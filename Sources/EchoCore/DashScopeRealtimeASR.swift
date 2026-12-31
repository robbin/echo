import Foundation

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

    func sendData(_ data: Data) async throws {
        try await task.send(.data(data))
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

/// DashScope realtime and inference share one ordered queue and one stop budget across reconnects.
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
    private let usesInference: Bool
    private let corpusText: String
    private let hotwords: [String: Int]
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
    private var activeTaskID: String?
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
    private var lastASRError: ASRError?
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
        hotwords: [String: Int] = [:],
        onUpdate: (@Sendable (String) -> Void)? = nil,
        onLog: (@Sendable (String) -> Void)? = nil
    ) {
        self.init(
            config: config, corpusText: corpusText, hotwords: hotwords, onUpdate: onUpdate, onLog: onLog,
            webSocketFactory: nil
        )
    }

    package init(
        config: ASRConfig,
        corpusText: String,
        hotwords: [String: Int] = [:],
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
        self.usesInference = config.resolvedProvider == .dashscopeInference
        self.corpusText = corpusText
        self.hotwords = hotwords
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
        guard let provider = config.resolvedProvider else { throw ASRError.unsupportedProvider }
        if usesInference && config.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ASRError.missingModel
        }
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
        lastASRError = nil
        encounteredTransportError = false
        finishStart = nil
        finishDeadline = nil
        readyDeadline = nil
        terminalResult = nil
        var request = URLRequest(url: url)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if provider == .dashscopeRealtime {
            request.setValue("realtime=v1", forHTTPHeaderField: "OpenAI-Beta")
        }
        try openSocket(request)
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

    private func openSocket(_ request: URLRequest) throws(ASRError) {
        let taskID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        // Preflight the actual frame before starting any network work, including on retries.
        let runTask: String?
        do {
            runTask = usesInference
                ? try InferenceEventParser.buildRunTaskPayload(config: config, hotwords: hotwords, taskID: taskID)
                : nil
        } catch {
            throw .invalidRequestPayload
        }
        activeTaskID = taskID
        connectionGeneration += 1
        let gen = connectionGeneration
        self.request = request
        phase = .connecting
        updateAcknowledged = false
        // Publish attempts and reconnects together for synchronous App cancellation.
        var attempt = diagnostics
        attempt.attempts += 1
        attempt.reconnects = attempt.attempts - 1
        if attempt.sentAudioBytes > 0 || !accumulator.liveText.isEmpty { attempt.reconnectedAfterAudio = true }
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
                    guard let self, await self.handleMessage(text, generation: gen, taskID: taskID) else { return }
                } catch {
                    await self?.handleDisconnect(generation: gen, code: classifyNetworkError(error))
                    return
                }
            }
        }
        if let runTask {
            sendSessionUpdate(generation: gen, runTask: runTask)
        } else {
            handshakeTask = Task { [weak self, handshakeFallbackDelayMs] in
                do { try await Task.sleep(for: .milliseconds(handshakeFallbackDelayMs)) } catch { return }
                await self?.sendSessionUpdate(generation: gen)
            }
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
        let connecting = phase == .connecting || phase == .updateSend || (usesInference && phase == .awaitUpdated)
        guard audio ? phase == .ready : connecting else { return }
        handleDisconnect(generation: gen, code: audio ? "send_timeout" : "connect_timeout")
    }

    private func sendSessionUpdate(generation gen: Int, runTask: String? = nil) {
        guard isActive(gen), phase == .connecting, let socket = socketTask else { return }
        phase = .updateSend
        observeTransport()
        handshakeTask?.cancel()
        updateTask = Task { [weak self, config, corpusText] in
            do {
                try Task.checkCancellation()
                let payload = try runTask ?? RealtimeEventParser.buildSessionUpdatePayload(config: config, corpusText: corpusText)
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
        if !usesInference {
            connectWatchdogTask?.cancel()
            connectWatchdogTask = nil
        }
        phase = .awaitUpdated
        observeTransport()
        onLog?(usesInference ? "-> run-task" : "-> session.update")
        // A very fast server can acknowledge before sendText resumes.
        if updateAcknowledged {
            becomeReady(generation: gen)
        } else if !usesInference {
            handshakeTask = Task { [weak self, updateConfirmTimeoutMs] in
                do { try await Task.sleep(for: .milliseconds(updateConfirmTimeoutMs)) } catch { return }
                await self?.becomeReady(generation: gen)
            }
        }
    }

    private func becomeReady(generation gen: Int) {
        guard isActive(gen), phase == .awaitUpdated, !usesInference || updateAcknowledged else { return }
        connectWatchdogTask?.cancel()
        connectWatchdogTask = nil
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
        guard phase == .ready, drainTask == nil, let socket = socketTask, let taskID = activeTaskID,
              !outboundQueue.isEmpty || finishStart != nil else { return }
        let gen = connectionGeneration
        drainTask = Task { [weak self] in
            await self?.drainOutbound(on: socket, generation: gen, taskID: taskID)
        }
    }

    private func sendPCM(_ pcm: Data, on socket: any RealtimeWebSocketTask) async throws {
        if usesInference {
            try await socket.sendData(pcm)
        } else {
            try await socket.sendText(RealtimeEventParser.buildAudioAppendPayload(pcmChunk: pcm))
        }
    }

    private func drainOutbound(on socket: any RealtimeWebSocketTask, generation gen: Int, taskID: String) async {
        guard isActive(gen), phase == .ready else { return }
        do {
            while let chunk = outboundQueue.first {
                let head = queueHead
                sendWatchdogTask = watchdog(until: .now + .milliseconds(sendStallTimeoutMs), generation: gen, audio: true)
                try await sendPCM(chunk, on: socket)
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
            try await sendPCM(silence, on: socket)
            guard isActive(gen), phase == .paddingSend else { return }
            phase = .finishSend
            diagnostics.finishTx = .sending
            if usesInference {
                onLog?("-> finish-task")
                try await socket.sendText(InferenceEventParser.buildFinishTaskPayload(taskID: taskID))
            } else {
                try await socket.sendText(RealtimeEventParser.buildSessionFinishPayload())
            }
            guard isActive(gen), phase == .finishSend else { return }
            finishSentAt = .now
            diagnostics.finishTx = .sent
            phase = .awaitFinished
            drainTask = nil
            if !usesInference { onLog?("-> session.finish") }
        } catch {
            handleDisconnect(generation: gen, code: classifyNetworkError(error))
        }
    }

    private func handleMessage(_ text: String, generation gen: Int, taskID: String) -> Bool {
        guard isActive(gen) else { return false }
        let event = usesInference
            ? InferenceEventParser.parse(jsonString: text, expectedTaskID: taskID)
            : RealtimeEventParser.parse(jsonString: text)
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
            onLog?(usesInference ? "<- task-started" : "<- session.updated")
        case .speechStarted:
            diagnostics.speechStartedCount += 1
        case .completed, .completedWithNext:
            diagnostics.completedCount += 1
            fallthrough
        case .partialText, .deltaText:
            accumulator.apply(event)
            onUpdate?(accumulator.liveText)
        case .sessionFinished:
            diagnostics.receivedFinished = true
            onLog?(usesInference ? "<- task-finished" : "<- session.finished")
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
            lastASRError = .serverError(
                code: code.map { ErrorSanitizer.redact($0, apiKey: key) },
                message: ErrorSanitizer.redact(message, apiKey: key)
            )
            onLog?("<- ASR server error")
            terminate(.serverError)
        case .protocolError:
            // Keep listening for valid text. A later finish cannot certify silence.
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
        do {
            try openSocket(request)
        } catch {
            lastASRError = error
            diagnostics.protocolError = true
            terminate(.protocolError)
        }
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
        if accumulator.liveText.isEmpty, let lastASRError {
            result = .failure(lastASRError)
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
        activeTaskID = nil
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
