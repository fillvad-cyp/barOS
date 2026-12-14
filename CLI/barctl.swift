import CoreFoundation
import Darwin
import Foundation

// MARK: - Signal Handling (Ctrl-C cleanup for `aurora demo`, `handy demo`, `listen`)

private nonisolated(unsafe) var gStopRequested: sig_atomic_t = 0

private func handleStopSignal(_: Int32) {
    gStopRequested = 1
}

private func installStopSignals(interruptSyscalls: Bool) {
    gStopRequested = 0
    var sa = sigaction()
    sa.__sigaction_u.__sa_handler = handleStopSignal
    sa.sa_flags = interruptSyscalls ? 0 : SA_RESTART
    sigemptyset(&sa.sa_mask)
    _ = sigaction(SIGINT, &sa, nil)
    _ = sigaction(SIGTERM, &sa, nil)
}

// MARK: - Socket Transport

private enum IPCError: Error {
    case invalidPath(String)
    case socketCreateFailed(Int32)
    case daemonNotRunning(path: String, code: Int32)
    case permissionDenied(path: String)
    case connectFailed(path: String, code: Int32)
    case writeFailed(Int32)
    case readTimeout
    case emptyResponse
    case readFailed(Int32)
    case interrupted

    var message: String {
        switch self {
        case .invalidPath(let path):
            return "barctl: socket path is too long or invalid: \(path)"
        case .socketCreateFailed(let code):
            return "barctl: failed to create Unix socket (\(errnoDescription(code)))"
        case .daemonNotRunning(let path, let code):
            let detail = (code == ENOENT) ? "socket not found" : "connection refused"
            return """
            barctl: BarOS daemon is not running (\(detail): \(path))
            Launch BarOS.app (e.g. `open /Applications/BarOS.app`) and try again.
            """
        case .permissionDenied(let path):
            return "barctl: permission denied accessing \(path) (expected socket owned by current user)"
        case .connectFailed(let path, let code):
            return "barctl: failed to connect to \(path) (\(errnoDescription(code)))"
        case .writeFailed(let code):
            return "barctl: failed writing to BarOS daemon (\(errnoDescription(code)))"
        case .readTimeout:
            return "barctl: timed out waiting for response from BarOS daemon"
        case .emptyResponse:
            return "barctl: BarOS daemon closed the connection without responding"
        case .readFailed(let code):
            return "barctl: failed reading from BarOS daemon (\(errnoDescription(code)))"
        case .interrupted:
            return "barctl: interrupted"
        }
    }
}

private func errnoDescription(_ code: Int32) -> String {
    if let cStr = Darwin.strerror(code) {
        return String(cString: cStr)
    }
    return "errno \(code)"
}

private func writeStderr(_ text: String) {
    let line = text.hasSuffix("\n") ? text : text + "\n"
    if let data = line.data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

private final class UnixSocketClient {
    private var fd: Int32
    private var readBuffer = Data()

    init(path: String, readTimeoutSeconds: Int? = 2, writeTimeoutSeconds: Int = 2) throws {
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw IPCError.socketCreateFailed(errno)
        }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(
            sock,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        )

        var sendTV = timeval(tv_sec: writeTimeoutSeconds, tv_usec: 0)
        _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &sendTV, socklen_t(MemoryLayout<timeval>.size))

        if let rTimeout = readTimeoutSeconds {
            var recvTV = timeval(tv_sec: rTimeout, tv_usec: 0)
            _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &recvTV, socklen_t(MemoryLayout<timeval>.size))
        }

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count < maxPathLen else {
            Darwin.close(sock)
            throw IPCError.invalidPath(path)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            for (idx, byte) in bytes.enumerated() {
                rawBuf[idx] = byte
            }
            rawBuf[bytes.count] = 0
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(sock, sockPtr, addrLen)
            }
        }
        if result != 0 {
            let err = errno
            Darwin.close(sock)
            if err == ENOENT || err == ECONNREFUSED {
                throw IPCError.daemonNotRunning(path: path, code: err)
            }
            if err == EACCES || err == EPERM {
                throw IPCError.permissionDenied(path: path)
            }
            throw IPCError.connectFailed(path: path, code: err)
        }

        self.fd = sock
    }

    deinit {
        close()
    }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    func sendLine(_ data: Data) throws {
        var framed = data
        if framed.last != 0x0A {
            framed.append(0x0A)
        }
        try framed.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            let total = rawBuf.count
            while sent < total {
                let n = Darwin.send(fd, base.advanced(by: sent), total - sent, 0)
                if n > 0 {
                    sent += n
                } else if n < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    throw IPCError.writeFailed(err)
                } else {
                    throw IPCError.writeFailed(EPIPE)
                }
            }
        }
    }

    func readLine(maxBytes: Int = 65_536, stopOnInterrupt: Bool = false) throws -> String {
        if let line = popBufferedLine() {
            return line
        }

        var chunk = [UInt8](repeating: 0, count: 1024)

        while readBuffer.count < maxBytes {
            if stopOnInterrupt && gStopRequested != 0 {
                throw IPCError.interrupted
            }

            let n = chunk.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.read(fd, base, rawBuf.count)
            }

            if n > 0 {
                readBuffer.append(contentsOf: chunk[0..<n])
                if let line = popBufferedLine() {
                    return line
                }
            } else if n == 0 {
                break
            } else {
                let err = errno
                if err == EINTR {
                    if stopOnInterrupt && gStopRequested != 0 {
                        throw IPCError.interrupted
                    }
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    throw IPCError.readTimeout
                }
                throw IPCError.readFailed(err)
            }
        }

        if readBuffer.isEmpty {
            throw IPCError.emptyResponse
        }
        var remainder = readBuffer
        readBuffer.removeAll(keepingCapacity: false)
        if remainder.last == 0x0D {
            remainder.removeLast()
        }
        return String(decoding: remainder, as: UTF8.self)
    }

    private func popBufferedLine() -> String? {
        guard let nl = readBuffer.firstIndex(of: 0x0A) else {
            return nil
        }
        var lineData = Data(readBuffer[readBuffer.startIndex..<nl])
        let after = readBuffer.index(after: nl)
        readBuffer.removeSubrange(readBuffer.startIndex..<after)
        if lineData.last == 0x0D {
            lineData.removeLast()
        }
        return String(decoding: lineData, as: UTF8.self)
    }
}

// MARK: - SSH Forwarding

