import Foundation

public enum ASRError: Error, LocalizedError {
    case missingAPIKey(String)
    case invalidEndpoint(String)
    case serverError(code: String?, message: String)
    case disconnected(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let env):
            return "未配置百炼 ASR API Key（请在 ~/.config/echo/config.json 填写 asr.apiKey 或设置环境变量 \(env)）"
        case .invalidEndpoint(let url):
            return "无效的 ASR WebSocket 地址：\(ErrorSanitizer.endpointSummary(url))"
        case .serverError(let code, let message):
            if let code, !code.isEmpty {
                return "ASR 服务端报错 [\(code)]：\(message)"
            }
            return "ASR 服务端报错：\(message)"
        case .disconnected(let reason):
            return "ASR 连接中断：\(reason)"
        }
    }
}

public enum RealtimeServerEvent: Equatable, Sendable {
    case sessionCreated(id: String?)
    case sessionUpdated
    case speechStarted
    case partialText(text: String, stash: String)
    case deltaText(delta: String)
    case completed(transcript: String)
    case sessionFinished
    case serverError(code: String?, message: String)
    case protocolError(String)
    case ignored(type: String)
}

public enum RealtimeEventParser {
    public static func parse(jsonString: String) -> RealtimeServerEvent {
        guard let data = jsonString.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String, !type.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return .protocolError("无效的 JSON 或缺少事件类型")
        }

