import EchoCore
import Foundation

enum SentFrame: Equatable, Sendable {
    case update, audio(Data), finish
    case run(String), binary(Data), end(String)

    static let binaryPadding = SentFrame.binary(Data(repeating: 0, count: 10_240))

    static let padding = SentFrame.audio(Data(repeating: 0, count: AudioFormat.bytesPerSecond * 320 / 1000))

    init(_ text: String) throws {
        let json = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        if let header = json?["header"] as? [String: String], let id = header["task_id"] {
            switch header["action"] {
            case "run-task": self = .run(id)
            case "finish-task": self = .end(id)
            default: throw TestFailure(description: "unexpected inference action")
            }
            return
        }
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

final class TestSocket: RealtimeWebSocketTask, @unchecked Sendable {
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
        try await send(SentFrame(text))
    }

    func sendData(_ data: Data) async throws {
        try await send(.binary(data))
    }

    private func send(_ frame: SentFrame) async throws {
        lock.withLock { sent.append(frame) }
        try await onSend(self, frame)
    }

    var taskID: String {
        guard case .run(let id) = frames.first else { return "" }
        return id
    }

    func event(_ name: String, id: String? = nil) {
        inject(#"{"header":{"event":"\#(name)","task_id":"\#(id ?? taskID)"}}"#)
    }

    func result(_ sentence: String, id: String? = nil) {
        inject("""
        {"header":{"event":"result-generated","task_id":"\(id ?? taskID)"},"payload":{"output":{"sentence":\(sentence)}}}
        """)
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

final class SocketPlan: @unchecked Sendable {
    private let lock = NSLock()
    private var sockets: [TestSocket]
    private var logs: [String] = []
    private var count = 0

    init(_ sockets: TestSocket...) { self.sockets = sockets }
    var opened: Int { lock.withLock { count } }
    var log: String { lock.withLock { logs.joined(separator: "\n") } }
    func events(_ prefix: String) -> Int { lock.withLock { logs.filter { $0.hasPrefix(prefix) }.count } }

    private func next() -> TestSocket {
        lock.withLock {
            count += 1
            return sockets.isEmpty ? TestSocket() : sockets.removeFirst()
        }
    }

    func client(
        config: ASRConfig = ASRConfig(provider: ASRProvider.dashscopeRealtime.rawValue, apiKey: "fixture"),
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
    private func inferenceTransportTests() async {
        let config = ASRConfig(provider: "dashscope-inference", apiKey: "fixture")
        let pcm = Data([1, 2])
        let tail = Data([3, 4])

        await runTest("inferencePreflightRejectsInvalidConfigBeforeNetworking") {
            let plan = SocketPlan()
            for invalid in [ASRConfig(provider: "private-provider", apiKey: "fixture"),
                            ASRConfig(provider: config.provider, model: " \n ", apiKey: "fixture")] {
                do {
                    try await plan.client(config: invalid).start()
                    throw TestFailure(description: "invalid ASR config started")
                } catch let error as ASRError {
                    switch error {
                    case .unsupportedProvider: try expect(invalid.resolvedProvider == nil, "wrong provider error")
                    case .missingModel: try expect(invalid.resolvedProvider == .dashscopeInference, "wrong model error")
                    default: throw TestFailure(description: "wrong preflight failure")
                    }
                    try expect(!error.localizedDescription.contains("private"), "provider leaked")
                }
            }
            try expect(plan.opened == 0 && plan.log.isEmpty, "preflight opened a socket or logged sensitive config")
        }

        await runTest("inferenceStopBeforeStartRequiresMatchingAckAndFinish") {
            let socket = TestSocket()
            let plan = SocketPlan(socket)
            let client = plan.client(config: config, handshake: 10_000, confirm: 0)
            try await client.start()
            await client.sendAudioChunk(pcm)
            await client.sendAudioChunk(tail)
            let stopped = Task { try await client.finish(waitTimeoutSeconds: 2) }
            try await eventually("did not immediately run task") {
                plan.events("-> run-task") == 1 && plan.events("ASR finish requested") == 1
            }
            let id = socket.taskID
            try expect(id.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil, "invalid task id")
            socket.event("task-started", id: "other")
            socket.result(#"{"text":"wrong"}"#, id: "other")
            socket.event("task-failed", id: "other")
            try await eventually("wrong IDs not rejected") { plan.events("<- ASR protocol error") == 3 }
            let waiting = await client.currentDiagnostics
            try expect(socket.frames == [.run(id)] && waiting.phase == .awaitUpdated && waiting.readyVia == .none,
                       "stop, mismatched task or realtime fallback bypassed task-started")
            socket.event("task-started")
            socket.event("task-started")
            try await eventually("finish missing") { await client.currentDiagnostics.finishTx == .sent }
            socket.event("task-finished", id: "other")
            try await eventually("foreign finish accepted") { plan.events("<- ASR protocol error") == 4 }
            socket.inject("{")
            socket.result(#"{"text":"kept","sentence_end":true}"#)
            socket.event("task-finished")
            let result = try await stopped.value
            try expect(socket.frames == [.run(id), .binary(pcm), .binary(tail), .binaryPadding, .end(id)],
                       "duplicated start, reordered PCM, wrong tail or task ID")
            try expect(result.transcript == "kept" && result.serverConfirmedFinish && result.encounteredTransportError &&
                       result.diagnostics.endReason == .protocolError && result.diagnostics.readyVia == .ack &&
                       result.diagnostics.sentAudioBytes == 4 && plan.events("<- ASR protocol error") == 5,
                       "protocol errors lost, foreign data accepted or padding counted as speech")
        }

        await runTest("inferenceFastAcksRequireSuccessfulRunSend") {
            for fails in [false, true] {
                let run = TestGate(), finish = TestGate()
                defer { Task { await run.open(); await finish.open() } }
                let socket = TestSocket { socket, frame in
                    if case .run = frame {
                        socket.event("task-started")
                        await run.wait()
                        if fails { throw URLError(.networkConnectionLost) }
                    }
                    if case .end = frame {
                        socket.event("task-finished")
                        socket.event("task-finished")
                        await finish.wait()
                    }
                }
                let retry = TestSocket()
                let plan = SocketPlan(socket, retry)
                let client = plan.client(config: config, confirm: 0)
                try await client.start()
                await client.sendAudioChunk(pcm)
                let stop = Task { try await client.finish(waitTimeoutSeconds: 2) }
                try await eventually("early ack not received") {
                    plan.events("<- task-started") == 1 && plan.events("ASR finish requested") == 1
                }
                let d = await client.currentDiagnostics
                try expect(d.phase == .updateSend && d.readyVia == .none && socket.frames == [.run(socket.taskID)],
                           "early ack advanced before send completed")
                await run.open()
                if fails {
                    try await eventually("failed run did not reconnect") { !retry.taskID.isEmpty }
                    try expect(socket.frames.count == 1 && retry.taskID != socket.taskID && plan.events("ws ready") == 0,
                               "failed send or stale ack released PCM")
                    retry.event("task-started")
                    try await eventually("retry didn't send finish") { retry.frames.last == .end(retry.taskID) }
                    retry.event("task-finished")
                }
                let result = try await stop.value
                let again = try await client.finish(waitTimeoutSeconds: 0)
                let active = fails ? retry : socket
                try expect(active.frames == [.run(active.taskID), .binary(pcm), .binaryPadding, .end(active.taskID)] &&
                           result.serverConfirmedFinish && again.serverConfirmedFinish && plan.events("<- task-finished") == 1 &&
                           result.reconnectCount == (fails ? 1 : 0) && !result.encounteredTransportError,
                           "early finish lost or duplicate finish accepted")
                if !fails {
                    try expect(result.diagnostics.finishTx == .sending && result.diagnostics.phase == .finishSend,
                               "did not exercise acknowledgement during send")
                }
            }
        }

        await runTest("inferenceConnectWatchdogRetiresOldSendAndReceive") {
            for blockSend in [false, true] {
                let send = TestGate(), receive = TestGate()
                defer { Task { await send.open(); await receive.open() } }
                let old = TestSocket(receiveGate: receive) { socket, frame in
                    if case .run = frame {
                        socket.result(#"{"text":"obsolete","sentence_end":true}"#)
                        if blockSend { await send.wait() }
                    }
                }
                let next = TestSocket { socket, frame in
                    if case .run = frame { socket.event("task-started") }
                    if case .end = frame { socket.event("task-finished") }
                }
                let plan = SocketPlan(old, next)
                let client = plan.client(config: config, confirm: 0, connect: 150)
                try await client.start()
                await client.sendAudioChunk(pcm)
                try await eventually("stale receive not captured") { await receive.waiting }
                try await eventually("missing watchdog recovery") { next.frames.last == .binary(pcm) }
                try expect(old.cancelled && old.frames == [.run(old.taskID)] && old.taskID != next.taskID,
                           "blind readiness or reused task id")
                await send.open()
                await receive.open()
                next.result(#"{"text":"live"}"#)
                try await eventually("current result lost") { await client.currentLiveCharCount == 4 }
                let result = try await client.finish(waitTimeoutSeconds: 1)
                try expect(result.transcript == "live" && result.diagnostics.netError == "connect_timeout" &&
                           result.reconnectCount == 1 && !result.encounteredTransportError && result.serverConfirmedFinish &&
                           next.frames == [.run(next.taskID), .binary(pcm), .binaryPadding, .end(next.taskID)] &&
                           plan.events("-> run-task") == (blockSend ? 1 : 2), "stale generation mutated retry")
            }
        }

        await runTest("inferenceBinaryOverflowAndStashSequence") {
            let socket = TestSocket { socket, frame in
                if case .end = frame {
                    socket.result(#"{"heartbeat":true}"#)
                    socket.result(#"{"sentence_begin":true,"text":""}"#)
                    socket.result(#"{"text":"甲","stash":{"text":"乙"}}"#)
                    socket.result(#"{"text":"","sentence_end":true,"stash":{"text":"乙"}}"#)
                    socket.result(#"{"text":"乙","sentence_end":true,"stash":{"text":"丙"}}"#)
                    socket.result(#"{"text":"丙","sentence_end":true,"stash":{"sentence_id":4}}"#)
                    socket.event("task-finished")
                }
            }
            let plan = SocketPlan(socket)
            let client = plan.client(config: config)
            try await client.start()
            let newest = Data(repeating: 9, count: 320_000)
            await client.sendAudioChunk(pcm)
            await client.sendAudioChunk(newest)
            try await eventually("missing run") { !socket.taskID.isEmpty }
            socket.event("task-started")
            let result = try await client.finish(waitTimeoutSeconds: 1)
            let d = result.diagnostics
            try expect(socket.frames == [.run(socket.taskID), .binary(newest), .binaryPadding, .end(socket.taskID)] &&
                       result.droppedAudioBytes == pcm.count && d.sentAudioBytes == newest.count, "wrong binary overflow accounting")
            try expect(result.transcript == "甲乙丙" && result.segmentCount == 3 && d.completedCount == 3 &&
                       d.speechStartedCount == 1 && !d.protocolError && result.serverConfirmedFinish &&
                       !plan.log.contains("甲") && !plan.log.contains(socket.taskID), "bad heartbeat, draft or log isolation")
        }

        await runTest("inferenceEarlyPaddingAckAndTailSendFailures") {
            for failure in ["early", "padding", "finish"] {
                let gate = TestGate()
                defer { Task { await gate.open() } }
                let socket = TestSocket { socket, frame in
                    if case .run = frame { socket.event("task-started") }
                    if frame == .binaryPadding {
                        if failure == "early" {
                            socket.event("task-finished")
                            await gate.wait()
                        }
                        if failure == "padding" { throw URLError(.networkConnectionLost) }
                    }
                    if case .end = frame { throw URLError(.networkConnectionLost) }
                }
                let plan = SocketPlan(socket)
                let client = plan.client(config: config)
                try await client.start()
                await client.sendAudioChunk(pcm)
                let result = try await client.finish(waitTimeoutSeconds: 1)
                let d = result.diagnostics
                try expect(!result.serverConfirmedFinish && result.encounteredTransportError && plan.opened == 1 &&
                           d.unexpectedEarlyFinish == (failure == "early") &&
                           d.endReason == (failure == "early" ? .unexpectedFinish : .transportError) &&
                           d.finishTx == (failure == "early" ? .padding : .failed) &&
                           socket.frames.last == (failure == "finish" ? .end(socket.taskID) : .binaryPadding),
                           "early acknowledgement or tail failure incorrectly confirmed or retried")
            }
        }
    }

    func realtimeASRTests() async {
        await inferenceTransportTests()
        let realtime = ASRConfig(provider: ASRProvider.dashscopeRealtime.rawValue)
        await runTest("inferenceTaskPayloads") {
            var config = ASRConfig(provider: "dashscope-inference", model: " qwen-audio-3.1-asr-flash-streaming\n",
                                   apiKey: "fixture", vadThreshold: 0.9, vadSilenceMs: 6000)
            for words in [[:], ["SwiftPM": 4, "回声": 3]] {
                let run = try InferenceEventParser.buildRunTaskPayload(config: config, hotwords: words, taskID: "abc")
                let vocabulary = words.isEmpty ? "" : #","vocabulary":{"SwiftPM":4,"回声":3}"#
                let expected = """
                {"header":{"action":"run-task","streaming":"duplex","task_id":"abc"},\
                "payload":{"function":"recognition","input":{},"model":"qwen-audio-3.1-asr-flash-streaming",\
                "parameters":{"disfluency_removal_enabled":false,"format":"pcm","max_sentence_silence":6000,\
                "sample_rate":16000\(vocabulary)},"task":"asr","task_group":"audio"}}
                """
                try expect(run == expected, "inference run-task shape, sorted keys or vocabulary mismatch")
            }
            let finish = try InferenceEventParser.buildFinishTaskPayload(taskID: "abc")
            try expect(finish == #"{"header":{"action":"finish-task","streaming":"duplex","task_id":"abc"},"payload":{"input":{}}}"#,
                       "inference finish-task mismatch")
            config.model = " \n "
            do {
                _ = try InferenceEventParser.buildRunTaskPayload(config: config, hotwords: [:], taskID: "abc")
                throw TestFailure(description: "encoded a blank model")
            } catch ASRError.missingModel {
                try expect(ASRError.missingModel.errorDescription == "未配置 ASR 模型名称（请在 config.json 填写 asr.model）",
                           "missing model guidance")
            }
            try expect(ASRError.unsupportedProvider.errorDescription ==
                       "不支持的 ASR 协议（仅支持 dashscope-inference 或 dashscope-realtime）" &&
                       ASRError.invalidRequestPayload.errorDescription == "ASR 请求报文编码失败", "unsafe ASR configuration errors")
        }

        await runTest("inferenceEventsRequireMatchingTask") {
            func parse(_ json: String) -> RealtimeServerEvent {
                InferenceEventParser.parse(jsonString: json, expectedTaskID: "current")
            }
            for malformed in ["{", "{}", #"{"header":{}}"#, #"{"header":{"event":0}}"#, #"{"header":{"event":" "}}"#] {
                guard case .protocolError = parse(malformed) else { throw TestFailure(description: "invalid header accepted") }
            }
            try expect(parse(#"{"header":{"event":"future-event"},"payload":"other"}"#) == .ignored(type: "future-event"),
                       "unknown event was not ignored")
            try expect(parse(#"{"header":{"event":"task-started","task_id":"current"}}"#) == .sessionUpdated,
                       "task start was not acknowledged")
            try expect(parse(#"{"header":{"event":"task-finished","task_id":"current"}}"#) == .sessionFinished,
                       "task finish was not acknowledged")
            for name in ["task-started", "result-generated", "task-finished", "task-failed"] {
                for field in ["", #","task_id":null"#, #","task_id":"old""#] {
                    let json = """
                    {"header":{"event":"\(name)"\(field)},"payload":{"output":{"sentence":{"text":"old","sentence_end":true}}}}
                    """
                    try expect(parse(json) == .protocolError("任务 ID 不匹配"), "cross-task \(name) accepted")
                }
            }
        }

        await runTest("inferenceFailureOnlyReturnsLocalSummary") {
            let cases: [([String], String)] = [
                (["InvalidApiKey", "AuthenticationError"], "百炼 API Key 无效或鉴权失败"),
                (["AccessDenied", "Forbidden"], "无权访问该模型或服务未开通"),
                (["Throttling", "RateLimitExceeded"], "请求频率超限"),
                (["InvalidParameter"], "请求参数无效"),
                (["ModelNotFound", "InvalidModel"], "指定的语音模型不可用"),
                (["QuotaExceeded", "InsufficientQuota"], "服务额度不足"),
                (["", "private-hotword", "InvalidParameter: private"], "上游语音服务返回错误")
            ]
            for (codes, summary) in cases {
                for code in codes {
                    let field = code.isEmpty ? "" : #","error_code":"\#(code)""#
                    let json = """
                    {"header":{"event":"task-failed","task_id":"abc"\(field),"error_message":"private vocabulary"}}
                    """
                    let event = InferenceEventParser.parse(jsonString: json, expectedTaskID: "abc")
                    try expect(event == .serverError(code: nil, message: summary), "upstream ASR error leaked or misclassified")
                }
            }
        }

        await runTest("inferenceStrictSentenceDecoding") {
            func result(_ payload: String) -> RealtimeServerEvent {
                let json = #"{"header":{"event":"result-generated","task_id":"abc"},"payload":\#(payload)}"#
                return InferenceEventParser.parse(jsonString: json, expectedTaskID: "abc")
            }
            func sentence(_ json: String) -> RealtimeServerEvent {
                result(#"{"output":{"sentence":\#(json)}}"#)
            }
            for payload in ["null", "{}", #"{"output":{}}"#, #"{"output":{"sentence":[]}}"#] {
                guard case .protocolError = result(payload) else { throw TestFailure(description: "invalid result accepted") }
            }
            for json in [
                "{}", #"{"text":null}"#, #"{"text":1}"#, #"{"heartbeat":1,"text":"x"}"#,
                #"{"heartbeat":"true"}"#, #"{"sentence_begin":1,"text":""}"#, #"{"sentence_end":0,"text":"x"}"#,
                #"{"text":"x","stash":"draft"}"#, #"{"text":"x","stash":{"text":false}}"#,
                #"{"text":"x","stash":{"text":1}}"#
            ] {
                guard case .protocolError = sentence(json) else { throw TestFailure(description: "invalid sentence accepted: \(json)") }
            }
            let cases: [(String, RealtimeServerEvent)] = [
                (#"{"heartbeat":true}"#, .ignored(type: "heartbeat")),
                (#"{"sentence_begin":true,"text":""}"#, .speechStarted),
                (#"{"sentence_begin":true,"text":"a"}"#, .partialText(text: "a", stash: "")),
                (#"{"sentence_begin":true,"text":"","stash":{"text":"b"}}"#, .partialText(text: "", stash: "b")),
                (#"{"heartbeat":false,"text":"a","sentence_end":false,"stash":{"text":"b"}}"#, .partialText(text: "a", stash: "b")),
                (#"{"sentence_end":true,"text":"a"}"#, .completed(transcript: "a")),
                (#"{"text":"a","stash":{"sentence_id":2}}"#, .partialText(text: "a", stash: "")),
                (#"{"text":"a","stash":{"text":null}}"#, .partialText(text: "a", stash: "")),
                (#"{"sentence_end":true,"text":"","stash":{"text":""}}"#, .completed(transcript: "")),
                (#"{"sentence_end":true,"text":"a","stash":{"text":"b"}}"#, .completedWithNext(transcript: "a", nextPartial: "b"))
            ]
            for (json, expected) in cases {
                try expect(sentence(json) == expected, "wrong inference sentence mapping: \(json)")
            }
        }

        await runTest("inferenceCompletionTransfersDraftExactlyOnce") {
            var acc = TranscriptAccumulator()
            acc.apply(.partialText(text: " 前句 ", stash: "后句"))
            acc.apply(.completedWithNext(transcript: " \n", nextPartial: " 后句 "))
            try expect(acc.completedSegments == ["前句"] && acc.currentText == "后句" && acc.currentStash.isEmpty &&
                       acc.liveText == "前句后句", "blank completion committed the next draft twice")
            acc.apply(.completedWithNext(transcript: " 后句修正。 ", nextPartial: " 末句 "))
            try expect(acc.completedSegments == ["前句", "后句修正。"] && acc.liveText == "前句后句修正。末句",
                       "final transcript did not replace the draft")
            acc.apply(.partialText(text: "末句", stash: "草稿"))
            acc.apply(.completedWithNext(transcript: "", nextPartial: "\n"))
            acc.flushPartialAsSegment()
            try expect(acc.completedSegments == ["前句", "后句修正。", "末句草稿"] && acc.currentText.isEmpty &&
                       acc.currentStash.isEmpty, "all-blank completion did not flush the whole partial once")
            acc.apply(.partialText(text: " ", stash: "新句"))
            acc.apply(.completedWithNext(transcript: "", nextPartial: "新句"))
            acc.apply(.completed(transcript: "新句。"))
            try expect(acc.completedSegments == ["前句", "后句修正。", "末句草稿", "新句。"],
                       "stash-only draft left a duplicate or empty segment")
        }

        await runTest("realtimeEventParsingAndAccumulator") {
            let updateJSON = try RealtimeEventParser.buildSessionUpdatePayload(config: realtime, corpusText: "Echo, Swift CLI")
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
                let pipe = RecordingPipeline(config: EchoConfig(asr: realtime), historyStore: store,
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
                let pipeline = RecordingPipeline(config: EchoConfig(asr: realtime), historyStore: store,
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
            let pipeline = RecordingPipeline(config: EchoConfig(asr: realtime), historyStore: store,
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
                config: ASRConfig(provider: ASRProvider.dashscopeRealtime.rawValue, apiKey: "test"), corpusText: "",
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
                ASRConfig(provider: realtime.provider, apiKeyEnv: "ECHO_OFFLINE_TEST_UNSET_\(UUID())"),
                ASRConfig(provider: realtime.provider, endpoint: "not-a-websocket", apiKey: "fixture"),
                ASRConfig(provider: realtime.provider, endpoint: "https://invalid.example", apiKey: "fixture"),
                ASRConfig(provider: realtime.provider, endpoint: "https://invalid.example/proxy/fixture/v1", apiKey: "fixture")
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