private func shellQuote(_ arg: String) -> String {
    "'" + arg.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

private func execSSHForward(host: String, forwardedArgs: [String]) -> Int32 {
    let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedHost.isEmpty, !trimmedHost.hasPrefix("-") else {
        writeStderr("barctl: invalid SSH host '\(host)'")
        return 2
    }

    let quotedArgs = forwardedArgs.map(shellQuote).joined(separator: " ")
    let remoteCmd = "exec /usr/bin/env BAROS_SSH_HOST= PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/Applications/BarOS.app/Contents/MacOS:$PATH\" barctl \(quotedArgs)"

    let sshPath = "/usr/bin/ssh"
    let argvStrings = [
        sshPath,
        "-T",
        "-o", "BatchMode=yes",
        "-o", "ConnectTimeout=5",
        "--",
        trimmedHost,
        remoteCmd
    ]

    var cArgs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
    cArgs.append(nil)
    defer {
        for ptr in cArgs {
            if let ptr {
                free(ptr)
            }
        }
    }

    _ = cArgs.withUnsafeBufferPointer { buf in
        Darwin.execv(sshPath, buf.baseAddress)
    }

    let err = errno
    writeStderr("barctl: failed to exec \(sshPath) (\(errnoDescription(err)))")
    return 127
}

// MARK: - Protocol Payloads

private struct PingMessage: Encodable {
    let type = "ping"
}

private struct DoctorMessage: Encodable {
    let type = "doctor"
}

private struct SubscribeMessage: Encodable {
    let type = "subscribe"
    let events: [String]
}

private struct AgentMessage: Encodable {
    let type = "agent"
    let state: String
    let source: String?
    let name: String?
    let detail: String?
    let count: Int?
    let progress: Double?
    let color: String?
}

private struct InstrumentMessage: Encodable {
    let type = "instrument"
    let action: String
    let kind: String?
}

private struct PianoMessage: Encodable {
    let type = "piano"
    let action: String
}

private struct FXMessage: Encodable {
    let type = "fx"
    let kind: String
    let x: Double?
    let width: Double?
    let color: String?
}

private struct ConfigMessage: Encodable {
    let type = "config"
    let reload: Bool?
    let theme: String?
    let handyStyle: String?
    let microFXMode: String?
    let selectedInstrument: String?
    let pianoPatch: String?
    let drumKit: String?
    let guitarTone: String?
    let thereminTone: String?
    let showInstrumentButton: Bool?
    let jamSyncEnabled: Bool?
    let jamAutoTuneEnabled: Bool?
    let jamBeatQuantizeEnabled: Bool?

    init(
        reload: Bool? = nil,
        theme: String? = nil,
        handyStyle: String? = nil,
        microFXMode: String? = nil,
        selectedInstrument: String? = nil,
        pianoPatch: String? = nil,
        drumKit: String? = nil,
        guitarTone: String? = nil,
        thereminTone: String? = nil,
        showInstrumentButton: Bool? = nil,
        jamSyncEnabled: Bool? = nil,
        jamAutoTuneEnabled: Bool? = nil,
        jamBeatQuantizeEnabled: Bool? = nil
    ) {
        self.reload = reload
        self.theme = theme
        self.handyStyle = handyStyle
        self.microFXMode = microFXMode
        self.selectedInstrument = selectedInstrument
        self.pianoPatch = pianoPatch
        self.drumKit = drumKit
        self.guitarTone = guitarTone
        self.thereminTone = thereminTone
        self.showInstrumentButton = showInstrumentButton
        self.jamSyncEnabled = jamSyncEnabled
        self.jamAutoTuneEnabled = jamAutoTuneEnabled
        self.jamBeatQuantizeEnabled = jamBeatQuantizeEnabled
    }
}

private struct HandyControlMessage: Encodable {
    let type = "handy"
    let state: String?
    let style: String?
    let preset: String?
    let post_preview: String?
}

private struct ToastMessage: Encodable {
    let type = "toast"
    let text: String
    let color: String
    let duration: Double
}

private struct NotifyMessage: Encodable {
    let type = "notify"
    let app: String
    let title: String
    let unread: Int
    let color: String
}

private struct ProgressMessage: Encodable {
    let type = "progress"
    let source: String
    let label: String
    let value: Double
    let color: String
}

private struct MediaMessage: Encodable {
    let type = "media"
    let app: String
    let title: String
    let artist: String
    let playing: Bool
    let progress: Double
    let duration: Double
}

private struct DemoAuroraMessage: Encodable {
    let type = "demo_aurora"
    let enabled: Bool
}

private struct ClearMessage: Encodable {
    let type = "clear"
    let target: String
}

private func encodeJSON<T: Encodable>(_ payload: T) throws -> Data {
    try JSONEncoder().encode(payload)
}

private func sendSingleMessage<T: Encodable>(_ payload: T, socketPath: String) throws {
    let data = try encodeJSON(payload)
    let client = try UnixSocketClient(path: socketPath)
    defer { client.close() }
    try client.sendLine(data)
}

// MARK: - Validation & Formatting Helpers

private func looksLikeHexColor(_ str: String) -> Bool {
    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("#") else { return false }
    let hex = trimmed.dropFirst()
    return (hex.count == 3 || hex.count == 6) && hex.allSatisfy { $0.isHexDigit }
}

private func normalizeHexColor(_ raw: String?, fallback: String) -> String {
    guard let raw else { return fallback }
    var hex = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if hex.hasPrefix("#") { hex.removeFirst() }
    if hex.count == 3, hex.allSatisfy({ $0.isHexDigit }) {
        return "#" + hex.map { "\($0)\($0)" }.joined().uppercased()
    }
    if hex.count == 6, hex.allSatisfy({ $0.isHexDigit }) {
        return "#" + hex.uppercased()
    }
    return fallback
}

private func canonicalThemeName(_ raw: String) -> String? {
    let normalized = raw
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
        .replacingOccurrences(of: "-", with: "")
        .replacingOccurrences(of: "_", with: "")
        .replacingOccurrences(of: " ", with: "")
    switch normalized {
    case "cybercyan", "cyan":
        return "cyberCyan"
    case "puremono", "mono", "monochrome":
        return "pureMono"
    case "ambercrt", "amber", "crt":
        return "amberCRT"
    case "emeraldmatrix", "emerald", "matrix":
        return "emeraldMatrix"
    case "sakuraneon", "sakura", "neon":
        return "sakuraNeon"
    default:
        return nil
    }
}

private func canonicalHandyStyle(_ raw: String) -> String? {
    switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "split", "island", "dynamic":
        return "split"
    case "edge", "ambient", "wave":
        return "edge"
    case "full", "cinema", "aurora":
        return "full"
    default:
        return nil
    }
}

private func canonicalMicroFXMode(_ raw: String) -> String? {
    let normalized = raw
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
        .replacingOccurrences(of: "-", with: "")
        .replacingOccurrences(of: "_", with: "")
        .replacingOccurrences(of: " ", with: "")
    switch normalized {
    case "shortcutsandenter", "shortcuts", "smart", "enter":
        return "shortcutsAndEnter"
    case "fullkeylight", "keylight", "keys", "full", "horizon":
        return "fullKeylight"
    case "off", "none", "disabled":
        return "off"
    default:
        return nil
    }
}

private func canonicalInstrumentKind(_ raw: String) -> String? {
    let normalized = raw
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
        .replacingOccurrences(of: "-", with: "")
        .replacingOccurrences(of: "_", with: "")
        .replacingOccurrences(of: " ", with: "")
    switch normalized {
    case "piano", "keys", "keyboard":
        return "piano"
    case "drums", "drum", "drumpads", "pads", "beats", "beat":
        return "drums"
    case "guitar", "bass", "strings", "pluck":
        return "guitar"
    case "theremin", "laser", "ribbon", "laserribbon":
        return "theremin"
    case "dj", "djpads", "djpad", "djdeck", "deck", "fxpads", "performance":
        return "dj"
    default:
        return nil
    }
}

private func parseBoolToggle(_ raw: String) -> Bool? {
    switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "on", "true", "1", "enable", "enabled", "yes":
        return true
    case "off", "false", "0", "disable", "disabled", "no":
        return false
    default:
        return nil
    }
}