        switch type {
        case "session.created":
            let session = obj["session"] as? [String: Any]
            return .sessionCreated(id: session?["id"] as? String)
        case "input_audio_buffer.speech_started":
            return .speechStarted
        case "session.updated":
            return .sessionUpdated
        case "conversation.item.input_audio_transcription.text":
            guard let text = obj["text"] as? String, obj["stash"] == nil || obj["stash"] is String else {
                return .protocolError("无效的实时文本")
            }
            return .partialText(text: text, stash: obj["stash"] as? String ?? "")
        case "conversation.item.input_audio_transcription.delta":
            guard let delta = obj["delta"] as? String else { return .protocolError("缺少增量文本") }
            return .deltaText(delta: delta)
        case "conversation.item.input_audio_transcription.completed":
            guard let transcript = obj["transcript"] as? String else { return .protocolError("缺少最终文本") }
            return .completed(transcript: transcript)
        case "session.finished":
            return .sessionFinished
        case "conversation.item.input_audio_transcription.failed":
            let err = obj["error"] as? [String: Any]
            let code = err?["code"] as? String
            let message = (err?["message"] as? String) ?? "转写失败"
            return .serverError(code: code, message: message)
        case "error":
            let err = obj["error"] as? [String: Any]
            let code = err?["code"] as? String
            let message = (err?["message"] as? String) ?? (obj["message"] as? String) ?? "未知服务端错误"
            return .serverError(code: code, message: message)
        default:
            return .ignored(type: type)
        }
    }

    public static func buildSessionUpdatePayload(
        config: ASRConfig,
        corpusText: String,
        eventID: String = UUID().uuidString
    ) throws -> String {
        var transcription: [String: Any] = [:]
        let cleanCorpus = corpusText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanCorpus.isEmpty {
            transcription["corpus"] = ["text": cleanCorpus]
        }

        var session: [String: Any] = [
            "modalities": ["text"],
            "input_audio_format": "pcm",
            "sample_rate": AudioFormat.sampleRate,
            "turn_detection": [
                "type": "server_vad",
                "threshold": config.vadThreshold,
                "silence_duration_ms": config.vadSilenceMs
            ]
        ]
        if !transcription.isEmpty {
            session["input_audio_transcription"] = transcription
        }

        let payload: [String: Any] = [
            "event_id": "evt_\(eventID)",
            "type": "session.update",
            "session": session
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    public static func buildAudioAppendPayload(pcmChunk: Data, eventID: String = UUID().uuidString) throws -> String {
        let payload: [String: Any] = [
            "event_id": "evt_\(eventID)",
            "type": "input_audio_buffer.append",
            "audio": pcmChunk.base64EncodedString()
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        return String(decoding: data, as: UTF8.self)
    }

    public static func buildSessionFinishPayload(eventID: String = UUID().uuidString) throws -> String {
        let payload: [String: Any] = [
            "event_id": "evt_\(eventID)",
            "type": "session.finish"
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        return String(decoding: data, as: UTF8.self)
    }
}

/// Accumulates completed VAD segments + current live partial text across long multi-minute sessions.
public struct TranscriptAccumulator: Equatable, Sendable {
    public private(set) var completedSegments: [String] = []
    public private(set) var currentText: String = ""
    public private(set) var currentStash: String = ""

    public init() {}

    public mutating func apply(_ event: RealtimeServerEvent) {
        switch event {
        case .partialText(let text, let stash):
            currentText = text
            currentStash = stash
        case .deltaText(let delta):
            currentText += delta
        case .completed(let transcript):
            let clean = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else {
                flushPartialAsSegment()
                return
            }
            completedSegments.append(clean)
            currentText = ""
            currentStash = ""
        default:
            break
        }
    }

    public mutating func flushPartialAsSegment() {
        let combined = (currentText + currentStash).trimmingCharacters(in: .whitespacesAndNewlines)
        if !combined.isEmpty {
            completedSegments.append(combined)
        }
        currentText = ""
        currentStash = ""
    }

    public var liveText: String {
        let tail = (currentText + currentStash).trimmingCharacters(in: .whitespacesAndNewlines)
        var all = completedSegments
        if !tail.isEmpty {
            all.append(tail)
        }
        return Self.joinSegments(all)
    }

    public static func joinSegments(_ segments: [String]) -> String {
        var result = ""
        for seg in segments {
            let trimmed = seg.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if result.isEmpty {
                result = trimmed
            } else {
                let needsSpace = result.last?.isASCII == true
                    && result.last?.isLetter == true
                    && trimmed.first?.isASCII == true
                    && trimmed.first?.isLetter == true
                result += needsSpace ? " \(trimmed)" : trimmed
            }
        }
        return result
    }
}

package enum ASRConnectionPhase: String, Equatable, Sendable {
    case idle, connecting, updateSend = "update_send", awaitUpdated = "await_updated", ready
    case paddingSend = "padding_send", finishSend = "finish_send", awaitFinished = "await_finished"
    case finished, cancelled

    var waitingForReady: Bool { self == .connecting || self == .updateSend || self == .awaitUpdated }
}

package enum ASRTerminationReason: String, Equatable, Sendable {
    case confirmed, readyTimeout = "ready_timeout", drainTimeout = "drain_timeout"
    case paddingSendTimeout = "padding_send_timeout", finishSendTimeout = "finish_send_timeout"
    case finishAckTimeout = "finish_ack_timeout", transportError = "transport_error"
    case serverError = "server_error", protocolError = "protocol_error"
    case unexpectedFinish = "unexpected_finish", cancelled
}

package enum ASRReadySource: String, Equatable, Sendable { case none, ack, fallback }
package enum ASRFinishSendState: String, Equatable, Sendable { case none, padding, sending, sent, failed }

package func classifyNetworkError(_ error: Error, httpStatus: Int? = nil) -> String {
    if let httpStatus { return "http_\(httpStatus)" }
    let ns = error as NSError
    switch ns.domain {
    case NSURLErrorDomain: return "url_\(ns.code)"
    case NSPOSIXErrorDomain: return "posix_\(ns.code)"
    default: return "other"
    }
}

package struct ASRDiagnostics: Equatable, Sendable {
    // A live snapshot is used only if the App cancels before the actor reaches a terminal event.
    package var endReason: ASRTerminationReason = .cancelled
    package var phase: ASRConnectionPhase = .idle
    package var attempts = 0
    package var reconnects = 0
    package var openMs: Int?
    package var receivedCreated = false
    package var receivedUpdated = false
    package var readyMs: Int?
    package var readyVia: ASRReadySource = .none
    package var sentAudioBytes = 0
    package var pendingAudioBytes = 0
    package var droppedQueueBytes = 0
    package var feedDroppedBytes = 0
    package var finishTx: ASRFinishSendState = .none
    package var receivedFinished = false
    package var finishAckMs: Int?
    package var speechStartedCount = 0
    package var completedCount = 0
    package var peerCloseCode: Int?
    package var httpStatus: Int?
    package var protocolError = false
    package var reconnectedAfterAudio = false
    package var unexpectedEarlyFinish = false

    // Validate even injected transports. No arbitrary string can reach the log.
    private var networkCode: String?
    package var netError: String? {
        get { networkCode }
        set {
            guard let code = newValue else { networkCode = nil; return }
            switch code {
            case "other", "connect_timeout", "send_timeout": networkCode = code
            default:
                let parts = code.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2, ["url", "posix", "http"].contains(parts[0]),
                      let number = Int(parts[1]) else { networkCode = "other"; return }
                networkCode = "\(parts[0])_\(number)"
            }
        }
    }

    package init() {}

    package func withFeedDropped(_ bytes: Int) -> Self {
        var copy = self
        copy.feedDroppedBytes = bytes
        return copy
    }
}

package struct WebSocketTransportSnapshot: Equatable, Sendable {
    package var openedAt: ContinuousClock.Instant?
    package var peerCloseCode: Int?
    package var httpStatus: Int?
    package var networkErrorCode: String?

    package init(openedAt: ContinuousClock.Instant? = nil, peerCloseCode: Int? = nil,
                 httpStatus: Int? = nil, networkErrorCode: String? = nil) {
        self.openedAt = openedAt
        self.peerCloseCode = peerCloseCode
        self.httpStatus = httpStatus
        self.networkErrorCode = networkErrorCode
    }
}

package final class WebSocketTaskObserver: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var state = WebSocketTransportSnapshot()
    private var localCancel = false

    package var snapshot: WebSocketTransportSnapshot { lock.withLock { state } }

    package func markLocalCancel() { lock.withLock { localCancel = true } }

    package func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                            didOpenWithProtocol protocol: String?) {
        lock.withLock { if !localCancel { state.openedAt = .now } }
    }

    package func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                            didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        lock.withLock { if !localCancel { state.peerCloseCode = closeCode.rawValue } }
    }

    package func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let status = (task.response as? HTTPURLResponse)?.statusCode
        lock.withLock {
            guard !localCancel else { return }
            if let status, status >= 400 { state.httpStatus = status }
            if let error { state.networkErrorCode = classifyNetworkError(error, httpStatus: state.httpStatus) }
        }
    }
}

