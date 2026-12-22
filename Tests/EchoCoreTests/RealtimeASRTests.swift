import EchoCore
import Foundation

private enum SentFrame: Equatable, Sendable {
    case update, audio(Data), finish

    static let padding = SentFrame.audio(Data(repeating: 0, count: AudioFormat.bytesPerSecond * 320 / 1000))

    init(_ text: String) throws {
        let json = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        switch json?["type"] as? String {
        case "session.update": self = .update
        case "session.finish": self = .finish
        case "input_audio_buffer.append":
            guard let encoded = json?["audio"] as? String, let data = Data(base64Encoded: encoded) else {
                throw TestFailure(description: "invalid audio payload")
            }
            self = .audio(data)
        default: throw TestFailure(description: "unexpected frame")
        }
    }
}

private final class TestSocket: RealtimeWebSocketTask, @unchecked Sendable {
    typealias SendHook = @Sendable (TestSocket, SentFrame) async throws -> Void
    private let messages = AsyncThrowingStream<String, Error>.makeStream()
    private let lock = NSLock()
    private var sent: [SentFrame] = []
    private var didResume = false
    private var didCancel = false
    private let receiveGate: TestGate?
    private let onSend: SendHook
    let transportSnapshot: WebSocketTransportSnapshot
    var frames: [SentFrame] { lock.withLock { sent } }
    var resumed: Bool { lock.withLock { didResume } }
    var cancelled: Bool { lock.withLock { didCancel } }

    init(receiveGate: TestGate? = nil, snapshot: WebSocketTransportSnapshot = WebSocketTransportSnapshot(),
         onSend: @escaping SendHook = { socket, frame in
        if frame == .update { socket.emit("session.updated") }
        if frame == .finish { socket.emit("session.finished") }
    }) {
        transportSnapshot = snapshot
        self.receiveGate = receiveGate
        self.onSend = onSend
    }

    func resume() { lock.withLock { didResume = true } }

    func sendText(_ text: String) async throws {
        let frame = try SentFrame(text)
        lock.withLock { sent.append(frame) }
        try await onSend(self, frame)
    }

    func receiveText() async throws -> String {
        var iterator = messages.stream.makeAsyncIterator()
        guard let text = try await iterator.next() else { throw CancellationError() }
        if let receiveGate { await receiveGate.wait() }
        return text
    }

