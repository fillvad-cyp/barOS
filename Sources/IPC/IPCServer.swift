import CoreFoundation
import Darwin
import Foundation

/// Zero-idle-CPU Unix domain socket NDJSON IPC server for BarOS (protocol v0.4.0).
/// Listens on `/tmp/touchbar-os.sock` (or `$BAROS_SOCK`, mode `0600`) via GCD kqueue read sources,
/// with bidirectional non-blocking event streaming back to subscribed clients (e.g. Handy 2.0).
public final class BarIPCServer: @unchecked Sendable {
    public static let protocolVersion = "0.4.0"
    public static let defaultSocketPath = "/tmp/touchbar-os.sock"

    public let socketPath: String

    /// Invoked on the main thread when a client sends `{"type":"doctor"}`.
    /// Returned keys are merged with core IPC fields (`ok`, `version`, `socketPath`, `layer`, `animating`, `connectedClients`).
    public var onDoctorRequest: (() -> [String: Any])?

    /// Invoked on the main thread when a client sends `{"type":"instrument",...}`, legacy `{"type":"piano",...}`, or clears `"instrument"`.
    public var onInstrumentRequest: ((_ action: String, _ kind: InstrumentKind?) -> Void)?

    /// Invoked on the main thread after `{"type":"config",...}` reloads or updates `BarConfigStore`.
    public var onConfigReload: (() -> Void)?

    private static let maxLineBytes = 65_536
    private static let handyRecordingTimeoutSeconds: TimeInterval = 10.0
    private static let progressCompletionClearSeconds: TimeInterval = 1.2
    private static let notifyZeroUnreadExpireSeconds: TimeInterval = 30.0

    private let queue = DispatchQueue(label: "com.baros.ipc", qos: .utility)
    private let queueKey = DispatchSpecificKey<UInt8>()

    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var didBindSocket = false
    private var nextClientId: UInt64 = 1
    private var connections: [UInt64: ClientConnection] = [:]

    // Failsafe and expiration timers (one-shot only while active — 0% CPU when idle).
    private var lastHandyMode: HandyMode = .hidden
    private var handyTimeoutGeneration: UInt64 = 0
    private var handyTimeoutWorkItem: DispatchWorkItem?

    private var handyPostClearGeneration: UInt64 = 0
    private var handyPostClearWorkItem: DispatchWorkItem?

    private var progressClearGeneration: UInt64 = 0
    private var progressClearWorkItem: DispatchWorkItem?

    private var notifyExpireGeneration: UInt64 = 0
    private var notifyExpireWorkItem: DispatchWorkItem?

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
        var subscribedEvents: Set<String> = []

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

    private struct SubscribeAckResponse: Encodable, Sendable {
        let ok: Bool
        let subscribed: [String]
    }

    private struct HandyActionEvent: Encodable, Sendable {
        let event: String
        let action: String
        let value: String?
    }