private func canonicalPianoPatch(_ raw: String) -> String? {
    let normalized = raw
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
        .replacingOccurrences(of: "-", with: "")
        .replacingOccurrences(of: "_", with: "")
        .replacingOccurrences(of: " ", with: "")
    switch normalized {
    case "electricpiano", "ep", "rhodes", "piano":
        return "electricPiano"
    case "neonsynth", "synth", "syn", "neon":
        return "neonSynth"
    case "chiptune", "8bit", "8b", "retro":
        return "chiptune"
    default:
        return nil
    }
}

private func canonicalDrumKit(_ raw: String) -> String? {
    let normalized = raw
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
        .replacingOccurrences(of: "-", with: "")
        .replacingOccurrences(of: "_", with: "")
        .replacingOccurrences(of: " ", with: "")
    switch normalized {
    case "kit808", "808", "tr808", "classic808", "classictr808":
        return "kit808"
    case "kit909", "909", "tr909", "electro909":
        return "kit909"
    default:
        return nil
    }
}

private func canonicalGuitarTone(_ raw: String) -> String? {
    let normalized = raw
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
        .replacingOccurrences(of: "-", with: "")
        .replacingOccurrences(of: "_", with: "")
        .replacingOccurrences(of: " ", with: "")
    switch normalized {
    case "acoustic", "acu", "pluck", "acousticpluck", "guitar":
        return "acoustic"
    case "bass", "funk", "electricbass", "funkelectricbass", "funkbass":
        return "bass"
    default:
        return nil
    }
}

private func canonicalThereminTone(_ raw: String) -> String? {
    let normalized = raw
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
        .replacingOccurrences(of: "-", with: "")
        .replacingOccurrences(of: "_", with: "")
        .replacingOccurrences(of: " ", with: "")
    switch normalized {
    case "pad", "space", "spacepad", "ambient", "ambientspacepad":
        return "pad"
    case "lead", "scifi", "theremin", "thereminlead", "scifithereminlead":
        return "lead"
    default:
        return nil
    }
}

private func canonicalFXKind(_ raw: String) -> String? {
    let normalized = raw
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
        .replacingOccurrences(of: "-", with: "_")
        .replacingOccurrences(of: " ", with: "_")
    switch normalized {
    case "enter", "enter_wave", "enterwave", "return":
        return "enter"
    case "cmd_enter", "cmdenter", "cmd_enter_wave", "cmdenterwave", "send":
        return "cmd_enter"
    case "copy", "copy_in", "copyin":
        return "copy"
    case "paste", "paste_out", "pasteout":
        return "paste"
    case "save", "save_glint", "saveglint":
        return "save"
    case "undo", "undo_sweep", "undosweep":
        return "undo"
    case "close", "close_collapse", "closecollapse":
        return "close"
    case "shutter", "screenshot", "camera":
        return "shutter"
    case "spark", "key_spark", "keyspark", "key":
        return "spark"
    case "lang", "language", "language_sweep", "languagesweep":
        return "lang"
    case "glint", "app_glint", "appglint", "app":
        return "glint"
    default:
        return nil
    }
}

private func sleepNanoseconds(_ ns: UInt64) {
    guard ns > 0 else { return }
    var req = timespec(
        tv_sec: Int(ns / 1_000_000_000),
        tv_nsec: Int(ns % 1_000_000_000)
    )
    _ = Darwin.nanosleep(&req, nil)
}

// MARK: - Local System Helpers (Doctor Fallback)

private func readSysctlString(_ name: String) -> String? {
    var size: Int = 0
    guard Darwin.sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else {
        return nil
    }
    var buf = [CChar](repeating: 0, count: size + 1)
    guard Darwin.sysctlbyname(name, &buf, &size, nil, 0) == 0 else {
        return nil
    }
    return String(cString: buf)
}

private func readMachineArch() -> String {
    var info = utsname()
    guard Darwin.uname(&info) == 0 else { return "unknown" }
    let capacity = MemoryLayout.size(ofValue: info.machine)
    return withUnsafePointer(to: &info.machine) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: capacity) { cStr in
            String(cString: cStr)
        }
    }
}

private func formatDiagnosticValue(_ value: Any) -> String {
    if let str = value as? String {
        return str
    }
    if let num = value as? NSNumber {
        if CFGetTypeID(num) == CFBooleanGetTypeID() {
            return num.boolValue ? "yes" : "no"
        }
        return num.stringValue
    }
    if let arr = value as? [Any] {
        return arr.map { formatDiagnosticValue($0) }.joined(separator: ", ")
    }
    if let dict = value as? [String: Any] {
        let pairs = dict.keys.sorted().map { "\($0)=\(formatDiagnosticValue(dict[$0]!))" }
        return pairs.joined(separator: ", ")
    }
    return String(describing: value)
}

private func printDoctorRow(_ label: String, _ value: String) {
    let padded = label.count < 20 ? label + String(repeating: " ", count: 20 - label.count) : label + " "
    print("\(padded)\(value)")
}

