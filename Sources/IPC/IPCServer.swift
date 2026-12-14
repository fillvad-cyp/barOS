import CoreFoundation
import Darwin
import Foundation

/// Zero-idle-CPU Unix domain socket NDJSON IPC server for BarOS.
/// Listens on `/tmp/touchbar-os.sock` (mode `0600`) via GCD kqueue read sources.
public final class BarIPCServer: @unchecked Sendable {
    public let socketPath: String

    private static let protocolVersion = "0.1.0"
    private static let maxLineBytes = 65_536
    private static let handyRecordingTimeoutSeconds: TimeInterval = 10.0
    private static let progressCompletionClearSeconds: TimeInterval = 1.2

    private let queue = DispatchQueue(label: "com.baros.ipc", qos: .utility)
    private let queueKey = DispatchSpecificKey<UInt8>()

    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var didBindSocket = false
    private var nextClientId: UInt64 = 1
    private var connections: [UInt64: ClientConnection] = [:]

    // Failsafe and completion timers (only scheduled while active — 0% CPU when idle).
    private var lastHandyMode: HandyMode = .hidden
    private var handyTimeoutGeneration: UInt64 = 0
    private var handyTimeoutWorkItem: DispatchWorkItem?

    private var progressClearGeneration: UInt64 = 0
    private var progressClearWorkItem: DispatchWorkItem?

    private final class ClientConnection {
        let id: UInt64
        let fd: Int32
        var readSource: DispatchSourceRead?
        var buffer = Data()
        var discardingOversizedLine = false
        var eofReached = false
        var sourceCancelled = false
        var pendingResponses = 0
        var fdClosed = false

        init(id: UInt64, fd: Int32) {
            self.id = id
            self.fd = fd
        }
    }

    private struct PingResponse: Encodable, Sendable {
        let ok: Bool
        let version: String
        let layer: String
        let animating: Bool
    }

    public init(socketPath: String = "/tmp/touchbar-os.sock") {
        self.socketPath = socketPath
        self.queue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        stop()
    }

    /// Starts listening on the Unix domain socket. Safe to call multiple times (no-op if already started).
    public func start() {
        runOnQueueSync {
            startLocked()
        }
    }

    /// Stops listening, disconnects active clients, cancels timers, and unlinks the socket file.
    public func stop() {
        runOnQueueSync {
            stopLocked()
        }
    }

    // MARK: - Queue Synchronization

