import Foundation
import IOKit
import Darwin

/// Ultra-lightweight (<0.1% CPU) zero-sudo hardware telemetry poller for Intel & Apple Silicon Macs.
/// Polls AppleSmartBattery, AppleSMC (Intel & M1/M2 SoC temp, fan RPM, PSTR system watts) with
/// dynamic IOHIDEventSystemClient thermal fallback, dual-GPU auto-detection, Mach CPU load + RAM,
/// 12h/24h clock, charging plug-in wave, and MediaRemote + macOS 15.4+ push Now Playing.
public final class HardwareTelemetry: @unchecked Sendable {
    // MARK: - AppleSMC 80-byte kernel ABI (verified on x86_64 & arm64 LP64)
    private struct SMCKeyDataVers {
        var major: UInt8 = 0
        var minor: UInt8 = 0
        var build: UInt8 = 0
        var reserved: UInt8 = 0
        var release: UInt16 = 0
    }

    private struct SMCKeyDataPLimit {
        var version: UInt16 = 0
        var length: UInt16 = 0
        var cpuPLimit: UInt32 = 0
        var gpuPLimit: UInt32 = 0
        var memPLimit: UInt32 = 0
    }

    private struct SMCKeyDataKeyInfo {
        var dataSize: UInt32 = 0
        var dataType: UInt32 = 0
        var dataAttributes: UInt8 = 0
        var pad0: UInt8 = 0
        var pad1: UInt8 = 0
        var pad2: UInt8 = 0
    }

    private typealias SMCBytes = (
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
    )

    private struct SMCKeyData {
        var key: UInt32 = 0
        var vers = SMCKeyDataVers()
        var pLimitData = SMCKeyDataPLimit()
        var keyInfo = SMCKeyDataKeyInfo()
        var result: UInt8 = 0
        var status: UInt8 = 0
        var data8: UInt8 = 0
        var pad: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: SMCBytes = (
            0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0
        )
    }