private func printFormattedDoctorReport(_ dict: [String: Any], running: Bool) {
    print("BarOS Doctor")
    print("────────────────────────────────────────────────")

    let version = (dict["version"] as? String) ?? "unknown"
    let daemonLabel = running ? "running (v\(version))" : "stopped"
    printDoctorRow("Daemon:", daemonLabel)

    let orderedKeys: [(key: String, label: String)] = [
        ("socketPath", "Socket:"),
        ("layer", "Active Layer:"),
        ("animating", "Animating:"),
        ("connectedClients", "IPC Clients:"),
        ("theme", "Theme:"),
        ("handyStyle", "Handy Style:"),
        ("microFXMode", "Micro-FX Mode:"),
        ("instrumentActive", "Instruments Mode:"),
        ("instrumentKind", "Active Instrument:"),
        ("pianoPatch", "Piano Patch:"),
        ("drumKit", "Drum Kit:"),
        ("guitarTone", "Guitar Tone:"),
        ("thereminTone", "Theremin Tone:"),
        ("showInstrumentButton", "Instruments Button:"),
        ("jamSyncEnabled", "Jam Sync:"),
        ("jamAudioTapActive", "Jam Audio Tap:"),
        ("jamMusicDetected", "Jam Music:"),
        ("jamBPM", "Jam BPM:"),
        ("jamKey", "Jam Key:"),
        ("jamAutoTuneEnabled", "Autotune:"),
        ("jamBeatQuantizeEnabled", "Beat Quantize:"),
        ("pianoActive", "Piano Mode:"),
        ("hardwareModel", "Hardware:"),
        ("model", "Hardware:"),
        ("architecture", "Arch:"),
        ("arch", "Arch:"),
        ("macOS", "macOS:"),
        ("activeGPUName", "Metal GPU:"),
        ("gpu", "Metal GPU:"),
        ("activeGPU", "Metal GPU:"),
        ("hasDFRHardware", "DFR Hardware:"),
        ("touchBarPresented", "Touch Bar:"),
        ("dfrActive", "DFR Touch Bar:"),
        ("canvasWidth", "Canvas Width:"),
        ("canvasHeight", "Canvas Height:"),
        ("needsVirtualEsc", "Virtual Esc:"),
        ("virtualEsc", "Virtual Esc:"),
        ("virtualEscMode", "Virtual Esc Mode:"),
        ("hardwareLayerModifier", "HW Layer Key:"),
        ("accessibilityTrusted", "Accessibility:"),
        ("accessibilityGranted", "Accessibility:"),
        ("inputMonitoringTrusted", "Input Monitoring:"),
        ("inputMonitoringGranted", "Input Monitoring:"),
        ("launchAtLogin", "Launch at Login:"),
        ("tempSensor", "Temp Sensor:"),
        ("cpuTempC", "CPU Temp (C):"),
        ("fanRPM", "Fan RPM:"),
        ("systemWatts", "System Watts:"),
        ("batteryWatts", "Battery Watts:"),
        ("batteryPct", "Battery (%):"),
        ("isCharging", "Charging:"),
        ("timeRemainingMin", "Time Left (min):"),
        ("hasDualGPU", "Dual GPU:"),
        ("inputSource", "Input Layout:"),
        ("audioOutput", "Audio Output:"),
        ("audioOutputDevices", "Audio Outputs:"),
        ("micInUseByApp", "Mic In Use:"),
        ("micMuted", "Mic Muted:"),
        ("ramMB", "BarOS RAM (MB):"),
        ("ramUsedGB", "System RAM Used:"),
        ("ramTotalGB", "System RAM Total:"),
        ("smcAvailable", "AppleSMC:"),
        ("iohidTempAvailable", "IOHID Thermal:"),
        ("displayServicesLoaded", "DisplayServices:"),
        ("mediaRemoteLoaded", "MediaRemote:"),
        ("clipboardHistoryEnabled", "Clipboard History:"),
        ("pinnedApps", "Pinned Apps:"),
        ("appInstalled", "App Installed:"),
        ("socketExists", "Socket File:"),
        ("configPath", "Config Path:"),
        ("configExists", "Config Exists:"),
        ("error", "Error:")
    ]

    var printedKeys: Set<String> = ["ok", "version", "daemonRunning", "activeLayer"]
    var printedLabels: Set<String> = []

    for entry in orderedKeys {
        guard let rawVal = dict[entry.key], !printedKeys.contains(entry.key) else { continue }
        printedKeys.insert(entry.key)
        if printedLabels.contains(entry.label) { continue }
        printedLabels.insert(entry.label)

        var rendered = formatDiagnosticValue(rawVal)
        if entry.key == "animating", let num = rawVal as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
            rendered = num.boolValue ? "active (60 FPS)" : "idle (0 FPS)"
        }
        printDoctorRow(entry.label, rendered)
    }

    // Print any additional diagnostics keys returned by daemon without dropping data.
    let remaining = dict.keys.filter { !printedKeys.contains($0) }.sorted()
    for key in remaining {
        guard let rawVal = dict[key] else { continue }
        printDoctorRow("\(key):", formatDiagnosticValue(rawVal))
    }

    if !running {
        print("────────────────────────────────────────────────")
        print("Hint: Launch BarOS with `open /Applications/BarOS.app`")
    }
}

private func runDoctor(socketPath: String, jsonOutput: Bool) -> Int32 {
    do {
        let client = try UnixSocketClient(path: socketPath)
        defer { client.close() }
        try client.sendLine(try encodeJSON(DoctorMessage()))
        let reply = try client.readLine()

        if jsonOutput {
            print(reply)
            return 0
        }

        if let data = reply.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data, options: []),
           let dict = obj as? [String: Any] {
            printFormattedDoctorReport(dict, running: true)
            return 0
        }

        print(reply)
        return 0
    } catch let err as IPCError {
        let configPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/baros/config.json")
            .path
        let fallback: [String: Any] = [
            "ok": false,
            "daemonRunning": false,
            "socketPath": socketPath,
            "socketExists": FileManager.default.fileExists(atPath: socketPath),
            "appInstalled": FileManager.default.fileExists(atPath: "/Applications/BarOS.app"),
            "configPath": configPath,
            "configExists": FileManager.default.fileExists(atPath: configPath),
            "hardwareModel": readSysctlString("hw.model") ?? "unknown",
            "architecture": readMachineArch(),
            "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
            "error": err.message.replacingOccurrences(of: "\n", with: " ")
        ]

        if jsonOutput {
            if let data = try? JSONSerialization.data(withJSONObject: fallback, options: [.sortedKeys]),
               let text = String(data: data, encoding: .utf8) {
                print(text)
            } else {
                print("{\"ok\":false,\"daemonRunning\":false}")
            }
        } else {
            printFormattedDoctorReport(fallback, running: false)
        }
        return 1
    } catch {
        writeStderr("barctl doctor: \(error.localizedDescription)")
        return 1
    }
}

// MARK: - Aurora / Handy 60 FPS Live Synthetic FFT Demo

private func runAuroraDemo(
    socketPath: String,
    durationSeconds: Double,
    includePostPreview: Bool = false
) throws {
    installStopSignals(interruptSyscalls: false)

    let client = try UnixSocketClient(path: socketPath)
    var completedNaturally = false
    defer {
        if includePostPreview && completedNaturally && gStopRequested == 0 {
            let transcribing = Data("{\"type\":\"handy\",\"state\":\"transcribing\",\"partial\":\"Finalizing dictation...\"}\n".utf8)
            try? client.sendLine(transcribing)
            sleepNanoseconds(350_000_000)
            let hideWithPost = Data("{\"type\":\"handy\",\"state\":\"hidden\",\"levels\":[0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],\"post_preview\":\"Touch Bar dictation ready\"}\n".utf8)
            try? client.sendLine(hideWithPost)
        } else {
            let hideLine = Data("{\"type\":\"handy\",\"state\":\"hidden\",\"levels\":[0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0]}\n".utf8)
            try? client.sendLine(hideLine)
        }
        client.close()
    }

    let fps = 60.0
    let frameIntervalNS: UInt64 = 16_666_667
    let totalFrames = max(1, Int((durationSeconds * fps).rounded()))
    let startNS = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    let startedAt = Date().timeIntervalSince1970

    var bins = [Double](repeating: 0, count: 16)

    for frame in 0..<totalFrames {
        if gStopRequested != 0 { break }

        let t = Double(frame) / fps
        let progress = t / max(0.001, durationSeconds)

        // Smooth bloom in (0..0.35s) and melt out (last 0.45s)
        let fadeIn = min(1.0, t / 0.35)
        let fadeOut = min(1.0, max(0.0, (durationSeconds - t) / 0.45))
        let envelope = fadeIn * fadeOut

        // Expressive vocal-like cadence + traveling harmonic shimmer across 16 FFT bins
        let phrasePulse = 0.55 + 0.45 * sin(t * 3.1) * sin(t * 1.4 + 0.4)
        let beatBurst = pow(0.5 + 0.5 * sin(t * 5.8 + 0.8 * sin(t * 1.9)), 2.2)

        for i in 0..<16 {
            let u = Double(i) / 15.0 // 0 = bass/center, 1 = treble/outer
            let bassWeight = 1.0 - 0.48 * u
            let waveA = 0.5 + 0.5 * sin(t * 6.4 - u * 5.2)
            let waveB = 0.5 + 0.5 * sin(t * 10.2 + u * 8.4 + 1.3)
            let sparkle = 0.5 + 0.5 * sin(t * 15.7 - u * 13.0 + progress * 6.28)

            let raw = (0.14 + 0.44 * waveA * phrasePulse + 0.28 * waveB * beatBurst + 0.14 * sparkle * u)
                * bassWeight * envelope
            bins[i] = min(1.0, max(0.0, raw))
        }

        let formattedBins = bins.map { String(format: "%.3f", $0) }.joined(separator: ",")
        let line: String
        if frame == 0 {
            let formattedStartedAt = String(format: "%.3f", startedAt)
            line = "{\"type\":\"handy\",\"state\":\"recording\",\"started_at\":\(formattedStartedAt),\"levels\":[\(formattedBins)]}\n"
        } else {
            line = "{\"type\":\"handy\",\"state\":\"recording\",\"levels\":[\(formattedBins)]}\n"
        }
        try client.sendLine(Data(line.utf8))

        let nextTargetNS = startNS &+ UInt64(frame + 1) &* frameIntervalNS
        let nowNS = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if nextTargetNS > nowNS {
            sleepNanoseconds(nextTargetNS - nowNS)
        }
    }

    if gStopRequested == 0 {
        completedNaturally = true
    }
}

