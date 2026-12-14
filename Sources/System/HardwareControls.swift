import Foundation
import CoreAudio
import AudioToolbox
import CoreGraphics
import IOKit
import IOKit.pwr_mgt
import IOKit.graphics

/// Zero-sudo macOS hardware bridge for volume, display brightness,
/// MediaRemote playback/Now Playing, caffeinate, mic mute, lock screen, and screenshot.
public final class HardwareControls: @unchecked Sendable {
    private let lock = NSLock()
    private let mediaQueue = DispatchQueue(label: "com.baros.hardware.media", qos: .utility)
    private let actionQueue = DispatchQueue(label: "com.baros.hardware.actions", qos: .utility)

    // MARK: - DisplayServices dynamic bindings
    private typealias DisplayServicesGetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias DisplayServicesSetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private var displayServicesHandle: UnsafeMutableRawPointer?
    private var dsGetBrightness: DisplayServicesGetBrightnessFn?
    private var dsSetBrightness: DisplayServicesSetBrightnessFn?

    // MARK: - MediaRemote dynamic bindings
    private typealias MRSendCommandFn = @convention(c) (UInt32, CFDictionary?) -> Bool
    private typealias MRSetElapsedTimeFn = @convention(c) (Double) -> Void
    private typealias MRGetNowPlayingInfoFn = @convention(c) (DispatchQueue, @escaping @convention(block) (CFDictionary?) -> Void) -> Void
    private typealias MRGetNowPlayingClientFn = @convention(c) (DispatchQueue, @escaping @convention(block) (UnsafeRawPointer?) -> Void) -> Void
    private typealias MRClientGetStringFn = @convention(c) (UnsafeRawPointer) -> Unmanaged<CFString>?

    private var mediaRemoteHandle: UnsafeMutableRawPointer?
    private var mrSendCommand: MRSendCommandFn?
    private var mrSetElapsedTime: MRSetElapsedTimeFn?
    private var mrGetNowPlayingInfo: MRGetNowPlayingInfoFn?
    private var mrGetNowPlayingClient: MRGetNowPlayingClientFn?
    private var mrClientGetDisplayName: MRClientGetStringFn?
    private var mrClientGetBundleId: MRClientGetStringFn?

    // MARK: - login.framework dynamic binding
    private typealias SACLockScreenImmediateFn = @convention(c) () -> Int32
    private var loginHandle: UnsafeMutableRawPointer?
    private var sacLockScreenImmediate: SACLockScreenImmediateFn?

    // MARK: - Mutable hardware toggle & media state (protected by `lock`)
    private var caffeinateAssertionID: IOPMAssertionID = 0
    private var caffeinateActive: Bool = false
    private var savedOutputVolume: Float = 0.5
    private var savedInputVolume: Float = 0.75
    private var lastKnownMediaDuration: Double = 0

    public init() {
        loadDisplayServices()
        loadMediaRemote()
        loadLoginFramework()
    }

    deinit {
        lock.lock()
        let active = caffeinateActive
        let assertion = caffeinateAssertionID
        caffeinateActive = false
        caffeinateAssertionID = 0
        lock.unlock()

        if active && assertion != 0 {
            IOPMAssertionRelease(assertion)
        }
        if let h = displayServicesHandle { dlclose(h) }
        if let h = mediaRemoteHandle { dlclose(h) }
        if let h = loginHandle { dlclose(h) }
    }

    // MARK: - Dynamic Private Framework Loaders

