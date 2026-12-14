import Darwin
import Foundation

// MARK: - Signal Handling (Ctrl-C cleanup for `aurora demo`)

private nonisolated(unsafe) var gStopRequested: sig_atomic_t = 0

private func handleStopSignal(_: Int32) {
    gStopRequested = 1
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

    init(path: String, timeoutSeconds: Int = 2) throws {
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

        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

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

    func readLine(maxBytes: Int = 65_536) throws -> String {
        var collected = Data()
        var chunk = [UInt8](repeating: 0, count: 1024)

        while collected.count < maxBytes {
            let n = chunk.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.read(fd, base, rawBuf.count)
            }
            if n > 0 {
                collected.append(contentsOf: chunk[0..<n])
                if let nl = collected.firstIndex(of: 0x0A) {
                    let lineData = collected[collected.startIndex..<nl]
                    return String(decoding: lineData, as: UTF8.self)
                }
            } else if n == 0 {
                break
            } else {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK {
                    throw IPCError.readTimeout
                }
                throw IPCError.readFailed(err)
            }
        }

        if collected.isEmpty {
            throw IPCError.emptyResponse
        }
        return String(decoding: collected, as: UTF8.self)
    }
}

// MARK: - Protocol Payloads

private struct PingMessage: Encodable {
    let type = "ping"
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

private func sleepNanoseconds(_ ns: UInt64) {
    guard ns > 0 else { return }
    var req = timespec(
        tv_sec: Int(ns / 1_000_000_000),
        tv_nsec: Int(ns % 1_000_000_000)
    )
    _ = Darwin.nanosleep(&req, nil)
}

// MARK: - Aurora 60 FPS Live Synthetic FFT Demo

private func runAuroraDemo(socketPath: String, durationSeconds: Double) throws {
    gStopRequested = 0
    _ = Darwin.signal(SIGINT, handleStopSignal)
    _ = Darwin.signal(SIGTERM, handleStopSignal)

    let client = try UnixSocketClient(path: socketPath)
    defer {
        let hideLine = Data("{\"type\":\"handy\",\"state\":\"hidden\",\"levels\":[0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0]}\n".utf8)
        try? client.sendLine(hideLine)
        client.close()
    }

    let fps = 60.0
    let frameIntervalNS: UInt64 = 16_666_667
    let totalFrames = max(1, Int((durationSeconds * fps).rounded()))
    let startNS = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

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
        let line = "{\"type\":\"handy\",\"state\":\"recording\",\"levels\":[\(formattedBins)]}\n"
        try client.sendLine(Data(line.utf8))

        let nextTargetNS = startNS &+ UInt64(frame + 1) &* frameIntervalNS
        let nowNS = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if nextTargetNS > nowNS {
            sleepNanoseconds(nextTargetNS - nowNS)
        }
    }
}

// MARK: - Usage & Command Dispatch

private func printUsage() {
    let usage = """
    barctl — BarOS Touch Bar CLI (Unix socket: /tmp/touchbar-os.sock)

    Usage:
      barctl [--socket <path>] <command> [args...]

    Commands:
      ping                                                Print BarOS daemon status JSON
      toast "<text>" [hexColor] [duration]                Flash OLED toast HUD
      notify <app> "<title>" [unread] [hexColor]          Update notification pill (unread=0 & "" clears)
      progress <0..1> "<label>" [source] [hexColor]       Update live progress bar (>=1.0 completes & clears)
      media "<title>" "<artist>" <play|pause> [progress]  Update media transport strip
      aurora <on|off|demo>                                Toggle aurora or stream 5s 60 FPS FFT demo
      clear [all|notify|progress|handy]                   Clear active Touch Bar overlay(s)

    Environment:
      BAROS_SOCK   Override Unix socket path (default: /tmp/touchbar-os.sock)
    """
    print(usage)
}

private func runCLI(_ rawArgs: [String]) -> Int32 {
    _ = Darwin.signal(SIGPIPE, SIG_IGN)

    var socketPath = ProcessInfo.processInfo.environment["BAROS_SOCK"] ?? "/tmp/touchbar-os.sock"
    var args = rawArgs

    if args.count >= 2 && (args[0] == "--socket" || args[0] == "-s") {
        socketPath = args[1]
        args.removeFirst(2)
    }

    guard let command = args.first?.lowercased() else {
        printUsage()
        return 2
    }

    if command == "-h" || command == "--help" || command == "help" {
        printUsage()
        return 0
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
                writeStderr("Usage: barctl aurora <on|off|demo>")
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
                try runAuroraDemo(socketPath: socketPath, durationSeconds: duration)
                return 0
            default:
                writeStderr("barctl aurora: expected 'on', 'off', or 'demo', got '\(mode)'")
                return 2
            }

        case "clear":
            let target = (rest.first ?? "all").lowercased()
            let validTargets: Set<String> = ["all", "notify", "progress", "handy", "media", "aurora"]
            guard validTargets.contains(target) else {
                writeStderr("barctl clear: unknown target '\(target)' (expected all|notify|progress|handy)")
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