    // MARK: - Dynamic IOHIDEventSystemClient Bindings (Apple Silicon Zero-Sudo Fallback)
    private typealias IOHIDEventSystemClientCreateFn = @convention(c) (CFAllocator?) -> UnsafeMutableRawPointer?
    private typealias IOHIDEventSystemClientSetMatchingFn = @convention(c) (UnsafeMutableRawPointer, CFDictionary) -> Void
    private typealias IOHIDEventSystemClientCopyServicesFn = @convention(c) (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer?
    private typealias IOHIDServiceClientCopyPropertyFn = @convention(c) (UnsafeRawPointer, CFString) -> UnsafeMutableRawPointer?
    private typealias IOHIDServiceClientCopyEventFn = @convention(c) (UnsafeRawPointer, UInt32, UnsafeRawPointer?, UInt32) -> UnsafeMutableRawPointer?
    private typealias IOHIDEventGetFloatValueFn = @convention(c) (UnsafeRawPointer, UInt32) -> Double

    private static let iohidEventTypeTemperature: UInt32 = 15
    private static let iohidEventFieldTemperatureLevel: UInt32 = 15 << 16 // 0x000F0000

    private static let smcSelectorIndex: UInt32 = 2 // KERNEL_INDEX_SMC
    private static let smcCmdReadKey: UInt8 = 5
    private static let smcCmdGetKeyInfo: UInt8 = 9

    private static let intelCPUTempKeys = ["TC0P", "TC0E", "TC0D", "TC0F", "TCXC"]
    private static let appleSiliconTempKeys = [
        "Tp09", "Tp0T", "Tp01", "Tp05", "Tp0D", "Tp0H", "Tp0L", "Tp0P",
        "Tp0X", "Tp0b", "Tg05", "Tg0D", "Tg0L"
    ]
    private static let orderedCPUTempKeys: [String] = {
        #if arch(arm64)
        return appleSiliconTempKeys + intelCPUTempKeys
        #else
        return intelCPUTempKeys + appleSiliconTempKeys
        #endif
    }()
    private static let systemWattsKeys = ["PSTR", "PDTR"]

    // MARK: - Queues & Formatters
    private let queue = DispatchQueue(label: "com.baros.hardware.telemetry", qos: .utility)
    private let controls: HardwareControls
    private let clockFormatter24: DateFormatter
    private let clockFormatter12: DateFormatter

    private var timer: DispatchSourceTimer?
    private var isRunning: Bool = false

    // Persistent SMC & IOHID handles (used exclusively on `queue`)
    private var smcConn: io_connect_t = 0
    private var cachedTempSMCKey: String?
    private var smcTempExhausted: Bool = false
    private var cachedWattsSMCKey: String?
    private var smcWattsExhausted: Bool = false

    private var ioKitHandle: UnsafeMutableRawPointer?
    private var hidCreate: IOHIDEventSystemClientCreateFn?
    private var hidSetMatching: IOHIDEventSystemClientSetMatchingFn?
    private var hidCopyServices: IOHIDEventSystemClientCopyServicesFn?
    private var hidServiceCopyProperty: IOHIDServiceClientCopyPropertyFn?
    private var hidServiceCopyEvent: IOHIDServiceClientCopyEventFn?
    private var hidEventGetFloatValue: IOHIDEventGetFloatValueFn?
    private var hidClient: UnsafeMutableRawPointer?
    private var iohidSymbolsLoaded: Bool = false

    // Dual-GPU auto-detection cache (computed once on `queue`)
    private var dualGPUDetermined: Bool = false
    private var detectedHasDualGPU: Bool = false

    // Diagnostics metadata (cross-thread protected)
    private let diagLock = NSLock()
    private var _detectedTempSensorSource: String = "uninitialized"
    private var _smcAvailable: Bool = false
    private var _iohidAvailable: Bool = false
    private var _hasDualGPU: Bool = false

    /// Human-readable sensor source used for CPU/SoC temperature (for `barctl doctor`).
    public var detectedTempSensorSource: String {
        diagLock.lock()
        defer { diagLock.unlock() }
        return _detectedTempSensorSource
    }

    /// Alias matching `CONTRACT.md` for `detectedTempSensorSource`.
    public var detectedTempSensorName: String {
        detectedTempSensorSource
    }

    public var isSMCAvailable: Bool {
        diagLock.lock()
        defer { diagLock.unlock() }
        return _smcAvailable
    }

    public var isIOHIDAvailable: Bool {
        diagLock.lock()
        defer { diagLock.unlock() }
        return _iohidAvailable
    }

    public var hasDualGPUDetected: Bool {
        diagLock.lock()
        defer { diagLock.unlock() }
        return _hasDualGPU
    }

    // Cached CPU load counters for delta computation (used exclusively on `queue`)
    private var prevCPUUser: UInt64 = 0
    private var prevCPUSystem: UInt64 = 0
    private var prevCPUIdle: UInt64 = 0
    private var prevCPUNice: UInt64 = 0
    private var hasPrevCPUTicks: Bool = false

    // Charging plug-in transition tracking (used exclusively on `queue`)
    private var hasInitialBatterySample: Bool = false
    private var prevIsCharging: Bool = false

    // MediaRemote / Push / IPC override coordination (cross-thread protected)
    private let mediaSyncLock = NSLock()
    private var lastPolledMedia: MediaSnapshot?
    private var externalMediaOverrideUntil: TimeInterval = 0
    private var mediaPollInFlight: Bool = false
    private var mediaSourceIsPush: Bool = false

    public init(controls: HardwareControls? = nil) {
        self.controls = controls ?? HardwareControls()

        let df24 = DateFormatter()
        df24.locale = Locale(identifier: "en_US_POSIX")
        df24.dateFormat = "HH:mm"
        self.clockFormatter24 = df24

        let df12 = DateFormatter()
        df12.locale = Locale(identifier: "en_US_POSIX")
        df12.dateFormat = "h:mm a"
        self.clockFormatter12 = df12
    }

    deinit {
        stop()
    }

    // MARK: - Lifecycle

    public func start() {
        queue.async { [weak self] in
            guard let self, !self.isRunning else { return }
            self.isRunning = true

            self.loadIOHIDSymbolsIfNeeded()
            self.detectDualGPUIfNeeded()

            // Wire macOS 15.4+ push-based Spotify/Music observer cleanly
            self.controls.onPushMediaUpdate = { [weak self] snapshot in
                self?.handlePushMediaUpdate(snapshot)
            }

            // Prime CPU tick baseline before first interval so tick 2 has an immediate delta
            _ = self.sampleCPULoadPct()

            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(2500), leeway: .milliseconds(250))
            t.setEventHandler { [weak self] in
                self?.pollTick()
            }
            self.timer = t
            t.resume()
        }
    }

