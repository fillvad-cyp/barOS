import Foundation
import CoreAudio
import AudioToolbox
import Darwin
import os

/// Real-time system-audio Live DJ Jam Sync engine for BarOS.
///
/// Architecture:
/// - **macOS 14.2+ CoreAudio Process Tap (`CATapDescription` + `AudioHardwareCreateProcessTap`)**:
///   Captures global system audio (Yandex Music web/desktop, Spotify, YouTube, etc.) into a
///   private aggregate device while excluding BarOS's own PID so BarOS's synth never feeds back.
/// - **Real-time safe IOProc -> lock-protected ring buffer**:
///   Zero Swift allocations and zero blocking stalls on the CoreAudio IO thread (`os_unfair_lock_trylock`).
/// - **Dedicated utility DSP queue**:
///   - Bass/kick low-pass (~160 Hz) onset flux + harmonic comb autocorrelation BPM tracker (`75...168 BPM`)
///   - Adaptive peak picker for live beat pulses + soft 1/16th beat-quantize lookahead (`nextSubdivisionDelaySeconds`)
///   - 36-bin Goertzel chromagram (`C2..B4`, 3 octaves × 12 semitones) + Krumhansl-Kessler 24-key detector
///     with 1.8s switching hysteresis
/// - **Zero idle CPU (`0.0%`)**:
///   Lazily created only in `start(...)` and completely torn down in `stop()`. Falls back seamlessly
///   to the internal manual BPM + Key clock on macOS 13 or if CoreAudio tap creation fails.
public final class LiveJamEngine: @unchecked Sendable {

    // MARK: - Lock-Protected Real-Time Safe Mono Ring Buffer

    private final class MonoRingBuffer: @unchecked Sendable {
        static let capacity = 65_536 // power of two (~1.36s @ 48 kHz)
        static let mask = capacity - 1

        private let lockPtr: os_unfair_lock_t
        private let storage: UnsafeMutablePointer<Float>
        private var readIndex: Int = 0
        private var writeIndex: Int = 0
        private var available: Int = 0

        init() {
            lockPtr = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
            lockPtr.initialize(to: os_unfair_lock())
            storage = UnsafeMutablePointer<Float>.allocate(capacity: Self.capacity)
            storage.initialize(repeating: 0.0, count: Self.capacity)
        }

        deinit {
            storage.deinitialize(count: Self.capacity)
            storage.deallocate()
            lockPtr.deinitialize(count: 1)
            lockPtr.deallocate()
        }

        func reset() {
            os_unfair_lock_lock(lockPtr)
            readIndex = 0
            writeIndex = 0
            available = 0
            os_unfair_lock_unlock(lockPtr)
        }

        /// Called directly on CoreAudio's real-time IOProc thread.
        /// Never allocates and never blocks (uses `os_unfair_lock_trylock`).
        func writeFromAudioBufferList(_ inputData: UnsafePointer<AudioBufferList>) {
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
            guard !abl.isEmpty else { return }

            let floatSize = MemoryLayout<Float>.size
            let isNonInterleavedStereo = (abl.count >= 2 && abl[0].mNumberChannels == 1 && abl[1].mNumberChannels == 1)
            let isInterleavedMulti = (abl[0].mNumberChannels >= 2)

            let frameCount: Int
            let ptr0: UnsafePointer<Float>?
            let ptr1: UnsafePointer<Float>?
            let interleavedChannels: Int

            if isNonInterleavedStereo {
                guard let d0 = abl[0].mData, let d1 = abl[1].mData else { return }
                let n0 = Int(abl[0].mDataByteSize) / floatSize
                let n1 = Int(abl[1].mDataByteSize) / floatSize
                frameCount = min(n0, n1)
                ptr0 = UnsafePointer(d0.assumingMemoryBound(to: Float.self))
                ptr1 = UnsafePointer(d1.assumingMemoryBound(to: Float.self))
                interleavedChannels = 1
            } else if isInterleavedMulti {
                guard let d0 = abl[0].mData else { return }
                interleavedChannels = Int(abl[0].mNumberChannels)
                frameCount = Int(abl[0].mDataByteSize) / (floatSize * interleavedChannels)
                ptr0 = UnsafePointer(d0.assumingMemoryBound(to: Float.self))
                ptr1 = nil
            } else {
                guard let d0 = abl[0].mData else { return }
                interleavedChannels = 1
                frameCount = Int(abl[0].mDataByteSize) / floatSize
                ptr0 = UnsafePointer(d0.assumingMemoryBound(to: Float.self))
                ptr1 = nil
            }

            guard frameCount > 0, let base0 = ptr0 else { return }
            guard os_unfair_lock_trylock(lockPtr) else { return }

            let cap = Self.capacity
            let m = Self.mask
            var w = writeIndex

            if isNonInterleavedStereo, let base1 = ptr1 {
                for f in 0..<frameCount {
                    var s = 0.5 * (base0[f] + base1[f])
                    if !s.isFinite { s = 0.0 }
                    storage[w] = s
                    w = (w + 1) & m
                }
            } else if isInterleavedMulti {
                let stride = interleavedChannels
                for f in 0..<frameCount {
                    let off = f * stride
                    var s = 0.5 * (base0[off] + base0[off + 1])
                    if !s.isFinite { s = 0.0 }
                    storage[w] = s
                    w = (w + 1) & m
                }
            } else {
                for f in 0..<frameCount {
                    var s = base0[f]
                    if !s.isFinite { s = 0.0 }
                    storage[w] = s
                    w = (w + 1) & m
                }
            }

            writeIndex = w
            let nextAvail = available + frameCount
            if nextAvail > cap {
                let overflow = nextAvail - cap
                readIndex = (readIndex + overflow) & m
                available = cap
            } else {
                available = nextAvail
            }

            os_unfair_lock_unlock(lockPtr)
        }