public struct ASRResult: Sendable {
    public let transcript: String
    public let segmentCount: Int
    public let reconnectCount: Int
    public let finishLatencyMs: Int

    public let serverConfirmedFinish: Bool
    public let droppedAudioBytes: Int
    public let encounteredTransportError: Bool
    package let diagnostics: ASRDiagnostics

    public init(
        transcript: String, segmentCount: Int, reconnectCount: Int, finishLatencyMs: Int,
        serverConfirmedFinish: Bool = true, droppedAudioBytes: Int = 0, encounteredTransportError: Bool = false
    ) {
        var diagnostics = ASRDiagnostics()
        diagnostics.reconnects = reconnectCount
        diagnostics.receivedFinished = serverConfirmedFinish
        diagnostics.endReason = serverConfirmedFinish ? .confirmed : .transportError
        diagnostics.droppedQueueBytes = droppedAudioBytes
        self.init(transcript: transcript, segmentCount: segmentCount, reconnectCount: reconnectCount,
                  finishLatencyMs: finishLatencyMs, serverConfirmedFinish: serverConfirmedFinish,
                  droppedAudioBytes: droppedAudioBytes, encounteredTransportError: encounteredTransportError,
                  diagnostics: diagnostics)
    }

    package init(
        transcript: String, segmentCount: Int, reconnectCount: Int, finishLatencyMs: Int,
        serverConfirmedFinish: Bool = true, droppedAudioBytes: Int = 0, encounteredTransportError: Bool = false,
        diagnostics: ASRDiagnostics
    ) {
        self.diagnostics = diagnostics
        self.transcript = transcript
        self.segmentCount = segmentCount
        self.reconnectCount = reconnectCount
        self.finishLatencyMs = finishLatencyMs
        self.serverConfirmedFinish = serverConfirmedFinish
        self.droppedAudioBytes = droppedAudioBytes
        self.encounteredTransportError = encounteredTransportError
    }
}

package protocol RealtimeWebSocketTask: AnyObject, Sendable {
    var transportSnapshot: WebSocketTransportSnapshot { get }
    func resume()
    func sendText(_ text: String) async throws
    func receiveText() async throws -> String
    func cancel(closeCode: URLSessionWebSocketTask.CloseCode)
}

extension RealtimeWebSocketTask {
    package var transportSnapshot: WebSocketTransportSnapshot { WebSocketTransportSnapshot() }
}

private final class URLSessionRealtimeWebSocketTask: RealtimeWebSocketTask {
    private let task: URLSessionWebSocketTask
    private let observer = WebSocketTaskObserver()

    var transportSnapshot: WebSocketTransportSnapshot {
        var snapshot = observer.snapshot
        // send/receive may throw before the task delegate reports completion.
        if let status = (task.response as? HTTPURLResponse)?.statusCode, status >= 400 {
            snapshot.httpStatus = status
        }
        return snapshot
    }

    init(_ task: URLSessionWebSocketTask) {
        self.task = task
        task.delegate = observer
    }