    public static func resolvedDefaultSocketPath() -> String {
        if let env = ProcessInfo.processInfo.environment["BAROS_SOCK"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        return defaultSocketPath
    }

    public init(socketPath: String = BarIPCServer.resolvedDefaultSocketPath()) {
        let trimmed = socketPath.trimmingCharacters(in: .whitespacesAndNewlines)
        self.socketPath = trimmed.isEmpty ? Self.defaultSocketPath : trimmed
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

    /// Non-blockingly broadcasts a Touch Bar reverse Handy action (`{"event":"handy_action","action":"...","value":"..."}\n`)
    /// to all connected clients subscribed to `"handy"`, `"handy_action"`, `"all"`, or `"*"`.
    public func broadcastHandyAction(action: String, value: String? = nil) {
        let trimmedAction = action.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAction.isEmpty else { return }

        let payload = HandyActionEvent(event: "handy_action", action: trimmedAction, value: value)
        guard var encoded = try? JSONEncoder().encode(payload) else { return }
        encoded.append(0x0A)
        let framed = encoded
        let categories: Set<String> = ["handy", "handy_action", "all", "*"]

        queue.async { [weak self] in
            self?.broadcastLocked(framed, matching: categories)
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
        cancelHandyPostClearLocked()
        cancelProgressClearLocked()
        cancelNotifyExpireLocked()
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

    @discardableResult
    private func writeResponse(_ data: Data, to conn: ClientConnection) -> Bool {
        guard !conn.fdClosed else { return false }
        var alive = true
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
                    if err == EAGAIN || err == EWOULDBLOCK {
                        // Non-blocking socket buffer is full; never stall the IPC queue.
                        break
                    }
                    alive = false
                    break
                } else {
                    alive = false
                    break
                }
            }
        }
        return alive
    }

    private func broadcastLocked(_ data: Data, matching categories: Set<String>) {
        var deadConnections: [ClientConnection] = []
        for conn in connections.values {
            guard !conn.fdClosed, !conn.eofReached else { continue }
            guard !conn.subscribedEvents.isDisjoint(with: categories) else { continue }
            if !writeResponse(data, to: conn) {
                deadConnections.append(conn)
            }
        }
        for conn in deadConnections {
            conn.pendingResponses = 0
            beginClose(conn)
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
            case "doctor":
                handleDoctor(from: conn)
            case "subscribe":
                handleSubscribe(dict, from: conn)
            case "handy":
                handleHandy(dict, from: conn)
            case "agent":
                handleAgent(dict)
            case "instrument", "instruments":
                handleInstrument(dict, defaultKind: nil)
            case "piano":
                handleInstrument(dict, defaultKind: .piano)
            case "fx":
                handleFX(dict)
            case "config":
                handleConfig(dict)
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

            let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? Self.protocolVersion
            let payload = PingResponse(
                ok: true,
                version: appVersion,
                layer: layer,
                animating: animating
            )
            var encoded = (try? JSONEncoder().encode(payload))
                ?? Data("{\"ok\":true,\"version\":\"\(appVersion)\",\"layer\":\"base\",\"animating\":false}".utf8)
            encoded.append(0x0A)
            let responseData = encoded

            guard let self else { return }
            self.queue.async {
                guard let activeConn = self.connections[clientId] else { return }
                _ = self.writeResponse(responseData, to: activeConn)
                activeConn.pendingResponses = max(0, activeConn.pendingResponses - 1)
                self.finishCloseIfReady(activeConn)
            }
        }
    }

    private func handleDoctor(from conn: ClientConnection) {
        let clientId = conn.id
        let connectedClients = connections.count
        let path = socketPath
        conn.pendingResponses += 1

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let store = BarStateStore.shared
            let snapshot = store.state
            let layer = snapshot.activeLayer.rawValue
            let animating = store.needsContinuousAnimation()

            var merged: [String: Any] = self.onDoctorRequest?() ?? [:]
            if merged["ok"] == nil {
                merged["ok"] = true
            }
            if merged["version"] == nil {
                merged["version"] = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? Self.protocolVersion
            }
            merged["protocolVersion"] = Self.protocolVersion
            merged["socketPath"] = path
            merged["layer"] = layer
            merged["animating"] = animating
            merged["connectedClients"] = connectedClients
            if merged["theme"] == nil {
                merged["theme"] = snapshot.theme.rawValue
            }
            if merged["handyStyle"] == nil {
                merged["handyStyle"] = snapshot.handy.displayStyle.rawValue
            }
            if merged["microFXMode"] == nil {
                merged["microFXMode"] = snapshot.microFXMode.rawValue
            }
            if merged["instrumentActive"] == nil {
                merged["instrumentActive"] = snapshot.instrument.isActive
            }
            if merged["instrumentKind"] == nil {
                merged["instrumentKind"] = snapshot.instrument.kind.rawValue
            }
            if merged["pianoPatch"] == nil {
                merged["pianoPatch"] = snapshot.instrument.pianoPatch.rawValue
            }
            if merged["drumKit"] == nil {
                merged["drumKit"] = snapshot.instrument.drumKit.rawValue
            }
            if merged["guitarTone"] == nil {
                merged["guitarTone"] = snapshot.instrument.guitarTone.rawValue
            }
            if merged["thereminTone"] == nil {
                merged["thereminTone"] = snapshot.instrument.thereminTone.rawValue
            }
            if merged["showInstrumentButton"] == nil {
                merged["showInstrumentButton"] = snapshot.showInstrumentButton
            }
            if merged["jamSyncEnabled"] == nil {
                merged["jamSyncEnabled"] = snapshot.instrument.jam.syncEnabled
            }
            if merged["jamAudioTapActive"] == nil {
                merged["jamAudioTapActive"] = snapshot.instrument.jam.audioTapActive
            }
            if merged["jamBPM"] == nil {
                merged["jamBPM"] = (snapshot.instrument.jam.bpm * 10.0).rounded() / 10.0
            }
            if merged["jamKey"] == nil {
                merged["jamKey"] = snapshot.instrument.jam.keyDisplayName
            }
            if merged["jamAutoTuneEnabled"] == nil {
                merged["jamAutoTuneEnabled"] = snapshot.instrument.jam.autoTuneEnabled
            }
            if merged["configPath"] == nil {
                merged["configPath"] = BarConfigStore.configFileURL.path
            }

            let sanitized = Self.sanitizeJSONDictionary(merged)
            var encoded: Data
            if JSONSerialization.isValidJSONObject(sanitized),
               let jsonData = try? JSONSerialization.data(withJSONObject: sanitized, options: [.sortedKeys]) {
                encoded = jsonData
            } else {
                let fallback = "{\"ok\":true,\"version\":\"\(Self.protocolVersion)\",\"layer\":\"\(layer)\",\"animating\":\(animating),\"connectedClients\":\(connectedClients)}"
                encoded = Data(fallback.utf8)
            }
            encoded.append(0x0A)
            let responseData = encoded

            self.queue.async {
                guard let activeConn = self.connections[clientId] else { return }
                _ = self.writeResponse(responseData, to: activeConn)
                activeConn.pendingResponses = max(0, activeConn.pendingResponses - 1)
                self.finishCloseIfReady(activeConn)
            }
        }
    }

