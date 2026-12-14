import Foundation
import AppKit
import CoreAudio
import AudioToolbox
import CoreGraphics
import Carbon
import IOKit
import IOKit.pwr_mgt
import IOKit.graphics

// MARK: - Public Audio Types

public struct AudioOutputDevice: Equatable, Sendable {
    public let id: AudioDeviceID
    public let uid: String
    public let name: String
    public let transportType: UInt32
    public let isDefault: Bool

    public init(
        id: AudioDeviceID,
        uid: String = "",
        name: String,
        transportType: UInt32 = 0,
        isDefault: Bool = false
    ) {
        self.id = id
        self.uid = uid
        self.name = name
        self.transportType = transportType
        self.isDefault = isDefault
    }
}

// MARK: - CoreAudio C Callback Bridge (Race-Free & Deterministic Unregister)

private final class CoreAudioListenerBridge: @unchecked Sendable {
    private let lock = NSLock()
    private weak var owner: HardwareControls?

    func attach(_ owner: HardwareControls) {
        lock.lock()
        self.owner = owner
        lock.unlock()
    }

    func detach() {
        lock.lock()
        self.owner = nil
        lock.unlock()
    }

    func currentOwner() -> HardwareControls? {
        lock.lock()
        defer { lock.unlock() }
        return owner
    }
}

private let barOSAudioSystemListenerProc: AudioObjectPropertyListenerProc = { (
    _: AudioObjectID,
    numberAddresses: UInt32,
    addresses: UnsafePointer<AudioObjectPropertyAddress>,
    clientData: UnsafeMutableRawPointer?
) -> OSStatus in
    guard let clientData else { return noErr }
    let bridge = Unmanaged<CoreAudioListenerBridge>.fromOpaque(clientData).takeUnretainedValue()
    guard let owner = bridge.currentOwner() else { return noErr }

    var selectors: [AudioObjectPropertySelector] = []
    let count = Int(numberAddresses)
    selectors.reserveCapacity(count)
    for i in 0..<count {
        selectors.append(addresses[i].mSelector)
    }
    owner.handleSystemAudioListenerEvent(selectors: selectors)
    return noErr
}

private let barOSAudioInputDeviceListenerProc: AudioObjectPropertyListenerProc = { (
    deviceID: AudioObjectID,
    numberAddresses: UInt32,
    addresses: UnsafePointer<AudioObjectPropertyAddress>,
    clientData: UnsafeMutableRawPointer?
) -> OSStatus in
    guard let clientData else { return noErr }
    let bridge = Unmanaged<CoreAudioListenerBridge>.fromOpaque(clientData).takeUnretainedValue()
    guard let owner = bridge.currentOwner() else { return noErr }

    var selectors: [AudioObjectPropertySelector] = []
    let count = Int(numberAddresses)
    selectors.reserveCapacity(count)
    for i in 0..<count {
        selectors.append(addresses[i].mSelector)
    }
    owner.handleInputDeviceListenerEvent(deviceID: deviceID, selectors: selectors)
    return noErr
}

// MARK: - HardwareControls

/// Zero-sudo macOS hardware bridge for volume, output device switching, mic-in-use guard,
/// keyboard input source observer, display brightness, MediaRemote + push Now Playing,
/// caffeinate, Escape, lock screen, and screenshot.
public final class HardwareControls: @unchecked Sendable {
    private let lock = NSLock()
    private let mediaQueue = DispatchQueue(label: "com.baros.hardware.media", qos: .utility)
    private let actionQueue = DispatchQueue(label: "com.baros.hardware.actions", qos: .utility)
    private let listenerQueue = DispatchQueue(label: "com.baros.hardware.listeners", qos: .utility)
    private let audioBridge = CoreAudioListenerBridge()

    // MARK: - Event-Driven Callbacks (0% Idle CPU)
    public var onMicStateChanged: ((_ inUse: Bool, _ muted: Bool) -> Void)?
    public var onMicInUseChanged: ((Bool) -> Void)?
    public var onAudioOutputChanged: ((String) -> Void)?
    public var onInputSourceChanged: ((String) -> Void)?
    public var onPushMediaUpdate: ((MediaSnapshot) -> Void)?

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