        /// Drains up to `maxCount` mono samples into `dest` on the analysis queue.
        func drain(into dest: UnsafeMutablePointer<Float>, maxCount: Int) -> Int {
            guard maxCount > 0 else { return 0 }
            os_unfair_lock_lock(lockPtr)
            let count = min(available, maxCount)
            if count == 0 {
                os_unfair_lock_unlock(lockPtr)
                return 0
            }

            let cap = Self.capacity
            let firstChunk = min(count, cap - readIndex)
            dest.update(from: storage.advanced(by: readIndex), count: firstChunk)
            if count > firstChunk {
                dest.advanced(by: firstChunk).update(from: storage, count: count - firstChunk)
            }
            readIndex = (readIndex + count) & Self.mask
            available -= count
            os_unfair_lock_unlock(lockPtr)
            return count
        }
    }

    // MARK: - Constants & Krumhansl-Kessler Key Profiles

    private static let hopSize = 1024             // ~21.3ms @ 48kHz, ~23.2ms @ 44.1kHz
    private static let chromaWindowSize = 2048    // 2x-decimated sliding window (= 4096 input samples, hopped every 2048 input samples)
    private static let chromaHopDecimated = 1024  // 2048 input samples -> 1024 decimated samples (~42.7ms @ 48kHz / ~46.4ms @ 44.1kHz)
    private static let fluxHistoryCapacity = 256  // ~5.4s @ 48kHz
    private static let minBPM: Double = 75.0
    private static let maxBPM: Double = 168.0
    private static let musicRMSThreshold: Double = 0.004
    private static let musicHoldSeconds: TimeInterval = 1.8
    private static let keySwitchHysteresisSeconds: TimeInterval = 1.8
    private static let initialKeyLockSeconds: TimeInterval = 0.85

    // Krumhansl-Kessler tonal hierarchy templates (normalized to zero-mean unit-norm)
    private static let kkMajorNormalized: [Double] = normalizeProfile([
        6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88
    ])
    private static let kkMinorNormalized: [Double] = normalizeProfile([
        6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17
    ])

    private static func normalizeProfile(_ raw: [Double]) -> [Double] {
        let mean = raw.reduce(0.0, +) / Double(raw.count)
        let centered = raw.map { $0 - mean }
        let norm = sqrt(centered.reduce(0.0) { $0 + $1 * $1 })
        guard norm > 1e-9 else { return centered }
        return centered.map { $0 / norm }
    }

    // MARK: - Public Callback & State

    public var onJamStateUpdate: ((
        _ bpm: Double,
        _ keyRoot: Int,
        _ isMinor: Bool,
        _ musicDetected: Bool,
        _ audioTapActive: Bool,
        _ beatTimestamp: TimeInterval?,
        _ beatIndex: Int,
        _ liveEnergy: Float
    ) -> Void)?