    private func handleSubscribe(_ dict: [String: Any], from conn: ClientConnection) {
        if let rawEvents = dict["events"] as? [Any] {
            if rawEvents.isEmpty {
                conn.subscribedEvents.removeAll()
            } else {
                for item in rawEvents {
                    if let name = jsonString(item)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                       !name.isEmpty {
                        conn.subscribedEvents.insert(name)
                    }
                }
            }
        } else if let rawSingle = jsonString(dict["events"]) ?? jsonString(dict["event"]) {
            let parts = rawSingle
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
            for name in parts {
                conn.subscribedEvents.insert(name)
            }
        } else {
            conn.subscribedEvents.insert("all")
        }

        if jsonBool(dict["ack"]) == true {
            let ack = SubscribeAckResponse(ok: true, subscribed: conn.subscribedEvents.sorted())
            if var data = try? JSONEncoder().encode(ack) {
                data.append(0x0A)
                _ = writeResponse(data, to: conn)
            }
        }
    }

    private func handleHandy(_ dict: [String: Any], from conn: ClientConnection) {
        // Auto-subscribe any Handy producer connection to receive reverse handy_action events.
        conn.subscribedEvents.insert("handy")

        let parsedMode: HandyMode?
        if let stateStr = jsonString(dict["state"])?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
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
        let parsedStyle = parseHandyDisplayStyle(
            jsonString(dict["style"]) ?? jsonString(dict["displayStyle"]) ?? jsonString(dict["display_style"])
        )
        let parsedPresetRaw = (
            jsonString(dict["preset"]) ?? jsonString(dict["activePreset"]) ?? jsonString(dict["active_preset"])
        )?.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedPreset = (parsedPresetRaw?.isEmpty == false) ? parsedPresetRaw : nil

        let parsedPresets = parseStringArray(
            dict["presets"] ?? dict["availablePresets"] ?? dict["available_presets"]
        )
        let parsedPartial = jsonString(dict["partial"]) ?? jsonString(dict["partialText"]) ?? jsonString(dict["partial_text"])
        let parsedStartedAt = jsonDouble(dict["started_at"]) ?? jsonDouble(dict["startedAt"])
        let parsedPostPreview = (
            jsonString(dict["post_preview"]) ?? jsonString(dict["postPreview"])
        )?.trimmingCharacters(in: .whitespacesAndNewlines)

        let hasAnyUpdate = parsedMode != nil
            || parsedLevels != nil
            || parsedStyle != nil
            || parsedPreset != nil
            || parsedPresets != nil
            || parsedPartial != nil
            || parsedStartedAt != nil
            || parsedPostPreview != nil
        guard hasAnyUpdate else { return }

        let effectiveMode = parsedMode ?? lastHandyMode
        lastHandyMode = effectiveMode

        if effectiveMode == .recording {
            scheduleHandyRecordingTimeoutLocked()
        } else {
            cancelHandyTimeoutLocked()
        }

        let now = Date().timeIntervalSince1970
        let shouldSetPostAction = (parsedPostPreview?.isEmpty == false)
            && (parsedMode == nil || parsedMode == .hidden)

        if shouldSetPostAction {
            scheduleHandyPostClearLocked(expectedTimestamp: now)
        } else if parsedMode != nil || parsedPostPreview != nil {
            cancelHandyPostClearLocked()
        }

        let modeToApply = parsedMode
        let levelsToApply = parsedLevels
        let styleToApply = parsedStyle
        let presetToApply = parsedPreset
        let presetsToApply = parsedPresets
        let partialToApply = parsedPartial
        let startedAtToApply = parsedStartedAt
        let postPreviewToApply = parsedPostPreview

        DispatchQueue.main.async {
            BarStateStore.shared.update { state in
                let previousMode = state.handy.mode

                if let style = styleToApply {
                    state.handy.displayStyle = style
                }
                if let presets = presetsToApply {
                    state.handy.availablePresets = presets
                }
                if let preset = presetToApply {
                    state.handy.activePreset = preset
                }

                if let mode = modeToApply {
                    state.handy.mode = mode
                    switch mode {
                    case .recording:
                        state.handy.postAction = nil
                        if let explicitStartedAt = startedAtToApply, explicitStartedAt > 0 {
                            state.handy.startedAt = explicitStartedAt
                        } else if previousMode != .recording || state.handy.startedAt <= 0 {
                            state.handy.startedAt = now
                        }
                        if partialToApply == nil && previousMode != .recording {
                            state.handy.partialText = ""
                        }
                    case .transcribing, .processing:
                        state.handy.postAction = nil
                        if let explicitStartedAt = startedAtToApply, explicitStartedAt > 0 {
                            state.handy.startedAt = explicitStartedAt
                        }
                    case .hidden:
                        state.handy.levels = Array(repeating: 0, count: 16)
                        state.handy.startedAt = 0
                        state.handy.partialText = ""
                        if let preview = postPreviewToApply, !preview.isEmpty {
                            state.handy.postAction = HandyPostAction(preview: preview, timestamp: now)
                        } else {
                            state.handy.postAction = nil
                        }
                    }
                } else {
                    if let explicitStartedAt = startedAtToApply, explicitStartedAt >= 0 {
                        state.handy.startedAt = explicitStartedAt
                    }
                    if let preview = postPreviewToApply {
                        if preview.isEmpty {
                            state.handy.postAction = nil
                        } else {
                            state.handy.postAction = HandyPostAction(preview: preview, timestamp: now)
                        }
                    }
                }

                if let partial = partialToApply, state.handy.mode != .hidden {
                    state.handy.partialText = partial
                }

                if let levels = levelsToApply, state.handy.mode != .hidden {
                    state.handy.levels = levels
                }
            }
        }
    }