    private func runOnQueueSync(_ block: () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            block()
        } else {
            queue.sync(execute: block)
        }
    }

    // MARK: - Lifecycle (Serial Queue Only)

    private func startLocked() {
        guard acceptSource == nil, listenFD < 0 else { return }

        // Ensure a client disconnect during send() can never raise SIGPIPE.
        _ = Darwin.signal(SIGPIPE, SIG_IGN)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        configureSocketFD(fd)

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count > 0, pathBytes.count < maxPathLen else {
            Darwin.close(fd)
            return
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            for (idx, byte) in pathBytes.enumerated() {
                rawBuf[idx] = byte
            }
            rawBuf[pathBytes.count] = 0
        }

        // Remove any stale socket file from a prior run.
        _ = Darwin.unlink(socketPath)

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, addrLen)
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            return
        }
        didBindSocket = true

        // Restrict socket access to the current user only (0600).
        _ = Darwin.chmod(socketPath, mode_t(0o600))

        guard Darwin.listen(fd, 64) == 0 else {
            Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            didBindSocket = false
            return
        }

        listenFD = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingClients()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        acceptSource = source
        source.resume()
    }

    private func stopLocked() {
        cancelHandyTimeoutLocked()
        cancelProgressClearLocked()
        lastHandyMode = .hidden

        if let source = acceptSource {
            acceptSource = nil
            listenFD = -1
            source.cancel()
        } else if listenFD >= 0 {
            Darwin.close(listenFD)
            listenFD = -1
        }

        for conn in connections.values {
            conn.eofReached = true
            conn.pendingResponses = 0
            if let src = conn.readSource {
                conn.readSource = nil
                src.cancel()
            } else if !conn.fdClosed {
                Darwin.close(conn.fd)
                conn.fdClosed = true
            }
        }
        connections.removeAll()

        if didBindSocket {
            _ = Darwin.unlink(socketPath)
            didBindSocket = false
        }
    }

    private func configureSocketFD(_ fd: Int32) {
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        )

        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let fdFlags = Darwin.fcntl(fd, F_GETFD, 0)
        if fdFlags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC)
        }
    }

    // MARK: - Connection Handling (Serial Queue Only)

    private func acceptPendingClients() {
        guard listenFD >= 0 else { return }

        while true {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                let err = errno
                if err == EINTR { continue }
                // EAGAIN / EWOULDBLOCK means all queued connections have been accepted.
                break
            }

            configureSocketFD(clientFD)

            let clientId = nextClientId
            nextClientId &+= 1
            let conn = ClientConnection(id: clientId, fd: clientFD)

            let readSource = DispatchSource.makeReadSource(fileDescriptor: clientFD, queue: queue)
            readSource.setEventHandler { [weak self] in
                self?.handleClientReadable(conn)
            }
            readSource.setCancelHandler { [weak self] in
                conn.sourceCancelled = true
                conn.readSource = nil
                self?.finishCloseIfReady(conn)
            }

            conn.readSource = readSource
            connections[clientId] = conn
            readSource.resume()
        }
    }

    private func handleClientReadable(_ conn: ClientConnection) {
        guard !conn.eofReached, !conn.fdClosed else { return }

        var chunk = [UInt8](repeating: 0, count: 4096)

        while true {
            let bytesRead = chunk.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.read(conn.fd, base, rawBuf.count)
            }

            if bytesRead > 0 {
                appendAndProcessBytes(chunk[0..<bytesRead], for: conn)
            } else if bytesRead == 0 {
                // Clean peer EOF (or half-close via shutdown(SHUT_WR)).
                // Flush any trailing non-empty line that omitted a final '\n'.
                if !conn.discardingOversizedLine, !conn.buffer.isEmpty {
                    let trailing = conn.buffer
                    conn.buffer.removeAll(keepingCapacity: false)
                    processLineData(trailing, from: conn)
                } else {
                    conn.buffer.removeAll(keepingCapacity: false)
                }
                beginClose(conn)
                return
            } else {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK {
                    return
                }
                // Fatal read error: close immediately.
                conn.pendingResponses = 0
                beginClose(conn)
                return
            }
        }
    }

    private func appendAndProcessBytes(_ slice: ArraySlice<UInt8>, for conn: ClientConnection) {
        conn.buffer.append(contentsOf: slice)

        while let newlineIndex = conn.buffer.firstIndex(of: 0x0A) {
            let lineRange = conn.buffer.startIndex..<newlineIndex
            var lineData = Data(conn.buffer[lineRange])
            let afterNewline = conn.buffer.index(after: newlineIndex)
            conn.buffer.removeSubrange(conn.buffer.startIndex..<afterNewline)

            if conn.discardingOversizedLine {
                conn.discardingOversizedLine = false
                continue
            }

            // Strip optional trailing '\r' for CRLF tolerance.
            if lineData.last == 0x0D {
                lineData.removeLast()
            }

            if lineData.count <= Self.maxLineBytes, !lineData.isEmpty {
                processLineData(lineData, from: conn)
            }
        }

        // Enforce 64 KB cap on incomplete buffered lines to prevent unbounded memory growth.
        if conn.buffer.count > Self.maxLineBytes {
            conn.buffer.removeAll(keepingCapacity: false)
            conn.discardingOversizedLine = true
        }
    }

    private func beginClose(_ conn: ClientConnection) {
        conn.eofReached = true
        if let src = conn.readSource {
            src.cancel()
        } else {
            conn.sourceCancelled = true
            finishCloseIfReady(conn)
        }
    }

    private func finishCloseIfReady(_ conn: ClientConnection) {
        guard conn.sourceCancelled, conn.pendingResponses <= 0, !conn.fdClosed else { return }
        Darwin.close(conn.fd)
        conn.fdClosed = true
        connections.removeValue(forKey: conn.id)
    }

    private func writeResponse(_ data: Data, to conn: ClientConnection) {
        guard !conn.fdClosed else { return }
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            let total = rawBuf.count
            var retries = 0
            while sent < total && retries < 8 {
                let n = Darwin.send(conn.fd, base.advanced(by: sent), total - sent, 0)
                if n > 0 {
                    sent += n
                } else if n < 0 {
                    let err = errno
                    if err == EINTR {
                        retries += 1
                        continue
                    }
                    break
                } else {
                    break
                }
            }
        }
    }

    // MARK: - NDJSON Message Dispatch (Serial Queue Only)

    private func processLineData(_ data: Data, from conn: ClientConnection) {
        guard let rawObj = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = rawObj as? [String: Any] else {
            return
        }

        // 1. Canonical BarOS protocol ("type": ...)
        if let msgType = jsonString(dict["type"])?.lowercased() {
            switch msgType {
            case "ping":
                handlePing(from: conn)
            case "handy":
                handleHandy(dict)
            case "notify":
                handleNotify(dict)
            case "media":
                handleMedia(dict)
            case "progress":
                handleProgress(dict)
            case "toast":
                handleToast(dict)
            case "demo_aurora":
                handleDemoAurora(dict)
            case "clear":
                handleClear(dict)
            default:
                break
            }
            return
        }

        // 2. TG-Lite / TG-Clean bridge schema ("event": ..., "source": "tg-lite")
        if let event = jsonString(dict["event"])?.lowercased() {
            handleLegacyBridgeEvent(event, dict: dict)
        }
    }

    // MARK: - Message Handlers

    private func handlePing(from conn: ClientConnection) {
        let clientId = conn.id
        conn.pendingResponses += 1
        DispatchQueue.main.async { [weak self] in
            let store = BarStateStore.shared
            let layer = store.state.activeLayer.rawValue
            let animating = store.needsContinuousAnimation()

            let payload = PingResponse(
                ok: true,
                version: Self.protocolVersion,
                layer: layer,
                animating: animating
            )
            var encoded = (try? JSONEncoder().encode(payload))
                ?? Data("{\"ok\":true,\"version\":\"0.1.0\",\"layer\":\"base\",\"animating\":false}".utf8)
            encoded.append(0x0A)
            let responseData = encoded

            guard let self else { return }
            self.queue.async {
                guard let activeConn = self.connections[clientId] else { return }
                self.writeResponse(responseData, to: activeConn)
                activeConn.pendingResponses = max(0, activeConn.pendingResponses - 1)
                self.finishCloseIfReady(activeConn)
            }
        }
    }

    private func handleHandy(_ dict: [String: Any]) {
        let parsedMode: HandyMode?
        if let stateStr = jsonString(dict["state"])?.lowercased() {
            switch stateStr {
            case "recording":
                parsedMode = .recording
            case "transcribing":
                parsedMode = .transcribing
            case "processing":
                parsedMode = .processing
            case "hidden", "idle", "off", "none":
                parsedMode = .hidden
            default:
                parsedMode = nil
            }
        } else if let stateCode = jsonInt(dict["state"]) {
            switch stateCode {
            case 0: parsedMode = .hidden
            case 1: parsedMode = .recording
            case 2: parsedMode = .transcribing
            case 3: parsedMode = .processing
            default: parsedMode = nil
            }
        } else {
            parsedMode = nil
        }

        let parsedLevels = parseHandyLevels(dict["levels"])
        guard parsedMode != nil || parsedLevels != nil else { return }

        let effectiveMode = parsedMode ?? lastHandyMode
        lastHandyMode = effectiveMode

        if effectiveMode == .recording {
            scheduleHandyRecordingTimeoutLocked()
        } else {
            cancelHandyTimeoutLocked()
        }

        let modeToApply = parsedMode
        let levelsToApply = parsedLevels
        DispatchQueue.main.async {
            BarStateStore.shared.update { state in
                if let mode = modeToApply {
                    state.handy.mode = mode
                    if mode == .hidden {
                        state.handy.levels = Array(repeating: 0, count: 16)
                    }
                }
                if let levels = levelsToApply {
                    if state.handy.mode != .hidden {
                        state.handy.levels = levels
                    }
                }
            }
        }
    }

    private func handleNotify(_ dict: [String: Any]) {
        let rawApp = jsonString(dict["app"]) ?? jsonString(dict["source"]) ?? "app"
        let app = normalizeAppIdentifier(rawApp)
        let rawTitle = (jsonString(dict["title"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let unread = max(0, jsonInt(dict["unread"]) ?? jsonInt(dict["total_unread"]) ?? jsonInt(dict["count"]) ?? 0)
        let defaultColor = (app == "telegram") ? "#2AABEE" : "#38BDF8"
        let color = normalizeHexColor(jsonString(dict["color"]) ?? jsonString(dict["accentHex"]), fallback: defaultColor)
        let timestamp = Date().timeIntervalSince1970

        if unread == 0 && rawTitle.isEmpty {
            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    state.notification = nil
                }
            }
            return
        }

        let displayTitle: String
        if !rawTitle.isEmpty {
            displayTitle = rawTitle
        } else if app == "telegram" {
            displayTitle = "TG · \(unread)"
        } else {
            displayTitle = "\(app) · \(unread)"
        }

        let notification = BarNotification(
            app: app,
            title: displayTitle,
            unread: unread,
            accentHex: color,
            timestamp: timestamp
        )

        DispatchQueue.main.async {
            BarStateStore.shared.update { state in
                state.notification = notification
            }
        }
    }

    private func handleLegacyBridgeEvent(_ event: String, dict: [String: Any]) {
        let rawSource = jsonString(dict["app"]) ?? jsonString(dict["source"]) ?? "telegram"
        let app = normalizeAppIdentifier(rawSource)
        let defaultColor = (app == "telegram") ? "#2AABEE" : "#38BDF8"
        let color = normalizeHexColor(jsonString(dict["color"]) ?? jsonString(dict["accentHex"]), fallback: defaultColor)
        let timestamp = Date().timeIntervalSince1970

        switch event {
        case "unread", "unread_summary":
            let unread = max(0, jsonInt(dict["unread"]) ?? jsonInt(dict["total_unread"]) ?? jsonInt(dict["count"]) ?? 0)
            let rawTitle = (jsonString(dict["title"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            if unread == 0 && rawTitle.isEmpty {
                DispatchQueue.main.async {
                    BarStateStore.shared.update { state in
                        if state.notification == nil || state.notification?.app == app {
                            state.notification = nil
                        }
                    }
                }
                return
            }

            let displayTitle: String
            if !rawTitle.isEmpty {
                displayTitle = rawTitle
            } else if app == "telegram" {
                displayTitle = "TG · \(unread)"
            } else {
                displayTitle = "\(app) · \(unread)"
            }

            let notification = BarNotification(
                app: app,
                title: displayTitle,
                unread: unread,
                accentHex: color,
                timestamp: timestamp
            )
            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    state.notification = notification
                }
            }

        case "new_message":
            let sender = (jsonString(dict["sender"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let chatTitle = (jsonString(dict["chat_title"]) ?? jsonString(dict["title"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let preview = (jsonString(dict["preview"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let explicitUnread = jsonInt(dict["unread"])

            let lead = !sender.isEmpty ? sender : (!chatTitle.isEmpty ? chatTitle : "Telegram")
            let rawLine = preview.isEmpty ? lead : "\(lead): \(preview)"
            let displayTitle = rawLine.count > 48 ? String(rawLine.prefix(47)) + "…" : rawLine

            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    let nextUnread: Int
                    if let explicit = explicitUnread {
                        nextUnread = max(1, explicit)
                    } else if let existing = state.notification, existing.app == app, existing.unread > 0 {
                        nextUnread = existing.unread
                    } else {
                        nextUnread = 1
                    }
                    state.notification = BarNotification(
                        app: app,
                        title: displayTitle,
                        unread: nextUnread,
                        accentHex: color,
                        timestamp: timestamp
                    )
                }
            }

        default:
            // Ignore informational bridge events such as "active_chat" or "auth_state".
            break
        }
    }

    private func handleMedia(_ dict: [String: Any]) {
        let appName = jsonString(dict["app"]) ?? jsonString(dict["appName"])
        let title = jsonString(dict["title"])
        let artist = jsonString(dict["artist"])
        let playing = jsonBool(dict["playing"]) ?? jsonBool(dict["isPlaying"])
        let progress = jsonDouble(dict["progress"]).map { min(1.0, max(0.0, $0)) }
        let duration = jsonDouble(dict["duration"]).map { max(0.0, $0) }

        guard appName != nil || title != nil || artist != nil || playing != nil || progress != nil || duration != nil else {
            return
        }

        let isFullReplace = (title != nil)

        DispatchQueue.main.async {
            BarStateStore.shared.update { state in
                var media = isFullReplace ? MediaSnapshot() : state.media
                if let appName { media.appName = appName }
                if let title { media.title = title }
                if let artist { media.artist = artist }
                if let playing { media.isPlaying = playing }
                if let progress { media.progress = progress }
                if let duration { media.duration = duration }
                state.media = media
            }
        }
    }

    private func handleProgress(_ dict: [String: Any]) {
        guard let rawValue = jsonDouble(dict["value"]) else { return }

        let source = (jsonString(dict["source"]) ?? "task").trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (jsonString(dict["label"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let color = normalizeHexColor(jsonString(dict["color"]) ?? jsonString(dict["accentHex"]), fallback: "#38BDF8")
        let clamped = min(1.0, max(0.0, rawValue))
        let isComplete = rawValue >= 1.0

        cancelProgressClearLocked()

        let progress = BarProgress(
            source: source.isEmpty ? "task" : source,
            label: label,
            value: clamped,
            accentHex: color
        )

        if isComplete {
            let toastText: String
            if !label.isEmpty {
                toastText = "✓ \(label)"
            } else if !source.isEmpty {
                toastText = "✓ \(source)"
            } else {
                toastText = "✓ Done"
            }

            scheduleProgressClearLocked()

            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    state.progress = progress
                }
                BarStateStore.shared.showHUD(
                    .toast(text: toastText, accentHex: "#22C55E"),
                    holdSeconds: Self.progressCompletionClearSeconds
                )
            }
        } else {
            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    state.progress = progress
                }
            }
        }
    }

    private func handleToast(_ dict: [String: Any]) {
        guard let rawText = jsonString(dict["text"]) else { return }
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        let color = normalizeHexColor(jsonString(dict["color"]) ?? jsonString(dict["accentHex"]), fallback: "#22C55E")
        let rawDuration = jsonDouble(dict["duration"]) ?? 1.5
        let holdSeconds = min(10.0, max(0.2, rawDuration))

        DispatchQueue.main.async {
            BarStateStore.shared.showHUD(
                .toast(text: text, accentHex: color),
                holdSeconds: holdSeconds
            )
        }
    }

    private func handleDemoAurora(_ dict: [String: Any]) {
        guard let enabled = jsonBool(dict["enabled"]) ?? jsonBool(dict["active"]) else { return }
        DispatchQueue.main.async {
            BarStateStore.shared.update { state in
                state.demoAuroraActive = enabled
            }
        }
    }

    private func handleClear(_ dict: [String: Any]) {
        let target = (jsonString(dict["target"]) ?? "all").lowercased()

        switch target {
        case "notify", "notification":
            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    state.notification = nil
                }
            }
        case "progress":
            cancelProgressClearLocked()
            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    state.progress = nil
                }
            }
        case "handy":
            cancelHandyTimeoutLocked()
            lastHandyMode = .hidden
            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    state.handy = HandyVisualState()
                }
            }
        case "media":
            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    state.media = MediaSnapshot()
                }
            }
        case "aurora", "demo_aurora":
            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    state.demoAuroraActive = false
                }
            }
        case "all":
            cancelHandyTimeoutLocked()
            cancelProgressClearLocked()
            lastHandyMode = .hidden
            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    state.notification = nil
                    state.progress = nil
                    state.handy = HandyVisualState()
                    state.demoAuroraActive = false
                }
            }
        default:
            break
        }
    }

    // MARK: - Failsafe & Completion Timers (Serial Queue Only)

    private func scheduleHandyRecordingTimeoutLocked() {
        handyTimeoutWorkItem?.cancel()
        handyTimeoutGeneration &+= 1
        let expectedGen = handyTimeoutGeneration

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.handyTimeoutGeneration == expectedGen else { return }
            self.handyTimeoutWorkItem = nil
            guard self.lastHandyMode == .recording else { return }
            self.lastHandyMode = .hidden

            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    if state.handy.mode == .recording {
                        state.handy = HandyVisualState()
                    }
                }
            }
        }
        handyTimeoutWorkItem = workItem
        queue.asyncAfter(deadline: .now() + Self.handyRecordingTimeoutSeconds, execute: workItem)
    }

    private func cancelHandyTimeoutLocked() {
        handyTimeoutGeneration &+= 1
        handyTimeoutWorkItem?.cancel()
        handyTimeoutWorkItem = nil
    }

    private func scheduleProgressClearLocked() {
        progressClearWorkItem?.cancel()
        progressClearGeneration &+= 1
        let expectedGen = progressClearGeneration

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.progressClearGeneration == expectedGen else { return }
            self.progressClearWorkItem = nil

            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    state.progress = nil
                }
            }
        }
        progressClearWorkItem = workItem
        queue.asyncAfter(deadline: .now() + Self.progressCompletionClearSeconds, execute: workItem)
    }

    private func cancelProgressClearLocked() {
        progressClearGeneration &+= 1
        progressClearWorkItem?.cancel()
        progressClearWorkItem = nil
    }

    // MARK: - JSON & Normalization Helpers

    private func jsonString(_ value: Any?) -> String? {
        value as? String
    }

    private func jsonBool(_ value: Any?) -> Bool? {
        guard let num = value as? NSNumber else { return nil }
        guard CFGetTypeID(num) == CFBooleanGetTypeID() else { return nil }
        return num.boolValue
    }

    private func jsonInt(_ value: Any?) -> Int? {
        guard let num = value as? NSNumber else { return nil }
        guard CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let dbl = num.doubleValue
        guard dbl.isFinite else { return nil }
        return num.intValue
    }

    private func jsonDouble(_ value: Any?) -> Double? {
        guard let num = value as? NSNumber else { return nil }
        guard CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let dbl = num.doubleValue
        guard dbl.isFinite else { return nil }
        return dbl
    }

    private func parseHandyLevels(_ value: Any?) -> [Float]? {
        guard let rawArray = value as? [Any] else { return nil }
        var out = Array(repeating: Float(0), count: 16)
        let count = min(16, rawArray.count)
        for idx in 0..<count {
            if let num = jsonDouble(rawArray[idx]) {
                out[idx] = Float(min(1.0, max(0.0, num)))
            }
        }
        return out
    }

    private func normalizeAppIdentifier(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "app" }
        let lower = trimmed.lowercased()
        if lower == "tg-lite" || lower == "tg-clean" || lower == "tg" {
            return "telegram"
        }
        return trimmed
    }

    private func normalizeHexColor(_ raw: String?, fallback: String) -> String {
        guard let raw else { return fallback }
        var hex = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("#") {
            hex.removeFirst()
        }
        if hex.count == 3, hex.allSatisfy({ $0.isHexDigit }) {
            let expanded = hex.map { "\($0)\($0)" }.joined().uppercased()
            return "#\(expanded)"
        }
        if hex.count == 6, hex.allSatisfy({ $0.isHexDigit }) {
            return "#\(hex.uppercased())"
        }
        return fallback
    }
}