    func emit(_ type: String) { inject(#"{"type":"\#(type)"}"#) }
    func inject(_ text: String) { messages.continuation.yield(text) }
    func disconnect() { messages.continuation.finish(throwing: URLError(.networkConnectionLost)) }

    func cancel(closeCode: URLSessionWebSocketTask.CloseCode) {
        lock.withLock { didCancel = true }
        messages.continuation.finish()
    }
}

private final class SocketPlan: @unchecked Sendable {
    private let lock = NSLock()
    private var sockets: [TestSocket]
    private var logs: [String] = []
    private var count = 0

    init(_ sockets: TestSocket...) { self.sockets = sockets }
    var opened: Int { lock.withLock { count } }
    func events(_ prefix: String) -> Int { lock.withLock { logs.filter { $0.hasPrefix(prefix) }.count } }

    private func next() -> TestSocket {
        lock.withLock {
            count += 1
            return sockets.isEmpty ? TestSocket() : sockets.removeFirst()
        }
    }

    func client(
        config: ASRConfig = ASRConfig(apiKey: "fixture"),
        handshake: UInt64 = 0, confirm: UInt64 = 10_000, reconnect: UInt64 = 0,
        connect: UInt64 = 2500, stall: UInt64 = 3000, ready: Double = 4, latency: RecordingLatency? = nil
    ) -> DashScopeRealtimeASR {
        DashScopeRealtimeASR(
            config: config, corpusText: "",
            onLog: { [self] message in lock.withLock { logs.append(message) } },
            webSocketFactory: { [self] _ in next() },
            handshakeFallbackDelayMs: handshake, updateConfirmTimeoutMs: confirm, reconnectBaseDelayMs: reconnect,
            connectTimeoutMs: connect, sendStallTimeoutMs: stall, readyTimeoutSeconds: ready,
            onDiagnostics: { latency?.observeASR($0) }
        )
    }
}

extension TestRunner {
    func realtimeASRTests() async {
        await runTest("realtimeEventParsingAndAccumulator") {
            let cfg = ASRConfig()
            let updateJSON = try RealtimeEventParser.buildSessionUpdatePayload(config: cfg, corpusText: "Echo, Swift CLI")
            try expect(updateJSON.contains("\"server_vad\""), "missing server_vad")
            try expect(updateJSON.contains("\"corpus\""), "missing corpus")
            try expect(!updateJSON.contains("\"language\""), "language should be omitted for mixed zh/en")

            let errEvent = RealtimeEventParser.parse(jsonString: """
            {"type":"error","error":{"code":"InvalidApiKey","message":"bad key"}}
            """)
            try expect(errEvent == .serverError(code: "InvalidApiKey", message: "bad key"), "error event parse mismatch")

            var acc = TranscriptAccumulator()
            acc.apply(RealtimeEventParser.parse(jsonString: """
            {"type":"conversation.item.input_audio_transcription.text","text":"今天测试一下","stash":"Echo"}
            """))
            try expect(acc.liveText == "今天测试一下Echo", "unexpected liveText: \(acc.liveText)")

            acc.apply(RealtimeEventParser.parse(jsonString: """
            {"type":"conversation.item.input_audio_transcription.completed","transcript":"今天测试一下 Echo。"}
            """))
            acc.apply(RealtimeEventParser.parse(jsonString: """
            {"type":"conversation.item.input_audio_transcription.text","text":"效果很不错","stash":""}
            """))
            try expect(acc.liveText == "今天测试一下 Echo。效果很不错", "unexpected joined liveText")

            acc.flushPartialAsSegment()
            try expect(acc.completedSegments == ["今天测试一下 Echo。", "效果很不错"], "unexpected segments")

            try expect(TranscriptAccumulator.joinSegments(["hello", "world"]) == "hello world", "ASCII segments should join with space")
            try expect(TranscriptAccumulator.joinSegments(["你好", "世界"]) == "你好世界", "CJK segments should join without space")
        }

        await runTest("realtimeSparseAndUnknownEvents") {
            let cases: [(String, RealtimeServerEvent)] = [
                ("{", .protocolError("无效的 JSON 或缺少事件类型")),
                ("{}", .protocolError("无效的 JSON 或缺少事件类型")),
                (#"{"type":" "}"#, .protocolError("无效的 JSON 或缺少事件类型")),
                (#"{"type":"new.event"}"#, .ignored(type: "new.event")),
                (#"{"type":"conversation.item.input_audio_transcription.text"}"#, .protocolError("无效的实时文本")),
                (#"{"type":"conversation.item.input_audio_transcription.delta","delta":null}"#, .protocolError("缺少增量文本")),
                (#"{"type":"conversation.item.input_audio_transcription.completed"}"#, .protocolError("缺少最终文本")),
                (#"{"type":"conversation.item.input_audio_transcription.completed","transcript":23}"#, .protocolError("缺少最终文本")),
                (#"{"type":"conversation.item.input_audio_transcription.failed"}"#,
                 .serverError(code: nil, message: "转写失败")),
                (#"{"type":"conversation.item.input_audio_transcription.failed","error":{"code":"bad","message":"audio"}}"#,
                 .serverError(code: "bad", message: "audio")),
                (#"{"type":"error","message":"busy"}"#, .serverError(code: nil, message: "busy")),
                (#"{"type":"error"}"#, .serverError(code: nil, message: "未知服务端错误"))
            ]
            for (json, expected) in cases {
                let event = RealtimeEventParser.parse(jsonString: json)
                try expect(event == expected, "wrong sparse event: \(json)")
                var acc = TranscriptAccumulator()
                acc.apply(.completed(transcript: "已确认"))
                acc.apply(event)
                try expect(acc.completedSegments == ["已确认"] && acc.liveText == "已确认",
                           "sparse event changed the confirmed transcript")
            }
        }

        await runTest("emptyCompletionPreservesPartialAndStashExactlyOnce") {
            var acc = TranscriptAccumulator()
            acc.apply(.partialText(text: "前半", stash: "后半"))
            acc.apply(.completed(transcript: " \n "))
            acc.flushPartialAsSegment()
            try expect(acc.completedSegments == ["前半后半"] && acc.liveText == "前半后半",
                       "blank completion lost or duplicated provisional text")
            try expect(acc.currentText.isEmpty && acc.currentStash.isEmpty, "stale partial left behind")
        }

        await runTest("malformedASRBeforeFinishedCannotCertifySilence") {
            for (malformed, hasPartial) in [
                (#"{"type":"conversation.item.input_audio_transcription.completed"}"#, true),
                ("{broken", true), ("{}", false)
            ] {
                let dir = root.appendingPathComponent(UUID().uuidString)
                let store = HistoryStore(fileURL: dir.appendingPathComponent("entries.jsonl"),
                                         recordingsDir: dir.appendingPathComponent("recordings"), keepRecordings: 0)
                let socket = TestSocket { socket, frame in
                    if frame == .update { socket.emit("session.updated") }
                    if frame == .finish {
                        if hasPartial {
                            socket.inject(#"{"type":"conversation.item.input_audio_transcription.text","text":"已有","stash":"内容"}"#)
                        }
                        socket.inject(malformed)
                        socket.emit("session.finished")
                    }
                }
                let client = SocketPlan(socket).client()
                let pipe = RecordingPipeline(config: EchoConfig(), historyStore: store,
                    asrFactory: { _, _, _, _ in client },
                    polisherFactory: { _, _ in { _, _, _, _, _ in throw TestFailure(description: "unexpected polish") } })
                try await pipe.start(activeApp: nil)
                let pcm = Data([4, 0])
                await pipe.appendAudio(pcm)
                do {
                    let result = try await pipe.finishAndPolish(skipPolish: true)
                    try expect(hasPartial && result?.entry.asrWarning != nil, "malformed ASR accepted as normal")
                } catch {
                    try expect(!hasPartial && error.localizedDescription == "识别服务返回异常数据", "wrong protocol failure")
                }
                let asr = try await client.finish(waitTimeoutSeconds: 1)
                try expect(asr.encounteredTransportError && asr.serverConfirmedFinish, "protocol fault erased by finish")
                try expect(asr.transcript == (hasPartial ? "已有内容" : ""), "provisional transcript lost")
                guard let entry = store.recent().first, let path = entry.audioPath else {
                    throw TestFailure(description: "protocol error misclassified as silence")
                }
                try expect(entry.rawText == asr.transcript && entry.status == (hasPartial ? .completed : .asrFailed),
                           "wrong persisted protocol outcome")
                try expect(path.contains("/recordings/pending/") && (try AudioFormat.readPCM16(from: URL(fileURLWithPath: path))) == pcm,
                           "malformed message discarded the only WAV")
            }
        }

        await runTest("asrTransportObserverOnlyReportsPeerAndAllowlistedCodes") {
            let error = NSError(domain: NSURLErrorDomain, code: -1001, userInfo: [
                NSLocalizedDescriptionKey: "private wss://invalid.example?token=hidden"
            ])
            try expect(classifyNetworkError(error) == "url_-1001", "unsafe URL error")
            try expect(classifyNetworkError(error, httpStatus: 403) == "http_403", "lost HTTP rejection")
            try expect(classifyNetworkError(NSError(domain: NSPOSIXErrorDomain, code: 61)) == "posix_61", "POSIX")
            try expect(classifyNetworkError(NSError(domain: "secret", code: 42)) == "other", "domain leaked")
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            // Never resume this task; drive delegate callbacks locally.
            let socket = session.webSocketTask(with: URL(string: "wss://example.invalid")!)
            let observer = WebSocketTaskObserver()
            observer.urlSession(session, webSocketTask: socket, didOpenWithProtocol: "private")
            observer.urlSession(session, webSocketTask: socket, didCloseWith: .policyViolation, reason: Data("hidden".utf8))
            observer.urlSession(session, task: socket, didCompleteWithError: error)
            let observed = observer.snapshot
            try expect(observed.openedAt != nil && observed.peerCloseCode == 1008 &&
                       observed.networkErrorCode == "url_-1001", "missing delegate observations")
            observer.markLocalCancel()
            observer.urlSession(session, task: socket, didCompleteWithError: URLError(.cancelled))
            observer.urlSession(session, webSocketTask: socket, didCloseWith: .normalClosure, reason: nil)
            try expect(observer.snapshot == observed, "local cancel overwrote peer failure")
            let local = WebSocketTaskObserver()
            local.markLocalCancel()
            local.urlSession(session, task: socket, didCompleteWithError: URLError(.cancelled))
            local.urlSession(session, webSocketTask: socket, didCloseWith: .goingAway, reason: nil)
            try expect(local.snapshot == WebSocketTransportSnapshot(), "local cancel reported as a peer event")
        }

        await runTest("asrRecordingWatchdogRecoversShortBacklogBeforeStop") {
            for stallUpdate in [true, false] {
                let gate = TestGate()
                defer { Task { await gate.open() } }
                let first = TestSocket { _, _ in await gate.wait() }
                let second = TestSocket(snapshot: WebSocketTransportSnapshot(openedAt: .now)) { socket, frame in
                    if frame == .update { socket.emit("session.updated") }
                    if frame == .finish {
                        socket.emit("input_audio_buffer.speech_started")
                        socket.inject(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":"恢复"}"#)
                        socket.emit("session.finished")
                    }
                }
                let plan = SocketPlan(first, second)
                let client = plan.client(handshake: stallUpdate ? 0 : 10_000, connect: 70)
                let pcm = (0..<(stallUpdate ? 30 : 29)).map { Data(repeating: UInt8($0), count: 3200) }
                try await client.start()
                second.emit("session.created")
                for chunk in pcm { await client.sendAudioChunk(chunk) }
                try await eventually("recording never reconnected") { second.frames.count == pcm.count + 1 }
                try expect(first.cancelled && first.frames == (stallUpdate ? [.update] : []), "wrong stalled stage")
                await gate.open()
                let result = try await client.finish()
                let d = result.diagnostics
                try expect(second.frames == [.update] + pcm.map(SentFrame.audio) + [.padding, .finish], "backlog reordered")
                try expect(d.sentAudioBytes == (stallUpdate ? 96_000 : 92_800) && d.pendingAudioBytes == 0 &&
                           result.droppedAudioBytes == 0 && !d.reconnectedAfterAudio, "wrong PCM accounting")
                try expect(d.reconnects == 1 && d.attempts == 2 && d.netError == "connect_timeout" &&
                           d.openMs != nil && d.readyMs != nil && d.readyVia == .ack && d.receivedCreated &&
                           d.receivedUpdated && d.completedCount == 1 && d.speechStartedCount == 1, "missing diagnostics")
                try expect(result.transcript == "恢复" && d.endReason == .confirmed && !result.encounteredTransportError,
                           "complete pre-audio recovery left a transport warning")
            }
        }

        await runTest("asrBacklogWithoutSpeechAndFinishDuringPaddingPreserveWAV") {
            for early in [false, true] {
                let gate = TestGate()
                defer { Task { await gate.open() } }
                let socket = TestSocket { socket, frame in
                    if frame == .update { socket.emit("session.updated") }
                    if early && frame == .padding {
                        socket.emit("session.finished")
                        await gate.wait()
                    }
                    if frame == .finish { socket.emit("session.finished") }
                }
                let first = TestSocket { _, _ in throw URLError(.cannotConnectToHost) }
                let client = SocketPlan(first, socket).client()
                let dir = root.appendingPathComponent(UUID().uuidString)
                let store = HistoryStore(fileURL: dir.appendingPathComponent("entries.jsonl"),
                                         recordingsDir: dir.appendingPathComponent("recordings"), keepRecordings: 0)
                let pipeline = RecordingPipeline(config: EchoConfig(), historyStore: store,
                    asrFactory: { _, _, _, _ in client },
                    polisherFactory: { _, _ in { _, _, _, _, _ in throw TestFailure(description: "unexpected polish") } })
                let pcm = Data(repeating: 8, count: 96_000)
                let timing = RecordingLatency()
                try await pipeline.start(activeApp: nil)
                await pipeline.appendAudio(pcm)
                do {
                    _ = try await pipeline.finishAndPolish(captureInterrupted: false, latency: timing)
                    throw TestFailure(description: "uncertain silence accepted")
                } catch PipelineFailure.asrFailed(let reason) {
                    try expect(reason == (early ? "识别服务提前结束会话" : "识别连接异常"), "wrong failure")
                }
                let d = await client.currentDiagnostics
                try expect(d.reconnects == 1 && d.sentAudioBytes == pcm.count && d.speechStartedCount == 0 &&
                           d.endReason == (early ? .unexpectedFinish : .confirmed) && !d.reconnectedAfterAudio,
                           "empty replay misclassified")
                if early {
                    try expect(d.phase == .paddingSend && d.finishTx == .padding && socket.frames.last == .padding,
                               "finish was sent after premature acknowledgement")
                }
                guard let entry = store.recent().first, let path = entry.audioPath else {
                    throw TestFailure(description: "missing draft")
                }
                try expect(entry.status == .asrFailed && path.contains("/pending/") &&
                           (try AudioFormat.readPCM16(from: URL(fileURLWithPath: path))) == pcm, "lost backlog WAV")
                try expect(timing.finish(.failed)?.line.contains("reconnect=1 | chunks=0 | asr_end=\(d.endReason.rawValue)") == true,
                           "terminal reason or reconnect count lost at pipeline boundary")
            }
        }

        await runTest("asrSpeechOnStalledFirstFrameCannotCertifySilenceAfterReconnect") {
            let gate = TestGate()
            defer { Task { await gate.open() } }
            let first = TestSocket { socket, frame in
                if frame == .update { socket.emit("session.updated") }
                if case .audio = frame { await gate.wait() }
            }
            let second = TestSocket()
            let client = SocketPlan(first, second).client()
            let dir = root.appendingPathComponent(UUID().uuidString)
            let file = dir.appendingPathComponent("entries.jsonl")
            let recordings = dir.appendingPathComponent("recordings")
            let store = HistoryStore(fileURL: file, recordingsDir: recordings, keepRecordings: 0)
            let pipeline = RecordingPipeline(config: EchoConfig(), historyStore: store,
                asrFactory: { _, _, _, _ in client },
                polisherFactory: { _, _ in { _, _, _, _, _ in throw TestFailure(description: "unexpected polish") } })
            let head = Data(repeating: 1, count: 3200)
            let tail = Data(repeating: 2, count: 3200)
            try await pipeline.start(activeApp: nil)
            await pipeline.appendAudio(head)
            try await eventually("first PCM send did not stall") { await gate.waiting }
            first.emit("input_audio_buffer.speech_started")
            await pipeline.appendAudio(tail)
            try await eventually("old connection did not observe speech with both frames pending") {
                let d = await client.currentDiagnostics
                return d.speechStartedCount == 1 && d.sentAudioBytes == 0 && d.pendingAudioBytes == head.count + tail.count
            }
            first.disconnect()
            try await eventually("pending PCM not replayed") { second.frames == [.update, .audio(head), .audio(tail)] }
            await gate.open()
            do {
                _ = try await pipeline.finishAndPolish()
                throw TestFailure(description: "speech on the old socket allowed silent WAV deletion")
            } catch PipelineFailure.asrFailed(let reason) {
                try expect(reason == "识别连接异常", "wrong empty replay failure")
            }

            let result = try await client.finish()
            let d = result.diagnostics
            try expect(result.transcript.isEmpty && result.serverConfirmedFinish && !result.encounteredTransportError &&
                       d.endReason == .confirmed && d.reconnects == 1 && !d.reconnectedAfterAudio &&
                       d.speechStartedCount == 1 && d.sentAudioBytes == head.count + tail.count &&
                       result.droppedAudioBytes == 0, "unexpected fault masked the empty replay")
            let reopened = HistoryStore(fileURL: file, recordingsDir: recordings, keepRecordings: 0)
            guard let entry = reopened.recent().first, let path = entry.audioPath else {
                throw TestFailure(description: "ASR failure missing from disk")
            }
            let wav = recordings.appendingPathComponent("pending").appendingPathComponent(entry.id + ".wav")
            try expect(entry.status == .asrFailed && entry.rawText.isEmpty && path == wav.path &&
                       (try AudioFormat.readPCM16(from: wav)) == head + tail, "pending WAV missing or corrupted")
        }

        await runTest("asrSendWatchdogRetainsHeadAndOnlyRunsDuringPCM") {
            let gate = TestGate()
            defer { Task { await gate.open() } }
            let first = TestSocket { socket, frame in
                if frame == .update { socket.emit("session.updated") }
                if frame == .audio(Data([2])) { await gate.wait() }
            }
            let second = TestSocket()
            let plan = SocketPlan(first, second)
            let client = plan.client(stall: 40)
            try await client.start()
            for byte: UInt8 in [1, 2, 3] { await client.sendAudioChunk(Data([byte])) }
            try await eventually("stall did not trigger reconnect") { second.frames.count == 3 }
            await gate.open()
            try await Task.sleep(for: .milliseconds(70))
            let result = try await client.finish()
            try expect(first.cancelled && second.frames == [.update, .audio(Data([2])), .audio(Data([3])), .padding, .finish],
                       "stalled head or suffix lost")
            let d = result.diagnostics
            try expect(plan.opened == 2 && d.netError == "send_timeout" && d.sentAudioBytes == 3 &&
                       d.reconnectedAfterAudio && result.encounteredTransportError && result.serverConfirmedFinish,
                       "idle timer fired, late send counted, or split-stream warning lost")
        }

        await runTest("asrReadyDeadlineSurvivesStopReconnects") {
            // Neither a handshake failure nor a brief ready interval can restart this clock.
            for budget in [2.0, 4.0] {
                let first = TestSocket { _, frame in
                    if case .audio = frame { throw URLError(.networkConnectionLost) }
                }
                let next = TestSocket { _, _ in }
                let plan = SocketPlan(first, next)
                let client = plan.client(reconnect: 20, ready: budget)
                try await client.start()
                await client.sendAudioChunk(Data([1, 2]))
                let pending = Task { try await client.finish(waitTimeoutSeconds: 8) }
                try await eventually("stop not active") { plan.events("ASR finish requested") == 1 }
                try await Task.sleep(for: .seconds(budget * 0.65))
                if budget == 4 { first.emit("session.updated") } else { first.disconnect() }
                let result = try await pending.value
                let d = result.diagnostics
                try expect(d.attempts == 2 && d.endReason == .readyTimeout && d.phase == .awaitUpdated &&
                           (d.readyVia == .ack) == (budget == 4),
                           "retry did not share the ready deadline")
                try expect(result.finishLatencyMs >= Int(budget * 950) && result.finishLatencyMs < Int(budget * 1500),
                           "ready budget reset or ignored")
            }
            for stopFirst in [true, false] {
                let first = TestSocket { _, _ in }
                let plan = SocketPlan(first)
                let client = plan.client(reconnect: 1000, ready: 0.3)
                try await client.start()
                if !stopFirst {
                    first.disconnect()
                    try await eventually("retry not scheduled") { plan.events("ws dropped") == 1 }
                }
                let pending = Task { try await client.finish(waitTimeoutSeconds: 2) }
                if stopFirst {
                    try await eventually("stop not active") { plan.events("ASR finish requested") == 1 }
                    first.disconnect()
                }
                let result = try await pending.value
                try expect(result.reconnectCount == 0 && result.diagnostics.endReason == .readyTimeout &&
                           result.finishLatencyMs < 200 && plan.opened == 1, "out-of-budget retry counted or awaited")
            }
        }

        await runTest("asrFatalHandshakeStatusDoesNotRetry") {
            for status in [400, 401, 403, 404] {
                let socket = TestSocket(snapshot: WebSocketTransportSnapshot(peerCloseCode: 1008, httpStatus: status))
                let plan = SocketPlan(socket)
                let client = plan.client(handshake: 10_000)
                try await client.start()
                socket.disconnect()
                try await eventually("fatal disconnect ignored") { socket.cancelled }
                await client.sendAudioChunk(Data([1, 2]))
                let result = try await client.finish()
                let d = result.diagnostics
                try expect(d.endReason == .transportError && d.httpStatus == status && d.peerCloseCode == 1008 &&
                           d.netError == "http_\(status)" &&
                           d.reconnects == 0 && plan.opened == 1 && result.encounteredTransportError &&
                           d.pendingAudioBytes == 2, "fatal handshake retried or diagnostics lost")
            }
        }

        await runTest("asrFailureAndCancellationKeepActualReconnects") {
            for cancel in [true, false] {
                let first = TestSocket()
                let second = TestSocket { _, _ in }
                let timing = RecordingLatency()
                let plan = SocketPlan(first, second)
                let client = plan.client(latency: timing)
                try await client.start()
                first.disconnect()
                try await eventually("retry never sent update") { second.frames == [.update] }
                let wait = Task { try await client.finish() }
                try await eventually("missing waiter") { plan.events("ASR finish requested") == 1 }
                if cancel {
                    let live = timing.finish(.cancelled)
                    try expect(live?.line.contains("reconnect=1 | chunks=0 | asr_end=cancelled") == true,
                               "synchronous App cancellation lost retry count")
                    wait.cancel()
                } else {
                    second.emit("conversation.item.input_audio_transcription.failed")
                }
                do {
                    _ = try await wait.value
                    throw TestFailure(description: "expected ASR failure")
                } catch is CancellationError {
                    try expect(cancel, "wrong cancellation")
                } catch ASRError.serverError {
                    try expect(!cancel, "wrong failure")
                }
                await client.cancel()
                let d = await client.currentDiagnostics
                try expect(d.reconnects == 1 && d.attempts == 2 && d.netError == "url_-1005" &&
                           d.endReason == (cancel ? .cancelled : .serverError), "cleanup erased terminal diagnostics")
            }
        }

        await runTest("injectedWebSocketLifecycle") {
            let socket = TestSocket()
            let client = DashScopeRealtimeASR(
                config: ASRConfig(apiKey: "test"), corpusText: "",
                webSocketFactory: { _ in socket },
                handshakeFallbackDelayMs: 250, updateConfirmTimeoutMs: 500, reconnectBaseDelayMs: 300
            )
            try await client.start()
            try expect(socket.resumed, "injected socket was not started")
            await client.cancel()
            try expect(socket.cancelled, "injected socket was not closed")
        }

        await runTest("asrCreatedAndFallbackShareOneUpdate") {
            let gate = TestGate()
            defer { Task { await gate.open() } }
            let socket = TestSocket { socket, frame in
                if frame == .update { await gate.wait() }
                if frame == .finish { socket.emit("session.finished") }
            }
            let plan = SocketPlan(socket)
            let client = plan.client()
            try await client.start()
            try await eventually("fallback did not send update") { await gate.waiting }
            try await client.start()
            try expect(plan.opened == 1, "duplicate start reopened a configuring connection")
            socket.emit("session.created")
            socket.emit("session.updated")
            try await eventually("early ack not processed") { plan.events("<- session.updated") == 1 }
            await client.sendAudioChunk(Data([1]))
            try expect(socket.frames == [.update], "duplicate update or audio overtook update")
            await gate.open()
            let result = try await client.finish(waitTimeoutSeconds: 1)
            try expect(result.serverConfirmedFinish, "lost early ack")
            try expect(socket.frames == [.update, .audio(Data([1])), .padding, .finish], "wrong handshake order")
        }

        await runTest("asrExplicitAndFallbackConfirmation") {
            for acknowledge in [true, false] {
                let socket = TestSocket { socket, frame in
                    if frame == .finish { socket.emit("session.finished") }
                }
                let plan = SocketPlan(socket)
                let client = plan.client(handshake: 10_000, confirm: acknowledge ? 10_000 : 0)
                try await client.start()
                await client.sendAudioChunk(Data([2]))
                socket.emit("session.created")
                try await eventually("update not sent") { plan.events("-> session.update") == 1 }
                if acknowledge {
                    try expect(socket.frames == [.update], "audio sent before update confirmation")
                    socket.emit("session.updated")
                }
                try await eventually("confirmation did not start drain") { socket.frames.count == 2 }
                if !acknowledge { socket.emit("session.updated") }
                let result = try await client.finish(waitTimeoutSeconds: 1)
                try expect(result.serverConfirmedFinish && !result.encounteredTransportError, "confirmation failed")
                try expect(socket.frames[1] == .audio(Data([2])), "buffered audio missing")
                try expect(result.diagnostics.readyVia == (acknowledge ? .ack : .fallback) &&
                           result.diagnostics.receivedUpdated, "late update changed the first ready source")
            }
        }

        await runTest("asrFIFOWhileHeadIsSuspended") {
            let gate = TestGate()
            defer { Task { await gate.open() } }
            let socket = TestSocket { socket, frame in
                if frame == .update { socket.emit("session.updated") }
                if frame == .audio(Data([1])) { await gate.wait() }
                if frame == .finish { socket.emit("session.finished") }
            }
            let client = SocketPlan(socket).client()
            try await client.start()
            await client.sendAudioChunk(Data([1]))
            try await eventually("head not in flight") { await gate.waiting }
            await client.sendAudioChunk(Data([2]))
            await client.sendAudioChunk(Data([3]))
            try expect(socket.frames.count == 2, "parallel send bypassed head")
            await gate.open()
            let result = try await client.finish(waitTimeoutSeconds: 1)
            try expect(result.droppedAudioBytes == 0, "unexpected loss")
            try expect(socket.frames == [.update, .audio(Data([1])), .audio(Data([2])), .audio(Data([3])),
                                         .padding, .finish], "audio or tail was reordered")
        }

        await runTest("asrRetryHeadAndSuffixDuringFinishBackoff") {
            let first = TestSocket { socket, frame in
                if frame == .update { socket.emit("session.updated") }
                if frame == .audio(Data([2])) { throw URLError(.networkConnectionLost) }
            }
            let second = TestSocket()
            let plan = SocketPlan(first, second)
            let client = plan.client(handshake: 10_000, reconnect: 30)
            try await client.start()
            for byte: UInt8 in [1, 2, 3] { await client.sendAudioChunk(Data([byte])) }
            first.emit("session.created")
            second.emit("session.created")
            try await eventually("reconnect not scheduled") { plan.events("ws dropped") == 1 }
            let result = try await client.finish(waitTimeoutSeconds: 1)
            try expect(result.reconnectCount == 1 && result.encounteredTransportError, "failure metadata lost")
            try expect(result.serverConfirmedFinish && result.droppedAudioBytes == 0, "recovery lost audio")
            try expect(first.frames == [.update, .audio(Data([1])), .audio(Data([2]))], "sent past failure")
            try expect(second.frames == [.update, .audio(Data([2])), .audio(Data([3])), .padding, .finish],
                       "unacknowledged suffix not replayed in order")
        }

        await runTest("asrStaleReceiveAndSendCannotMutateNewGeneration") {
            let lateReceive = TestGate()
            let lateSend = TestGate()
            defer { Task { await lateReceive.open(); await lateSend.open() } }
            let old = TestSocket(receiveGate: lateReceive) { _, frame in
                if frame == .update {
                    try await eventually("stale receive not suspended") { await lateReceive.waiting }
                    throw URLError(.cannotConnectToHost)
                }
            }
            let middle = TestSocket { socket, frame in
                if frame == .update { socket.emit("session.updated") }
                if frame == .audio(Data([9])) {
                    await lateSend.wait()
                    throw URLError(.networkConnectionLost)
                }
            }
            let latest = TestSocket()
            let plan = SocketPlan(old, middle, latest)
            let client = plan.client()
            try await client.start()
            old.inject(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":"stale"}"#)
            try await eventually("old receive not suspended") { await lateReceive.waiting }
            await client.sendAudioChunk(Data([9]))
            try await eventually("middle send not suspended") { await lateSend.waiting }
            middle.disconnect()
            try await eventually("third generation not ready") { latest.frames.count == 2 }
            await lateSend.open()
            await lateReceive.open()
            latest.inject(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":"current"}"#)
            try await eventually("current transcript not received") { await client.currentLiveCharCount == 7 }
            let result = try await client.finish(waitTimeoutSeconds: 1)
            try expect(plan.opened == 3 && result.reconnectCount == 2, "late failure caused another reconnect")
            try expect(result.transcript == "current" && result.serverConfirmedFinish, "stale event leaked")
        }

        await runTest("asrOverflowDropsOldestIncludingInFlightHead") {
            for inFlight in [false, true] {
                let gate = TestGate()
                defer { Task { await gate.open() } }
                let socket = TestSocket { socket, frame in
                    if frame == .update { socket.emit("session.updated") }
                    if frame == .audio(Data([1, 2])) { await gate.wait() }
                    if frame == .finish { socket.emit("session.finished") }
                }
                let client = SocketPlan(socket).client(handshake: 10_000)
                try await client.start()
                await client.sendAudioChunk(Data([1, 2]))
                if inFlight {
                    socket.emit("session.created")
                    try await eventually("head not suspended") { await gate.waiting }
                }
                let newest = Data(repeating: 8, count: 320_000)
                await client.sendAudioChunk(newest)
                if !inFlight { socket.emit("session.created") }
                await gate.open()
                let result = try await client.finish(waitTimeoutSeconds: 1)
                try expect(result.droppedAudioBytes == (inFlight ? 0 : 2), "inexact dropped byte count")
                try expect(socket.frames.suffix(3) == [.audio(newest), .padding, .finish], "evicted wrong frame")
            }
        }

        await runTest("asrEarlyTerminalAndRepeatedFinish") {
            let gate = TestGate()
            defer { Task { await gate.open() } }
            let socket = TestSocket { socket, frame in
                if frame == .update { socket.emit("session.updated") }
                if frame == .finish {
                    socket.emit("session.finished")
                    await gate.wait()
                }
            }
            let client = SocketPlan(socket).client()
            try await client.start()
            let result = try await client.finish(waitTimeoutSeconds: 1)
            let repeated = try await client.finish(waitTimeoutSeconds: 0)
            try expect(result.serverConfirmedFinish && repeated.serverConfirmedFinish, "missed early finish")
            try expect(socket.frames == [.update, .padding, .finish], "repeated finish sent twice")
            let early = TestSocket()
            let second = SocketPlan(early).client(handshake: 10_000)
            try await second.start()
            early.emit("session.finished")
            try await eventually("early terminal ignored") { early.cancelled }
            let done = try await second.finish(waitTimeoutSeconds: 0)
            try expect(!done.serverConfirmedFinish && early.frames.isEmpty && done.diagnostics.unexpectedEarlyFinish &&
                       done.diagnostics.endReason == .unexpectedFinish && done.diagnostics.phase == .connecting,
                       "unsolicited session.finished certified silence")
            try expect(result.diagnostics.finishTx == .sending && result.diagnostics.finishAckMs == nil &&
                       result.diagnostics.endReason == .confirmed, "legal acknowledgement racing send rejected")
        }

        await runTest("asrStopDeadlineIncludesHandshakeDrainAndTail") {
            let stalls: [(String, ASRConnectionPhase, ASRTerminationReason)] = [
                ("handshake", .awaitUpdated, .readyTimeout), ("audio", .ready, .drainTimeout),
                ("padding", .paddingSend, .paddingSendTimeout), ("finish", .finishSend, .finishSendTimeout),
                ("terminal", .awaitFinished, .finishAckTimeout)
            ]
            for (stall, phase, reason) in stalls {
                let gate = TestGate()
                defer { Task { await gate.open() } }
                let socket = TestSocket { socket, frame in
                    if frame == .update && stall != "handshake" { socket.emit("session.updated") }
                    if (stall == "audio" && frame == .audio(Data([4, 5]))) ||
                        (stall == "padding" && frame == .padding) || (stall == "finish" && frame == .finish) {
                        await gate.wait()
                    }
                }
                let client = SocketPlan(socket).client()
                try await client.start()
                await client.sendAudioChunk(Data([4, 5]))
                if stall != "handshake" {
                    try await eventually("no audio before deadline") { socket.frames.count >= 2 }
                }
                let result = try await client.finish(waitTimeoutSeconds: 0.04)
                try expect(!result.serverConfirmedFinish && !result.encounteredTransportError &&
                           result.diagnostics.endReason == reason && result.diagnostics.phase == phase &&
                           result.reconnectCount == 0, "misclassified timeout: \(stall)")
                try expect(result.droppedAudioBytes == (["handshake", "audio"].contains(stall) ? 2 : 0),
                           "wrong pending count on timeout")
                try expect(socket.cancelled && result.finishLatencyMs < 1000, "stop did not respect deadline")
            }
        }

        await runTest("asrTailSendFailureAndServerErrors") {
            for failed in [SentFrame.padding, .finish] {
                let socket = TestSocket { socket, frame in
                    if frame == .update { socket.emit("session.updated") }
                    if frame == failed { throw URLError(.networkConnectionLost) }
                }
                let client = SocketPlan(socket).client()
                try await client.start()
                let result = try await client.finish(waitTimeoutSeconds: 1)
                try expect(result.encounteredTransportError && !result.serverConfirmedFinish, "tail error ignored")
                try expect(result.droppedAudioBytes == 0 && socket.frames.last == failed, "padding counted as input")
                try expect(result.diagnostics.finishTx == .failed && result.reconnectCount == 0, "retried tail failure")
            }
            for partial in [false, true] {
                let socket = TestSocket()
                let client = SocketPlan(socket).client(handshake: 10_000)
                try await client.start()
                if partial {
                    socket.inject(#"{"type":"conversation.item.input_audio_transcription.delta","delta":"partial"}"#)
                }
                socket.inject(#"{"type":"error","error":{"code":"Quota","message":"limit reached"}}"#)
                do {
                    let result = try await client.finish(waitTimeoutSeconds: 1)
                    try expect(partial && result.transcript == "partial" && result.encounteredTransportError,
                               "server failure lost partial text")
                } catch ASRError.serverError(let code, let message) {
                    try expect(!partial && code == "Quota" && message == "limit reached", "lost server error")
                }
            }
        }

        await runTest("asrRedactsEmbeddedEndpointBeforeThrowing") {
            let socket = TestSocket()
            let client = SocketPlan(socket).client(handshake: 10_000)
            try await client.start()
            socket.inject(#"{"type":"error","error":{"code":"ws://a.invalid/v1?x=private","message":"failed wss://u:p@b.invalid/realtime?signature=secret#frag"}}"#)
            do {
                _ = try await client.finish(waitTimeoutSeconds: 1)
                throw TestFailure(description: "ignored ASR error")
            } catch ASRError.serverError(let code, let message) {
                try expect(code == "ws://a.invalid/v1" && message == "failed wss://b.invalid/realtime",
                           "unsafe endpoint in ASR error")
            }
        }

        await runTest("asrCancelWakesWaitersAndInvalidatesOldTimeouts") {
            for waitingForFinish in [false, true] {
                let first = TestSocket { socket, frame in
                    if frame == .update && waitingForFinish { socket.emit("session.updated") }
                }
                let second = TestSocket()
                let plan = SocketPlan(first, second)
                let client = plan.client()
                try await client.start()
                let firstWait = Task { try await client.finish(waitTimeoutSeconds: 1) }
                let secondWait = Task { try await client.finish(waitTimeoutSeconds: 1) }
                try await eventually("finish waiters not installed") {
                    plan.events("ASR finish requested") == 2 && first.frames.last == (waitingForFinish ? .finish : .update)
                }
                firstWait.cancel()
                do {
                    _ = try await firstWait.value
                    throw TestFailure(description: "cancelled waiter succeeded")
                } catch is CancellationError {}
                try expect(!first.cancelled, "one cancelled caller stopped a shared finish")
                await client.cancel()
                await client.cancel()
                do {
                    _ = try await secondWait.value
                    throw TestFailure(description: "cancel did not wake remaining waiter")
                } catch is CancellationError {}
                try expect(first.cancelled, "cancel did not close socket")
                try await client.start()
                let fresh = try await client.finish(waitTimeoutSeconds: 1)
                try expect(fresh.serverConfirmedFinish && !fresh.encounteredTransportError, "old timeout hit restart")
            }
        }

        await runTest("asrExpiredOldDeadlineCannotCloseRestartedSession") {
            let first = TestSocket { _, _ in }
            let second = TestSocket { socket, frame in
                if frame == .update { socket.emit("session.updated") }
            }
            let plan = SocketPlan(first, second)
            let client = plan.client()
            try await client.start()
            let old = Task { try await client.finish(waitTimeoutSeconds: 0.08) }
            try await eventually("old finish never started") { plan.events("ASR finish requested") == 1 }
            let afterOldDeadline = ContinuousClock.now.advanced(by: .milliseconds(90))
            await client.cancel()
            do {
                _ = try await old.value
                throw TestFailure(description: "old waiter succeeded")
            } catch is CancellationError {}
            try await client.start()
            let fresh = Task { try await client.finish(waitTimeoutSeconds: 1) }
            defer { fresh.cancel() }
            try await eventually("new finish not sent") { second.frames.last == .finish }
            // Cross the first stop's absolute deadline with a different socket awaiting its terminal event.
            try await Task.sleep(until: afterOldDeadline, clock: .continuous)
            try expect(!second.cancelled, "stale deadline closed the new connection")
            second.emit("session.finished")
            let result = try await fresh.value
            try expect(result.serverConfirmedFinish && !result.encounteredTransportError, "new waiter was lost")
            try expect(result.diagnostics.finishAckMs != nil && result.diagnostics.phase == .awaitFinished &&
                       result.diagnostics.finishTx == .sent, "missing finish ack timing")
        }

        await runTest("asrConfigurationAndErrorDescriptions") {
            let plan = SocketPlan()
            for config in [
                ASRConfig(apiKeyEnv: "ECHO_OFFLINE_TEST_UNSET_\(UUID())"),
                ASRConfig(endpoint: "not-a-websocket", apiKey: "fixture"),
                ASRConfig(endpoint: "https://invalid.example", apiKey: "fixture"),
                ASRConfig(endpoint: "https://invalid.example/proxy/fixture/v1", apiKey: "fixture")
            ] {
                do {
                    try await plan.client(config: config).start()
                    throw TestFailure(description: "invalid config accepted")
                } catch let error as ASRError {
                    try expect(!error.localizedDescription.isEmpty, "empty configuration diagnostic")
                    switch error {
                    case .missingAPIKey(let key): try expect(key == config.apiKeyEnv, "missing environment hint")
                    case .invalidEndpoint(let endpoint):
                        try expect(endpoint == ErrorSanitizer.endpointSummary(config.endpoint, apiKey: config.apiKey)
                                   && !endpoint.contains("fixture") && !error.localizedDescription.contains("fixture"),
                                   "unsafe ASR path")
                    default: throw TestFailure(description: "unexpected config error")
                    }
                }
            }
            try expect(plan.opened == 0, "opened a socket with invalid config")
            try expect(ASRError.serverError(code: nil, message: "reason").localizedDescription.contains("reason"), "reason")
            try expect(ASRError.serverError(code: "code", message: "reason").localizedDescription.contains("code"), "code")
            try expect(ASRError.disconnected("offline").localizedDescription.contains("offline"), "disconnect")
        }
    }
}