    func resume() { task.resume() }

    func sendText(_ text: String) async throws {
        try await task.send(.string(text))
    }

    func receiveText() async throws -> String {
        while true {
            switch try await task.receive() {
            case .string(let text):
                return text
            case .data(let data):
                return String(data: data, encoding: .utf8) ?? "" // Invalid UTF-8 must also flag the session.
            @unknown default:
                continue
            }
        }
    }

    func cancel(closeCode: URLSessionWebSocketTask.CloseCode) {
        observer.markLocalCancel()
        task.cancel(with: closeCode, reason: nil)
    }
}

/// Streaming client for Alibaba Cloud DashScope `qwen3-asr-flash-realtime` with auto-reconnect.
public actor DashScopeRealtimeASR {
    private static let sharedSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 3600
        return URLSession(configuration: configuration)
    }()

    private let config: ASRConfig
    private let corpusText: String
    private let webSocketFactory: @Sendable (URLRequest) -> any RealtimeWebSocketTask
    private let handshakeFallbackDelayMs: UInt64
    private let updateConfirmTimeoutMs: UInt64
    private let reconnectBaseDelayMs: UInt64
    private let connectTimeoutMs: UInt64
    private let sendStallTimeoutMs: UInt64
    private let readyTimeoutSeconds: Double
    private let onUpdate: (@Sendable (String) -> Void)?
    private let onLog: (@Sendable (String) -> Void)?
    private let onDiagnostics: (@Sendable (ASRDiagnostics) -> Void)?

    private var diagnostics = ASRDiagnostics() {
        didSet { onDiagnostics?(diagnostics) }
    }
    private var phase: ASRConnectionPhase = .idle {
        didSet {
            if phase != .finished && phase != .cancelled { diagnostics.phase = phase }
        }
    }
    private var startedAt = ContinuousClock.now
    private var resumedAt = ContinuousClock.now
    private var finishSentAt: ContinuousClock.Instant?
    private var connectionGeneration = 0
    private var request: URLRequest?
    private var socketTask: (any RealtimeWebSocketTask)?
    private var receiveLoopTask: Task<Void, Never>?
    private var handshakeTask: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAt: ContinuousClock.Instant?
    private var connectWatchdogTask: Task<Void, Never>?
    private var sendWatchdogTask: Task<Void, Never>?
    private var updateAcknowledged = false
    private var accumulator = TranscriptAccumulator()
    private var lastServerError: ASRError?
    private var encounteredTransportError = false

    private var outboundQueue: [Data] = []
    private var queueHead = 0
    private let maxOutboundBytes = AudioFormat.bytesPerSecond * 10
    private var drainTask: Task<Void, Never>?

    // One stop operation spans reconnects. Individual callers have independent cancellation tokens.
    private var finishStart: ContinuousClock.Instant?
    private var finishDeadline: ContinuousClock.Instant?
    private var readyDeadline: ContinuousClock.Instant?
    private var timeoutTask: Task<Void, Never>?
    private var finishWaiters: [UUID: CheckedContinuation<ASRResult, Error>] = [:]
    private var terminalResult: Result<ASRResult, Error>?

    public init(
        config: ASRConfig,
        corpusText: String,
        onUpdate: (@Sendable (String) -> Void)? = nil,
        onLog: (@Sendable (String) -> Void)? = nil
    ) {
        self.init(
            config: config, corpusText: corpusText, onUpdate: onUpdate, onLog: onLog,
            webSocketFactory: nil
        )
    }

    package init(
        config: ASRConfig,
        corpusText: String,
        onUpdate: (@Sendable (String) -> Void)? = nil,
        onLog: (@Sendable (String) -> Void)? = nil,
        webSocketFactory: (@Sendable (URLRequest) -> any RealtimeWebSocketTask)?,
        handshakeFallbackDelayMs: UInt64 = 250,
        updateConfirmTimeoutMs: UInt64 = 500,
        reconnectBaseDelayMs: UInt64 = 200,
        connectTimeoutMs: UInt64 = 2500,
        sendStallTimeoutMs: UInt64 = 3000,
        readyTimeoutSeconds: Double = 4.0,
        onDiagnostics: (@Sendable (ASRDiagnostics) -> Void)? = nil
    ) {
        self.config = config
        self.corpusText = corpusText
        self.webSocketFactory = webSocketFactory ?? {
            URLSessionRealtimeWebSocketTask(Self.sharedSession.webSocketTask(with: $0))
        }
        self.connectTimeoutMs = connectTimeoutMs
        self.sendStallTimeoutMs = sendStallTimeoutMs
        self.readyTimeoutSeconds = readyTimeoutSeconds.isFinite ? max(0, readyTimeoutSeconds) : 0
        self.onDiagnostics = onDiagnostics
        self.handshakeFallbackDelayMs = handshakeFallbackDelayMs
        self.updateConfirmTimeoutMs = updateConfirmTimeoutMs
        self.reconnectBaseDelayMs = min(3000, reconnectBaseDelayMs)
        self.onUpdate = onUpdate
        self.onLog = onLog
    }

    public func start() async throws {
        try Task.checkCancellation()
        guard phase == .idle || phase == .cancelled || phase == .finished else { return }
        let key = config.resolvedAPIKey()
        guard !key.isEmpty else { throw ASRError.missingAPIKey(config.apiKeyEnv) }
        guard let url = URL(string: config.endpoint, encodingInvalidCharacters: false),
              ["ws", "wss"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else {
            throw ASRError.invalidEndpoint(ErrorSanitizer.endpointSummary(config.endpoint, apiKey: key))
        }

        accumulator = TranscriptAccumulator()
        outboundQueue.removeAll()
        diagnostics = ASRDiagnostics()
        startedAt = .now
        finishSentAt = nil
        lastServerError = nil
        encounteredTransportError = false
        finishStart = nil
        finishDeadline = nil
        readyDeadline = nil
        terminalResult = nil
        var request = URLRequest(url: url)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("realtime=v1", forHTTPHeaderField: "OpenAI-Beta")
        openSocket(request)
    }

    public var currentLiveCharCount: Int { accumulator.liveText.count }

    package var currentDiagnostics: ASRDiagnostics {
        observeTransport()
        return diagnostics
    }

    public func sendAudioChunk(_ pcmChunk: Data) async {
        guard !pcmChunk.isEmpty, finishStart == nil else { return }
        // An early terminal event stops the socket, not local capture.
        guard phase.waitingForReady || phase == .ready else {
            if phase == .finished { diagnostics.pendingAudioBytes += pcmChunk.count }
            return
        }
        outboundQueue.append(pcmChunk)
        diagnostics.pendingAudioBytes += pcmChunk.count
        while diagnostics.pendingAudioBytes > maxOutboundBytes {
            let dropped = removeHead()
            diagnostics.droppedQueueBytes += dropped
        }
        startDrainIfNeeded()
    }

    @discardableResult
    private func removeHead() -> Int {
        let count = outboundQueue.removeFirst().count
        diagnostics.pendingAudioBytes -= count
        queueHead += 1
        return count
    }

    private func milliseconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant = .now) -> Int {
        let parts = start.duration(to: end).components
        return max(0, Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000))
    }

    @discardableResult
    private func observeTransport() -> WebSocketTransportSnapshot? {
        guard let snapshot = socketTask?.transportSnapshot else { return nil }
        if let opened = snapshot.openedAt { diagnostics.openMs = milliseconds(from: resumedAt, to: opened) }
        if let close = snapshot.peerCloseCode { diagnostics.peerCloseCode = close }
        if let status = snapshot.httpStatus {
            diagnostics.httpStatus = status
            diagnostics.netError = "http_\(status)"
        } else if let code = snapshot.networkErrorCode {
            diagnostics.netError = code
        }
        return snapshot
    }

    private func openSocket(_ request: URLRequest) {
        connectionGeneration += 1
        let gen = connectionGeneration
        self.request = request
        phase = .connecting
        updateAcknowledged = false
        // Publish attempts and reconnects together for synchronous App cancellation.
        var attempt = diagnostics
        attempt.attempts += 1
        attempt.reconnects = attempt.attempts - 1
        if attempt.sentAudioBytes > 0 { attempt.reconnectedAfterAudio = true }
        attempt.openMs = nil
        diagnostics = attempt
        let socket = webSocketFactory(request)
        socketTask = socket
        resumedAt = .now
        socket.resume()
        onLog?("ws connecting")
        connectWatchdogTask = watchdog(until: resumedAt + .milliseconds(connectTimeoutMs), generation: gen, audio: false)
        receiveLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let text = try await socket.receiveText()
                    guard let self, await self.handleMessage(text, generation: gen) else { return }
                } catch {
                    await self?.handleDisconnect(generation: gen, code: classifyNetworkError(error))
                    return
                }
            }
        }
        handshakeTask = Task { [weak self, handshakeFallbackDelayMs] in
            do { try await Task.sleep(for: .milliseconds(handshakeFallbackDelayMs)) } catch { return }
            await self?.sendSessionUpdate(generation: gen)
        }
        armDeadline()
    }

    private func watchdog(until deadline: ContinuousClock.Instant, generation gen: Int, audio: Bool) -> Task<Void, Never> {
        Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            await self?.watchdogExpired(generation: gen, audio: audio)
        }
    }

    private func watchdogExpired(generation gen: Int, audio: Bool) {
        // Cancellation is checked on the actor: the previous frame's timer may already have woken.
        guard !Task.isCancelled, isActive(gen) else { return }
        guard audio ? phase == .ready : (phase == .connecting || phase == .updateSend) else { return }
        handleDisconnect(generation: gen, code: audio ? "send_timeout" : "connect_timeout")
    }

    private func sendSessionUpdate(generation gen: Int) {
        guard isActive(gen), phase == .connecting, let socket = socketTask else { return }
        phase = .updateSend
        observeTransport()
        handshakeTask?.cancel()
        updateTask = Task { [weak self, config, corpusText] in
            do {
                try Task.checkCancellation()
                let payload = try RealtimeEventParser.buildSessionUpdatePayload(config: config, corpusText: corpusText)
                try await socket.sendText(payload)
                await self?.updateSent(generation: gen)
            } catch {
                await self?.handleDisconnect(generation: gen, code: classifyNetworkError(error))
            }
        }
    }

    private func updateSent(generation gen: Int) {
        guard isActive(gen), phase == .updateSend else { return }
        updateTask = nil
        connectWatchdogTask?.cancel()
        connectWatchdogTask = nil
        phase = .awaitUpdated
        observeTransport()
        onLog?("-> session.update")
        // A very fast server can acknowledge before sendText resumes.
        if updateAcknowledged {
            becomeReady(generation: gen)
        } else {
            handshakeTask = Task { [weak self, updateConfirmTimeoutMs] in
                do { try await Task.sleep(for: .milliseconds(updateConfirmTimeoutMs)) } catch { return }
                await self?.becomeReady(generation: gen)
            }
        }
    }

    private func becomeReady(generation gen: Int) {
        guard isActive(gen), phase == .awaitUpdated else { return }
        handshakeTask?.cancel()
        handshakeTask = nil
        phase = .ready
        observeTransport()
        if diagnostics.readyMs == nil {
            diagnostics.readyMs = milliseconds(from: startedAt)
            diagnostics.readyVia = updateAcknowledged ? .ack : .fallback
        }
        onLog?("ws ready")
        armDeadline()
        startDrainIfNeeded()
    }

    private func startDrainIfNeeded() {
        guard phase == .ready, drainTask == nil, let socket = socketTask,
              !outboundQueue.isEmpty || finishStart != nil else { return }
        let gen = connectionGeneration
        drainTask = Task { [weak self] in
            await self?.drainOutbound(on: socket, generation: gen)
        }
    }

    private func drainOutbound(on socket: any RealtimeWebSocketTask, generation gen: Int) async {
        guard isActive(gen), phase == .ready else { return }
        do {
            while let chunk = outboundQueue.first {
                let head = queueHead
                sendWatchdogTask = watchdog(until: .now + .milliseconds(sendStallTimeoutMs), generation: gen, audio: true)
                try await socket.sendText(RealtimeEventParser.buildAudioAppendPayload(pcmChunk: chunk))
                guard isActive(gen), phase == .ready else { return }
                sendWatchdogTask?.cancel()
                sendWatchdogTask = nil
                diagnostics.sentAudioBytes += chunk.count
                if head == queueHead {
                    removeHead()
                } else {
                    // Overflow evicted this in-flight head, but the send did succeed.
                    diagnostics.droppedQueueBytes -= chunk.count
                }
            }
            guard finishStart != nil else {
                drainTask = nil
                return
            }

            phase = .paddingSend
            diagnostics.finishTx = .padding
            let silence = Data(repeating: 0, count: AudioFormat.bytesPerSecond * 320 / 1000)
            try await socket.sendText(RealtimeEventParser.buildAudioAppendPayload(pcmChunk: silence))
            guard isActive(gen), phase == .paddingSend else { return }
            phase = .finishSend
            diagnostics.finishTx = .sending
            try await socket.sendText(RealtimeEventParser.buildSessionFinishPayload())
            guard isActive(gen), phase == .finishSend else { return }
            finishSentAt = .now
            diagnostics.finishTx = .sent
            phase = .awaitFinished
            drainTask = nil
            onLog?("-> session.finish")
        } catch {
            handleDisconnect(generation: gen, code: classifyNetworkError(error))
        }
    }

    private func handleMessage(_ text: String, generation gen: Int) -> Bool {
        guard isActive(gen) else { return false }
        let event = RealtimeEventParser.parse(jsonString: text)
        switch event {
        case .sessionCreated:
            diagnostics.receivedCreated = true
            onLog?("<- session.created")
            sendSessionUpdate(generation: gen)
        case .sessionUpdated:
            diagnostics.receivedUpdated = true
            if phase == .updateSend || phase == .awaitUpdated {
                updateAcknowledged = true
                becomeReady(generation: gen)
            }
            onLog?("<- session.updated")
        case .speechStarted:
            diagnostics.speechStartedCount += 1
        case .partialText, .deltaText, .completed:
            if case .completed = event { diagnostics.completedCount += 1 }
            accumulator.apply(event)
            onUpdate?(accumulator.liveText)
        case .sessionFinished:
            diagnostics.receivedFinished = true
            onLog?("<- session.finished")
            guard diagnostics.finishTx == .sending || diagnostics.finishTx == .sent else {
                diagnostics.unexpectedEarlyFinish = true
                encounteredTransportError = true
                terminate(.unexpectedFinish)
                return false
            }
            if let finishSentAt { diagnostics.finishAckMs = milliseconds(from: finishSentAt) }
            // A retry before the first successful PCM send can fully recover the stream.
            encounteredTransportError = diagnostics.protocolError || diagnostics.reconnectedAfterAudio
            terminate(diagnostics.protocolError ? .protocolError : .confirmed)
        case .serverError(let code, let message):
            encounteredTransportError = true
            let key = config.resolvedAPIKey()
            lastServerError = .serverError(
                code: code.map { ErrorSanitizer.redact($0, apiKey: key) },
                message: ErrorSanitizer.redact(message, apiKey: key)
            )
            onLog?("<- ASR server error")
            terminate(.serverError)
        case .protocolError:
            // Keep listening for valid text. A later session.finished cannot certify silence.
            diagnostics.protocolError = true
            encounteredTransportError = true
            onLog?("<- ASR protocol error")
        case .ignored:
            break
        }
        return gen == connectionGeneration
    }

    private func handleDisconnect(generation gen: Int, code: String) {
        guard isActive(gen) else { return }
        encounteredTransportError = true
        diagnostics.netError = code
        let status = observeTransport()?.httpStatus
        guard diagnostics.finishTx == .none, let request,
              ![400, 401, 403, 404].contains(status) else {
            if phase == .paddingSend || phase == .finishSend { diagnostics.finishTx = .failed }
            terminate(.transportError)
            return
        }
        accumulator.flushPartialAsSegment()
        let next = diagnostics.reconnects + 1
        let delayMs = min(3000, reconnectBaseDelayMs * UInt64(next))
        let retry = ContinuousClock.now + .milliseconds(delayMs)
        if let deadline = readyLimit(), retry >= deadline {
            terminate(.readyTimeout)
            return
        }
        teardownSocket()
        phase = .connecting
        reconnectAt = retry
        onLog?("ws dropped, reconnecting #\(next) in \(delayMs)ms")
        let token = connectionGeneration
        reconnectTask = Task { [weak self] in
            do { try await Task.sleep(until: retry, clock: .continuous) } catch { return }
            await self?.reconnect(request, generation: token)
        }
        armDeadline()
    }

    private func reconnect(_ request: URLRequest, generation gen: Int) {
        guard isActive(gen), phase == .connecting else { return }
        reconnectTask = nil
        reconnectAt = nil
        openSocket(request)
    }

    // Install the terminal waiter before scheduling any work. No socket send is awaited by
    // this caller, so even a blocked send cannot extend the absolute finish deadline.
    public func finish(waitTimeoutSeconds: Double = 8.0) async throws -> ASRResult {
        if let terminalResult {
            try Task.checkCancellation()
            return try terminalResult.get()
        }
        if phase == .cancelled { throw CancellationError() }
        let id = UUID()
        let result: ASRResult = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                finishWaiters[id] = waiter
                onLog?("ASR finish requested")
                if Task.isCancelled {
                    cancelWaiter(id)
                    return
                }
                guard finishStart == nil else { return }
                let now = ContinuousClock.now
                finishStart = now
                finishDeadline = now.advanced(by: .seconds(waitTimeoutSeconds.isFinite ? max(0, waitTimeoutSeconds) : 0))
                if phase == .finished {
                    resolveFinish()
                } else if phase == .idle {
                    terminate(.readyTimeout)
                } else {
                    armDeadline()
                    startDrainIfNeeded()
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
        try Task.checkCancellation()
        return result
    }

    private func cancelWaiter(_ id: UUID) {
        guard let waiter = finishWaiters.removeValue(forKey: id) else { return }
        waiter.resume(throwing: CancellationError())
        if finishWaiters.isEmpty { cancel() }
    }

    // Lazily allocate one ready budget for the entire stop, including any later retries.
    private func readyLimit() -> ContinuousClock.Instant? {
        guard let finishDeadline else { return nil }
        if readyDeadline == nil {
            readyDeadline = min(finishDeadline, .now + .seconds(readyTimeoutSeconds))
        }
        return readyDeadline
    }

    private var activeDeadline: ContinuousClock.Instant? {
        phase.waitingForReady ? readyDeadline ?? finishDeadline : finishDeadline
    }

    private func armDeadline() {
        timeoutTask?.cancel()
        guard finishDeadline != nil else { return }
        if phase.waitingForReady, let limit = readyLimit(), let reconnectAt, reconnectAt >= limit {
            terminate(.readyTimeout)
            return
        }
        guard !expireIfNeeded(), let deadline = activeDeadline else { return }
        let gen = connectionGeneration
        timeoutTask = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            await self?.deadlineReached(generation: gen)
        }
    }

    private func deadlineReached(generation gen: Int) {
        guard !Task.isCancelled else { return }
        _ = isActive(gen)
    }

    // A queued timer may lose the actor to a late socket callback. Never expire a newer generation.
    private func isActive(_ gen: Int) -> Bool {
        gen == connectionGeneration && phase != .finished && phase != .cancelled && !expireIfNeeded()
    }

    private func expireIfNeeded() -> Bool {
        guard let deadline = activeDeadline, ContinuousClock.now >= deadline else { return false }
        switch phase {
        case .ready: terminate(.drainTimeout)
        case .paddingSend: terminate(.paddingSendTimeout)
        case .finishSend: terminate(.finishSendTimeout)
        case .awaitFinished: terminate(.finishAckTimeout)
        default: terminate(.readyTimeout)
        }
        return true
    }

    private func terminate(_ reason: ASRTerminationReason) {
        observeTransport()
        diagnostics.endReason = reason
        phase = .finished
        teardownSocket()
        request = nil
        accumulator.flushPartialAsSegment()
        resolveFinish()
    }

    private func resolveFinish() {
        // A server terminal event may arrive before the caller asks for finish.
        guard let start = finishStart else { return }
        let result: Result<ASRResult, Error>
        if accumulator.liveText.isEmpty, let lastServerError {
            result = .failure(lastServerError)
        } else {
            result = .success(ASRResult(
                transcript: accumulator.liveText,
                segmentCount: accumulator.completedSegments.count,
                reconnectCount: diagnostics.reconnects,
                finishLatencyMs: milliseconds(from: start),
                serverConfirmedFinish: diagnostics.receivedFinished && !diagnostics.unexpectedEarlyFinish,
                droppedAudioBytes: diagnostics.droppedQueueBytes + diagnostics.pendingAudioBytes,
                encounteredTransportError: encounteredTransportError,
                diagnostics: diagnostics
            ))
        }
        terminalResult = result
        resolveWaiters(result)
    }

    public func cancel() {
        guard phase != .finished, phase != .cancelled else { return }
        observeTransport()
        diagnostics.endReason = .cancelled
        phase = .cancelled
        teardownSocket()
        request = nil
        resolveWaiters(.failure(CancellationError()))
    }

    private func resolveWaiters(_ result: Result<ASRResult, Error>) {
        outboundQueue.removeAll()
        let waiters = finishWaiters
        finishWaiters.removeAll()
        for waiter in waiters.values { waiter.resume(with: result) }
    }

    private func teardownSocket() {
        connectionGeneration += 1
        for task in [handshakeTask, updateTask, receiveLoopTask, reconnectTask, drainTask, timeoutTask,
                     connectWatchdogTask, sendWatchdogTask] {
            task?.cancel()
        }
        handshakeTask = nil
        updateTask = nil
        receiveLoopTask = nil
        reconnectTask = nil
        reconnectAt = nil
        connectWatchdogTask = nil
        sendWatchdogTask = nil
        drainTask = nil
        timeoutTask = nil
        socketTask?.cancel(closeCode: phase == .finished ? .normalClosure : .goingAway)
        socketTask = nil
    }
}