// MARK: - Event Streaming (`listen`)

private func runListen(socketPath: String, events: [String]) -> Int32 {
    installStopSignals(interruptSyscalls: true)

    do {
        let client = try UnixSocketClient(path: socketPath, readTimeoutSeconds: nil)
        defer { client.close() }

        let normalizedEvents = events.isEmpty ? ["handy", "all"] : events
        try client.sendLine(try encodeJSON(SubscribeMessage(events: normalizedEvents)))

        while gStopRequested == 0 {
            do {
                let line = try client.readLine(stopOnInterrupt: true)
                if !line.isEmpty {
                    if let outData = (line + "\n").data(using: .utf8) {
                        FileHandle.standardOutput.write(outData)
                    }
                }
            } catch IPCError.interrupted {
                return 0
            } catch IPCError.emptyResponse {
                if gStopRequested != 0 { return 0 }
                writeStderr("barctl listen: daemon closed connection")
                return 1
            }
        }
        return 0
    } catch let err as IPCError {
        if case .interrupted = err { return 0 }
        writeStderr(err.message)
        return 1
    } catch {
        writeStderr("barctl listen: \(error.localizedDescription)")
        return 1
    }
}

// MARK: - Usage & Command Dispatch

private func printUsage() {
    let usage = """
    barctl — BarOS Touch Bar CLI (v0.4.0 · Unix socket: /tmp/touchbar-os.sock)

    Usage:
      barctl [--socket <path>] [--ssh <host> | --local] <command> [args...]

    Commands:
      ping                                                Print BarOS daemon status JSON
      doctor [--json]                                     Print diagnostics report (with local fallback)
      instrument <piano|drums|guitar|theremin|dj|on|off|toggle> [tone/kit]
                                                          Open/switch OLED Musical Instruments & DJ Studio
      jam <on|off|autotune <on|off>|quantize <on|off>>    Control Live DJ Jam Sync, Autotune & Beat Quantize
      piano <on|off|toggle|patch <electricPiano|neonSynth|chiptune>>
                                                          Piano shortcut alias & synth patch switcher
      fx <enter|cmd_enter|copy|paste|save|undo|close|shutter|spark|lang|glint> [x] [hexColor]
                                                          Emit a GPU OLED Micro-FX light pulse
      fx-mode <shortcutsAndEnter|fullKeylight|off>        Switch keyboard Micro-FX mode (persisted)
      agent <thinking|coding|waiting|done|error|clear> [source] [detail]
            [--name <name>] [--count <N>] [--progress <0..1>] [--color <#hex>]
                                                          Update or clear AI Agent / V3 Code radar pill
      theme <cyberCyan|pureMono|amberCRT|emeraldMatrix|sakuraNeon>
                                                          Switch active OLED color theme (persisted)
      handy style <split|edge|full>                       Switch Handy 2.0 display style (persisted)
      handy preset <name>                                 Update active Handy preset badge
      handy demo [seconds]                                Run 60 FPS Handy 2.0 FFT + post-action demo
      handy post "<preview>"                              Show Handy post-dictation action strip
      listen [events...]                                  Stream reverse NDJSON events (default: handy,all)
      config reload                                       Reload ~/.config/baros/config.json
      toast "<text>" [hexColor] [duration]                Flash OLED toast HUD
      notify <app> "<title>" [unread] [hexColor]          Update notification pill (unread=0 expires in 30s)
      progress <0..1> "<label>" [source] [hexColor]       Update live progress bar (>=1.0 completes & clears)
      media "<title>" "<artist>" <play|pause> [progress]  Update media transport strip
      aurora <on|off|demo [seconds]>                      Toggle aurora or stream 60 FPS FFT demo
      clear [all|notify|progress|handy|media|aurora|agent|instrument|piano|fx]
                                                          Clear active Touch Bar overlay(s)

    Environment:
      BAROS_SOCK       Override Unix socket path (default: /tmp/touchbar-os.sock)
      BAROS_SSH_HOST   Forward commands via /usr/bin/ssh to a remote MacBook (e.g. macbook-pro)
    """
    print(usage)
}