    private func loadDisplayServices() {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY) else {
            return
        }
        displayServicesHandle = handle
        if let sym = dlsym(handle, "DisplayServicesGetBrightness") {
            dsGetBrightness = unsafeBitCast(sym, to: DisplayServicesGetBrightnessFn.self)
        }
        if let sym = dlsym(handle, "DisplayServicesSetBrightness") {
            dsSetBrightness = unsafeBitCast(sym, to: DisplayServicesSetBrightnessFn.self)
        }
    }

    private func loadMediaRemote() {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY) else {
            return
        }
        mediaRemoteHandle = handle
        if let sym = dlsym(handle, "MRMediaRemoteSendCommand") {
            mrSendCommand = unsafeBitCast(sym, to: MRSendCommandFn.self)
        }
        if let sym = dlsym(handle, "MRMediaRemoteSetElapsedTime") {
            mrSetElapsedTime = unsafeBitCast(sym, to: MRSetElapsedTimeFn.self)
        }
        if let sym = dlsym(handle, "MRMediaRemoteGetNowPlayingInfo") {
            mrGetNowPlayingInfo = unsafeBitCast(sym, to: MRGetNowPlayingInfoFn.self)
        }
        if let sym = dlsym(handle, "MRMediaRemoteGetNowPlayingClient") {
            mrGetNowPlayingClient = unsafeBitCast(sym, to: MRGetNowPlayingClientFn.self)
        }
        if let sym = dlsym(handle, "MRNowPlayingClientGetDisplayName") {
            mrClientGetDisplayName = unsafeBitCast(sym, to: MRClientGetStringFn.self)
        }
        if let sym = dlsym(handle, "MRNowPlayingClientGetBundleIdentifier") {
            mrClientGetBundleId = unsafeBitCast(sym, to: MRClientGetStringFn.self)
        }
    }

    private func loadLoginFramework() {
        let paths = [
            "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login",
            "/System/Library/PrivateFrameworks/login.framework/login"
        ]
        for path in paths {
            if let handle = dlopen(path, RTLD_LAZY) {
                loginHandle = handle
                if let sym = dlsym(handle, "SACLockScreenImmediate") {
                    sacLockScreenImmediate = unsafeBitCast(sym, to: SACLockScreenImmediateFn.self)
                }
                return
            }
        }
    }

    // MARK: - CoreAudio Volume & Mute

    private func defaultAudioDevice(selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            return nil
        }
        return deviceID
    }

    private func readAudioVolume(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Float? {
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)

        // 1. Primary: VirtualMainVolume on master channel 0
        var virtualAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &virtualAddr),
           AudioObjectGetPropertyData(deviceID, &virtualAddr, 0, nil, &size, &value) == noErr {
            return clamp01(value)
        }

        // 2. Fallback: scalar volume on master channel 0
        var masterAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        size = UInt32(MemoryLayout<Float32>.size)
        if AudioObjectHasProperty(deviceID, &masterAddr),
           AudioObjectGetPropertyData(deviceID, &masterAddr, 0, nil, &size, &value) == noErr {
            return clamp01(value)
        }

        // 3. Fallback: average channels 1 & 2
        var sum: Float = 0
        var count: Int = 0
        for ch: UInt32 in [1, 2] {
            var chAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: scope,
                mElement: ch
            )
            var chVal: Float32 = 0
            size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectHasProperty(deviceID, &chAddr),
               AudioObjectGetPropertyData(deviceID, &chAddr, 0, nil, &size, &chVal) == noErr {
                sum += clamp01(chVal)
                count += 1
            }
        }
        return count > 0 ? clamp01(sum / Float(count)) : nil
    }

    @discardableResult
    private func writeAudioVolume(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope, level: Float) -> Bool {
        var clamped = clamp01(level)
        let size = UInt32(MemoryLayout<Float32>.size)

        // 1. Primary: VirtualMainVolume on channel 0
        var virtualAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &virtualAddr) {
            var settable: DarwinBoolean = false
            if AudioObjectIsPropertySettable(deviceID, &virtualAddr, &settable) == noErr,
               settable.boolValue,
               AudioObjectSetPropertyData(deviceID, &virtualAddr, 0, nil, size, &clamped) == noErr {
                return true
            }
        }

        // 2. Fallback: scalar volume on master channel 0
        var masterAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &masterAddr) {
            var settable: DarwinBoolean = false
            if AudioObjectIsPropertySettable(deviceID, &masterAddr, &settable) == noErr,
               settable.boolValue,
               AudioObjectSetPropertyData(deviceID, &masterAddr, 0, nil, size, &clamped) == noErr {
                return true
            }
        }

        // 3. Fallback: channels 1 & 2 individually
        var wroteAny = false
        for ch: UInt32 in [1, 2] {
            var chAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: scope,
                mElement: ch
            )
            if AudioObjectHasProperty(deviceID, &chAddr) {
                var settable: DarwinBoolean = false
                if AudioObjectIsPropertySettable(deviceID, &chAddr, &settable) == noErr,
                   settable.boolValue,
                   AudioObjectSetPropertyData(deviceID, &chAddr, 0, nil, size, &clamped) == noErr {
                    wroteAny = true
                }
            }
        }
        return wroteAny
    }

    private func readAudioMute(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Bool? {
        for ch: UInt32 in [kAudioObjectPropertyElementMain, 1] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: scope,
                mElement: ch
            )
            if AudioObjectHasProperty(deviceID, &addr) {
                var val: UInt32 = 0
                var size = UInt32(MemoryLayout<UInt32>.size)
                if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &val) == noErr {
                    return val != 0
                }
            }
        }
        return nil
    }

    @discardableResult
    private func writeAudioMute(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope, muted: Bool) -> Bool {
        var val: UInt32 = muted ? 1 : 0
        let size = UInt32(MemoryLayout<UInt32>.size)

        var masterAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &masterAddr) {
            var settable: DarwinBoolean = false
            if AudioObjectIsPropertySettable(deviceID, &masterAddr, &settable) == noErr,
               settable.boolValue,
               AudioObjectSetPropertyData(deviceID, &masterAddr, 0, nil, size, &val) == noErr {
                return true
            }
        }

        var wroteAny = false
        for ch: UInt32 in [1, 2] {
            var chAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: scope,
                mElement: ch
            )
            if AudioObjectHasProperty(deviceID, &chAddr) {
                var settable: DarwinBoolean = false
                if AudioObjectIsPropertySettable(deviceID, &chAddr, &settable) == noErr,
                   settable.boolValue,
                   AudioObjectSetPropertyData(deviceID, &chAddr, 0, nil, size, &val) == noErr {
                    wroteAny = true
                }
            }
        }
        return wroteAny
    }

    public func getVolume() -> (level: Float, muted: Bool) {
        guard let dev = defaultAudioDevice(selector: kAudioHardwarePropertyDefaultOutputDevice) else {
            return (0, true)
        }
        let level = readAudioVolume(deviceID: dev, scope: kAudioDevicePropertyScopeOutput) ?? 0
        let muted = readAudioMute(deviceID: dev, scope: kAudioDevicePropertyScopeOutput) ?? (level <= 0.001)
        return (level, muted)
    }

    public func adjustVolume(delta: Float) -> (level: Float, muted: Bool) {
        guard let dev = defaultAudioDevice(selector: kAudioHardwarePropertyDefaultOutputDevice) else {
            return (0, true)
        }
        let current = getVolume()
        let target = clamp01(current.level + delta)

        // Unmute naturally when turning volume up
        var muted = current.muted
        if delta > 0 && muted {
            if writeAudioMute(deviceID: dev, scope: kAudioDevicePropertyScopeOutput, muted: false) {
                muted = false
            }
        }

        writeAudioVolume(deviceID: dev, scope: kAudioDevicePropertyScopeOutput, level: target)
        let updatedLevel = readAudioVolume(deviceID: dev, scope: kAudioDevicePropertyScopeOutput) ?? target
        let updatedMute = readAudioMute(deviceID: dev, scope: kAudioDevicePropertyScopeOutput) ?? muted
        return (updatedLevel, updatedMute)
    }

    public func toggleMute() -> (level: Float, muted: Bool) {
        guard let dev = defaultAudioDevice(selector: kAudioHardwarePropertyDefaultOutputDevice) else {
            return (0, true)
        }
        let current = getVolume()
        let nextMuted = !current.muted

        if writeAudioMute(deviceID: dev, scope: kAudioDevicePropertyScopeOutput, muted: nextMuted) {
            return (current.level, nextMuted)
        }

        // Software fallback for output devices without hardware mute selector
        lock.lock()
        if nextMuted {
            if current.level > 0.01 { savedOutputVolume = current.level }
            lock.unlock()
            writeAudioVolume(deviceID: dev, scope: kAudioDevicePropertyScopeOutput, level: 0)
            return (0, true)
        } else {
            let restore = max(0.15, savedOutputVolume)
            lock.unlock()
            writeAudioVolume(deviceID: dev, scope: kAudioDevicePropertyScopeOutput, level: restore)
            return (restore, false)
        }
    }

    // MARK: - Display Brightness (DisplayServices + IOKit fallback)

    private func candidateDisplayIDs() -> [CGDirectDisplayID] {
        var ids: [CGDirectDisplayID] = [CGMainDisplayID()]
        var onlineCount: UInt32 = 0
        var online = [CGDirectDisplayID](repeating: 0, count: 8)
        if CGGetOnlineDisplayList(8, &online, &onlineCount) == .success {
            for i in 0..<Int(onlineCount) {
                let id = online[i]
                if CGDisplayIsBuiltin(id) != 0 && !ids.contains(id) {
                    ids.append(id)
                }
            }
        }
        return ids
    }

    private func ioKitGetBrightness() -> Float? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IODisplayConnect"), &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer { IOObjectRelease(service) }
            var value: Float = 0
            if IODisplayGetFloatParameter(service, 0, kIODisplayBrightnessKey as CFString, &value) == kIOReturnSuccess {
                return clamp01(value)
            }
            service = IOIteratorNext(iterator)
        }
        return nil
    }

    @discardableResult
    private func ioKitSetBrightness(_ value: Float) -> Bool {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IODisplayConnect"), &iterator) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(iterator) }

        let clamped = clamp01(value)
        var succeeded = false
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer { IOObjectRelease(service) }
            if IODisplaySetFloatParameter(service, 0, kIODisplayBrightnessKey as CFString, clamped) == kIOReturnSuccess {
                succeeded = true
            }
            service = IOIteratorNext(iterator)
        }
        return succeeded
    }

    public func getBrightness() -> Float {
        if let getter = dsGetBrightness {
            for displayID in candidateDisplayIDs() {
                var val: Float = 0
                if getter(displayID, &val) == 0 {
                    return clamp01(val)
                }
            }
        }
        return ioKitGetBrightness() ?? 0.5
    }

    public func adjustBrightness(delta: Float) -> Float {
        let target = clamp01(getBrightness() + delta)

        if let setter = dsSetBrightness {
            for displayID in candidateDisplayIDs() {
                if setter(displayID, target) == 0 {
                    return target
                }
            }
        }

        _ = ioKitSetBrightness(target)
        return target
    }

    // MARK: - Media Control & Now Playing (MediaRemote)

    public func togglePlayPause() {
        _ = mrSendCommand?(2, nil) // kMRTogglePlayPause
    }

    public func nextTrack() {
        _ = mrSendCommand?(4, nil) // kMRNextTrack
    }

    public func previousTrack() {
        _ = mrSendCommand?(5, nil) // kMRPreviousTrack
    }

    public func seekMedia(normalizedProgress: Double) {
        guard let setElapsed = mrSetElapsedTime else { return }
        let clamped = max(0.0, min(1.0, normalizedProgress))

        lock.lock()
        var duration = lastKnownMediaDuration
        lock.unlock()

        if duration <= 0, Thread.isMainThread {
            duration = BarStateStore.shared.state.media.duration
        }

        if duration > 0 {
            setElapsed(clamped * duration)
            return
        }

        // Last resort: fetch current duration once asynchronously, then seek
        fetchNowPlaying { snap in
            if snap.duration > 0 {
                setElapsed(clamped * snap.duration)
            }
        }
    }

    private final class OnceGate<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private let body: (Value) -> Void

        init(_ body: @escaping (Value) -> Void) {
            self.body = body
        }

        func fire(_ value: Value) {
            lock.lock()
            let already = done
            done = true
            lock.unlock()
            if !already {
                body(value)
            }
        }
    }

    public func fetchNowPlaying(completion: @escaping (MediaSnapshot) -> Void) {
        guard let getInfo = mrGetNowPlayingInfo else {
            completion(MediaSnapshot())
            return
        }

        let finishGate = OnceGate<MediaSnapshot>(completion)

        // Guard against macOS 15 entitlement/XPC stalls so callback is always delivered cleanly
        mediaQueue.asyncAfter(deadline: .now() + 1.5) {
            finishGate.fire(MediaSnapshot())
        }

        getInfo(mediaQueue) { [weak self] cfDict in
            guard let self else {
                finishGate.fire(MediaSnapshot())
                return
            }
            guard let dict = cfDict as? [String: Any], !dict.isEmpty else {
                self.lock.lock()
                self.lastKnownMediaDuration = 0
                self.lock.unlock()
                finishGate.fire(MediaSnapshot())
                return
            }

            let title = (dict["kMRMediaRemoteNowPlayingInfoTitle"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let artist = (dict["kMRMediaRemoteNowPlayingInfoArtist"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty || !artist.isEmpty else {
                self.lock.lock()
                self.lastKnownMediaDuration = 0
                self.lock.unlock()
                finishGate.fire(MediaSnapshot())
                return
            }

            let duration = (dict["kMRMediaRemoteNowPlayingInfoDuration"] as? NSNumber)?.doubleValue ?? 0
            let rawElapsed = (dict["kMRMediaRemoteNowPlayingInfoElapsedTime"] as? NSNumber)?.doubleValue ?? 0
            let rate = (dict["kMRMediaRemoteNowPlayingInfoPlaybackRate"] as? NSNumber)?.doubleValue ?? 0
            let isPlaying = rate > 0.01

            var elapsed = rawElapsed
            if isPlaying, let timestamp = dict["kMRMediaRemoteNowPlayingInfoTimestamp"] as? Date {
                let delta = Date().timeIntervalSince(timestamp)
                if delta > 0 && delta < 86400 {
                    elapsed += delta * rate
                }
            }
            if duration > 0 {
                elapsed = max(0, min(duration, elapsed))
            } else {
                elapsed = max(0, elapsed)
            }

            var snapshot = MediaSnapshot()
            snapshot.title = title
            snapshot.artist = artist
            snapshot.isPlaying = isPlaying
            snapshot.duration = max(0, duration)
            snapshot.progress = duration > 0 ? max(0.0, min(1.0, elapsed / duration)) : 0.0

            self.lock.lock()
            self.lastKnownMediaDuration = snapshot.duration
            self.lock.unlock()

            // Opportunistically attach client display name with a tight 0.4s budget
            guard let getClient = self.mrGetNowPlayingClient else {
                finishGate.fire(snapshot)
                return
            }

            let baseSnapshot = snapshot
            let clientGate = OnceGate<String> { appName in
                var finalSnap = baseSnapshot
                finalSnap.appName = appName
                finishGate.fire(finalSnap)
            }

            self.mediaQueue.asyncAfter(deadline: .now() + 0.4) {
                clientGate.fire("")
            }

            getClient(self.mediaQueue) { [weak self] clientPtr in
                guard let self, let clientPtr else {
                    clientGate.fire("")
                    return
                }
                if let nameFn = self.mrClientGetDisplayName,
                   let unmanaged = nameFn(clientPtr) {
                    let name = (unmanaged.takeUnretainedValue() as String).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty {
                        clientGate.fire(name)
                        return
                    }
                }
                if let bundleFn = self.mrClientGetBundleId,
                   let unmanaged = bundleFn(clientPtr) {
                    let bid = unmanaged.takeUnretainedValue() as String
                    let short = bid.split(separator: ".").last.map(String.init) ?? bid
                    clientGate.fire(short)
                    return
                }
                clientGate.fire("")
            }
        }
    }

    // MARK: - Quick Hardware Toggles

    public var isCaffeinateActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return caffeinateActive
    }

    public func toggleCaffeinate() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if caffeinateActive {
            if caffeinateAssertionID != 0 {
                IOPMAssertionRelease(caffeinateAssertionID)
            }
            caffeinateAssertionID = 0
            caffeinateActive = false
            return false
        }

        var assertionID: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "BarOS Caffeinate" as CFString,
            &assertionID
        )
        if status == kIOReturnSuccess {
            caffeinateAssertionID = assertionID
            caffeinateActive = true
            return true
        }
        return false
    }

    public func isMicMuted() -> Bool {
        guard let dev = defaultAudioDevice(selector: kAudioHardwarePropertyDefaultInputDevice) else {
            return false
        }
        if let muted = readAudioMute(deviceID: dev, scope: kAudioDevicePropertyScopeInput) {
            return muted
        }
        if let vol = readAudioVolume(deviceID: dev, scope: kAudioDevicePropertyScopeInput) {
            return vol <= 0.001
        }
        return false
    }

    public func toggleMicMute() -> Bool {
        guard let dev = defaultAudioDevice(selector: kAudioHardwarePropertyDefaultInputDevice) else {
            return false
        }
        let currentlyMuted = isMicMuted()
        let nextMuted = !currentlyMuted

        // Primary: native input device mute flag (verified settable on MacBookPro16,1)
        if writeAudioMute(deviceID: dev, scope: kAudioDevicePropertyScopeInput, muted: nextMuted) {
            return nextMuted
        }

        // Fallback: toggle input volume between 0 and restored gain
        lock.lock()
        if nextMuted {
            if let curVol = readAudioVolume(deviceID: dev, scope: kAudioDevicePropertyScopeInput), curVol > 0.05 {
                savedInputVolume = curVol
            }
            lock.unlock()
            _ = writeAudioVolume(deviceID: dev, scope: kAudioDevicePropertyScopeInput, level: 0)
            return true
        } else {
            let restore = max(0.5, savedInputVolume)
            lock.unlock()
            _ = writeAudioVolume(deviceID: dev, scope: kAudioDevicePropertyScopeInput, level: restore)
            return false
        }
    }

    public func triggerLockScreen() {
        _ = sacLockScreenImmediate?()
    }

    public func triggerScreenshot() {
        actionQueue.async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-i", "-c"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
        }
    }

    // MARK: - Helpers

    private func clamp01(_ value: Float) -> Float {
        if value.isNaN || value.isInfinite { return 0 }
        return max(0.0, min(1.0, value))
    }
}