    public func stop() {
        queue.sync {
            isRunning = false
            controls.onPushMediaUpdate = nil
            timer?.setEventHandler {}
            timer?.cancel()
            timer = nil
            closeSMC()
            closeIOHID()
            hasPrevCPUTicks = false
            hasInitialBatterySample = false
            prevIsCharging = false
            cachedTempSMCKey = nil
            smcTempExhausted = false
            cachedWattsSMCKey = nil
            smcWattsExhausted = false
        }
    }

    /// Call when an external IPC source explicitly sets `state.media` to prevent MediaRemote overwrite.
    public func markExternalMediaOverride(holdSeconds: TimeInterval = 15.0) {
        mediaSyncLock.lock()
        externalMediaOverrideUntil = max(externalMediaOverrideUntil, Date().timeIntervalSinceReferenceDate + holdSeconds)
        mediaSourceIsPush = false
        mediaSyncLock.unlock()
    }

    // MARK: - Main Poll Tick (runs on `queue` every 2.5s)

    private func pollTick() {
        let cfg = BarConfigStore.shared.current

        let battery = sampleBattery()
        let tempReading = sampleCPUTempC(batteryFallback: battery.temperatureC)
        let fanRPM = readSMCFanRPM()
        let sysWatts = readSMCSystemWatts()
        let dualGPU = detectDualGPUIfNeeded()
        let dgpu = dualGPU ? sampleDiscreteActiveGPU() : false
        let cpuLoad = sampleCPULoadPct()
        let ram = sampleMemoryGB()
        let timeStr = (cfg.use24HourClock ? clockFormatter24 : clockFormatter12).string(from: Date())

        // Detect AC charging plug-in transition (only after initial baseline sample)
        if hasInitialBatterySample && !prevIsCharging && battery.isCharging {
            if cfg.enableChargingWave {
                let chargeWatts = abs(battery.watts) > 0.5 ? abs(battery.watts) : sysWatts
                BarStateStore.shared.showHUD(
                    .charging(pct: battery.pct, watts: (chargeWatts * 10.0).rounded() / 10.0),
                    holdSeconds: 1.8
                )
            }
        }
        prevIsCharging = battery.isCharging
        hasInitialBatterySample = true

        // Quantize gently to prevent 0.001 noise from triggering redundant OLED redraws
        let roundedTemp = tempReading > 0 ? (tempReading * 2.0).rounded() / 2.0 : 0.0
        let roundedBattWatts = (battery.watts * 10.0).rounded() / 10.0
        let roundedSysWatts = (sysWatts * 10.0).rounded() / 10.0

        let cachedLayout = controls.currentInputSourceCode()
        let cachedAudioOut = HardwareControls.shortAudioDeviceName(controls.currentOutputDeviceName())

        BarStateStore.shared.update { state in
            var next = state.hardware
            next.cpuTempC = roundedTemp
            next.fanRPM = fanRPM
            next.batteryWatts = roundedBattWatts
            next.systemWatts = roundedSysWatts
            next.batteryPct = battery.pct
            next.isCharging = battery.isCharging
            next.timeRemainingMin = battery.timeRemainingMin
            next.cpuLoadPct = cpuLoad
            next.ramUsedGB = ram.usedGB
            next.ramTotalGB = ram.totalGB
            next.hasDualGPU = dualGPU
            next.dgpuActive = dgpu
            next.timeString = timeStr

            // Seed event-driven fields only if unset (never overwrite live CoreAudio/TIS callbacks)
            if next.inputSourceLabel.isEmpty && !cachedLayout.isEmpty {
                next.inputSourceLabel = cachedLayout
            }
            if next.audioOutputName.isEmpty && !cachedAudioOut.isEmpty {
                next.audioOutputName = cachedAudioOut
            }

            if state.hardware != next {
                state.hardware = next
            }
        }

        pollMediaIfAllowed()
    }

    // MARK: - Battery (AppleSmartBattery via IOKit)

    private struct BatterySample {
        var watts: Double = 0
        var pct: Int = 0
        var isCharging: Bool = false
        var timeRemainingMin: Int = -1
        var temperatureC: Double? = nil
    }

    private func sampleBattery() -> BatterySample {
        var sample = BatterySample()
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return sample }
        defer { IOObjectRelease(service) }

        var propsRef: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let props = propsRef?.takeRetainedValue() as? [String: Any] else {
            return sample
        }

        let voltageMV = (props["Voltage"] as? NSNumber)?.int64Value ?? 0
        let ampNumber = (props["InstantAmperage"] as? NSNumber) ?? (props["Amperage"] as? NSNumber)
        // Proper signed 64-bit two's complement decoding for negative discharge currents
        let signedAmperageMA = ampNumber.map { Int64(bitPattern: $0.uint64Value) } ?? 0