    // MARK: - Listener Registration State (protected by `lock`)
    private var listenersStarted: Bool = false
    private var monitoredInputDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var monitoredInputAddresses: [AudioObjectPropertyAddress] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var lastReportedMicInUse: Bool?
    private var lastReportedMicMuted: Bool?
    private var lastReportedOutputName: String?
    private var cachedInputSourceCode: String = ""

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
        audioBridge.attach(self)
    }

    deinit {
        stopHardwareListeners()
        audioBridge.detach()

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

    // MARK: - Framework Availability Diagnostics

    public func isDisplayServicesLoaded() -> Bool {
        displayServicesHandle != nil && dsGetBrightness != nil && dsSetBrightness != nil
    }

    public func isMediaRemoteLoaded() -> Bool {
        mediaRemoteHandle != nil && (mrSendCommand != nil || mrGetNowPlayingInfo != nil)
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

    // MARK: - Event-Driven Hardware Listeners (0% Idle CPU)

    public func startHardwareListeners() {
        let initialOutputName = currentOutputDeviceName()
        lock.lock()
        guard !listenersStarted else {
            lock.unlock()
            return
        }
        listenersStarted = true
        lastReportedOutputName = initialOutputName
        lock.unlock()

        audioBridge.attach(self)

        // 1. CoreAudio system listeners for default input & output device switches
        let clientData = Unmanaged.passUnretained(audioBridge).toOpaque()
        var defaultInAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectAddPropertyListener(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultInAddr,
            barOSAudioSystemListenerProc,
            clientData
        )

        var defaultOutAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectAddPropertyListener(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultOutAddr,
            barOSAudioSystemListenerProc,
            clientData
        )

        // 2. Attach listeners to the active default input device (mic-in-use + mute)
        rebindDefaultInputDeviceListeners()

        // 3. Carbon keyboard input source observer (main thread safe)
        let distCenter = DistributedNotificationCenter.default()
        var tokens: [NSObjectProtocol] = []

        let tisName = Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
        let tisToken = distCenter.addObserver(
            forName: tisName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleInputSourceNotificationOnMain()
        }
        tokens.append(tisToken)

        // 4. macOS 15.4+ MediaRemote fallback: push-based Apple Music & Spotify observers
        let musicToken = distCenter.addObserver(
            forName: Notification.Name("com.apple.Music.playerInfo"),
            object: nil,
            queue: nil
        ) { [weak self] note in
            self?.handleDistributedMediaNotification(note, defaultAppName: "Music", isSpotify: false)
        }
        tokens.append(musicToken)

        let spotifyToken = distCenter.addObserver(
            forName: Notification.Name("com.spotify.client.PlaybackStateChanged"),
            object: nil,
            queue: nil
        ) { [weak self] note in
            self?.handleDistributedMediaNotification(note, defaultAppName: "Spotify", isSpotify: true)
        }
        tokens.append(spotifyToken)

        lock.lock()
        distributedObservers.append(contentsOf: tokens)
        lock.unlock()

        // Seed cached keyboard layout on main thread cleanly
        if Thread.isMainThread {
            let code = readCurrentInputSourceCodeOnMain()
            lock.lock()
            cachedInputSourceCode = code
            lock.unlock()
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let code = self.readCurrentInputSourceCodeOnMain()
                self.lock.lock()
                self.cachedInputSourceCode = code
                self.lock.unlock()
            }
        }
    }

    public func stopHardwareListeners() {
        lock.lock()
        guard listenersStarted else {
            lock.unlock()
            return
        }
        listenersStarted = false
        let tokens = distributedObservers
        distributedObservers.removeAll()
        lastReportedMicInUse = nil
        lastReportedMicMuted = nil
        lastReportedOutputName = nil
        lock.unlock()

        let distCenter = DistributedNotificationCenter.default()
        for token in tokens {
            distCenter.removeObserver(token)
        }

        let clientData = Unmanaged.passUnretained(audioBridge).toOpaque()
        var defaultInAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListener(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultInAddr,
            barOSAudioSystemListenerProc,
            clientData
        )

        var defaultOutAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListener(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultOutAddr,
            barOSAudioSystemListenerProc,
            clientData
        )

        detachCurrentInputDeviceListeners()
    }

    fileprivate func handleSystemAudioListenerEvent(selectors: [AudioObjectPropertySelector]) {
        listenerQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let active = self.listenersStarted
            self.lock.unlock()
            guard active else { return }

            for selector in selectors {
                if selector == kAudioHardwarePropertyDefaultInputDevice {
                    self.rebindDefaultInputDeviceListeners()
                    self.emitMicStateIfChanged(force: false)
                } else if selector == kAudioHardwarePropertyDefaultOutputDevice {
                    self.emitAudioOutputIfChanged()
                }
            }
        }
    }

    fileprivate func handleInputDeviceListenerEvent(deviceID: AudioDeviceID, selectors: [AudioObjectPropertySelector]) {
        listenerQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let active = self.listenersStarted
            let currentMonitored = self.monitoredInputDeviceID
            self.lock.unlock()
            guard active, deviceID == currentMonitored else { return }

            let relevant = selectors.contains {
                $0 == kAudioDevicePropertyDeviceIsRunningSomewhere ||
                $0 == kAudioDevicePropertyMute ||
                $0 == kAudioDevicePropertyVolumeScalar
            }
            if relevant {
                self.emitMicStateIfChanged(force: false)
            }
        }
    }

    private func detachCurrentInputDeviceListeners() {
        lock.lock()
        let prevDev = monitoredInputDeviceID
        let prevAddresses = monitoredInputAddresses
        monitoredInputDeviceID = AudioDeviceID(kAudioObjectUnknown)
        monitoredInputAddresses.removeAll()
        lock.unlock()

        guard prevDev != AudioDeviceID(kAudioObjectUnknown), !prevAddresses.isEmpty else { return }
        let clientData = Unmanaged.passUnretained(audioBridge).toOpaque()
        for addr in prevAddresses {
            var mutableAddr = addr
            _ = AudioObjectRemovePropertyListener(
                prevDev,
                &mutableAddr,
                barOSAudioInputDeviceListenerProc,
                clientData
            )
        }
    }

    private func rebindDefaultInputDeviceListeners() {
        detachCurrentInputDeviceListeners()

        guard let devID = defaultAudioDevice(selector: kAudioHardwarePropertyDefaultInputDevice) else {
            return
        }

        let candidates: [AudioObjectPropertyAddress] = [
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: 1
            )
        ]

        let clientData = Unmanaged.passUnretained(audioBridge).toOpaque()
        var registered: [AudioObjectPropertyAddress] = []

        for addr in candidates {
            var mutableAddr = addr
            guard AudioObjectHasProperty(devID, &mutableAddr) else { continue }
            if AudioObjectAddPropertyListener(
                devID,
                &mutableAddr,
                barOSAudioInputDeviceListenerProc,
                clientData
            ) == noErr {
                registered.append(addr)
            }
        }

        lock.lock()
        if listenersStarted {
            monitoredInputDeviceID = devID
            monitoredInputAddresses = registered
        }
        lock.unlock()
    }

    private func emitMicStateIfChanged(force: Bool) {
        let inUse = isMicInUseByApp()
        let muted = isMicMuted()

        lock.lock()
        let prevInUse = lastReportedMicInUse
        let prevMuted = lastReportedMicMuted
        let changed = force || prevInUse != inUse || prevMuted != muted
        if changed {
            lastReportedMicInUse = inUse
            lastReportedMicMuted = muted
        }
        let stateHandler = onMicStateChanged
        let inUseHandler = onMicInUseChanged
        lock.unlock()

        guard changed else { return }
        DispatchQueue.main.async {
            stateHandler?(inUse, muted)
            if prevInUse != inUse || force {
                inUseHandler?(inUse)
            }
        }
    }

    private func emitAudioOutputIfChanged() {
        let name = currentOutputDeviceName()
        lock.lock()
        let changed = (lastReportedOutputName != name)
        if changed {
            lastReportedOutputName = name
        }
        let handler = onAudioOutputChanged
        lock.unlock()

        guard changed else { return }
        DispatchQueue.main.async {
            handler?(name)
        }
    }

    // MARK: - CoreAudio Helpers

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

    private func readAudioStringProperty(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &unmanaged)
        guard status == noErr, let cfStr = unmanaged?.takeRetainedValue() else {
            return nil
        }
        return cfStr as String
    }

    private func readAudioUInt32Property(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else {
            return nil
        }
        return value
    }

    private func deviceChannelCount(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return 0 }

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &dataSize) == noErr,
              dataSize >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return 0
        }

        let rawBuffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawBuffer.deallocate() }

        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &dataSize, rawBuffer) == noErr else {
            return 0
        }

        let listPtr = rawBuffer.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(listPtr)
        var totalChannels = 0
        for buf in buffers {
            totalChannels += Int(buf.mNumberChannels)
        }
        return totalChannels
    }

    // MARK: - CoreAudio Output Switcher

    public func listOutputDevices() -> [AudioOutputDevice] {
        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddr,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }

        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        guard deviceCount > 0 else { return [] }

        var deviceIDs = [AudioDeviceID](repeating: AudioDeviceID(kAudioObjectUnknown), count: deviceCount)
        let status = deviceIDs.withUnsafeMutableBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return OSStatus(-1) }
            return AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &devicesAddr,
                0,
                nil,
                &dataSize,
                base
            )
        }
        guard status == noErr else { return [] }

        let defaultOut = defaultAudioDevice(selector: kAudioHardwarePropertyDefaultOutputDevice)
        var result: [AudioOutputDevice] = []
        result.reserveCapacity(deviceIDs.count)

        for devID in deviceIDs {
            guard devID != AudioDeviceID(kAudioObjectUnknown) else { continue }
            guard deviceChannelCount(deviceID: devID, scope: kAudioDevicePropertyScopeOutput) > 0 else {
                continue
            }
            if let isAlive = readAudioUInt32Property(deviceID: devID, selector: kAudioDevicePropertyDeviceIsAlive),
               isAlive == 0 {
                continue
            }
            if let isHidden = readAudioUInt32Property(deviceID: devID, selector: kAudioDevicePropertyIsHidden),
               isHidden != 0 {
                continue
            }

            let uid = readAudioStringProperty(deviceID: devID, selector: kAudioDevicePropertyDeviceUID) ?? ""
            if uid.hasPrefix("CADefaultDeviceAggregate") {
                continue
            }

            let rawName = readAudioStringProperty(deviceID: devID, selector: kAudioObjectPropertyName)
                ?? "Audio Output"
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }

            let transport = readAudioUInt32Property(deviceID: devID, selector: kAudioDevicePropertyTransportType) ?? 0
            result.append(AudioOutputDevice(
                id: devID,
                uid: uid,
                name: name,
                transportType: transport,
                isDefault: (devID == defaultOut)
            ))
        }

        return result.sorted { lhs, rhs in
            let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.id < rhs.id
        }
    }

    public func currentOutputDeviceName() -> String {
        guard let devID = defaultAudioDevice(selector: kAudioHardwarePropertyDefaultOutputDevice) else {
            return ""
        }
        let name = readAudioStringProperty(deviceID: devID, selector: kAudioObjectPropertyName) ?? ""
        return name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    public func cycleOutputDevice() -> String {
        let devices = listOutputDevices()
        guard !devices.isEmpty else { return currentOutputDeviceName() }
        if devices.count == 1 {
            return devices[0].name
        }

        let currentIdx = devices.firstIndex(where: { $0.isDefault }) ?? -1
        let nextDevice = devices[(currentIdx + 1) % devices.count]

        var nextID = nextDevice.id
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var outAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &outAddr,
            0,
            nil,
            size,
            &nextID
        )
        if status == noErr {
            // Also keep system alert output aligned when settable
            var sysOutAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var settable: DarwinBoolean = false
            if AudioObjectIsPropertySettable(AudioObjectID(kAudioObjectSystemObject), &sysOutAddr, &settable) == noErr,
               settable.boolValue {
                _ = AudioObjectSetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject),
                    &sysOutAddr,
                    0,
                    nil,
                    size,
                    &nextID
                )
            }
            emitAudioOutputIfChanged()
            return nextDevice.name
        }

        return currentOutputDeviceName()
    }

    /// Formats a verbose macOS CoreAudio output name into a crisp OLED label (e.g. "AirPods", "Speakers").
    public static func shortAudioDeviceName(_ fullName: String) -> String {
        let trimmed = fullName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Audio Out" }
        let lower = trimmed.lowercased()

        if lower.contains("airpods max") { return "AirPods Max" }
        if lower.contains("airpods pro") { return "AirPods Pro" }
        if lower.contains("airpods") { return "AirPods" }
        if lower.contains("macbook") && lower.contains("speaker") { return "Speakers" }
        if lower.contains("built-in") && lower.contains("output") { return "Speakers" }
        if lower.contains("external headphones") { return "Headphones" }
        if lower.contains("headphones") && trimmed.count > 12 { return "Headphones" }
        if lower.contains("studio display") { return "Display" }
        if lower.contains("homepod") { return "HomePod" }
        if lower.contains("blackhole") { return "BlackHole" }

        if trimmed.count <= 12 {
            return trimmed
        }
        return String(trimmed.prefix(11)) + "…"
    }

    // MARK: - CoreAudio Volume & Mute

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

    // MARK: - Mic-In-Use Guard & Input Mute

    public func isMicInUseByApp() -> Bool {
        guard let dev = defaultAudioDevice(selector: kAudioHardwarePropertyDefaultInputDevice) else {
            return false
        }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(dev, &addr) else { return false }
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &running) == noErr && running != 0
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

        // Primary: native input device mute flag (verified settable on MacBookPro16,1 & Apple Silicon)
        if writeAudioMute(deviceID: dev, scope: kAudioDevicePropertyScopeInput, muted: nextMuted) {
            emitMicStateIfChanged(force: true)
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
            emitMicStateIfChanged(force: true)
            return true
        } else {
            let restore = max(0.5, savedInputVolume)
            lock.unlock()
            _ = writeAudioVolume(deviceID: dev, scope: kAudioDevicePropertyScopeInput, level: restore)
            emitMicStateIfChanged(force: true)
            return false
        }
    }

    // MARK: - Keyboard Input Source Observer (Carbon TIS, 0% Idle CPU)

    /// Returns a crisp 2-letter keyboard layout code (e.g. "EN", "RU", "DE", "JA").
    /// Safe to call from any thread: queries live TIS on main thread and returns the cached value off-main.
    public func currentInputSourceCode() -> String {
        if Thread.isMainThread {
            let code = readCurrentInputSourceCodeOnMain()
            lock.lock()
            cachedInputSourceCode = code
            lock.unlock()
            return code
        }

        lock.lock()
        let cached = cachedInputSourceCode
        lock.unlock()
        if !cached.isEmpty {
            return cached
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let code = self.readCurrentInputSourceCodeOnMain()
            self.lock.lock()
            self.cachedInputSourceCode = code
            self.lock.unlock()
        }
        return "EN"
    }

    private func handleInputSourceNotificationOnMain() {
        let code = readCurrentInputSourceCodeOnMain()
        lock.lock()
        let changed = (cachedInputSourceCode != code)
        cachedInputSourceCode = code
        let handler = onInputSourceChanged
        lock.unlock()

        if changed {
            handler?(code)
        }
    }

    private func readCurrentInputSourceCodeOnMain() -> String {
        guard let sourceRef = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
            return "EN"
        }

        // 1. Primary: kTISPropertyInputSourceLanguages (CFArray of CFString like ["en"], ["ru"], ["zh-Hans"])
        if let rawLangs = TISGetInputSourceProperty(sourceRef, kTISPropertyInputSourceLanguages) {
            let cfArray = Unmanaged<CFArray>.fromOpaque(rawLangs).takeUnretainedValue()
            if let langs = cfArray as? [String], let first = langs.first, !first.isEmpty {
                let primary = first.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? first
                let code = primary.uppercased()
                if code != "MUL" && code != "UND" && code.count >= 2 && code.count <= 3 {
                    return code
                }
            }
        }

        // 2. Fallback: kTISPropertyInputSourceID (e.g. "com.apple.keylayout.RussianWin")
        if let rawID = TISGetInputSourceProperty(sourceRef, kTISPropertyInputSourceID) {
            let sid = (Unmanaged<CFString>.fromOpaque(rawID).takeUnretainedValue() as String).lowercased()
            if sid.contains("russian") { return "RU" }
            if sid.contains("ukrainian") { return "UK" }
            if sid.contains("belarusian") { return "BE" }
            if sid.contains("japanese") || sid.contains("kotoeri") { return "JA" }
            if sid.contains("korean") || sid.contains("hangul") { return "KO" }
            if sid.contains("pinyin") || sid.contains("chinese") || sid.contains("wubi") { return "ZH" }
            if sid.contains("german") { return "DE" }
            if sid.contains("french") { return "FR" }
            if sid.contains("spanish") { return "ES" }
            if sid.contains("abc") || sid.contains(".us") || sid.contains("british") || sid.contains("english") {
                return "EN"
            }
        }

        // 3. Fallback: kTISPropertyLocalizedName
        if let rawName = TISGetInputSourceProperty(sourceRef, kTISPropertyLocalizedName) {
            let name = (Unmanaged<CFString>.fromOpaque(rawName).takeUnretainedValue() as String)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                let upper = name.uppercased()
                if upper == "ABC" || upper == "U.S." || upper == "US" {
                    return "EN"
                }
                return String(upper.prefix(2))
            }
        }

        return "EN"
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

    // MARK: - Media Control & Now Playing (MediaRemote + macOS 15.4+ Push Fallback)

    public func togglePlayPause() {
        if mrSendCommand?(2, nil) == true { // kMRTogglePlayPause
            return
        }
        postSystemMediaKey(16) // NX_KEYTYPE_PLAY
    }

    public func nextTrack() {
        if mrSendCommand?(4, nil) == true { // kMRNextTrack
            return
        }
        postSystemMediaKey(17) // NX_KEYTYPE_NEXT
    }

    public func previousTrack() {
        if mrSendCommand?(5, nil) == true { // kMRPreviousTrack
            return
        }
        postSystemMediaKey(18) // NX_KEYTYPE_PREVIOUS
    }

    private func postSystemMediaKey(_ keyType: Int32) {
        for isKeyDown in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: isKeyDown ? 0x0a00 : 0x0b00)
            let data1 = (Int(keyType) << 16) | ((isKeyDown ? 0x0a : 0x0b) << 8)
            if let ev = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: data1,
                data2: -1
            ) {
                ev.cgEvent?.post(tap: .cghidEventTap)
            }
        }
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

    private func handleDistributedMediaNotification(
        _ notification: Notification,
        defaultAppName: String,
        isSpotify: Bool
    ) {
        guard let info = notification.userInfo else { return }
        let playerState = ((info["Player State"] as? String) ?? "").lowercased()

        if playerState == "stopped" {
            lock.lock()
            lastKnownMediaDuration = 0
            let handler = onPushMediaUpdate
            lock.unlock()
            handler?(MediaSnapshot())
            return
        }

        let title = ((info["Name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = ((info["Artist"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty || !artist.isEmpty else { return }

        let isPlaying = (playerState == "playing")
        let positionSec = (info["Playback Position"] as? NSNumber)?.doubleValue
            ?? (info["Player Position"] as? NSNumber)?.doubleValue
            ?? 0

        let rawDuration: Double
        if isSpotify {
            rawDuration = (info["Duration"] as? NSNumber)?.doubleValue ?? 0
        } else {
            rawDuration = (info["Total Time"] as? NSNumber)?.doubleValue
                ?? (info["Duration"] as? NSNumber)?.doubleValue
                ?? 0
        }

        let durationSec: Double
        if rawDuration <= 0 {
            durationSec = 0
        } else if !isSpotify {
            // Apple Music "Total Time" is in milliseconds
            durationSec = rawDuration > 1000 ? (rawDuration / 1000.0) : rawDuration
        } else {
            // Spotify "Duration" is typically ms, while "Playback Position" is seconds
            if positionSec > 0 && positionSec > (rawDuration / 1000.0) {
                durationSec = rawDuration
            } else if rawDuration >= 1000 {
                durationSec = rawDuration / 1000.0
            } else {
                durationSec = rawDuration
            }
        }

        let progress: Double
        if durationSec > 0 && positionSec >= 0 {
            progress = max(0.0, min(1.0, positionSec / durationSec))
        } else {
            progress = 0.0
        }

        let snapshot = MediaSnapshot(
            title: title,
            artist: artist,
            appName: defaultAppName,
            isPlaying: isPlaying,
            progress: progress,
            duration: max(0.0, durationSec)
        )

        lock.lock()
        lastKnownMediaDuration = snapshot.duration
        let handler = onPushMediaUpdate
        lock.unlock()

        handler?(snapshot)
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

    // MARK: - Quick Hardware Toggles & Additional Controls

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

    /// Posts a clean synthetic Escape keystroke (`kVK_Escape` = 53) with isolated modifier state.
    public func pressEscape() {
        let source = CGEventSource(stateID: .privateState)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(53), keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(53), keyDown: false) else {
            return
        }
        keyDown.flags = []
        keyUp.flags = []
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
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