    private func handleAgent(_ dict: [String: Any]) {
        let rawState = (jsonString(dict["state"]) ?? "thinking")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if rawState == "idle" || rawState == "clear" || rawState == "off" || rawState == "none" {
            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    state.agent = nil
                }
            }
            return
        }

        let activityState: AgentActivityState
        switch rawState {
        case "thinking", "planning", "running", "working":
            activityState = .thinking
        case "coding", "editing", "building", "writing":
            activityState = .coding
        case "waiting", "approval", "input", "paused":
            activityState = .waiting
        case "done", "completed", "complete", "success":
            activityState = .done
        case "error", "failed", "fail":
            activityState = .error
        default:
            return
        }

        let defaultColor: String
        switch activityState {
        case .thinking, .coding:
            defaultColor = "#38BDF8"
        case .waiting:
            defaultColor = "#F59E0B"
        case .done:
            defaultColor = "#22C55E"
        case .error:
            defaultColor = "#EF4444"
        case .idle:
            defaultColor = "#38BDF8"
        }

        let rawSource = (jsonString(dict["source"]) ?? "agent")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let source = rawSource.isEmpty ? "agent" : rawSource

        let rawName = (jsonString(dict["name"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = rawName.isEmpty ? defaultAgentName(for: source) : rawName
        let detail = (jsonString(dict["detail"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let activeCount = max(1, jsonInt(dict["count"]) ?? jsonInt(dict["activeCount"]) ?? 1)
        let progress = jsonDouble(dict["progress"]).map { min(1.0, max(0.0, $0)) }
        let accentHex = normalizeHexColor(
            jsonString(dict["color"]) ?? jsonString(dict["accentHex"]),
            fallback: defaultColor
        )
        let timestamp = Date().timeIntervalSince1970

        let snapshot = AgentStatusSnapshot(
            source: source,
            name: name,
            state: activityState,
            detail: detail,
            activeCount: activeCount,
            progress: progress,
            accentHex: accentHex,
            timestamp: timestamp
        )

        DispatchQueue.main.async {
            BarStateStore.shared.update { state in
                state.agent = snapshot
            }
        }
    }

    private func handleInstrument(_ dict: [String: Any], defaultKind: InstrumentKind?) {
        let explicitKind = parseInstrumentKind(
            jsonString(dict["kind"]) ?? jsonString(dict["instrument"])
        )
        var resolvedKind = explicitKind ?? defaultKind

        let normalizedAction: String
        if let raw = (jsonString(dict["action"]) ?? jsonString(dict["state"]))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() {
            switch raw {
            case "on", "open", "show", "start", "enable", "true", "1":
                normalizedAction = "on"
            case "off", "close", "hide", "stop", "exit", "disable", "false", "0":
                normalizedAction = "off"
            case "toggle":
                normalizedAction = "toggle"
            case "select", "switch":
                normalizedAction = "select"
            default:
                if let actionAsKind = parseInstrumentKind(raw) {
                    normalizedAction = "on"
                    resolvedKind = actionAsKind
                } else {
                    return
                }
            }
        } else if let enabled = jsonBool(dict["enabled"]) ?? jsonBool(dict["active"]) {
            normalizedAction = enabled ? "on" : "off"
        } else if explicitKind != nil {
            normalizedAction = "on"
        } else {
            return
        }

        let targetKind = resolvedKind
        DispatchQueue.main.async { [weak self] in
            if let handler = self?.onInstrumentRequest {
                handler(normalizedAction, targetKind)
            } else {
                BarStateStore.shared.update { state in
                    switch normalizedAction {
                    case "on", "select":
                        if let kind = targetKind {
                            state.instrument.kind = kind
                        }
                        state.instrument.isActive = true
                    case "off":
                        state.instrument.isActive = false
                        state.instrument.activeNotes.removeAll()
                        state.instrument.activeDrumPads.removeAll()
                        state.instrument.activeGuitarFrets.removeAll()
                        state.instrument.activeDJPads.removeAll()
                        state.instrument.thereminPoints.removeAll()
                    default:
                        if let kind = targetKind {
                            if state.instrument.isActive && state.instrument.kind == kind {
                                state.instrument.isActive = false
                                state.instrument.activeNotes.removeAll()
                                state.instrument.activeDrumPads.removeAll()
                                state.instrument.activeGuitarFrets.removeAll()
                                state.instrument.activeDJPads.removeAll()
                                state.instrument.thereminPoints.removeAll()
                            } else {
                                state.instrument.kind = kind
                                state.instrument.isActive = true
                            }
                        } else {
                            state.instrument.isActive.toggle()
                            if !state.instrument.isActive {
                                state.instrument.activeNotes.removeAll()
                                state.instrument.activeDrumPads.removeAll()
                                state.instrument.activeGuitarFrets.removeAll()
                                state.instrument.activeDJPads.removeAll()
                                state.instrument.thereminPoints.removeAll()
                            }
                        }
                    }
                }
            }
        }
    }

    private func handleFX(_ dict: [String: Any]) {
        guard let rawKind = jsonString(dict["kind"]) ?? jsonString(dict["fx"]) ?? jsonString(dict["name"]),
              let spec = parseMicroFXKind(rawKind) else {
            return
        }

        let kind = spec.kind
        let x = Float(min(1.0, max(0.0, jsonDouble(dict["x"]) ?? Double(spec.defaultX))))
        let width = Float(min(0.6, max(0.015, jsonDouble(dict["width"]) ?? Double(spec.defaultWidth))))
        let rawColor = jsonString(dict["color"]) ?? jsonString(dict["accentHex"])
        let resolvedColor: String?
        if let rawColor, let validHex = parseOptionalHexColor(rawColor) {
            resolvedColor = validHex
        } else {
            resolvedColor = spec.defaultColor
        }
        let duration = jsonDouble(dict["duration"]).map { max(0.12, min(1.0, $0)) }

        DispatchQueue.main.async {
            BarStateStore.shared.emitFX(
                kind,
                x: x,
                width: width,
                accentHex: resolvedColor,
                duration: duration
            )
        }
    }

    private func handleConfig(_ dict: [String: Any]) {
        let shouldReload = jsonBool(dict["reload"]) ?? false
        let parsedTheme = parseTheme(jsonString(dict["theme"]))
        let parsedHandyStyle = parseHandyDisplayStyle(
            jsonString(dict["handyStyle"]) ?? jsonString(dict["handy_style"]) ?? jsonString(dict["handyDisplayStyle"])
        )
        let parsedMicroFXMode = parseMicroFXMode(
            jsonString(dict["microFXMode"]) ?? jsonString(dict["micro_fx_mode"]) ?? jsonString(dict["fxMode"]) ?? jsonString(dict["fx_mode"])
        )
        let parsedSelectedInstrument = parseInstrumentKind(
            jsonString(dict["selectedInstrument"]) ?? jsonString(dict["selected_instrument"]) ?? jsonString(dict["instrument"])
        )
        let parsedPianoPatch = parsePianoPatch(
            jsonString(dict["pianoPatch"]) ?? jsonString(dict["piano_patch"])
        )
        let parsedDrumKit = parseDrumKit(
            jsonString(dict["drumKit"]) ?? jsonString(dict["drum_kit"])
        )
        let parsedGuitarTone = parseGuitarTone(
            jsonString(dict["guitarTone"]) ?? jsonString(dict["guitar_tone"])
        )
        let parsedThereminTone = parseThereminTone(
            jsonString(dict["thereminTone"]) ?? jsonString(dict["theremin_tone"])
        )
        let parsedShowInstrumentButton = jsonBool(dict["showInstrumentButton"])
            ?? jsonBool(dict["show_instrument_button"])
            ?? jsonBool(dict["showPianoButton"])
            ?? jsonBool(dict["show_piano_button"])
        let parsedJamSyncEnabled = jsonBool(dict["jamSyncEnabled"])
            ?? jsonBool(dict["jam_sync_enabled"])
        let parsedJamAutoTuneEnabled = jsonBool(dict["jamAutoTuneEnabled"])
            ?? jsonBool(dict["jam_auto_tune_enabled"])
            ?? jsonBool(dict["jam_autotune_enabled"])
        let parsedJamBeatQuantizeEnabled = jsonBool(dict["jamBeatQuantizeEnabled"])
            ?? jsonBool(dict["jam_beat_quantize_enabled"])
        let parsedJamManualBPM = jsonDouble(dict["jamManualBPM"])
            ?? jsonDouble(dict["jam_manual_bpm"])
        let parsedJamManualRoot = jsonInt(dict["jamManualRoot"])
            ?? jsonInt(dict["jam_manual_root"])
        let parsedJamManualIsMinor = jsonBool(dict["jamManualIsMinor"])
            ?? jsonBool(dict["jam_manual_is_minor"])
        let parsedUseFahrenheit = jsonBool(dict["useFahrenheit"]) ?? jsonBool(dict["use_fahrenheit"])
        let parsedUse24HourClock = jsonBool(dict["use24HourClock"]) ?? jsonBool(dict["use_24h_clock"])
        let parsedEnableTouchRipple = jsonBool(dict["enableTouchRipple"]) ?? jsonBool(dict["enable_touch_ripple"])
        let parsedEnableChargingWave = jsonBool(dict["enableChargingWave"]) ?? jsonBool(dict["enable_charging_wave"])
        let parsedEnableLayoutFlash = jsonBool(dict["enableLayoutFlash"]) ?? jsonBool(dict["enable_layout_flash"])
        let parsedEnableAppGlint = jsonBool(dict["enableAppGlint"]) ?? jsonBool(dict["enable_app_glint"])
        let parsedEnableAudioWave = jsonBool(dict["enableAudioWave"]) ?? jsonBool(dict["enable_audio_wave"])
        let parsedEnableMicGuard = jsonBool(dict["enableMicGuard"]) ?? jsonBool(dict["enable_mic_guard"])
        let parsedClipboardHistory = jsonBool(dict["clipboardHistoryEnabled"]) ?? jsonBool(dict["clipboard_history_enabled"])
        let parsedVirtualEscMode = jsonString(dict["virtualEscMode"]) ?? jsonString(dict["virtual_esc_mode"])
        let parsedHardwareMod = jsonString(dict["hardwareLayerModifier"]) ?? jsonString(dict["hardware_layer_modifier"])

        let hasDirectUpdates = parsedTheme != nil
            || parsedHandyStyle != nil
            || parsedMicroFXMode != nil
            || parsedSelectedInstrument != nil
            || parsedPianoPatch != nil
            || parsedDrumKit != nil
            || parsedGuitarTone != nil
            || parsedThereminTone != nil
            || parsedShowInstrumentButton != nil
            || parsedJamSyncEnabled != nil
            || parsedJamAutoTuneEnabled != nil
            || parsedJamBeatQuantizeEnabled != nil
            || parsedJamManualBPM != nil
            || parsedJamManualRoot != nil
            || parsedJamManualIsMinor != nil
            || parsedUseFahrenheit != nil
            || parsedUse24HourClock != nil
            || parsedEnableTouchRipple != nil
            || parsedEnableChargingWave != nil
            || parsedEnableLayoutFlash != nil
            || parsedEnableAppGlint != nil
            || parsedEnableAudioWave != nil
            || parsedEnableMicGuard != nil
            || parsedClipboardHistory != nil
            || parsedVirtualEscMode != nil
            || parsedHardwareMod != nil

        guard shouldReload || hasDirectUpdates else { return }

        DispatchQueue.main.async { [weak self] in
            if shouldReload {
                BarConfigStore.shared.reload()
            }
            if hasDirectUpdates {
                BarConfigStore.shared.update { cfg in
                    if let theme = parsedTheme {
                        cfg.theme = theme
                    }
                    if let style = parsedHandyStyle {
                        cfg.handyDisplayStyle = style
                    }
                    if let fxMode = parsedMicroFXMode {
                        cfg.microFXMode = fxMode
                    }
                    if let inst = parsedSelectedInstrument {
                        cfg.selectedInstrument = inst
                    }
                    if let patch = parsedPianoPatch {
                        cfg.pianoPatch = patch
                    }
                    if let kit = parsedDrumKit {
                        cfg.drumKit = kit
                    }
                    if let guitar = parsedGuitarTone {
                        cfg.guitarTone = guitar
                    }
                    if let theremin = parsedThereminTone {
                        cfg.thereminTone = theremin
                    }
                    if let showInst = parsedShowInstrumentButton {
                        cfg.showInstrumentButton = showInst
                    }
                    if let jamSync = parsedJamSyncEnabled {
                        cfg.jamSyncEnabled = jamSync
                    }
                    if let jamAutoTune = parsedJamAutoTuneEnabled {
                        cfg.jamAutoTuneEnabled = jamAutoTune
                    }
                    if let jamBeatQuantize = parsedJamBeatQuantizeEnabled {
                        cfg.jamBeatQuantizeEnabled = jamBeatQuantize
                    }
                    if let bpm = parsedJamManualBPM {
                        cfg.jamManualBPM = max(65.0, min(180.0, bpm))
                    }
                    if let root = parsedJamManualRoot {
                        cfg.jamManualRoot = ((root % 12) + 12) % 12
                    }
                    if let isMinor = parsedJamManualIsMinor {
                        cfg.jamManualIsMinor = isMinor
                    }
                    if let useF = parsedUseFahrenheit {
                        cfg.useFahrenheit = useF
                    }
                    if let use24 = parsedUse24HourClock {
                        cfg.use24HourClock = use24
                    }
                    if let ripple = parsedEnableTouchRipple {
                        cfg.enableTouchRipple = ripple
                    }
                    if let chargingWave = parsedEnableChargingWave {
                        cfg.enableChargingWave = chargingWave
                    }
                    if let layoutFlash = parsedEnableLayoutFlash {
                        cfg.enableLayoutFlash = layoutFlash
                    }
                    if let appGlint = parsedEnableAppGlint {
                        cfg.enableAppGlint = appGlint
                    }
                    if let audioWave = parsedEnableAudioWave {
                        cfg.enableAudioWave = audioWave
                    }
                    if let micGuard = parsedEnableMicGuard {
                        cfg.enableMicGuard = micGuard
                    }
                    if let clipHist = parsedClipboardHistory {
                        cfg.clipboardHistoryEnabled = clipHist
                    }
                    if let esc = parsedVirtualEscMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                       esc == "auto" || esc == "always" || esc == "never" {
                        cfg.virtualEscMode = esc
                    }
                    if let mod = parsedHardwareMod?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                       mod == "control" || mod == "fn" {
                        cfg.hardwareLayerModifier = mod
                    }
                }
            }
            self?.onConfigReload?()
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

        cancelNotifyExpireLocked()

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

        if unread == 0 {
            scheduleNotifyExpireLocked(expectedTimestamp: timestamp)
        }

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

            cancelNotifyExpireLocked()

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

            if unread == 0 {
                scheduleNotifyExpireLocked(expectedTimestamp: timestamp)
            }

            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    state.notification = notification
                }
            }

        case "new_message":
            cancelNotifyExpireLocked()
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
            cancelNotifyExpireLocked()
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
            cancelHandyPostClearLocked()
            lastHandyMode = .hidden
            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    state.handy.mode = .hidden
                    state.handy.levels = Array(repeating: 0, count: 16)
                    state.handy.startedAt = 0
                    state.handy.partialText = ""
                    state.handy.postAction = nil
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
        case "agent":
            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    state.agent = nil
                }
            }
        case "instrument", "instruments", "piano":
            DispatchQueue.main.async { [weak self] in
                if let handler = self?.onInstrumentRequest {
                    handler("off", nil)
                } else {
                    BarStateStore.shared.update { state in
                        state.instrument.isActive = false
                        state.instrument.activeNotes.removeAll()
                        state.instrument.activeDrumPads.removeAll()
                        state.instrument.activeGuitarFrets.removeAll()
                        state.instrument.activeDJPads.removeAll()
                        state.instrument.thereminPoints.removeAll()
                    }
                }
            }
        case "fx":
            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    state.fxPulses.removeAll()
                }
            }
        case "all":
            cancelHandyTimeoutLocked()
            cancelHandyPostClearLocked()
            cancelProgressClearLocked()
            cancelNotifyExpireLocked()
            lastHandyMode = .hidden
            DispatchQueue.main.async { [weak self] in
                let instHandler = self?.onInstrumentRequest
                if BarStateStore.shared.state.instrument.isActive, let instHandler {
                    instHandler("off", nil)
                }
                let clearInstrumentFallback = (instHandler == nil)
                BarStateStore.shared.update { state in
                    state.notification = nil
                    state.progress = nil
                    state.handy.mode = .hidden
                    state.handy.levels = Array(repeating: 0, count: 16)
                    state.handy.startedAt = 0
                    state.handy.partialText = ""
                    state.handy.postAction = nil
                    state.demoAuroraActive = false
                    state.agent = nil
                    state.fxPulses.removeAll()
                    if clearInstrumentFallback {
                        state.instrument.isActive = false
                        state.instrument.activeNotes.removeAll()
                        state.instrument.activeDrumPads.removeAll()
                        state.instrument.activeGuitarFrets.removeAll()
                        state.instrument.activeDJPads.removeAll()
                        state.instrument.thereminPoints.removeAll()
                    }
                }
            }
        default:
            break
        }
    }

    // MARK: - Failsafe & Expiration Timers (Serial Queue Only)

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
                        state.handy.mode = .hidden
                        state.handy.levels = Array(repeating: 0, count: 16)
                        state.handy.startedAt = 0
                        state.handy.partialText = ""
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

    private func scheduleHandyPostClearLocked(expectedTimestamp: TimeInterval) {
        handyPostClearWorkItem?.cancel()
        handyPostClearGeneration &+= 1
        let expectedGen = handyPostClearGeneration

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.handyPostClearGeneration == expectedGen else { return }
            self.handyPostClearWorkItem = nil

            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    if let post = state.handy.postAction, post.timestamp == expectedTimestamp {
                        state.handy.postAction = nil
                    }
                }
            }
        }
        handyPostClearWorkItem = workItem
        queue.asyncAfter(deadline: .now() + BarStateStore.handyPostActionDuration, execute: workItem)
    }

    private func cancelHandyPostClearLocked() {
        handyPostClearGeneration &+= 1
        handyPostClearWorkItem?.cancel()
        handyPostClearWorkItem = nil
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

    private func scheduleNotifyExpireLocked(expectedTimestamp: TimeInterval) {
        notifyExpireWorkItem?.cancel()
        notifyExpireGeneration &+= 1
        let expectedGen = notifyExpireGeneration

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.notifyExpireGeneration == expectedGen else { return }
            self.notifyExpireWorkItem = nil

            DispatchQueue.main.async {
                BarStateStore.shared.update { state in
                    if let notif = state.notification,
                       notif.unread == 0,
                       notif.timestamp == expectedTimestamp {
                        state.notification = nil
                    }
                }
            }
        }
        notifyExpireWorkItem = workItem
        queue.asyncAfter(deadline: .now() + Self.notifyZeroUnreadExpireSeconds, execute: workItem)
    }

    private func cancelNotifyExpireLocked() {
        notifyExpireGeneration &+= 1
        notifyExpireWorkItem?.cancel()
        notifyExpireWorkItem = nil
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

    private func parseStringArray(_ value: Any?) -> [String]? {
        guard let raw = value as? [Any] else { return nil }
        let parsed = raw.compactMap { item -> String? in
            guard let str = jsonString(item)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !str.isEmpty else {
                return nil
            }
            return str
        }
        return parsed.isEmpty ? nil : parsed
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

    private func parseHandyDisplayStyle(_ raw: String?) -> HandyDisplayStyle? {
        guard let raw else { return nil }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch key {
        case "split", "island", "dynamic":
            return .split
        case "edge", "ambient", "wave":
            return .edge
        case "full", "cinema", "aurora":
            return .full
        default:
            return HandyDisplayStyle(rawValue: key)
        }
    }

    private func parseTheme(_ raw: String?) -> BarTheme? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = BarTheme(rawValue: trimmed) {
            return exact
        }
        let normalized = trimmed
            .lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
        switch normalized {
        case "cybercyan", "cyan":
            return .cyberCyan
        case "puremono", "mono", "monochrome":
            return .pureMono
        case "ambercrt", "amber", "crt":
            return .amberCRT
        case "emeraldmatrix", "emerald", "matrix":
            return .emeraldMatrix
        case "sakuraneon", "sakura", "neon":
            return .sakuraNeon
        default:
            return nil
        }
    }

    private func parseMicroFXMode(_ raw: String?) -> MicroFXMode? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = MicroFXMode(rawValue: trimmed) {
            return exact
        }
        let normalized = trimmed
            .lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
        switch normalized {
        case "shortcutsandenter", "shortcuts", "smart", "enter":
            return .shortcutsAndEnter
        case "fullkeylight", "keylight", "keys", "full", "horizon":
            return .fullKeylight
        case "off", "none", "disabled":
            return .off
        default:
            return nil
        }
    }

    private func parseInstrumentKind(_ raw: String?) -> InstrumentKind? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = InstrumentKind(rawValue: trimmed) {
            return exact
        }
        let normalized = trimmed
            .lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
        switch normalized {
        case "piano", "keys", "keyboard":
            return .piano
        case "drums", "drum", "drumpads", "pads", "beats", "beat":
            return .drums
        case "guitar", "bass", "strings", "pluck":
            return .guitar
        case "theremin", "laser", "ribbon", "laserribbon":
            return .theremin
        case "dj", "djpads", "djpad", "djdeck", "deck", "fxpads", "performance":
            return .dj
        default:
            return nil
        }
    }

    private func parsePianoPatch(_ raw: String?) -> PianoPatch? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = PianoPatch(rawValue: trimmed) {
            return exact
        }
        let normalized = trimmed
            .lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
        switch normalized {
        case "electricpiano", "ep", "rhodes", "piano":
            return .electricPiano
        case "neonsynth", "synth", "syn", "neon":
            return .neonSynth
        case "chiptune", "8bit", "8b", "retro":
            return .chiptune
        default:
            return nil
        }
    }

    private func parseDrumKit(_ raw: String?) -> DrumKit? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = DrumKit(rawValue: trimmed) {
            return exact
        }
        let normalized = trimmed
            .lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
        switch normalized {
        case "kit808", "808", "tr808", "classic808", "classictr808":
            return .kit808
        case "kit909", "909", "tr909", "electro909":
            return .kit909
        default:
            return nil
        }
    }

    private func parseGuitarTone(_ raw: String?) -> GuitarTone? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = GuitarTone(rawValue: trimmed) {
            return exact
        }
        let normalized = trimmed
            .lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
        switch normalized {
        case "acoustic", "acu", "pluck", "acousticpluck", "guitar":
            return .acoustic
        case "bass", "funk", "electricbass", "funkelectricbass", "funkbass":
            return .bass
        default:
            return nil
        }
    }

    private func parseThereminTone(_ raw: String?) -> ThereminTone? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = ThereminTone(rawValue: trimmed) {
            return exact
        }
        let normalized = trimmed
            .lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
        switch normalized {
        case "pad", "space", "spacepad", "ambient", "ambientspacepad":
            return .pad
        case "lead", "scifi", "theremin", "thereminlead", "scifithereminlead":
            return .lead
        default:
            return nil
        }
    }

    private func parseMicroFXKind(_ raw: String) -> (kind: MicroFXKind, defaultX: Float, defaultWidth: Float, defaultColor: String?)? {
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        switch normalized {
        case "enter", "enter_wave", "enterwave", "return":
            return (.enterWave, 0.86, 0.08, nil)
        case "cmd_enter", "cmdenter", "cmd_enter_wave", "cmdenterwave", "send":
            return (.cmdEnterWave, 0.86, 0.12, nil)
        case "copy", "copy_in", "copyin":
            return (.copyIn, 0.50, 0.08, "#A855F7")
        case "paste", "paste_out", "pasteout":
            return (.pasteOut, 0.50, 0.08, "#38BDF8")
        case "save", "save_glint", "saveglint":
            return (.saveGlint, 0.50, 0.08, "#22C55E")
        case "undo", "undo_sweep", "undosweep":
            return (.undoSweep, 0.50, 0.08, "#F59E0B")
        case "close", "close_collapse", "closecollapse":
            return (.closeCollapse, 0.50, 0.08, "#94A3B8")
        case "shutter", "screenshot", "camera":
            return (.shutter, 0.50, 0.10, "#FFFFFF")
        case "spark", "key_spark", "keyspark", "key":
            return (.keySpark, 0.50, 0.05, nil)
        case "lang", "language", "language_sweep", "languagesweep":
            return (.languageSweep, 0.90, 0.14, nil)
        case "glint", "app_glint", "appglint", "app":
            return (.appGlint, 0.50, 0.12, nil)
        default:
            return nil
        }
    }

    private func parseOptionalHexColor(_ raw: String) -> String? {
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
        return nil
    }

    private func defaultAgentName(for source: String) -> String {
        switch source.lowercased() {
        case "v3code", "v3":
            return "V3"
        case "t3code", "t3":
            return "T3"
        case "claude", "claude-code", "claudecode":
            return "Claude"
        case "codex":
            return "Codex"
        default:
            return source
        }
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

    private static func sanitizeJSONDictionary(_ dict: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        out.reserveCapacity(dict.count)
        for (key, value) in dict {
            out[key] = sanitizeJSONValue(value)
        }
        return out
    }

    private static func sanitizeJSONValue(_ value: Any) -> Any {
        switch value {
        case let str as String:
            return str
        case is NSNull:
            return NSNull()
        case let arr as [Any]:
            return arr.map { sanitizeJSONValue($0) }
        case let dict as [String: Any]:
            return sanitizeJSONDictionary(dict)
        case let num as NSNumber:
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue
            }
            let d = num.doubleValue
            return d.isFinite ? num : 0.0
        default:
            return String(describing: value)
        }
    }
}