    public var isTapActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isTapActive
    }

    // MARK: - Thread-Safe Synchronization & CoreAudio Handles

    private let stateLock = NSLock()
    private let analysisQueue = DispatchQueue(label: "com.baros.livejam.dsp", qos: .utility)
    private let ringBuffer = MonoRingBuffer()

    private var _isRunning: Bool = false
    private var _isTapActive: Bool = false
    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var analysisTimer: DispatchSourceTimer?

    // Shared beat/key snapshot (protected by `stateLock` for lock-safe reads from `nextSubdivisionDelaySeconds`)
    private var manualBPM: Double = 120.0
    private var manualRoot: Int = 9
    private var manualIsMinor: Bool = true

    private var currentBPM: Double = 120.0
    private var currentKeyRoot: Int = 9
    private var currentIsMinor: Bool = true
    private var beatAnchorTime: TimeInterval = 0
    private var currentBeatIndex: Int = 0
    private var currentMusicDetected: Bool = false
    private var currentLiveEnergy: Float = 0

    // MARK: - DSP State (Owned Exclusively by `analysisQueue`)

    private var sampleRate: Double = 48_000.0
    private var drainScratch = [Float](repeating: 0, count: 4096)
    private var hopAccumulator = [Float](repeating: 0, count: LiveJamEngine.hopSize)
    private var hopFillCount: Int = 0

    // Bass onset & beat tracking state
    private var bassLPAlpha: Double = 0.0207
    private var bassLPState: Double = 0.0
    private var prevBassLog: Double = 0.0
    private var prevFlux: Double = 0.0
    private var fluxHistory = [Double](repeating: 0, count: LiveJamEngine.fluxHistoryCapacity)
    private var fluxWriteIdx: Int = 0
    private var fluxCount: Int = 0
    private var hopsSinceBPMEstimate: Int = 0
    private var hasLockedBPM: Bool = false
    private var pendingShiftBPM: Double = 0.0
    private var pendingShiftCount: Int = 0
    private var lastMusicAudioTime: TimeInterval = 0
    private var lastBeatEmitTime: TimeInterval = 0
    private var missedBeatsCount: Int = 0
    private var smoothedEnergy: Float = 0

    // Decimated 2x anti-aliased chromagram & Goertzel key detector state
    private var aaLPAlpha: Float = 0.16
    private var aaLP1: Float = 0
    private var aaLP2: Float = 0
    private var decimToggle: Bool = false
    private var chromaWindow = [Float](repeating: 0, count: LiveJamEngine.chromaWindowSize)
    private var chromaWindowed = [Float](repeating: 0, count: LiveJamEngine.chromaWindowSize)
    private var chromaNewDecim = [Float](repeating: 0, count: LiveJamEngine.chromaHopDecimated)
    private var chromaNewFill: Int = 0
    private var hannWindow = [Float](repeating: 0, count: LiveJamEngine.chromaWindowSize)
    private var goertzelCoeffs = [Float](repeating: 0, count: 36)
    private var frameChromaScratch = [Double](repeating: 0, count: 12)
    private var bpmScoresScratch = [Double](repeating: 0, count: LiveJamEngine.fluxHistoryCapacity)
    private var avgChroma = [Double](repeating: 0, count: 12)
    private var hasLockedInitialKey: Bool = false
    private var candidateKeyRoot: Int = 9
    private var candidateKeyIsMinor: Bool = true
    private var candidateKeySeconds: TimeInterval = 0

    // Update throttle tracking
    private var lastPublishedBPM: Double = -1
    private var lastPublishedRoot: Int = -1
    private var lastPublishedIsMinor: Bool = true
    private var lastPublishedMusicDetected: Bool = false
    private var lastPublishedTapActive: Bool = false
    private var lastPublishedEnergy: Float = -1
    private var lastEnergyPublishTime: TimeInterval = 0

    // MARK: - Init / Deinit

    public init() {
        let n = Self.chromaWindowSize
        let denom = Double(n - 1)
        for i in 0..<n {
            hannWindow[i] = Float(0.5 * (1.0 - cos(2.0 * Double.pi * Double(i) / denom)))
        }
        recomputeSampleRateDSP(sampleRate: 48_000.0)
    }

    deinit {
        stop()
    }

    // MARK: - Public Lifecycle API

    public func start(fallbackBPM: Double, fallbackRoot: Int, fallbackIsMinor: Bool) {
        let safeBPM = Self.clampBPM(fallbackBPM)
        let safeRoot = Self.normalizePitchClass(fallbackRoot)

        stateLock.lock()
        manualBPM = safeBPM
        manualRoot = safeRoot
        manualIsMinor = fallbackIsMinor

        if _isRunning {
            let musicActive = currentMusicDetected
            if !musicActive {
                currentBPM = safeBPM
                currentKeyRoot = safeRoot
                currentIsMinor = fallbackIsMinor
            }
            stateLock.unlock()
            return
        }

        _isRunning = true
        let now = Date().timeIntervalSince1970
        currentBPM = safeBPM
        currentKeyRoot = safeRoot
        currentIsMinor = fallbackIsMinor
        beatAnchorTime = now
        currentBeatIndex = 0
        currentMusicDetected = false
        currentLiveEnergy = 0
        stateLock.unlock()

        var tapOK = false
        var detectedSR: Double = 48_000.0
        if #available(macOS 14.2, *) {
            let result = createAndStartProcessTap()
            tapOK = result.started
            detectedSR = result.sampleRate
        }

        stateLock.lock()
        guard _isRunning else {
            stateLock.unlock()
            if tapOK {
                tearDownProcessTap()
            }
            return
        }
        _isTapActive = tapOK
        stateLock.unlock()

        analysisQueue.async { [weak self] in
            guard let self else { return }
            self.resetDSPState(sampleRate: detectedSR, now: now, fallbackBPM: safeBPM, fallbackRoot: safeRoot, fallbackIsMinor: fallbackIsMinor)
            self.emitState(
                bpm: safeBPM,
                keyRoot: safeRoot,
                isMinor: fallbackIsMinor,
                musicDetected: false,
                audioTapActive: tapOK,
                beatTimestamp: nil,
                beatIndex: 0,
                liveEnergy: 0,
                force: true
            )
            self.startAnalysisTimerOnQueue()
        }
    }

    public func stop() {
        stateLock.lock()
        _isRunning = false
        _isTapActive = false
        currentMusicDetected = false
        currentLiveEnergy = 0
        beatAnchorTime = 0
        currentBeatIndex = 0
        let timerToCancel = analysisTimer
        analysisTimer = nil
        stateLock.unlock()

        timerToCancel?.cancel()

        // Always tear down CoreAudio resources cleanly without holding `stateLock`
        tearDownProcessTap()
        ringBuffer.reset()
    }

    public func updateManualFallback(bpm: Double, root: Int, isMinor: Bool) {
        let safeBPM = Self.clampBPM(bpm)
        let safeRoot = Self.normalizePitchClass(root)

        stateLock.lock()
        manualBPM = safeBPM
        manualRoot = safeRoot
        manualIsMinor = isMinor
        let running = _isRunning
        let musicActive = currentMusicDetected
        let tapActive = _isTapActive
        let beatIdx = currentBeatIndex
        if !musicActive {
            currentBPM = safeBPM
            currentKeyRoot = safeRoot
            currentIsMinor = isMinor
        }
        stateLock.unlock()

        if running && !musicActive {
            analysisQueue.async { [weak self] in
                self?.emitState(
                    bpm: safeBPM,
                    keyRoot: safeRoot,
                    isMinor: isMinor,
                    musicDetected: false,
                    audioTapActive: tapActive,
                    beatTimestamp: nil,
                    beatIndex: beatIdx,
                    liveEnergy: 0,
                    force: false
                )
            }
        }
    }

    /// Returns a tiny lookahead snap delay (`0...maxLookaheadSeconds`) to align slightly-early
    /// taps onto the next musical subdivision (default 1/16th note). Returns `0` when inactive,
    /// already on/past the grid, or farther than `maxLookaheadSeconds` from the next grid tick.
    public func nextSubdivisionDelaySeconds(
        subdivisionPerBeat: Double = 4.0,
        maxLookaheadSeconds: Double = 0.042
    ) -> TimeInterval {
        guard subdivisionPerBeat > 0.0, maxLookaheadSeconds > 0.0 else { return 0.0 }

        stateLock.lock()
        let running = _isRunning
        let bpm = currentBPM
        let anchor = beatAnchorTime
        stateLock.unlock()

        guard running, anchor > 0.0 else { return 0.0 }

        let safeBPM = max(65.0, min(180.0, bpm))
        let stepPeriod = (60.0 / safeBPM) / subdivisionPerBeat
        guard stepPeriod > 0.01 else { return 0.0 }

        let now = Date().timeIntervalSince1970
        let elapsed = now - anchor

        if elapsed < 0.0 {
            let wait = -elapsed
            return wait <= maxLookaheadSeconds ? wait : 0.0
        }

        let phaseInStep = elapsed.truncatingRemainder(dividingBy: stepPeriod)
        // Already on or just after a grid tick -> fire immediately at 0ms latency
        if phaseInStep <= 0.014 {
            return 0.0
        }

        let toNext = stepPeriod - phaseInStep
        if toNext > 0.003 && toNext <= maxLookaheadSeconds {
            return toNext
        }
        return 0.0
    }

    // MARK: - CoreAudio Process Tap (macOS 14.2+)

    @available(macOS 14.2, *)
    private func createAndStartProcessTap() -> (started: Bool, sampleRate: Double) {
        // 1. Translate BarOS's own PID to a CoreAudio Process Object so we exclude our synth cleanly
        var selfProcessObj = AudioObjectID(kAudioObjectUnknown)
        var pidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var myPID = pid_t(getpid())
        var objSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let pidQualSize = UInt32(MemoryLayout<pid_t>.size)

        let pidStatus = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &pidAddr,
            pidQualSize,
            &myPID,
            &objSize,
            &selfProcessObj
        )
        let excludedProcesses: [AudioObjectID] = (pidStatus == noErr && selfProcessObj != AudioObjectID(kAudioObjectUnknown))
            ? [selfProcessObj]
            : []

        // 2. Build private global stereo process tap description excluding BarOS itself
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedProcesses)
        desc.uuid = UUID()
        desc.name = "BarOSJamTap"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted

        var createdTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(desc, &createdTapID)
        guard tapStatus == noErr, createdTapID != AudioObjectID(kAudioObjectUnknown) else {
            return (false, 48_000.0)
        }

        // Read tap stream sample rate hint
        var detectedSR: Double = 48_000.0
        var tapASBD = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(createdTapID, &fmtAddr, 0, nil, &asbdSize, &tapASBD) == noErr,
           tapASBD.mSampleRate.isFinite,
           tapASBD.mSampleRate >= 8_000.0,
           tapASBD.mSampleRate <= 192_000.0 {
            detectedSR = tapASBD.mSampleRate
        }

        // 3. Create private aggregate device wrapping the tap
        let tapUIDString = desc.uuid.uuidString
        let aggUID = "com.baros.jam.aggregate.\(UUID().uuidString)"
        let tapList: [[String: Any]] = [
            [
                kAudioSubTapUIDKey: tapUIDString,
                kAudioSubTapDriftCompensationKey: true
            ]
        ]

        let tapOnlyDict: [String: Any] = [
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceNameKey: "BarOSJamAggregate",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: tapList
        ]

        var createdAggID = AudioObjectID(kAudioObjectUnknown)
        var aggStatus = AudioHardwareCreateAggregateDevice(tapOnlyDict as CFDictionary, &createdAggID)

        // Fallback for macOS 14.2 builds requiring an explicit clock sub-device
        if aggStatus != noErr || createdAggID == AudioObjectID(kAudioObjectUnknown) {
            if let defaultOutUID = Self.defaultOutputDeviceUID() {
                let clockedDict: [String: Any] = [
                    kAudioAggregateDeviceUIDKey: "com.baros.jam.aggregate.\(UUID().uuidString)",
                    kAudioAggregateDeviceNameKey: "BarOSJamAggregate",
                    kAudioAggregateDeviceIsPrivateKey: true,
                    kAudioAggregateDeviceIsStackedKey: false,
                    kAudioAggregateDeviceMainSubDeviceKey: defaultOutUID,
                    kAudioAggregateDeviceSubDeviceListKey: [
                        [kAudioSubDeviceUIDKey: defaultOutUID]
                    ],
                    kAudioAggregateDeviceTapAutoStartKey: true,
                    kAudioAggregateDeviceTapListKey: tapList
                ]
                createdAggID = AudioObjectID(kAudioObjectUnknown)
                aggStatus = AudioHardwareCreateAggregateDevice(clockedDict as CFDictionary, &createdAggID)
            }
        }

        guard aggStatus == noErr, createdAggID != AudioObjectID(kAudioObjectUnknown) else {
            _ = AudioHardwareDestroyProcessTap(createdTapID)
            return (false, 48_000.0)
        }

        // 4. Read nominal sample rate of the aggregate device
        var nominalSR: Float64 = detectedSR
        var srSize = UInt32(MemoryLayout<Float64>.size)
        var srAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(createdAggID, &srAddr, 0, nil, &srSize, &nominalSR) == noErr,
           nominalSR.isFinite,
           nominalSR >= 8_000.0,
           nominalSR <= 192_000.0 {
            detectedSR = nominalSR
        }

        // 5. Attach lock-free/trylock IOProc block and start streaming
        ringBuffer.reset()
        let ring = self.ringBuffer
        var createdProcID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&createdProcID, createdAggID, nil) { _, inInputData, _, _, _ in
            ring.writeFromAudioBufferList(inInputData)
        }

        guard procStatus == noErr, let validProcID = createdProcID else {
            _ = AudioHardwareDestroyAggregateDevice(createdAggID)
            _ = AudioHardwareDestroyProcessTap(createdTapID)
            return (false, 48_000.0)
        }

        let startStatus = AudioDeviceStart(createdAggID, validProcID)
        guard startStatus == noErr else {
            _ = AudioDeviceDestroyIOProcID(createdAggID, validProcID)
            _ = AudioHardwareDestroyAggregateDevice(createdAggID)
            _ = AudioHardwareDestroyProcessTap(createdTapID)
            return (false, 48_000.0)
        }

        stateLock.lock()
        tapID = createdTapID
        aggregateDeviceID = createdAggID
        ioProcID = validProcID
        stateLock.unlock()

        return (true, detectedSR)
    }

    private func tearDownProcessTap() {
        stateLock.lock()
        let activeAgg = aggregateDeviceID
        let activeProc = ioProcID
        let activeTap = tapID
        aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        ioProcID = nil
        tapID = AudioObjectID(kAudioObjectUnknown)
        _isTapActive = false
        stateLock.unlock()

        if activeAgg != AudioObjectID(kAudioObjectUnknown) {
            if let proc = activeProc {
                _ = AudioDeviceStop(activeAgg, proc)
                _ = AudioDeviceDestroyIOProcID(activeAgg, proc)
            }
            _ = AudioHardwareDestroyAggregateDevice(activeAgg)
        }

        if activeTap != AudioObjectID(kAudioObjectUnknown) {
            if #available(macOS 14.2, *) {
                _ = AudioHardwareDestroyProcessTap(activeTap)
            }
        }
    }

    private static func defaultOutputDeviceUID() -> String? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var devAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &devAddr,
            0,
            nil,
            &size,
            &deviceID
        ) == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return nil
        }

        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanaged: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &uidAddr, 0, nil, &uidSize, &unmanaged) == noErr,
              let cfStr = unmanaged?.takeRetainedValue() else {
            return nil
        }
        return cfStr as String
    }

    // MARK: - Analysis Loop (Utility Queue)

    private func startAnalysisTimerOnQueue() {
        stateLock.lock()
        let running = _isRunning
        let prevTimer = analysisTimer
        analysisTimer = nil
        stateLock.unlock()

        prevTimer?.cancel()
        guard running else { return }

        let timer = DispatchSource.makeTimerSource(queue: analysisQueue)
        timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(4))
        timer.setEventHandler { [weak self] in
            self?.processAnalysisTick()
        }

        stateLock.lock()
        guard _isRunning else {
            stateLock.unlock()
            timer.cancel()
            return
        }
        analysisTimer = timer
        stateLock.unlock()

        timer.resume()
    }

    private func resetDSPState(
        sampleRate sr: Double,
        now: TimeInterval,
        fallbackBPM: Double,
        fallbackRoot: Int,
        fallbackIsMinor: Bool
    ) {
        recomputeSampleRateDSP(sampleRate: sr)
        hopFillCount = 0
        bassLPState = 0.0
        prevBassLog = 0.0
        prevFlux = 0.0
        for i in 0..<fluxHistory.count { fluxHistory[i] = 0.0 }
        fluxWriteIdx = 0
        fluxCount = 0
        hopsSinceBPMEstimate = 0
        hasLockedBPM = false
        pendingShiftBPM = 0.0
        pendingShiftCount = 0
        lastMusicAudioTime = 0
        lastBeatEmitTime = now
        missedBeatsCount = 0
        smoothedEnergy = 0

        aaLP1 = 0
        aaLP2 = 0
        decimToggle = false
        for i in 0..<chromaWindow.count { chromaWindow[i] = 0 }
        chromaNewFill = 0
        for i in 0..<12 { avgChroma[i] = 0.0 }
        hasLockedInitialKey = false
        candidateKeyRoot = fallbackRoot
        candidateKeyIsMinor = fallbackIsMinor
        candidateKeySeconds = 0

        lastPublishedBPM = -1
        lastPublishedRoot = -1
        lastPublishedIsMinor = fallbackIsMinor
        lastPublishedMusicDetected = false
        lastPublishedTapActive = false
        lastPublishedEnergy = -1
        lastEnergyPublishTime = 0
    }

    private func recomputeSampleRateDSP(sampleRate sr: Double) {
        let safeSR = (sr.isFinite && sr >= 8_000.0 && sr <= 192_000.0) ? sr : 48_000.0
        self.sampleRate = safeSR

        // One-pole ~160 Hz lowpass for kick/bass energy
        self.bassLPAlpha = 1.0 - exp(-2.0 * Double.pi * 160.0 / safeSR)

        // Two-pole ~1200 Hz anti-alias lowpass before 2x decimation into Goertzel bank
        let aaCutoff = min(1_250.0, safeSR * 0.12)
        let wAA = 2.0 * Double.pi * aaCutoff / safeSR
        self.aaLPAlpha = Float(max(0.02, min(0.85, wAA / (1.0 + wAA))))

        // Precompute 36 Goertzel recurrence coefficients for C2 (MIDI 36) .. B4 (MIDI 71)
        let chromaSR = safeSR * 0.5
        for i in 0..<36 {
            let midi = 36 + i
            let freq = 440.0 * pow(2.0, Double(midi - 69) / 12.0)
            let omega = 2.0 * Double.pi * freq / chromaSR
            goertzelCoeffs[i] = Float(2.0 * cos(omega))
        }
    }

    private func processAnalysisTick() {
        stateLock.lock()
        guard _isRunning else {
            stateLock.unlock()
            return
        }
        let tapActive = _isTapActive
        let fbBPM = manualBPM
        let fbRoot = manualRoot
        let fbMinor = manualIsMinor
        stateLock.unlock()

        let now = Date().timeIntervalSince1970

        if !tapActive {
            // Clean internal fallback beat clock (macOS 13 or tap unavailable)
            advanceFallbackBeatClock(now: now, bpm: fbBPM, root: fbRoot, isMinor: fbMinor, tapActive: false)
            return
        }

        // Drain audio from lock-protected ring buffer in bounded chunks (zero allocations)
        let ring = self.ringBuffer
        var totalDrained = 0
        while totalDrained < 8192 {
            let count = drainScratch.withUnsafeMutableBufferPointer { buf -> Int in
                guard let base = buf.baseAddress else { return 0 }
                return ring.drain(into: base, maxCount: buf.count)
            }
            if count == 0 { break }
            totalDrained += count

            for i in 0..<count {
                let s = drainScratch[i]
                hopAccumulator[hopFillCount] = s
                hopFillCount += 1

                // Anti-alias lowpass + 2x decimation into chromagram window
                aaLP1 += aaLPAlpha * (s - aaLP1)
                aaLP2 += aaLPAlpha * (aaLP1 - aaLP2)
                if decimToggle {
                    chromaNewDecim[chromaNewFill] = aaLP2
                    chromaNewFill += 1
                    if chromaNewFill >= Self.chromaHopDecimated {
                        processChromaFrame()
                        chromaNewFill = 0
                    }
                }
                decimToggle.toggle()

                if hopFillCount >= Self.hopSize {
                    processBassHopFrame(now: now, tapActive: true, fallbackBPM: fbBPM, fallbackRoot: fbRoot, fallbackIsMinor: fbMinor)
                    hopFillCount = 0
                }
            }
        }

        // If tap delivered silence or no buffers recently, maintain hold expiration & fallback clock
        if totalDrained == 0 {
            stateLock.lock()
            let wasMusic = currentMusicDetected
            stateLock.unlock()

            if wasMusic && (now - lastMusicAudioTime) > Self.musicHoldSeconds {
                smoothedEnergy = 0
                stateLock.lock()
                currentMusicDetected = false
                currentLiveEnergy = 0
                currentBPM = fbBPM
                currentKeyRoot = fbRoot
                currentIsMinor = fbMinor
                let bIdx = currentBeatIndex
                stateLock.unlock()

                emitState(
                    bpm: fbBPM,
                    keyRoot: fbRoot,
                    isMinor: fbMinor,
                    musicDetected: false,
                    audioTapActive: true,
                    beatTimestamp: nil,
                    beatIndex: bIdx,
                    liveEnergy: 0,
                    force: true
                )
            } else if !wasMusic {
                advanceFallbackBeatClock(now: now, bpm: fbBPM, root: fbRoot, isMinor: fbMinor, tapActive: true)
            }
        }
    }

    private func advanceFallbackBeatClock(
        now: TimeInterval,
        bpm: Double,
        root: Int,
        isMinor: Bool,
        tapActive: Bool
    ) {
        let safeBPM = Self.clampBPM(bpm)
        let beatPeriod = 60.0 / safeBPM

        stateLock.lock()
        if beatAnchorTime <= 0 {
            beatAnchorTime = now
        }
        let elapsed = now - beatAnchorTime
        if elapsed >= beatPeriod {
            let steps = Int(floor(elapsed / beatPeriod))
            beatAnchorTime += Double(steps) * beatPeriod
            currentBeatIndex = (currentBeatIndex + steps) % 4
        }
        currentBPM = safeBPM
        currentKeyRoot = root
        currentIsMinor = isMinor
        currentMusicDetected = false
        currentLiveEnergy = 0
        let bIdx = currentBeatIndex
        stateLock.unlock()

        emitState(
            bpm: safeBPM,
            keyRoot: root,
            isMinor: isMinor,
            musicDetected: false,
            audioTapActive: tapActive,
            beatTimestamp: nil,
            beatIndex: bIdx,
            liveEnergy: 0,
            force: false
        )
    }

    // MARK: - Bass Onset, Beat Picker & Autocorrelation BPM Tracker

    private func processBassHopFrame(
        now: TimeInterval,
        tapActive: Bool,
        fallbackBPM: Double,
        fallbackRoot: Int,
        fallbackIsMinor: Bool
    ) {
        let n = Self.hopSize
        let invN = 1.0 / Double(n)
        let alpha = bassLPAlpha
        var lp = bassLPState
        var fullSumSq = 0.0
        var bassSumSq = 0.0

        for i in 0..<n {
            let x = Double(hopAccumulator[i])
            fullSumSq += x * x
            lp += alpha * (x - lp)
            bassSumSq += lp * lp
        }
        bassLPState = lp

        let fullRMS = sqrt(fullSumSq * invN)
        let bassRMS = sqrt(bassSumSq * invN)

        // 1. Music activity detection with 1.8s hold so brief bar pauses don't flicker
        let musicNow: Bool
        if fullRMS > Self.musicRMSThreshold {
            lastMusicAudioTime = now
            musicNow = true
        } else {
            musicNow = (lastMusicAudioTime > 0) && ((now - lastMusicAudioTime) <= Self.musicHoldSeconds)
        }

        // Smooth live energy (0...1) for OLED edge pulse
        let rawEnergy = Float(min(1.0, max(0.0, bassRMS * 5.2 + fullRMS * 1.4)))
        if musicNow {
            let smoothA: Float = (rawEnergy > smoothedEnergy) ? 0.45 : 0.16
            smoothedEnergy += (rawEnergy - smoothedEnergy) * smoothA
        } else {
            smoothedEnergy *= 0.80
            if smoothedEnergy < 0.005 { smoothedEnergy = 0 }
        }

        // 2. Log-compressed bass energy positive flux
        let bassLog = log1p(bassRMS * 42.0)
        let flux = max(0.0, bassLog - prevBassLog)
        prevBassLog = bassLog

        fluxHistory[fluxWriteIdx] = flux
        fluxWriteIdx = (fluxWriteIdx + 1) % Self.fluxHistoryCapacity
        if fluxCount < Self.fluxHistoryCapacity {
            fluxCount += 1
        }

        if !musicNow {
            prevFlux = flux
            hasLockedBPM = false
            pendingShiftCount = 0
            advanceFallbackBeatClock(now: now, bpm: fallbackBPM, root: fallbackRoot, isMinor: fallbackIsMinor, tapActive: tapActive)
            return
        }

        // 3. Periodic harmonic-comb autocorrelation BPM estimation (~every 250ms)
        hopsSinceBPMEstimate += 1
        if hopsSinceBPMEstimate >= 12 && fluxCount >= 96 {
            hopsSinceBPMEstimate = 0
            estimateBPMFromFluxHistory()
        }

        // 4. Adaptive peak picker for live beat pulses
        let localWindow = min(fluxCount, 20)
        var meanFlux = 0.0
        for k in 0..<localWindow {
            let idx = (fluxWriteIdx - 1 - k + Self.fluxHistoryCapacity) % Self.fluxHistoryCapacity
            meanFlux += fluxHistory[idx]
        }
        meanFlux /= Double(max(1, localWindow))

        var varFlux = 0.0
        for k in 0..<localWindow {
            let idx = (fluxWriteIdx - 1 - k + Self.fluxHistoryCapacity) % Self.fluxHistoryCapacity
            let d = fluxHistory[idx] - meanFlux
            varFlux += d * d
        }
        let stdFlux = sqrt(varFlux / Double(max(1, localWindow)))
        let threshold = meanFlux + 1.30 * stdFlux + 0.014

        stateLock.lock()
        let activeBPM = currentBPM
        let activeRoot = currentKeyRoot
        let activeMinor = currentIsMinor
        var beatIdx = currentBeatIndex
        stateLock.unlock()

        let beatPeriod = 60.0 / max(Self.minBPM, min(Self.maxBPM, activeBPM))
        let minInterBeat = max(0.27, beatPeriod * 0.60)
        let sinceLastBeat = now - lastBeatEmitTime

        var beatFiredTimestamp: TimeInterval? = nil

        if flux > threshold && flux >= prevFlux && sinceLastBeat >= minInterBeat {
            // Genuine acoustic kick/bass onset
            beatIdx = (beatIdx + 1) % 4
            lastBeatEmitTime = now
            missedBeatsCount = 0
            beatFiredTimestamp = now
        } else if sinceLastBeat >= beatPeriod * 1.03 && missedBeatsCount < 2 {
            // Brief breakdown phase-continuation so the 4/4 grid stays tight between drops
            beatIdx = (beatIdx + 1) % 4
            lastBeatEmitTime = now
            missedBeatsCount += 1
            beatFiredTimestamp = now
        }

        prevFlux = flux

        stateLock.lock()
        currentMusicDetected = true
        currentLiveEnergy = smoothedEnergy
        if let ts = beatFiredTimestamp {
            beatAnchorTime = ts
            currentBeatIndex = beatIdx
        }
        stateLock.unlock()

        emitState(
            bpm: activeBPM,
            keyRoot: activeRoot,
            isMinor: activeMinor,
            musicDetected: true,
            audioTapActive: tapActive,
            beatTimestamp: beatFiredTimestamp,
            beatIndex: beatIdx,
            liveEnergy: smoothedEnergy,
            force: beatFiredTimestamp != nil
        )
    }

    private func estimateBPMFromFluxHistory() {
        let frameRate = sampleRate / Double(Self.hopSize)
        let maxWindowFrames = min(fluxCount, min(Self.fluxHistoryCapacity, Int((4.5 * frameRate).rounded())))
        guard maxWindowFrames >= 80 else { return }

        let minLag = max(8, Int(floor(frameRate * 60.0 / Self.maxBPM)))
        let maxLag = min(maxWindowFrames / 2 - 1, Int(ceil(frameRate * 60.0 / Self.minBPM)))
        guard maxLag > minLag + 2 else { return }

        // Compute mean baseline over the active window
        let cap = Self.fluxHistoryCapacity
        let startIdx = (fluxWriteIdx - maxWindowFrames + cap) % cap
        var mean = 0.0
        for i in 0..<maxWindowFrames {
            mean += fluxHistory[(startIdx + i) % cap]
        }
        mean /= Double(maxWindowFrames)
        let baseline = mean * 0.45

        func rawAutocorr(_ lag: Int) -> Double {
            guard lag > 0 && lag < maxWindowFrames - 8 else { return 0.0 }
            let count = maxWindowFrames - lag
            var sum = 0.0
            for i in lag..<maxWindowFrames {
                let a = max(0.0, fluxHistory[(startIdx + i) % cap] - baseline)
                let b = max(0.0, fluxHistory[(startIdx + i - lag) % cap] - baseline)
                sum += a * b
            }
            return sum / Double(count)
        }

        var bestLag = minLag
        var bestScore = -1.0
        for i in minLag...maxLag {
            bpmScoresScratch[i] = 0.0
        }

        for lag in minLag...maxLag {
            let r1 = rawAutocorr(lag)
            let r2 = (lag * 2 < maxWindowFrames - 8) ? rawAutocorr(lag * 2) : 0.0
            let r3 = (lag * 3 < maxWindowFrames - 8) ? rawAutocorr(lag * 3) : 0.0
            let comb = r1 + 0.50 * r2 + 0.25 * r3

            // Gentle perceptual tempo preference centered around ~120 BPM (95...145 sweet spot)
            let candBPM = frameRate * 60.0 / Double(lag)
            let logRatio = log2(candBPM / 118.0)
            let priorWeight = exp(-0.5 * (logRatio / 0.42) * (logRatio / 0.42))
            let weighted = comb * priorWeight

            bpmScoresScratch[lag] = weighted
            if weighted > bestScore {
                bestScore = weighted
                bestLag = lag
            }
        }

        guard bestScore > 1e-5 else { return }

        // Parabolic interpolation around bestLag for sub-frame BPM precision
        var refinedLag = Double(bestLag)
        if bestLag > minLag && bestLag < maxLag {
            let y0 = bpmScoresScratch[bestLag - 1]
            let y1 = bpmScoresScratch[bestLag]
            let y2 = bpmScoresScratch[bestLag + 1]
            let denom = y0 - 2.0 * y1 + y2
            if abs(denom) > 1e-12 {
                let delta = max(-0.5, min(0.5, 0.5 * (y0 - y2) / denom))
                refinedLag += delta
            }
        }

        let estimatedBPM = max(Self.minBPM, min(Self.maxBPM, frameRate * 60.0 / refinedLag))

        stateLock.lock()
        let prevBPM = currentBPM
        var nextBPM = prevBPM

        if !hasLockedBPM {
            // Fast initial lock onto the song's tempo
            nextBPM = estimatedBPM
            hasLockedBPM = true
            pendingShiftCount = 0
        } else {
            let diff = abs(estimatedBPM - prevBPM)
            if diff <= 12.0 {
                // Smooth exponential tracking
                nextBPM = prevBPM * 0.84 + estimatedBPM * 0.16
                pendingShiftCount = 0
            } else {
                // Require 3 consistent estimates before snapping across a large tempo jump (e.g. next song)
                if abs(estimatedBPM - pendingShiftBPM) <= 5.0 {
                    pendingShiftCount += 1
                } else {
                    pendingShiftBPM = estimatedBPM
                    pendingShiftCount = 1
                }
                if pendingShiftCount >= 3 {
                    nextBPM = prevBPM * 0.55 + estimatedBPM * 0.45
                    pendingShiftCount = 0
                }
            }
        }
        currentBPM = (nextBPM * 10.0).rounded() / 10.0
        stateLock.unlock()
    }

    // MARK: - 36-Bin Goertzel Chromagram + Krumhansl-Kessler 24-Key Detector

    private func processChromaFrame() {
        // Shift sliding 2048-sample decimated window by 1024 samples (50% overlap)
        let half = Self.chromaHopDecimated
        let full = Self.chromaWindowSize
        for i in 0..<half {
            chromaWindow[i] = chromaWindow[i + half]
            chromaWindow[i + half] = chromaNewDecim[i]
        }

        // Apply Hann window and measure frame energy
        var sumSq: Float = 0
        for i in 0..<full {
            let w = chromaWindow[i] * hannWindow[i]
            chromaWindowed[i] = w
            sumSq += w * w
        }
        let rms = sqrt(sumSq / Float(full))
        guard rms > 0.0025 else { return }

        // Evaluate 36 Goertzel bins (C2..B4 = 3 octaves × 12 semitones)
        for pc in 0..<12 {
            frameChromaScratch[pc] = 0.0
        }

        for bin in 0..<36 {
            let c = goertzelCoeffs[bin]
            var s0: Float = 0
            var s1: Float = 0
            var s2: Float = 0

            for n in 0..<full {
                s0 = chromaWindowed[n] + c * s1 - s2
                s2 = s1
                s1 = s0
            }

            let magSq = max(0.0, Double(s1 * s1 + s2 * s2 - c * s1 * s2))
            let mag = sqrt(magSq)
            let octave = bin / 12
            let octaveWeight: Double
            switch octave {
            case 0: octaveWeight = 0.88 // C2..B2 (strong bass root cues)
            case 1: octaveWeight = 1.00 // C3..B3 (core harmony)
            default: octaveWeight = 0.92 // C4..B4 (melody/chords)
            }
            frameChromaScratch[bin % 12] += mag * octaveWeight
        }

        // Normalize instantaneous chroma vector (L2) and EMA-average over ~3.5s
        var normSq = 0.0
        for pc in 0..<12 {
            normSq += frameChromaScratch[pc] * frameChromaScratch[pc]
        }
        guard normSq > 1e-9 else { return }
        let invNorm = 1.0 / sqrt(normSq)

        let dtChroma = Double(Self.chromaHopDecimated * 2) / sampleRate
        let chromaAlpha = 1.0 - exp(-dtChroma / 3.5)

        for pc in 0..<12 {
            let v = frameChromaScratch[pc] * invNorm
            avgChroma[pc] += chromaAlpha * (v - avgChroma[pc])
        }

        // Correlate averaged 12-bin chromagram against all 24 Krumhansl-Kessler Major & Minor keys
        let meanC = avgChroma.reduce(0.0, +) / 12.0
        var normSqC = 0.0
        for pc in 0..<12 {
            let d = avgChroma[pc] - meanC
            normSqC += d * d
        }
        guard normSqC > 1e-10 else { return }
        let invNormC = 1.0 / sqrt(normSqC)

        stateLock.lock()
        let curRoot = currentKeyRoot
        let curMinor = currentIsMinor
        stateLock.unlock()

        var bestRoot = curRoot
        var bestIsMinor = curMinor
        var bestCorr = -2.0
        var currentKeyCorr = -2.0

        for root in 0..<12 {
            var corrMaj = 0.0
            var corrMin = 0.0
            for iv in 0..<12 {
                let cVal = (avgChroma[(root + iv) % 12] - meanC) * invNormC
                corrMaj += cVal * Self.kkMajorNormalized[iv]
                corrMin += cVal * Self.kkMinorNormalized[iv]
            }

            if root == curRoot && !curMinor { currentKeyCorr = corrMaj }
            if root == curRoot && curMinor { currentKeyCorr = corrMin }

            if corrMaj > bestCorr {
                bestCorr = corrMaj
                bestRoot = root
                bestIsMinor = false
            }
            if corrMin > bestCorr {
                bestCorr = corrMin
                bestRoot = root
                bestIsMinor = true
            }
        }

        // Apply ~1.8s dominance hysteresis so key stays rock-solid while a song plays
        if bestRoot == curRoot && bestIsMinor == curMinor {
            candidateKeySeconds = 0
            if bestCorr > 0.30 {
                hasLockedInitialKey = true
            }
            return
        }

        let requiredMargin = hasLockedInitialKey ? 0.045 : 0.015
        let requiredHold = hasLockedInitialKey ? Self.keySwitchHysteresisSeconds : Self.initialKeyLockSeconds

        if bestCorr > 0.24 && bestCorr > (currentKeyCorr + requiredMargin) {
            if bestRoot == candidateKeyRoot && bestIsMinor == candidateKeyIsMinor {
                candidateKeySeconds += dtChroma
            } else {
                candidateKeyRoot = bestRoot
                candidateKeyIsMinor = bestIsMinor
                candidateKeySeconds = dtChroma
            }

            if candidateKeySeconds >= requiredHold {
                hasLockedInitialKey = true
                candidateKeySeconds = 0
                stateLock.lock()
                currentKeyRoot = bestRoot
                currentIsMinor = bestIsMinor
                let bpm = currentBPM
                let music = currentMusicDetected
                let tap = _isTapActive
                let bIdx = currentBeatIndex
                let energy = currentLiveEnergy
                stateLock.unlock()

                emitState(
                    bpm: bpm,
                    keyRoot: bestRoot,
                    isMinor: bestIsMinor,
                    musicDetected: music,
                    audioTapActive: tap,
                    beatTimestamp: nil,
                    beatIndex: bIdx,
                    liveEnergy: energy,
                    force: true
                )
            }
        } else {
            candidateKeySeconds = max(0, candidateKeySeconds - dtChroma * 0.5)
        }
    }

    // MARK: - Throttled Callback Emission

    private func emitState(
        bpm: Double,
        keyRoot: Int,
        isMinor: Bool,
        musicDetected: Bool,
        audioTapActive: Bool,
        beatTimestamp: TimeInterval?,
        beatIndex: Int,
        liveEnergy: Float,
        force: Bool
    ) {
        let now = Date().timeIntervalSince1970
        let roundedBPM = (bpm * 10.0).rounded() / 10.0
        let significantChange = force
            || beatTimestamp != nil
            || abs(roundedBPM - lastPublishedBPM) >= 0.5
            || keyRoot != lastPublishedRoot
            || isMinor != lastPublishedIsMinor
            || musicDetected != lastPublishedMusicDetected
            || audioTapActive != lastPublishedTapActive
            || (musicDetected && abs(liveEnergy - lastPublishedEnergy) >= 0.06 && (now - lastEnergyPublishTime) >= 0.09)
            || (!musicDetected && lastPublishedEnergy > 0.001 && liveEnergy <= 0.001)

        guard significantChange else { return }

        lastPublishedBPM = roundedBPM
        lastPublishedRoot = keyRoot
        lastPublishedIsMinor = isMinor
        lastPublishedMusicDetected = musicDetected
        lastPublishedTapActive = audioTapActive
        lastPublishedEnergy = liveEnergy
        lastEnergyPublishTime = now

        onJamStateUpdate?(
            roundedBPM,
            keyRoot,
            isMinor,
            musicDetected,
            audioTapActive,
            beatTimestamp,
            beatIndex,
            liveEnergy
        )
    }

    // MARK: - Helpers

    private static func clampBPM(_ bpm: Double) -> Double {
        guard bpm.isFinite else { return 120.0 }
        return max(65.0, min(180.0, bpm))
    }

    private static func normalizePitchClass(_ root: Int) -> Int {
        ((root % 12) + 12) % 12
    }
}