        let rawWatts = -(Double(voltageMV) * Double(signedAmperageMA) / 1_000_000.0)
        sample.watts = abs(rawWatts) < 0.05 ? 0.0 : rawWatts

        let curCap = (props["CurrentCapacity"] as? NSNumber)?.intValue ?? 0
        let maxCap = (props["MaxCapacity"] as? NSNumber)?.intValue ?? 0
        if let battData = props["BatteryData"] as? [String: Any],
           let uiSoc = (battData["UISoc"] as? NSNumber)?.intValue,
           uiSoc >= 0 && uiSoc <= 100 {
            sample.pct = uiSoc
        } else if maxCap > 0 {
            let pct = Int((Double(curCap) / Double(maxCap) * 100.0).rounded())
            sample.pct = max(0, min(100, pct))
        }

        if let charging = props["IsCharging"] as? Bool {
            sample.isCharging = charging
        } else if let chargingNum = props["IsCharging"] as? NSNumber {
            sample.isCharging = chargingNum.boolValue
        }

        // TimeRemaining / AvgTimeToEmpty / AvgTimeToFull (ignore 65535 unknown sentinel)
        let candidateTimeKeys = sample.isCharging
            ? ["AvgTimeToFull", "TimeRemaining"]
            : ["TimeRemaining", "AvgTimeToEmpty"]
        for key in candidateTimeKeys {
            if let mins = (props[key] as? NSNumber)?.intValue, mins > 0 && mins < 6000 {
                sample.timeRemainingMin = mins
                break
            }
        }

        if let rawTemp = (props["Temperature"] as? NSNumber)?.doubleValue {
            let tempC = rawTemp / 100.0
            if tempC >= 5.0 && tempC <= 95.0 {
                sample.temperatureC = tempC
            }
        }