private func runCLI(_ rawArgs: [String]) -> Int32 {
    _ = Darwin.signal(SIGPIPE, SIG_IGN)

    let envSock = ProcessInfo.processInfo.environment["BAROS_SOCK"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    var socketPath = (envSock?.isEmpty == false) ? envSock! : "/tmp/touchbar-os.sock"
    var explicitSocketPath: String? = nil
    var sshHost = ProcessInfo.processInfo.environment["BAROS_SSH_HOST"]?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if sshHost?.isEmpty == true {
        sshHost = nil
    }
    var forceLocal = false
    var args = rawArgs

    // Parse global flags before command in any order.
    while let first = args.first {
        if first == "--socket" || first == "-s" {
            guard args.count >= 2 else {
                writeStderr("barctl: \(first) requires a path argument")
                return 2
            }
            socketPath = args[1]
            explicitSocketPath = args[1]
            args.removeFirst(2)
        } else if first == "--ssh" {
            guard args.count >= 2 else {
                writeStderr("barctl: --ssh requires a host argument")
                return 2
            }
            sshHost = args[1]
            forceLocal = false
            args.removeFirst(2)
        } else if first == "--local" {
            forceLocal = true
            sshHost = nil
            args.removeFirst()
        } else {
            break
        }
    }

    guard let command = args.first?.lowercased() else {
        printUsage()
        return 2
    }

    if command == "-h" || command == "--help" || command == "help" {
        printUsage()
        return 0
    }

    if !forceLocal, let remoteHost = sshHost, !remoteHost.isEmpty {
        var forwarded: [String] = []
        if let sock = explicitSocketPath {
            forwarded.append("--socket")
            forwarded.append(sock)
        }
        forwarded.append(contentsOf: args)
        return execSSHForward(host: remoteHost, forwardedArgs: forwarded)
    }

    let rest = Array(args.dropFirst())

    do {
        switch command {
        case "ping":
            let client = try UnixSocketClient(path: socketPath)
            defer { client.close() }
            try client.sendLine(try encodeJSON(PingMessage()))
            let reply = try client.readLine()
            print(reply)
            return 0

        case "doctor":
            var jsonMode = false
            for arg in rest {
                if arg == "--json" || arg == "-j" {
                    jsonMode = true
                } else {
                    writeStderr("Usage: barctl doctor [--json]")
                    return 2
                }
            }
            return runDoctor(socketPath: socketPath, jsonOutput: jsonMode)

        case "agent":
            guard let rawState = rest.first?.lowercased() else {
                writeStderr("Usage: barctl agent <thinking|coding|waiting|done|error|clear> [source] [detail] [--name ...] [--count N] [--progress 0..1]")
                return 2
            }
            let validStates: Set<String> = ["thinking", "coding", "waiting", "done", "error", "idle", "clear"]
            guard validStates.contains(rawState) else {
                writeStderr("barctl agent: unknown state '\(rawState)' (expected thinking|coding|waiting|done|error|clear)")
                return 2
            }
            if rawState == "clear" || rawState == "idle" {
                try sendSingleMessage(
                    AgentMessage(state: "idle", source: nil, name: nil, detail: nil, count: nil, progress: nil, color: nil),
                    socketPath: socketPath
                )
                return 0
            }

            var name: String? = nil
            var count: Int? = nil
            var progress: Double? = nil
            var color: String? = nil
            var sourceFlag: String? = nil
            var detailFlag: String? = nil
            var positional: [String] = []

            var i = 1
            while i < rest.count {
                let tok = rest[i]
                switch tok {
                case "--name", "-n":
                    guard i + 1 < rest.count else {
                        writeStderr("barctl agent: \(tok) requires a value")
                        return 2
                    }
                    name = rest[i + 1]
                    i += 2
                case "--count", "-c":
                    guard i + 1 < rest.count, let parsed = Int(rest[i + 1]), parsed >= 1 else {
                        writeStderr("barctl agent: \(tok) requires a positive integer")
                        return 2
                    }
                    count = parsed
                    i += 2
                case "--progress", "-p":
                    guard i + 1 < rest.count, let parsed = Double(rest[i + 1]), parsed.isFinite else {
                        writeStderr("barctl agent: \(tok) requires a number in 0..1")
                        return 2
                    }
                    progress = min(1.0, max(0.0, parsed))
                    i += 2
                case "--color":
                    guard i + 1 < rest.count else {
                        writeStderr("barctl agent: --color requires a hex color")
                        return 2
                    }
                    color = normalizeHexColor(rest[i + 1], fallback: "#38BDF8")
                    i += 2
                case "--source":
                    guard i + 1 < rest.count else {
                        writeStderr("barctl agent: --source requires a value")
                        return 2
                    }
                    sourceFlag = rest[i + 1]
                    i += 2
                case "--detail":
                    guard i + 1 < rest.count else {
                        writeStderr("barctl agent: --detail requires a value")
                        return 2
                    }
                    detailFlag = rest[i + 1]
                    i += 2
                default:
                    positional.append(tok)
                    i += 1
                }
            }

            let source = sourceFlag ?? (positional.first ?? "cli")
            let detail: String?
            if let explicitDetail = detailFlag {
                detail = explicitDetail
            } else if positional.count >= 2 {
                detail = positional.dropFirst().joined(separator: " ")
            } else {
                detail = nil
            }

            try sendSingleMessage(
                AgentMessage(
                    state: rawState,
                    source: source,
                    name: name,
                    detail: detail,
                    count: count,
                    progress: progress,
                    color: color
                ),
                socketPath: socketPath
            )
            return 0

        case "instrument", "instruments":
            guard let sub = rest.first?.lowercased() else {
                writeStderr("Usage: barctl instrument <piano|drums|guitar|theremin|dj|on|off|toggle> [tone/kit]")
                return 2
            }
            if let kind = canonicalInstrumentKind(sub) {
                if rest.count >= 2 {
                    let toneArg = rest[1]
                    switch kind {
                    case "piano":
                        guard let patch = canonicalPianoPatch(toneArg) else {
                            writeStderr("Usage: barctl instrument piano [electricPiano|neonSynth|chiptune]")
                            return 2
                        }
                        try sendSingleMessage(ConfigMessage(pianoPatch: patch), socketPath: socketPath)
                    case "drums":
                        guard let kit = canonicalDrumKit(toneArg) else {
                            writeStderr("Usage: barctl instrument drums [kit808|kit909]")
                            return 2
                        }
                        try sendSingleMessage(ConfigMessage(drumKit: kit), socketPath: socketPath)
                    case "guitar":
                        guard let tone = canonicalGuitarTone(toneArg) else {
                            writeStderr("Usage: barctl instrument guitar [acoustic|bass]")
                            return 2
                        }
                        try sendSingleMessage(ConfigMessage(guitarTone: tone), socketPath: socketPath)
                    case "theremin":
                        guard let tone = canonicalThereminTone(toneArg) else {
                            writeStderr("Usage: barctl instrument theremin [pad|lead]")
                            return 2
                        }
                        try sendSingleMessage(ConfigMessage(thereminTone: tone), socketPath: socketPath)
                    default:
                        break
                    }
                }
                try sendSingleMessage(InstrumentMessage(action: "on", kind: kind), socketPath: socketPath)
                return 0
            }

            switch sub {
            case "on", "open", "show", "start", "enable":
                let kind: String?
                if rest.count >= 2 {
                    guard let parsed = canonicalInstrumentKind(rest[1]) else {
                        writeStderr("Usage: barctl instrument on [piano|drums|guitar|theremin|dj]")
                        return 2
                    }
                    kind = parsed
                } else {
                    kind = nil
                }
                try sendSingleMessage(InstrumentMessage(action: "on", kind: kind), socketPath: socketPath)
                return 0
            case "off", "close", "hide", "stop", "exit", "disable":
                try sendSingleMessage(InstrumentMessage(action: "off", kind: nil), socketPath: socketPath)
                return 0
            case "toggle":
                let kind: String?
                if rest.count >= 2 {
                    guard let parsed = canonicalInstrumentKind(rest[1]) else {
                        writeStderr("Usage: barctl instrument toggle [piano|drums|guitar|theremin|dj]")
                        return 2
                    }
                    kind = parsed
                } else {
                    kind = nil
                }
                try sendSingleMessage(InstrumentMessage(action: "toggle", kind: kind), socketPath: socketPath)
                return 0
            case "select", "switch":
                guard rest.count >= 2, let kind = canonicalInstrumentKind(rest[1]) else {
                    writeStderr("Usage: barctl instrument select <piano|drums|guitar|theremin|dj>")
                    return 2
                }
                try sendSingleMessage(InstrumentMessage(action: "select", kind: kind), socketPath: socketPath)
                return 0
            case "patch":
                guard rest.count >= 2, let patch = canonicalPianoPatch(rest[1]) else {
                    writeStderr("Usage: barctl instrument patch <electricPiano|neonSynth|chiptune>")
                    return 2
                }
                try sendSingleMessage(ConfigMessage(pianoPatch: patch), socketPath: socketPath)
                return 0
            case "kit":
                guard rest.count >= 2, let kit = canonicalDrumKit(rest[1]) else {
                    writeStderr("Usage: barctl instrument kit <kit808|kit909>")
                    return 2
                }
                try sendSingleMessage(ConfigMessage(drumKit: kit), socketPath: socketPath)
                return 0
            case "guitar-tone", "guitartone":
                guard rest.count >= 2, let tone = canonicalGuitarTone(rest[1]) else {
                    writeStderr("Usage: barctl instrument guitar-tone <acoustic|bass>")
                    return 2
                }
                try sendSingleMessage(ConfigMessage(guitarTone: tone), socketPath: socketPath)
                return 0
            case "theremin-tone", "theremintone":
                guard rest.count >= 2, let tone = canonicalThereminTone(rest[1]) else {
                    writeStderr("Usage: barctl instrument theremin-tone <pad|lead>")
                    return 2
                }
                try sendSingleMessage(ConfigMessage(thereminTone: tone), socketPath: socketPath)
                return 0
            default:
                writeStderr("Usage: barctl instrument <piano|drums|guitar|theremin|dj|on|off|toggle>")
                return 2
            }

        case "jam":
            guard let sub = rest.first?.lowercased() else {
                writeStderr("Usage: barctl jam <on|off|autotune <on|off>|quantize <on|off>>")
                return 2
            }
            if let enabled = parseBoolToggle(sub) {
                try sendSingleMessage(ConfigMessage(jamSyncEnabled: enabled), socketPath: socketPath)
                return 0
            }
            switch sub {
            case "autotune", "auto-tune", "scale", "scalelock":
                guard rest.count >= 2, let enabled = parseBoolToggle(rest[1]) else {
                    writeStderr("Usage: barctl jam autotune <on|off>")
                    return 2
                }
                try sendSingleMessage(ConfigMessage(jamAutoTuneEnabled: enabled), socketPath: socketPath)
                return 0
            case "quantize", "beat-quantize", "beatquantize", "beat", "rolls":
                guard rest.count >= 2, let enabled = parseBoolToggle(rest[1]) else {
                    writeStderr("Usage: barctl jam quantize <on|off>")
                    return 2
                }
                try sendSingleMessage(ConfigMessage(jamBeatQuantizeEnabled: enabled), socketPath: socketPath)
                return 0
            default:
                writeStderr("Usage: barctl jam <on|off|autotune <on|off>|quantize <on|off>>")
                return 2
            }

        case "piano":
            guard let sub = rest.first?.lowercased() else {
                writeStderr("Usage: barctl piano <on|off|toggle|patch <electricPiano|neonSynth|chiptune>>")
                return 2
            }
            switch sub {
            case "on", "open", "show", "start", "enable":
                try sendSingleMessage(PianoMessage(action: "on"), socketPath: socketPath)
                return 0
            case "off", "close", "hide", "stop", "exit", "disable":
                try sendSingleMessage(PianoMessage(action: "off"), socketPath: socketPath)
                return 0
            case "toggle":
                try sendSingleMessage(PianoMessage(action: "toggle"), socketPath: socketPath)
                return 0
            case "patch":
                guard rest.count >= 2, let patch = canonicalPianoPatch(rest[1]) else {
                    writeStderr("Usage: barctl piano patch <electricPiano|neonSynth|chiptune>")
                    return 2
                }
                try sendSingleMessage(ConfigMessage(pianoPatch: patch), socketPath: socketPath)
                return 0
            default:
                writeStderr("Usage: barctl piano <on|off|toggle>")
                return 2
            }

        case "fx":
            guard let rawKind = rest.first, let kind = canonicalFXKind(rawKind) else {
                writeStderr("Usage: barctl fx <enter|cmd_enter|copy|paste|save|undo|close|shutter|spark|lang|glint> [x] [hexColor]")
                return 2
            }
            var xVal: Double? = nil
            var colorVal: String? = nil
            if rest.count >= 2 {
                if rest.count == 2 && looksLikeHexColor(rest[1]) {
                    colorVal = normalizeHexColor(rest[1], fallback: "#38BDF8")
                } else if let parsedX = Double(rest[1]), parsedX.isFinite {
                    xVal = min(1.0, max(0.0, parsedX))
                    if rest.count >= 3 {
                        guard looksLikeHexColor(rest[2]) else {
                            writeStderr("barctl fx: invalid hex color '\(rest[2])' (expected #RRGGBB)")
                            return 2
                        }
                        colorVal = normalizeHexColor(rest[2], fallback: "#38BDF8")
                    }
                } else {
                    writeStderr("barctl fx: invalid x position '\(rest[1])' (expected 0.0..1.0 or #RRGGBB)")
                    return 2
                }
            }
            try sendSingleMessage(
                FXMessage(kind: kind, x: xVal, width: nil, color: colorVal),
                socketPath: socketPath
            )
            return 0

        case "fx-mode", "fxmode":
            guard let rawMode = rest.first, let mode = canonicalMicroFXMode(rawMode) else {
                writeStderr("Usage: barctl fx-mode <shortcutsAndEnter|fullKeylight|off>")
                return 2
            }
            try sendSingleMessage(ConfigMessage(microFXMode: mode), socketPath: socketPath)
            return 0

        case "theme":
            guard let rawTheme = rest.first, let theme = canonicalThemeName(rawTheme) else {
                writeStderr("Usage: barctl theme <cyberCyan|pureMono|amberCRT|emeraldMatrix|sakuraNeon>")
                return 2
            }
            try sendSingleMessage(
                ConfigMessage(reload: nil, theme: theme, handyStyle: nil),
                socketPath: socketPath
            )
            return 0

        case "handy":
            guard let sub = rest.first?.lowercased() else {
                writeStderr("Usage: barctl handy <style <split|edge|full>|preset <name>|demo [seconds]|post \"<preview>\">")
                return 2
            }
            switch sub {
            case "style":
                guard rest.count >= 2, let style = canonicalHandyStyle(rest[1]) else {
                    writeStderr("Usage: barctl handy style <split|edge|full>")
                    return 2
                }
                try sendSingleMessage(
                    ConfigMessage(reload: nil, theme: nil, handyStyle: style),
                    socketPath: socketPath
                )
                return 0

            case "preset":
                guard rest.count >= 2 else {
                    writeStderr("Usage: barctl handy preset <name>")
                    return 2
                }
                let presetName = rest.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !presetName.isEmpty else {
                    writeStderr("barctl handy preset: preset name cannot be empty")
                    return 2
                }
                try sendSingleMessage(
                    HandyControlMessage(state: nil, style: nil, preset: presetName, post_preview: nil),
                    socketPath: socketPath
                )
                return 0

            case "demo":
                var duration = 5.0
                if rest.count >= 2 {
                    guard let parsed = Double(rest[1]), parsed.isFinite, parsed > 0, parsed <= 120 else {
                        writeStderr("barctl handy demo: invalid duration '\(rest[1])'")
                        return 2
                    }
                    duration = parsed
                }
                try runAuroraDemo(socketPath: socketPath, durationSeconds: duration, includePostPreview: true)
                return 0

            case "post":
                guard rest.count >= 2 else {
                    writeStderr("Usage: barctl handy post \"<preview>\"")
                    return 2
                }
                let preview = rest.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !preview.isEmpty else {
                    writeStderr("barctl handy post: preview cannot be empty")
                    return 2
                }
                try sendSingleMessage(
                    HandyControlMessage(state: "hidden", style: nil, preset: nil, post_preview: preview),
                    socketPath: socketPath
                )
                return 0

            case "state":
                guard rest.count >= 2 else {
                    writeStderr("Usage: barctl handy state <recording|transcribing|processing|hidden>")
                    return 2
                }
                let mode = rest[1].lowercased()
                let validModes: Set<String> = ["recording", "transcribing", "processing", "hidden", "idle"]
                guard validModes.contains(mode) else {
                    writeStderr("barctl handy state: unknown state '\(mode)'")
                    return 2
                }
                try sendSingleMessage(
                    HandyControlMessage(state: mode, style: nil, preset: nil, post_preview: nil),
                    socketPath: socketPath
                )
                return 0

            default:
                writeStderr("Usage: barctl handy <style <split|edge|full>|preset <name>|demo [seconds]|post \"<preview>\">")
                return 2
            }

        case "listen":
            let events = rest
                .flatMap { $0.split(separator: ",").map(String.init) }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
            return runListen(socketPath: socketPath, events: events)

        case "config":
            guard let sub = rest.first?.lowercased(), sub == "reload" else {
                writeStderr("Usage: barctl config reload")
                return 2
            }
            try sendSingleMessage(
                ConfigMessage(reload: true, theme: nil, handyStyle: nil),
                socketPath: socketPath
            )
            return 0

        case "toast":
            guard !rest.isEmpty else {
                writeStderr("Usage: barctl toast \"<text>\" [hexColor] [duration]")
                return 2
            }
            let text = rest[0]
            let color = normalizeHexColor(rest.count >= 2 ? rest[1] : nil, fallback: "#22C55E")
            let duration: Double
            if rest.count >= 3 {
                guard let parsed = Double(rest[2]), parsed.isFinite, parsed > 0 else {
                    writeStderr("barctl toast: invalid duration '\(rest[2])'")
                    return 2
                }
                duration = parsed
            } else {
                duration = 1.5
            }
            try sendSingleMessage(
                ToastMessage(text: text, color: color, duration: duration),
                socketPath: socketPath
            )
            return 0

        case "notify":
            guard rest.count >= 2 else {
                writeStderr("Usage: barctl notify <app> \"<title>\" [unread] [hexColor]")
                return 2
            }
            let app = rest[0]
            let title = rest[1]
            let defaultColor = (app.lowercased().contains("telegram") || app.lowercased().hasPrefix("tg"))
                ? "#2AABEE"
                : "#38BDF8"

            var unread = title.isEmpty ? 0 : 1
            var color = defaultColor

            if rest.count >= 3 {
                if let parsedUnread = Int(rest[2]) {
                    unread = max(0, parsedUnread)
                    if rest.count >= 4 {
                        color = normalizeHexColor(rest[3], fallback: defaultColor)
                    }
                } else if looksLikeHexColor(rest[2]) {
                    color = normalizeHexColor(rest[2], fallback: defaultColor)
                } else {
                    writeStderr("barctl notify: invalid unread count '\(rest[2])'")
                    return 2
                }
            }

            try sendSingleMessage(
                NotifyMessage(app: app, title: title, unread: unread, color: color),
                socketPath: socketPath
            )
            return 0

        case "progress":
            guard rest.count >= 2 else {
                writeStderr("Usage: barctl progress <0..1> \"<label>\" [source] [hexColor]")
                return 2
            }
            guard let value = Double(rest[0]), value.isFinite else {
                writeStderr("barctl progress: invalid value '\(rest[0])' (expected number in 0..1)")
                return 2
            }
            let label = rest[1]
            let source = rest.count >= 3 ? rest[2] : "cli"
            let color = normalizeHexColor(rest.count >= 4 ? rest[3] : nil, fallback: "#38BDF8")
            try sendSingleMessage(
                ProgressMessage(source: source, label: label, value: value, color: color),
                socketPath: socketPath
            )
            return 0

        case "media":
            guard rest.count >= 3 else {
                writeStderr("Usage: barctl media \"<title>\" \"<artist>\" <play|pause> [progress] [duration] [app]")
                return 2
            }
            let title = rest[0]
            let artist = rest[1]
            let playArg = rest[2].lowercased()
            let playing: Bool
            switch playArg {
            case "play", "playing", "true", "1":
                playing = true
            case "pause", "paused", "stop", "false", "0":
                playing = false
            default:
                writeStderr("barctl media: expected 'play' or 'pause', got '\(rest[2])'")
                return 2
            }

            var progress = 0.0
            if rest.count >= 4 {
                guard let parsed = Double(rest[3]), parsed.isFinite else {
                    writeStderr("barctl media: invalid progress '\(rest[3])' (expected 0..1)")
                    return 2
                }
                progress = min(1.0, max(0.0, parsed))
            }

            var duration = 0.0
            if rest.count >= 5 {
                guard let parsed = Double(rest[4]), parsed.isFinite, parsed >= 0 else {
                    writeStderr("barctl media: invalid duration '\(rest[4])'")
                    return 2
                }
                duration = parsed
            }

            let app = rest.count >= 6 ? rest[5] : ""
            try sendSingleMessage(
                MediaMessage(
                    app: app,
                    title: title,
                    artist: artist,
                    playing: playing,
                    progress: progress,
                    duration: duration
                ),
                socketPath: socketPath
            )
            return 0

        case "aurora":
            guard let mode = rest.first?.lowercased() else {
                writeStderr("Usage: barctl aurora <on|off|demo [seconds]>")
                return 2
            }
            switch mode {
            case "on", "true", "1":
                try sendSingleMessage(DemoAuroraMessage(enabled: true), socketPath: socketPath)
                return 0
            case "off", "false", "0":
                try sendSingleMessage(DemoAuroraMessage(enabled: false), socketPath: socketPath)
                return 0
            case "demo":
                var duration = 5.0
                if rest.count >= 2 {
                    guard let parsed = Double(rest[1]), parsed.isFinite, parsed > 0, parsed <= 120 else {
                        writeStderr("barctl aurora demo: invalid duration '\(rest[1])'")
                        return 2
                    }
                    duration = parsed
                }
                try runAuroraDemo(socketPath: socketPath, durationSeconds: duration, includePostPreview: false)
                return 0
            default:
                writeStderr("barctl aurora: expected 'on', 'off', or 'demo', got '\(mode)'")
                return 2
            }

        case "clear":
            let target = (rest.first ?? "all").lowercased()
            let validTargets: Set<String> = [
                "all", "notify", "notification", "progress", "handy", "media", "aurora", "demo_aurora", "agent", "instrument", "instruments", "piano", "fx"
            ]
            guard validTargets.contains(target) else {
                writeStderr("barctl clear: unknown target '\(target)' (expected all|notify|progress|handy|media|aurora|agent|instrument|piano|fx)")
                return 2
            }
            try sendSingleMessage(ClearMessage(target: target), socketPath: socketPath)
            return 0

        default:
            writeStderr("barctl: unknown command '\(command)'")
            printUsage()
            return 2
        }
    } catch let err as IPCError {
        writeStderr(err.message)
        return 1
    } catch {
        writeStderr("barctl: \(error.localizedDescription)")
        return 1
    }
}

Darwin.exit(runCLI(Array(CommandLine.arguments.dropFirst())))
