import Foundation
import IOKit
import Darwin

/// Ultra-lightweight (<0.1% CPU) zero-sudo hardware telemetry poller for MacBookPro16,1.
/// Polls AppleSmartBattery, AppleSMC (CPU temp & fan RPM), AMD dGPU activity,
/// Mach CPU load delta, clock string, and MediaRemote Now Playing every 2.5 seconds.
public final class HardwareTelemetry: @unchecked Sendable {
    // MARK: - AppleSMC 80-byte kernel ABI (verified on x86_64 macOS 15.8.3)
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

    private static let smcSelectorIndex: UInt32 = 2 // KERNEL_INDEX_SMC
    private static let smcCmdReadKey: UInt8 = 5
    private static let smcCmdGetKeyInfo: UInt8 = 9
    private static let cpuTempKeys = ["TC0P", "TC0E", "TC0D", "TC0F", "TCXC"]

    // MARK: - Queues & Timer
    private let queue = DispatchQueue(label: "com.baros.hardware.telemetry", qos: .utility)
    private let controls: HardwareControls
    private let clockFormatter: DateFormatter

    private var timer: DispatchSourceTimer?
    private var isRunning: Bool = false

    // Persistent SMC user client handle (used exclusively on `queue`)
    private var smcConn: io_connect_t = 0

    // Cached CPU load counters for delta computation (used exclusively on `queue`)
    private var prevCPUUser: UInt64 = 0
    private var prevCPUSystem: UInt64 = 0
    private var prevCPUIdle: UInt64 = 0
    private var prevCPUNice: UInt64 = 0
    private var hasPrevCPUTicks: Bool = false

    // MediaRemote / IPC override coordination (cross-thread protected)
    private let mediaSyncLock = NSLock()
    private var lastPolledMedia: MediaSnapshot?
    private var externalMediaOverrideUntil: TimeInterval = 0
    private var mediaPollInFlight: Bool = false

    public init(controls: HardwareControls? = nil) {
        self.controls = controls ?? HardwareControls()
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "HH:mm"
        self.clockFormatter = df
    }

    deinit {
        stop()
    }

    // MARK: - Lifecycle

    public func start() {
        queue.async { [weak self] in
            guard let self, !self.isRunning else { return }
            self.isRunning = true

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
            timer?.setEventHandler {}
            timer?.cancel()
            timer = nil
            closeSMC()
            hasPrevCPUTicks = false
        }
    }

    /// Call when an external IPC source explicitly sets `state.media` to prevent MediaRemote overwrite.
    public func markExternalMediaOverride(holdSeconds: TimeInterval = 15.0) {
        mediaSyncLock.lock()
        externalMediaOverrideUntil = max(externalMediaOverrideUntil, Date().timeIntervalSinceReferenceDate + holdSeconds)
        mediaSyncLock.unlock()
    }

    // MARK: - Main Poll Tick (runs on `queue` every 2.5s)

    private func pollTick() {
        let battery = sampleBattery()
        let smcTemp = readSMCCPUTempC()
        let fanRPM = readSMCFanRPM()
        let dgpu = sampleAMDActiveGPU()
        let cpuLoad = sampleCPULoadPct()
        let timeStr = clockFormatter.string(from: Date())

        var snap = HardwareSnapshot()
        if let t = smcTemp {
            snap.cpuTempC = t
        } else if let battTemp = battery.temperatureC {
            snap.cpuTempC = battTemp
        } else {
            snap.cpuTempC = 0
        }
        snap.fanRPM = fanRPM
        snap.batteryWatts = battery.watts
        snap.batteryPct = battery.pct
        snap.isCharging = battery.isCharging
        snap.cpuLoadPct = cpuLoad
        snap.dgpuActive = dgpu
        snap.timeString = timeStr

        BarStateStore.shared.update { state in
            if state.hardware != snap {
                state.hardware = snap
            }
        }

        pollMediaIfAllowed()
    }

    // MARK: - Battery (AppleSmartBattery via IOKit)

    private struct BatterySample {
        var watts: Double = 0
        var pct: Int = 0
        var isCharging: Bool = false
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

        if let rawTemp = (props["Temperature"] as? NSNumber)?.doubleValue {
            let tempC = rawTemp / 100.0
            if tempC >= 5.0 && tempC <= 95.0 {
                sample.temperatureC = tempC
            }
        }

        return sample
    }

    // MARK: - AppleSMC (Read-Only, Zero-Sudo)

    private func ensureSMCConnection() -> io_connect_t {
        if smcConn != 0 { return smcConn }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return 0 }
        defer { IOObjectRelease(service) }

        var conn: io_connect_t = 0
        if IOServiceOpen(service, mach_task_self_, 0, &conn) == kIOReturnSuccess {
            smcConn = conn
            return conn
        }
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

    private func readSMCCPUTempC() -> Double? {
        for key in Self.cpuTempKeys {
            if let temp = readSMCValue(forKey: key), temp >= 10.0 && temp <= 125.0 {
                return temp
            }
        }
        return nil
    }

    private func readSMCFanRPM() -> Int {
        let f0 = readSMCValue(forKey: "F0Ac") ?? 0
        let f1 = readSMCValue(forKey: "F1Ac") ?? 0
        let peak = max(f0, f1)
        guard peak > 0 && peak < 15000 else { return 0 }
        return Int(peak.rounded())
    }

    // MARK: - Active dGPU (AMD Radeon Pro 5300M via IOAccelerator)

    private func sampleAMDActiveGPU() -> Bool {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(iterator) }

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer { IOObjectRelease(service) }
            if let classRef = IORegistryEntryCreateCFProperty(service, "IOClass" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
               classRef.contains("AMDRadeon") || classRef.contains("AMD") {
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

    // MARK: - MediaRemote Polling (Respecting External IPC Overrides)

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

                // Never clobber non-empty external media with an empty MediaRemote snapshot
                if polled.title.isEmpty && polled.artist.isEmpty {
                    if let last = self.lastPolledMedia, state.media == last {
                        state.media = MediaSnapshot()
                        self.lastPolledMedia = MediaSnapshot()
                    }
                    return
                }

                self.lastPolledMedia = polled
                if state.media != polled {
                    state.media = polled
                }
            }
        }
    }
}