        return sample
    }

    // MARK: - AppleSMC (Read-Only, Zero-Sudo — Intel & Apple Silicon)

    private func ensureSMCConnection() -> io_connect_t {
        if smcConn != 0 { return smcConn }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else {
            updateSMCAvailable(false)
            return 0
        }
        defer { IOObjectRelease(service) }

        var conn: io_connect_t = 0
        if IOServiceOpen(service, mach_task_self_, 0, &conn) == kIOReturnSuccess {
            smcConn = conn
            updateSMCAvailable(true)
            return conn
        }
        updateSMCAvailable(false)
        return 0
    }

    private func closeSMC() {
        if smcConn != 0 {
            IOServiceClose(smcConn)
            smcConn = 0
        }
    }

    private func fourCC(_ key: String) -> UInt32 {
        var result: UInt32 = 0
        for byte in key.utf8.prefix(4) {
            result = (result << 8) | UInt32(byte)
        }
        return result
    }

    private func fourCCString(_ value: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        ]
        return String(bytes: bytes, encoding: .ascii) ?? ""
    }

    private func readSMCValue(forKey key: String) -> Double? {
        guard MemoryLayout<SMCKeyData>.size == 80 else { return nil }
        let conn = ensureSMCConnection()
        guard conn != 0 else { return nil }

        let structSize = MemoryLayout<SMCKeyData>.size
        var input = SMCKeyData()
        var output = SMCKeyData()
        input.key = fourCC(key)
        input.data8 = Self.smcCmdGetKeyInfo

        var outSize = structSize
        let infoStatus = IOConnectCallStructMethod(
            conn,
            Self.smcSelectorIndex,
            &input,
            structSize,
            &output,
            &outSize
        )
        if infoStatus != kIOReturnSuccess {
            if infoStatus == kIOReturnNotOpen || infoStatus == kIOReturnIPCError {
                closeSMC()
            }
            return nil
        }

        let dataSize = output.keyInfo.dataSize
        let dataType = output.keyInfo.dataType
        guard output.result == 0, dataSize > 0, dataSize <= 32 else { return nil }

        input.keyInfo.dataSize = dataSize
        input.data8 = Self.smcCmdReadKey
        output = SMCKeyData()
        outSize = structSize

        let readStatus = IOConnectCallStructMethod(
            conn,
            Self.smcSelectorIndex,
            &input,
            structSize,
            &output,
            &outSize
        )
        guard readStatus == kIOReturnSuccess, output.result == 0 else { return nil }

        let b = output.bytes
        let typeStr = fourCCString(dataType)

        switch typeStr {
        case "sp78":
            guard dataSize >= 2 else { return nil }
            let raw = Int16(bitPattern: (UInt16(b.0) << 8) | UInt16(b.1))
            return Double(raw) / 256.0
        case "flt ":
            guard dataSize >= 4 else { return nil }
            var f: Float = 0
            withUnsafeMutableBytes(of: &f) { ptr in
                ptr[0] = b.0
                ptr[1] = b.1
                ptr[2] = b.2
                ptr[3] = b.3
            }
            guard !f.isNaN && !f.isInfinite else { return nil }
            return Double(f)
        case "fpe2":
            guard dataSize >= 2 else { return nil }
            let raw = (UInt16(b.0) << 8) | UInt16(b.1)
            return Double(raw) / 4.0
        case "ui8 ":
            return Double(b.0)
        case "ui16":
            guard dataSize >= 2 else { return nil }
            return Double((UInt16(b.0) << 8) | UInt16(b.1))
        default:
            return nil
        }
    }

    private func sampleCPUTempC(batteryFallback: Double?) -> Double {
        // 1. Primary: AppleSMC with cached first-working key (Intel TC0* & Apple Silicon Tp0*/Tg0*)
        if let smc = readSMCCPUTempC() {
            return smc
        }

        // 2. Fallback: Dynamic IOHIDEventSystemClient die sensors (Apple Silicon M1/M2 zero-sudo)
        if let hidReading = readIOHIDDieTempC() {
            updateTempSensorSource(hidReading.source)
            return hidReading.tempC
        }

        // 3. Final fallback: AppleSmartBattery temperature
        if let batt = batteryFallback {
            updateTempSensorSource("AppleSmartBattery")
            return batt
        }

        updateTempSensorSource("unavailable")
        return 0
    }

    private func readSMCCPUTempC() -> Double? {
        if let cached = cachedTempSMCKey {
            if let temp = readSMCValue(forKey: cached), temp >= 10.0 && temp <= 125.0 {
                return temp
            }
            // Cached key stopped responding; clear and probe once
            cachedTempSMCKey = nil
        }

        guard !smcTempExhausted else { return nil }

        for key in Self.orderedCPUTempKeys {
            if let temp = readSMCValue(forKey: key), temp >= 10.0 && temp <= 125.0 {
                cachedTempSMCKey = key
                updateTempSensorSource("AppleSMC (\(key))")
                return temp
            }
        }

        smcTempExhausted = true
        return nil
    }

    private func readSMCFanRPM() -> Int {
        let f0 = readSMCValue(forKey: "F0Ac") ?? 0
        let f1 = readSMCValue(forKey: "F1Ac") ?? 0
        let peak = max(f0, f1)
        guard peak > 0 && peak < 15000 else { return 0 }
        return Int(peak.rounded())
    }

    private func readSMCSystemWatts() -> Double {
        if let cached = cachedWattsSMCKey {
            if let w = readSMCValue(forKey: cached), w >= 0.5 && w <= 250.0 {
                return w
            }
            cachedWattsSMCKey = nil
        }

        guard !smcWattsExhausted else { return 0 }

        for key in Self.systemWattsKeys {
            if let w = readSMCValue(forKey: key), w >= 0.5 && w <= 250.0 {
                cachedWattsSMCKey = key
                return w
            }
        }

        smcWattsExhausted = true
        return 0
    }

    // MARK: - Dynamic IOHIDEventSystemClient Thermal Sensor Fallback (Apple Silicon M1/M2)

    private func loadIOHIDSymbolsIfNeeded() {
        guard ioKitHandle == nil else { return }
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else {
            updateIOHIDAvailable(false)
            return
        }
        ioKitHandle = handle

        if let s1 = dlsym(handle, "IOHIDEventSystemClientCreate"),
           let s2 = dlsym(handle, "IOHIDEventSystemClientSetMatching"),
           let s3 = dlsym(handle, "IOHIDEventSystemClientCopyServices"),
           let s4 = dlsym(handle, "IOHIDServiceClientCopyProperty"),
           let s5 = dlsym(handle, "IOHIDServiceClientCopyEvent"),
           let s6 = dlsym(handle, "IOHIDEventGetFloatValue") {
            hidCreate = unsafeBitCast(s1, to: IOHIDEventSystemClientCreateFn.self)
            hidSetMatching = unsafeBitCast(s2, to: IOHIDEventSystemClientSetMatchingFn.self)
            hidCopyServices = unsafeBitCast(s3, to: IOHIDEventSystemClientCopyServicesFn.self)
            hidServiceCopyProperty = unsafeBitCast(s4, to: IOHIDServiceClientCopyPropertyFn.self)
            hidServiceCopyEvent = unsafeBitCast(s5, to: IOHIDServiceClientCopyEventFn.self)
            hidEventGetFloatValue = unsafeBitCast(s6, to: IOHIDEventGetFloatValueFn.self)
            iohidSymbolsLoaded = true
            updateIOHIDAvailable(true)
        } else {
            iohidSymbolsLoaded = false
            updateIOHIDAvailable(false)
        }
    }

    private func ensureIOHIDClient() -> UnsafeMutableRawPointer? {
        if let existing = hidClient { return existing }
        guard iohidSymbolsLoaded,
              let create = hidCreate,
              let setMatching = hidSetMatching else {
            return nil
        }
        guard let client = create(kCFAllocatorDefault) else {
            return nil
        }
        let match: [String: Any] = [
            "PrimaryUsagePage": 0xff00,
            "PrimaryUsage": 5
        ]
        setMatching(client, match as CFDictionary)
        hidClient = client
        return client
    }

    private func closeIOHID() {
        if let client = hidClient {
            Unmanaged<AnyObject>.fromOpaque(client).release()
            hidClient = nil
        }
        if let handle = ioKitHandle {
            dlclose(handle)
            ioKitHandle = nil
        }
        hidCreate = nil
        hidSetMatching = nil
        hidCopyServices = nil
        hidServiceCopyProperty = nil
        hidServiceCopyEvent = nil
        hidEventGetFloatValue = nil
        iohidSymbolsLoaded = false
    }

    private func readIOHIDDieTempC() -> (tempC: Double, source: String)? {
        guard iohidSymbolsLoaded,
              let client = ensureIOHIDClient(),
              let copyServices = hidCopyServices,
              let copyProp = hidServiceCopyProperty,
              let copyEvent = hidServiceCopyEvent,
              let getFloat = hidEventGetFloatValue else {
            return nil
        }

        guard let rawServices = copyServices(client) else {
            return nil
        }
        let services = Unmanaged<CFArray>.fromOpaque(rawServices).takeRetainedValue()

        let count = CFArrayGetCount(services)
        guard count > 0 else { return nil }

        var dieTemps: [Double] = []
        var fallbackTemps: [Double] = []
        var firstDieName: String?

        for i in 0..<count {
            guard let servicePtr = CFArrayGetValueAtIndex(services, i) else { continue }
            var product = ""
            if let rawProp = copyProp(servicePtr, "Product" as CFString) {
                let propObj = Unmanaged<AnyObject>.fromOpaque(rawProp).takeRetainedValue()
                if let str = propObj as? String {
                    product = str
                }
            }

            guard let eventPtr = copyEvent(servicePtr, Self.iohidEventTypeTemperature, nil, 0) else {
                continue
            }
            defer { Unmanaged<AnyObject>.fromOpaque(eventPtr).release() }

            let value = getFloat(eventPtr, Self.iohidEventFieldTemperatureLevel)
            guard value.isFinite, value >= 15.0 && value <= 115.0 else { continue }

            let lower = product.lowercased()
            if lower.contains("gas gauge") || lower.contains("battery") || lower.contains("nand") {
                continue
            }

            let isDieSensor = product.hasPrefix("PMU tdie")
                || product.hasPrefix("SOC MTR Temp Sensor")
                || product.hasPrefix("eACC")
                || product.hasPrefix("pACC")
                || lower.contains("tdie")
                || lower.contains("soc mtr")

            if isDieSensor {
                dieTemps.append(value)
                if firstDieName == nil && !product.isEmpty {
                    firstDieName = product
                }
            } else {
                fallbackTemps.append(value)
            }
        }

        if !dieTemps.isEmpty {
            let avg = dieTemps.reduce(0, +) / Double(dieTemps.count)
            let label = firstDieName.map { "IOHID (\($0), \(dieTemps.count) sensors)" }
                ?? "IOHID (\(dieTemps.count) die sensors)"
            return (avg, label)
        }

        if !fallbackTemps.isEmpty {
            let avg = fallbackTemps.reduce(0, +) / Double(fallbackTemps.count)
            return (avg, "IOHID (\(fallbackTemps.count) thermal sensors)")
        }

        return nil
    }

    // MARK: - Dual-GPU Auto-Detection & Discrete GPU Activity

    @discardableResult
    private func detectDualGPUIfNeeded() -> Bool {
        if dualGPUDetermined {
            return detectedHasDualGPU
        }
        dualGPUDetermined = true

        #if arch(arm64)
        // Apple Silicon SoCs use a single unified GPU — never dual-GPU
        detectedHasDualGPU = false
        updateHasDualGPU(false)
        return false
        #else
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
            detectedHasDualGPU = false
            updateHasDualGPU(false)
            return false
        }
        defer { IOObjectRelease(iterator) }

        var foundIntegrated = false
        var foundDiscrete = false

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer { IOObjectRelease(service) }
            if let ioClass = IORegistryEntryCreateCFProperty(service, "IOClass" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String {
                if ioClass.contains("Intel") {
                    foundIntegrated = true
                }
                if ioClass.contains("AMDRadeon") || ioClass.contains("AMD") ||
                   ioClass.contains("NVDA") || ioClass.contains("GeForce") {
                    foundDiscrete = true
                }
            }
            service = IOIteratorNext(iterator)
        }

        detectedHasDualGPU = foundIntegrated && foundDiscrete
        updateHasDualGPU(detectedHasDualGPU)
        return detectedHasDualGPU
        #endif
    }

    private func sampleDiscreteActiveGPU() -> Bool {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(iterator) }

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer { IOObjectRelease(service) }
            if let classRef = IORegistryEntryCreateCFProperty(service, "IOClass" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
               classRef.contains("AMDRadeon") || classRef.contains("AMD") ||
               classRef.contains("NVDA") || classRef.contains("GeForce") {
                if let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any] {
                    let vramInUse = (stats["inUseVidMemoryBytes"] as? NSNumber)?.int64Value ?? 0
                    let devUtil = (stats["Device Utilization %"] as? NSNumber)?.intValue ?? 0
                    let gpuActivity = (stats["GPU Activity(%)"] as? NSNumber)?.intValue ?? 0
                    if vramInUse > 0 || devUtil > 0 || gpuActivity > 0 {
                        return true
                    }
                }
            }
            service = IOIteratorNext(iterator)
        }
        return false
    }

    // MARK: - CPU Load % (Mach host_processor_info delta)

    private func sampleCPULoadPct() -> Int {
        var numCPUs: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCPUInfo: mach_msg_type_number_t = 0

        let kr = host_processor_info(
            mach_host_self(),
            PROCESSOR_CPU_LOAD_INFO,
            &numCPUs,
            &cpuInfo,
            &numCPUInfo
        )
        guard kr == KERN_SUCCESS, let info = cpuInfo else { return 0 }
        defer {
            let byteSize = vm_size_t(numCPUInfo) * vm_size_t(MemoryLayout<integer_t>.size)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), byteSize)
        }

        var user: UInt64 = 0
        var system: UInt64 = 0
        var idle: UInt64 = 0
        var nice: UInt64 = 0

        for i in 0..<Int(numCPUs) {
            let base = i * Int(CPU_STATE_MAX)
            user   &+= UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
            system &+= UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
            idle   &+= UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
            nice   &+= UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
        }

        defer {
            prevCPUUser = user
            prevCPUSystem = system
            prevCPUIdle = idle
            prevCPUNice = nice
            hasPrevCPUTicks = true
        }

        guard hasPrevCPUTicks else { return 0 }

        let dUser = user &- prevCPUUser
        let dSys  = system &- prevCPUSystem
        let dIdle = idle &- prevCPUIdle
        let dNice = nice &- prevCPUNice

        let active = dUser &+ dSys &+ dNice
        let total = active &+ dIdle
        guard total > 0 else { return 0 }

        let pct = Int((Double(active) / Double(total) * 100.0).rounded())
        return max(0, min(100, pct))
    }

    // MARK: - RAM Used / Total GB (Mach host_statistics64)

    private func sampleMemoryGB() -> (usedGB: Double, totalGB: Double) {
        let bytesPerGB = 1_073_741_824.0
        let totalRaw = Double(ProcessInfo.processInfo.physicalMemory) / bytesPerGB
        let totalGB = (totalRaw * 10.0).rounded() / 10.0

        var pageSize: vm_size_t = 0
        guard host_page_size(mach_host_self(), &pageSize) == KERN_SUCCESS, pageSize > 0 else {
            return (0, totalGB)
        }

        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr: kern_return_t = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else {
            return (0, totalGB)
        }

        let internalPages = UInt64(stats.internal_page_count)
        let purgeablePages = UInt64(stats.purgeable_count)
        let wiredPages = UInt64(stats.wire_count)
        let compressedPages = UInt64(stats.compressor_page_count)

        let appPages = internalPages > purgeablePages ? (internalPages - purgeablePages) : 0
        let usedPages = appPages &+ wiredPages &+ compressedPages
        let usedRaw = min(totalRaw, (Double(usedPages) * Double(pageSize)) / bytesPerGB)
        let usedGB = (usedRaw * 10.0).rounded() / 10.0
        return (usedGB, totalGB)
    }

    // MARK: - MediaRemote Polling + Push Fallback (Respecting External IPC Overrides)

    private func handlePushMediaUpdate(_ pushed: MediaSnapshot) {
        BarStateStore.shared.update { [weak self] state in
            guard let self else { return }
            let now = Date().timeIntervalSinceReferenceDate

            self.mediaSyncLock.lock()
            defer { self.mediaSyncLock.unlock() }

            // Detect external IPC writes (e.g. barctl media from Yandex Music / Orion)
            let isExternallySet: Bool = {
                guard !state.media.title.isEmpty else { return false }
                guard let last = self.lastPolledMedia else { return true }
                return state.media != last
            }()

            if isExternallySet {
                self.externalMediaOverrideUntil = now + 15.0
                return
            }

            if now < self.externalMediaOverrideUntil {
                return
            }

            if pushed.title.isEmpty && pushed.artist.isEmpty {
                self.mediaSourceIsPush = false
                if let last = self.lastPolledMedia, state.media == last {
                    state.media = MediaSnapshot()
                    self.lastPolledMedia = MediaSnapshot()
                }
                return
            }

            self.mediaSourceIsPush = true
            self.lastPolledMedia = pushed
            if state.media != pushed {
                state.media = pushed
            }
        }
    }

    private func pollMediaIfAllowed() {
        let now = Date().timeIntervalSinceReferenceDate
        mediaSyncLock.lock()
        if mediaPollInFlight || now < externalMediaOverrideUntil {
            mediaSyncLock.unlock()
            return
        }
        mediaPollInFlight = true
        mediaSyncLock.unlock()

        controls.fetchNowPlaying { [weak self] polled in
            guard let self else { return }

            BarStateStore.shared.update { state in
                let updateNow = Date().timeIntervalSinceReferenceDate
                self.mediaSyncLock.lock()
                defer {
                    self.mediaPollInFlight = false
                    self.mediaSyncLock.unlock()
                }

                // Detect external IPC media writes (e.g. Yandex Music / Orion via barctl):
                // If current state differs from our last polled snapshot and is non-empty,
                // hold off MediaRemote overwrites for 15 seconds.
                let isExternallySet: Bool = {
                    guard !state.media.title.isEmpty else { return false }
                    guard let last = self.lastPolledMedia else { return true }
                    return state.media != last
                }()

                if isExternallySet {
                    self.externalMediaOverrideUntil = updateNow + 15.0
                    return
                }

                if updateNow < self.externalMediaOverrideUntil {
                    return
                }

                // Never clobber non-empty external media or macOS 15.4+ push media with an empty MediaRemote snapshot
                if polled.title.isEmpty && polled.artist.isEmpty {
                    if self.mediaSourceIsPush {
                        return
                    }
                    if let last = self.lastPolledMedia, state.media == last {
                        state.media = MediaSnapshot()
                        self.lastPolledMedia = MediaSnapshot()
                    }
                    return
                }

                self.mediaSourceIsPush = false
                self.lastPolledMedia = polled
                if state.media != polled {
                    state.media = polled
                }
            }
        }
    }

    // MARK: - Diagnostics Helpers

    private func updateTempSensorSource(_ source: String) {
        diagLock.lock()
        _detectedTempSensorSource = source
        diagLock.unlock()
    }

    private func updateSMCAvailable(_ available: Bool) {
        diagLock.lock()
        _smcAvailable = available
        diagLock.unlock()
    }

    private func updateIOHIDAvailable(_ available: Bool) {
        diagLock.lock()
        _iohidAvailable = available
        diagLock.unlock()
    }

    private func updateHasDualGPU(_ value: Bool) {
        diagLock.lock()
        _hasDualGPU = value
        diagLock.unlock()
    }
}
