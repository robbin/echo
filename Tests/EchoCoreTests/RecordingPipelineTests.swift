import EchoCore
import Foundation

private actor Signal {
    private var signalled = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        if !signalled {
            await withCheckedContinuation { waiter = $0 }
        }
    }

    func signal() {
        signalled = true
        waiter?.resume()
        waiter = nil
    }
}

private struct TestASR: RealtimeASRSession {
    var text = "离线"
    var confirmed = true
    var reconnects = 0
    var dropped = 0
    var transportError = false
    var end: ASRTerminationReason = .confirmed
    var afterAudio = false
    var currentDiagnostics: ASRDiagnostics {
        var d = ASRDiagnostics()
        d.endReason = end
        d.reconnects = reconnects
        d.attempts = reconnects + 1
        d.droppedQueueBytes = dropped
        d.protocolError = end == .protocolError
        d.unexpectedEarlyFinish = end == .unexpectedFinish
        d.reconnectedAfterAudio = afterAudio
        d.receivedFinished = confirmed || d.unexpectedEarlyFinish
        return d
    }
    var started: Flag?
    var send: @Sendable (Data) async -> Void = { _ in }
    var onFinish: @Sendable () async throws -> Void = {}
    var onCancel: @Sendable () async -> Void = {}

    var currentLiveCharCount: Int { text.count }
    func start() async throws { started?.set() }
    func sendAudioChunk(_ pcmChunk: Data) async { await send(pcmChunk) }
    func cancel() async { await onCancel() }
    func finish(waitTimeoutSeconds: Double) async throws -> ASRResult {
        try expect(waitTimeoutSeconds == 8, "pipeline used an obsolete stop budget")
        try await onFinish()
        return ASRResult(
            transcript: text, segmentCount: 1, reconnectCount: reconnects, finishLatencyMs: 1,
            serverConfirmedFinish: confirmed, droppedAudioBytes: dropped, encounteredTransportError: transportError,
            diagnostics: currentDiagnostics
        )
    }
}

private actor RequestLog: LLMHTTPTransport {
    private(set) var bodies: [String] = []

    func stream(for request: URLRequest) async throws -> LLMHTTPStream {
        guard let body = request.httpBody else { throw TestFailure(description: "missing HTTP body") }
        bodies.append(String(decoding: body, as: UTF8.self))
        return try await FixedHTTP(body: #"{"choices":[{"message":{"content":"FixtureDraft"}}]}"#).stream(for: request)
    }
}

private extension LLMHTTPTransport {
    func pipeline(_ fixture: RecordingFixture, store: HistoryStore? = nil, asr: TestASR = TestASR()) -> RecordingPipeline {
        RecordingPipeline(config: fixture.config, historyStore: store ?? fixture.store,
                          asrFactory: { _, _, _, _ in asr },
                          polisherFactory: RecordingPipeline.makePolisherFactory(transport: self))
    }
}

private struct RecordingFixture: Sendable {
    let recordings: URL
    let file: URL
    let store: HistoryStore
    var config: EchoConfig
    let pcm = Data([1, 2, 3, 4])

    init(_ root: URL, keep: Int = 0, translationReady: Bool = false) throws {
        let dir = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        recordings = dir.appendingPathComponent("recordings")
        file = dir.appendingPathComponent("entries.jsonl")
        store = HistoryStore(fileURL: file, recordingsDir: recordings, keepRecordings: keep)
        config = EchoConfig(vocabPath: dir.appendingPathComponent("vocab.txt").path, keepAudioRecordings: keep)
        if translationReady { config.llm.apiKey = "fixture" }
    }

    func pipeline(
        asr: TestASR = TestASR(),
        polish: @escaping PolishHandler = { raw, _, _, _, _ in PolishResult(text: raw + "。", latencyMs: 2) }
    ) -> RecordingPipeline {
        RecordingPipeline(
            config: config, historyStore: store, recordingsDirectory: recordings,
            asrFactory: { _, _, _, _ in asr }, polisherFactory: { _, _ in polish }
        )
    }

    func pipeline(client: DashScopeRealtimeASR) -> RecordingPipeline {
        RecordingPipeline(config: config, historyStore: store, asrFactory: { _, _, _, _ in client },
                          polisherFactory: { _, _ in { _, _, _, _, _ in throw TestFailure(description: "unexpected polish") } })
    }

    func record(_ pipe: RecordingPipeline, mode: OutputMode = .polish) async throws {
        try await pipe.start(activeApp: "Echo", outputMode: mode)
        await pipe.appendAudio(pcm)
    }

    func diskEntry() throws -> HistoryEntry {
        let reopened = HistoryStore(fileURL: file, recordingsDir: recordings)
        guard let saved = reopened.recent().first else { throw TestFailure(description: "missing disk entry") }
        return saved
    }

    var pending: URL { recordings.appendingPathComponent("pending", isDirectory: true) }

    func wavs() throws -> [URL] {
        try [recordings, pending].flatMap {
            try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "wav" }
        }
    }

    func snapshot() throws -> [String: Data] {
        var files = [file.path: try Data(contentsOf: file)]
        for path in try FileManager.default.subpathsOfDirectory(atPath: recordings.path) {
            let url = recordings.appendingPathComponent(path)
            files[url.path] = try url.hasDirectoryPath ? Data() : Data(contentsOf: url)
        }
        return files
    }

    func completeAfterRestart(protecting old: URL, expected: Data) async throws {
        let restarted = HistoryStore(fileURL: file, recordingsDir: recordings, limit: 1, keepRecordings: 0)
        let next = RecordingPipeline(config: config, historyStore: restarted,
                                     asrFactory: { _, _, _, _ in TestASR() },
                                     polisherFactory: { _, _ in { raw, _, _, _, _ in PolishResult(text: raw, latencyMs: 0) } })
        try await record(next)
        let result = try await next.finishAndPolish()
        try expect(result?.entry.status == .completed, "next session did not commit")
        try expect(old.deletingLastPathComponent().standardizedFileURL.path == pending.standardizedFileURL.path,
                   "recovery recording escaped pending")
        try expect(try wavs().count == 1 && AudioFormat.readPCM16(from: old) == expected,
                   "restart pruned or modified pending audio instead of the clean completion")
    }

    func verifyAudio(_ entry: HistoryEntry) throws {
        guard let path = entry.audioPath else { throw TestFailure(description: "missing WAV path") }
        if entry.status != .completed || entry.asrWarning != nil || entry.audioWarning != nil {
            try expect(path == pending.appendingPathComponent(entry.id + ".wav").path, "draft outside pending")
        }
        try expect(try AudioFormat.readPCM16(from: URL(fileURLWithPath: path)) == pcm, "lost recorded audio")
    }
}

private func expectedFailure<T>(_ body: () async throws -> T) async throws -> Error {
    do {
        _ = try await body()
    } catch {
        return error
    }
    throw TestFailure(description: "expected operation to fail")
}

func futureHistoryEntry() throws -> HistoryEntry {
    let json = #"{"id":"unknown","createdAt":0,"durationSeconds":1,"rawText":"原文","polishedText":"future","status":"completed","outputMode":"future"}"#
    return try JSONDecoder().decode(HistoryEntry.self, from: Data(json.utf8))
}

extension TestRunner {
    private func translationPipelineTests() async {
        await runTest("translationPersistsModeBeforeLLMAndPublishesOnlyTranslationProgress") {
            let f = try RecordingFixture(root, keep: 1, translationReady: true)
            try f.store.upsert(HistoryEntry(createdAt: Date().addingTimeInterval(-10), activeApp: "Echo",
                                            rawText: "前条", polishedText: "前条整理稿", status: .completed))
            let saved = Flag(), translating = Flag(), polishing = Flag()
            let progress = PolishProgress(generatedChars: 2, totalSourceChars: 2, previewText: "Of",
                                          chunkCount: 1, completedChunks: 0)
            let pipe = f.pipeline { raw, app, recent, mode, publish in
                let draft = try f.diskEntry()
                try expect(saved.isSet && draft.status == .rawSaved && draft.outputMode == .translateToEnglish,
                           "LLM started before the English draft reached disk")
                try expect(raw == "离线" && draft.rawText == raw && app == "Echo" &&
                           recent == nil && mode == .translateToEnglish, "wrong translation input")
                try f.verifyAudio(draft)
                publish?(progress)
                return PolishResult(text: "Offline", latencyMs: 3)
            }
            try await f.record(pipe, mode: .translateToEnglish)
            let result = try await pipe.finishAndPolish(outputMode: .translateToEnglish) { stage in
                switch stage {
                case .rawSaved(let entry) where entry.outputMode == .translateToEnglish: saved.set()
                case .translating(let value) where value == progress: translating.set()
                case .polishing: polishing.set()
                default: break
                }
            }
            try expect(translating.isSet && !polishing.isSet && result?.textToOutput == "Offline" &&
                       result?.usedRawFallback == false, "incorrect translation completion")
            let disk = try f.diskEntry()
            try expect(disk.status == .completed && disk.polishedText == "Offline" && disk.polishLatencyMs == 3 &&
                       disk.outputMode == .translateToEnglish, "lost completed translation")
            try f.verifyAudio(disk)
        }

        await runTest("translationReadinessBlocksStartFinishRetryAndTemporaryRequests") {
            for enabled in [false, true] {
                var f = try RecordingFixture(root)
                f.config.llm = LLMConfig(enabled: enabled, apiKeyEnv: "ECHO_UNSET_\(UUID())")
                let started = Flag(), called = Flag()
                let pipe = f.pipeline(asr: TestASR(started: started)) { _, _, _, _, _ in
                    called.set()
                    return PolishResult(text: "unexpected", latencyMs: 1)
                }
                let start = try await expectedFailure { try await pipe.start(activeApp: nil, outputMode: .translateToEnglish) }
                let hint = enabled ? "llm.apiKey" : "llm.enabled"
                try expect(start.localizedDescription.contains(hint) && !started.isSet &&
                           !FileManager.default.fileExists(atPath: f.recordings.path), "invalid setup reached WAV or ASR")
                // Simulate changing to translation at stop, bypassing the start check.
                try await f.record(pipe)
                let finish = try await expectedFailure { try await pipe.finishAndPolish(outputMode: .translateToEnglish) }
                let failed = try f.diskEntry()
                try expect(finish.localizedDescription.contains(hint) && failed.status == .polishFailed &&
                           failed.errorMessage == finish.localizedDescription && failed.outputMode == .translateToEnglish,
                           "finish bypassed translation readiness")
                try f.verifyAudio(failed)
                let before = try f.snapshot()
                let retry = try await expectedFailure { try await pipe.retryPolish(entry: failed) }
                let temporary = try await expectedFailure {
                    try await RecordingPipeline.translateEntry(entry: failed, config: f.config)
                }
                try expect([retry, temporary].allSatisfy { $0.localizedDescription.contains(hint) } && !called.isSet,
                           "invalid translation reached the polisher")
                try expect(try f.snapshot() == before, "readiness failure modified the draft")
            }
        }

        await runTest("translationRequiresRawPersistenceAndUninterruptedCapture") {
            for interrupted in [false, true] {
                let f = try RecordingFixture(root, translationReady: true)
                let called = Flag()
                let pipe = f.pipeline { _, _, _, _, _ in
                    called.set()
                    return PolishResult(text: "unexpected", latencyMs: 0)
                }
                try await f.record(pipe, mode: .translateToEnglish)
                if interrupted {
                    let result = try await pipe.finishAndPolish(outputMode: .translateToEnglish, captureInterrupted: true)
                    let saved = try f.diskEntry()
                    try expect(result?.textToOutput.isEmpty == true && saved.rawText == "离线" &&
                               saved.outputMode == .translateToEnglish && saved.status == .rawSaved &&
                               saved.asrWarning?.contains("采集中断") == true, "interrupted translation leaked raw text")
                    try f.verifyAudio(saved)
                } else {
                    try FileManager.default.createDirectory(at: f.file, withIntermediateDirectories: false)
                    let error = try await expectedFailure { try await pipe.finishAndPolish(outputMode: .translateToEnglish) }
                    try expect(error.localizedDescription.contains("历史写入失败") && f.store.recent().isEmpty,
                               "failed raw write was not reported")
                    try expect(try f.wavs().count == 1, "unsaved audio lost")
                }
                try expect(!called.isSet, "translated an interrupted or unsaved transcript")
            }
        }

        await runTest("translationNeverFallsBackAndRetryUsesPersistedMode") {
            for outcome in ["skipFlag", "skipped", "empty", "timeout"] {
                let f = try RecordingFixture(root, keep: 0, translationReady: true)
                let called = Flag()
                let pipe = f.pipeline { raw, _, _, _, _ in
                    called.set()
                    if outcome == "timeout" { throw URLError(.timedOut) }
                    if outcome == "empty" { return PolishResult(text: " \n", latencyMs: 1) }
                    return PolishResult(text: raw, latencyMs: 0, skipped: true)
                }
                try await f.record(pipe, mode: .translateToEnglish)
                let error = try await expectedFailure {
                    try await pipe.finishAndPolish(skipPolish: outcome == "skipFlag", outputMode: .translateToEnglish)
                }
                let failed = try f.diskEntry()
                try expect(f.config.fallbackToRawOnPolishError && called.isSet == (outcome != "skipFlag") &&
                           failed.status == .polishFailed && !failed.hasPolishedText && failed.rawText == "离线" &&
                           failed.errorMessage == error.localizedDescription, "translation failure treated as success")
                try f.verifyAudio(failed)
                let retryFailure = try await expectedFailure { try await pipe.retryPolish(entry: failed) }
                try expect(retryFailure.localizedDescription == error.localizedDescription, "invalid retry accepted")
                let draft = try f.diskEntry()
                try f.verifyAudio(draft)
                let retry = f.pipeline { raw, _, history, mode, _ in
                    try expect(mode == .translateToEnglish && raw == "离线" && history == nil, "retry changed mode")
                    return PolishResult(text: "Offline", latencyMs: 8)
                }
                let success = try await retry.retryPolish(entry: draft)
                try expect(success.status == .completed && success.outputMode == .translateToEnglish &&
                           success.errorMessage == nil && success.preferredText == "Offline", "English retry failed")
                try expect(try f.wavs().isEmpty, "clean retry ignored zero retention")
            }
        }

        await runTest("translationCancellationLeavesPendingRawSnapshotAndUnknownRetryIsRejected") {
            let f = try RecordingFixture(root, translationReady: true)
            let gate = TestGate()
            defer { Task { await gate.open() } }
            let pipe = f.pipeline { _, _, _, _, _ in
                await gate.wait()
                return PolishResult(text: "Late", latencyMs: 3)
            }
            try await f.record(pipe, mode: .translateToEnglish)
            let task = Task { try await pipe.finishAndPolish(outputMode: .translateToEnglish) }
            try await eventually("translation never started") { await gate.waiting }
            let before = try f.snapshot()
            task.cancel()
            await gate.open()
            let cancelled = try await expectedFailure { try await task.value }
            try expect(cancelled is CancellationError, "late translation succeeded")
            try expect(try f.snapshot() == before && f.diskEntry().status == .rawSaved, "cancelled translation committed")
            let unknown = try futureHistoryEntry()
            try f.store.upsert(unknown)
            let bytes = try f.snapshot()
            let error = try await expectedFailure { try await pipe.retryPolish(entry: unknown) }
            guard case PipelineFailure.unknownOutputMode = error else { throw TestFailure(description: "retried future mode") }
            try expect(try f.snapshot() == bytes && error.localizedDescription.contains("未知"), "modified future mode")
        }

        await runTest("finishFallbackAndRetryNeverOutputAnotherWritersMode") {
            for action in ["translate", "fallback", "retry", "otherFailure", "future"] {
                let f = try RecordingFixture(root, keep: 1, translationReady: true)
                let mode: OutputMode = action == "fallback" ? .polish : .translateToEnglish
                let gate = TestGate()
                defer { Task { await gate.open() } }
                let pipe = f.pipeline { _, _, _, _, _ in
                    await gate.wait()
                    if action == "fallback" { throw URLError(.timedOut) }
                    return PolishResult(text: "Late", latencyMs: 5)
                }
                let task: Task<Void, Error>
                if action == "retry" {
                    let draft = HistoryEntry(rawText: "原文", outputMode: mode)
                    try f.store.upsert(draft)
                    task = Task { _ = try await pipe.retryPolish(entry: draft) }
                } else {
                    try await f.record(pipe, mode: mode)
                    task = Task { _ = try await pipe.finishAndPolish(outputMode: mode) }
                }
                try await eventually("no suspended LLM") { await gate.waiting }
                let other = HistoryStore(fileURL: f.file, recordingsDir: f.recordings)
                let draft = try f.diskEntry()
                var winner = draft
                winner.outputMode = mode == .polish ? .translateToEnglish : .polish
                winner.status = action == "otherFailure" ? .polishFailed : .completed
                winner.polishedText = action == "otherFailure" ? nil : (mode == .polish ? "Winner" : "获胜稿")
                if action == "future" {
                    let data = try JSONEncoder().encode(winner)
                    let json = String(decoding: data, as: UTF8.self)
                        .replacingOccurrences(of: #""outputMode":"polish""#, with: #""outputMode":"future""#)
                    winner = try JSONDecoder().decode(HistoryEntry.self, from: Data(json.utf8))
                    try expect(winner.hasUnknownOutputMode, "future-mode fixture not created")
                }
                let committed = try other.commit(winner, replacing: draft)
                try expect(committed.outputMode == winner.outputMode, "fresh draft did not switch modes")
                let before = try Data(contentsOf: f.file)
                await gate.open()
                let error = try await expectedFailure { try await task.value }
                guard case PipelineFailure.historyUpdatedByOtherMode = error else {
                    throw TestFailure(description: "cross-mode winner not reported")
                }
                try expect(error.localizedDescription.contains("未输出"), "missing no-output notice")
                try expect(try Data(contentsOf: f.file) == before && f.diskEntry() == committed,
                           "late result overwrote the other mode")
            }
        }

        await runTest("temporaryTranslationNeverChangesHistoryOrAudio") {
            let f = try RecordingFixture(root, keep: 1, translationReady: true)
            let recording = f.pipeline()
            try await f.record(recording)
            _ = try await recording.finishAndPolish()
            let entry = try f.diskEntry()
            try f.verifyAudio(entry)
            let pending = f.pipeline()
            try await f.record(pending)
            await pending.cancel(keepingAudio: true)
            let before = try f.snapshot()
            for outcome in ["success", "fail", "cancel", "skip", "empty"] {
                let gate = TestGate()
                defer { Task { await gate.open() } }
                let progress = Flag()
                let pipe = f.pipeline { raw, app, history, mode, publish in
                    try expect(raw == entry.rawText && raw != entry.preferredText && app == "Echo" &&
                               history == nil && mode == .translateToEnglish, "temporary request used the wrong source")
                    publish?(PolishProgress(generatedChars: 1, totalSourceChars: 2, previewText: "O",
                                            chunkCount: 1, completedChunks: 0))
                    if outcome == "cancel" { await gate.wait() }
                    if outcome == "fail" { throw URLError(.timedOut) }
                    return PolishResult(text: outcome == "empty" ? "\n " : "Offline", latencyMs: 1, skipped: outcome == "skip")
                }
                let task = Task { try await pipe.translateEntry(entry) { _ in progress.set() } }
                if outcome == "cancel" {
                    try await eventually("temporary translation did not start") { await gate.waiting }
                    task.cancel()
                    await gate.open()
                }
                if outcome == "success" {
                    let text = try await task.value
                    try expect(text == "Offline", "wrong temporary translation")
                } else {
                    let error = try await expectedFailure { try await task.value }
                    switch (outcome, error) {
                    case ("cancel", is CancellationError), ("skip", PipelineFailure.translationSkipped),
                         ("empty", PipelineFailure.emptyTranslation): break
                    case ("fail", let failure as URLError) where failure.code == .timedOut: break
                    default: throw TestFailure(description: "wrong temporary translation error")
                    }
                }
                try expect(progress.isSet, "translation progress was not forwarded")
                try expect(try f.snapshot() == before, "temporary translation changed JSONL or WAV files")
            }
            for invalid in [HistoryEntry(rawText: " \n"), HistoryEntry(rawText: "失败", status: .asrFailed)] {
                let error = try await expectedFailure { try await recording.translateEntry(invalid) }
                try expect(error.localizedDescription.contains("没有可翻译"), "invalid source translated")
            }
            try expect(try f.snapshot() == before, "invalid temporary request changed files")
        }
    }

    private func contextLeakPipelineTests() async {
        func fixture() throws -> RecordingFixture {
            var f = try RecordingFixture(root, keep: 1, translationReady: true)
            f.config.llm.chunkPolishThresholdChars = 200
            f.config.llm.chunkTargetChars = 200
            f.config.llm.maxConcurrentChunks = 1
            return f
        }

        func rejected() throws -> ScriptedHTTP {
            try ScriptedHTTP([.reply("FirstDraft"), .reply(LeakFixture.passage + "PrivateAttempt", sse: true),
                              .reply(LeakFixture.passage + "PrivateRetry")])
        }

        await runTest("contextLeakFailureProtectsPendingAudioAndObeysFallbackMode") {
            for (mode, fallback) in [(OutputMode.polish, true), (.polish, false), (.translateToEnglish, true)] {
                var f = try fixture()
                f.config.fallbackToRawOnPolishError = fallback
                let http = try rejected()
                let pipe = http.pipeline(f, asr: TestASR(text: LeakFixture.source))
                try await f.record(pipe, mode: mode)
                if mode == .polish && fallback {
                    let result = try await pipe.finishAndPolish(outputMode: mode)
                    try expect(result?.usedRawFallback == true && result?.textToOutput == LeakFixture.source &&
                               result?.chunkCount == 2, "expected only an explicit raw fallback")
                } else {
                    let error = try await expectedFailure { try await pipe.finishAndPolish(outputMode: mode) }
                    guard case PolishError.contextLeak = error else { throw TestFailure(description: "wrong failure") }
                }
                let entry = try f.diskEntry()
                let requests = await http.messages
                try expect(requests.count == 3 && entry.status == .polishFailed && entry.outputMode == mode &&
                           entry.rawText == LeakFixture.source && entry.polishedText == nil && entry.polishLatencyMs == nil,
                           "leak treated as a successful draft or retried too many times")
                try expect(entry.errorMessage == PolishError.contextLeak.localizedDescription &&
                           entry.errorMessage?.contains(LeakFixture.passage) == false, "unsafe error description")
                let disk = try String(contentsOf: f.file, encoding: .utf8)
                for marker in ["FirstDraft", "PrivateAttempt", "PrivateRetry"] {
                    try expect(!disk.contains(marker), "discarded model output persisted")
                }
                try f.verifyAudio(entry)
            }
        }

        await runTest("contextLeakManualRetryPreservesEarlierSuccessfulDraft") {
            let f = try fixture()
            let recording = f.pipeline(asr: TestASR(text: LeakFixture.source)) { _, _, _, _, _ in
                PolishResult(text: "原有成功稿", latencyMs: 3)
            }
            try await f.record(recording)
            _ = try await recording.finishAndPolish()
            let entry = try f.diskEntry()
            let before = try f.snapshot()
            let http = try rejected()
            let retry = http.pipeline(f)
            let error = try await expectedFailure { try await retry.retryPolish(entry: entry) }
            guard case PolishError.contextLeak = error else { throw TestFailure(description: "lost leak failure") }
            let requests = await http.messages
            try expect(try requests.count == 3 && f.snapshot() == before && entry.polishedText == "原有成功稿",
                       "failed manual retry touched a successful draft or WAV")
        }

        await runTest("contextLeakCancellationDuringRetryLeavesOnlyRawDraft") {
            let f = try fixture()
            let http = ControlledHTTP()
            let pipe = http.pipeline(f, asr: TestASR(text: LeakFixture.source))
            try await f.record(pipe)
            let task = Task { try await pipe.finishAndPolish() }
            defer { task.cancel() }
            try await eventually("first chunk not running") { http.active == ["甲"] }
            http.complete("甲")
            try await eventually("second chunk not running") { http.active == ["乙"] }
            http.complete("乙", reply: LeakFixture.passage)
            try await eventually("missing safe retry") { http.count == 3 && http.active == ["乙"] }
            guard let retry = http.continuation(for: "乙") else { throw TestFailure(description: "missing retry stream") }
            let before = try f.snapshot()
            task.cancel()
            try await eventually("cancel did not close the retry reader") { http.active.isEmpty }
            let late = #"data: {"choices":[{"delta":{"content":"LateResult"}}]}"# + "\ndata: [DONE]\n"
            guard case .terminated = retry.yield(Data(late.utf8)) else {
                throw TestFailure(description: "cancelled retry still accepted output")
            }
            let error = try await expectedFailure { try await task.value }
            let entry = try f.diskEntry()
            try expect(error is CancellationError && http.count == 3 && entry.status == .rawSaved &&
                       entry.polishedText == nil && entry.errorMessage == nil, "cancelled retry committed output")
            try expect(try f.snapshot() == before, "cancelled retry changed JSONL or WAV")
            try f.verifyAudio(entry)
        }
    }

    private func inferencePipelineTests() async {
        let config = ASRConfig(provider: "dashscope-inference", apiKey: "fixture")

        await runTest("inferencePipelineProtectsPendingOnUncertainFirstSend") {
            for hasText in [true, false] {
                var f = try RecordingFixture(root)
                f.config.asr = config
                let gate = TestGate()
                defer { Task { await gate.open() } }
                let old = TestSocket { socket, frame in
                    if case .run = frame { socket.event("task-started") }
                    if case .binary = frame {
                        if hasText { socket.result(#"{"text":"原文","stash":{"text":"草稿"}}"#) }
                        await gate.wait()
                    }
                }
                let next = TestSocket { socket, frame in
                    if case .run = frame { socket.event("task-started") }
                    if case .end = frame { socket.event("task-finished") }
                }
                let client = SocketPlan(old, next).client(config: config)
                let pipe = f.pipeline(client: client)
                try await f.record(pipe)
                try await eventually("first binary send not suspended") { await gate.waiting }
                if hasText {
                    try await eventually("initial draft missing") { await client.currentLiveCharCount == 4 }
                }
                let before = await client.currentDiagnostics
                try expect(before.sentAudioBytes == 0, "first send completed before disconnect")
                old.disconnect()
                try await eventually("in-flight frame not replayed") { next.frames.count == 2 }
                await gate.open()
                do {
                    let completion = try await pipe.finishAndPolish(skipPolish: true)
                    try expect(hasText && completion?.entry.asrWarning != nil, "lost reconnect warning")
                } catch PipelineFailure.asrFailed {
                    try expect(!hasText, "text reconnect treated as failure")
                }
                let result = try await client.finish()
                let d = result.diagnostics
                try expect(d.reconnectedAfterAudio == hasText && result.serverConfirmedFinish &&
                           d.reconnects == 1 && d.sentAudioBytes == f.pcm.count && result.droppedAudioBytes == 0 &&
                           next.frames == [.run(next.taskID), .binary(f.pcm), .binaryPadding, .end(next.taskID)],
                           "retry lost head, double counted stale send or certified uncertain audio")
                let saved = try f.diskEntry()
                try expect(saved.rawText == (hasText ? "原文草稿" : "") && saved.status == (hasText ? .completed : .asrFailed) &&
                           saved.errorMessage != nil && (saved.asrWarning != nil) == hasText, "incorrect persisted retry state")
                try f.verifyAudio(saved)
            }
        }

        await runTest("inferenceTaskFailureProtectsDraftAndRedactsHistory") {
            for hasText in [true, false] {
                var f = try RecordingFixture(root)
                f.config.asr = config
                let socket = TestSocket { socket, frame in
                    if case .run = frame { socket.event("task-started") }
                    if case .end(let id) = frame {
                        if hasText { socket.result(#"{"text":"已有","stash":{"text":"草稿"}}"#) }
                        socket.inject("""
                        {"header":{"task_id":"\(id)","event":"task-failed","error_code":"private-code",
                                   "error_message":"private-hotword fixture"}}
                        """)
                    }
                }
                let plan = SocketPlan(socket)
                let client = plan.client(config: config)
                let pipe = f.pipeline(client: client)
                try await f.record(pipe)
                do {
                    let completion = try await pipe.finishAndPolish(skipPolish: true)
                    try expect(hasText && completion?.entry.asrWarning != nil, "task failure unexpectedly succeeded")
                } catch PipelineFailure.asrFailed(let message) {
                    try expect(!hasText && message == "ASR 服务端报错：上游语音服务返回错误", "unsafe task failure message")
                }
                let saved = try f.diskEntry()
                let d = await client.currentDiagnostics
                try expect(saved.status == (hasText ? .completed : .asrFailed) && d.endReason == .serverError &&
                           saved.rawText == (hasText ? "已有草稿" : "") && saved.errorMessage != nil &&
                           (saved.asrWarning != nil) == hasText && plan.opened == 1, "server error state lost")
                let output = try String(contentsOf: f.file, encoding: .utf8) + plan.log
                try expect(!output.contains("private-code") && !output.contains("private-hotword") &&
                           !output.contains("fixture") && !plan.log.contains("已有"), "private ASR data leaked")
                try f.verifyAudio(saved)
            }
        }
    }

    func recordingPipelineTests() async {
        await inferencePipelineTests()
        await translationPipelineTests()
        await contextLeakPipelineTests()
        await runTest("pipelineLatencyUsesThisRecordingsASRAndLLMCounts") {
            let f = try RecordingFixture(root)
            let latency = RecordingLatency()
            let pipe = f.pipeline(asr: TestASR(reconnects: 2)) { raw, _, _, _, _ in
                PolishResult(text: raw, latencyMs: 790, chunkCount: 3)
            }
            try await f.record(pipe)
            let result = try await pipe.finishAndPolish(captureInterrupted: false, latency: latency)
            let line = latency.finish(.ok)?.line
            try expect(result?.chunkCount == 3 && line?.contains("asr=1ms | llm=790ms | reconnect=2 | chunks=3 | asr_end=confirmed") == true,
                       "lost reconnects or actual chunk count")
            try expect(!FileManager.default.fileExists(atPath: EchoPaths.latencyLogURL.path),
                       "pipeline wrote an App-only log")
        }

        await runTest("injectedRecordingAndRetry") {
            let recordings = root.appendingPathComponent("injected-recordings")
            let history = HistoryStore(fileURL: root.appendingPathComponent("entries.jsonl"), recordingsDir: recordings)
            let config = EchoConfig(vocabPath: root.appendingPathComponent("pipeline-vocab.txt").path)
            let glossary = "Echo\nSwfit -> Swift"
            try Data(glossary.utf8).write(to: config.resolvedVocabURL)
            let receivedVocab = Flag()
            let pipeline = RecordingPipeline(
                config: config, historyStore: history, recordingsDirectory: recordings,
                asrFactory: { _, vocab, _, _ in
                    if vocab == Vocab.parse(glossary) { receivedVocab.set() }
                    return TestASR()
                },
                polisherFactory: { _, _ in
                    { raw, app, _, _, _ in PolishResult(text: raw + (app ?? ""), latencyMs: 1) }
                }
            )
            try await pipeline.start(activeApp: "Echo")
            let pcm = Data(repeating: 0, count: 320)
            await pipeline.appendAudio(pcm)
            guard let result = try await pipeline.finishAndPolish() else {
                throw TestFailure(description: "expected injected result")
            }
            try expect(receivedVocab.isSet, "ASR factory did not receive the complete vocabulary")
            try expect(result.textToOutput == "离线Echo", "injected polisher was not called")
            let wav = recordings.appendingPathComponent(result.entry.id + ".wav")
            try expect(try AudioFormat.readPCM16(from: wav) == pcm, "recording directory injection failed")
            let updated = try await RecordingPipeline.retryPolish(
                entry: result.entry, config: config, historyStore: history,
                polisherFactory: { _, _ in
                    { raw, _, _, _, _ in PolishResult(text: raw + "重试", latencyMs: 2) }
                }
            )
            try expect(updated.polishedText == "离线重试", "retry did not use injected polisher")
            let reopened = HistoryStore(fileURL: root.appendingPathComponent("entries.jsonl"), recordingsDir: recordings)
            try expect(reopened.recent().first?.preferredText == "离线重试", "retry not saved")
        }

        await runTest("pipelinePublicStartRejectsMissingKeyAndCleansRecording") {
            var f = try RecordingFixture(root)
            f.config.asr.apiKeyEnv = "ECHO_UNSET_\(UUID())"
            let pipe = RecordingPipeline(config: f.config, historyStore: f.store)
            for _ in 0..<2 {
                let error = try await expectedFailure { try await pipe.start(activeApp: "Echo") }
                guard case ASRError.missingAPIKey(let env) = error else {
                    throw TestFailure(description: "failed start left a busy pipeline or lost its error")
                }
                try expect(env == f.config.asr.apiKeyEnv, "wrong missing key hint")
                try expect(try f.wavs().isEmpty && f.store.recent().isEmpty, "failed start left an empty draft")
            }
        }

        await runTest("pipelinePublicRetryFailsBeforeTransportWithoutCredentials") {
            var f = try RecordingFixture(root)
            f.config.llm.apiKeyEnv = "ECHO_UNSET_\(UUID())"
            let entry = HistoryEntry(rawText: "保留这份原文")
            try f.store.upsert(entry)
            let error = try await expectedFailure {
                try await RecordingPipeline.retryPolish(entry: entry, config: f.config, historyStore: f.store)
            }
            guard case PolishError.missingAPIKey(let env) = error else {
                throw TestFailure(description: "missing polish key was not reported")
            }
            let disk = try f.diskEntry()
            try expect(env == f.config.llm.apiKeyEnv && disk.errorMessage == error.localizedDescription, "missing retry hint")
            try expect(disk.status == .polishFailed && disk.preferredText == entry.rawText, "lost raw draft after retry")
        }

        await runTest("pipelinePublishesBaseNameAndOrderedProgress") {
            let f = try RecordingFixture(root)
            let rawSaved = Flag()
            let progressed = Flag()
            let progress = PolishProgress(generatedChars: 1, totalSourceChars: 2, previewText: "离",
                                          chunkCount: 1, completedChunks: 0)
            let pipe = f.pipeline { raw, app, _, _, publish in
                try expect(app == "Echo", "window title reached polisher")
                publish?(progress)
                return PolishResult(text: raw + "。", latencyMs: 2)
            }
            try await f.record(pipe)
            let duplicate = try await expectedFailure { try await pipe.start(activeApp: "other") }
            try expect(duplicate.localizedDescription == "录音尚未结束", "second start replaced active pipeline")
            let window = sampleWindow()
            let result = try await pipe.finishAndPolish(captureInterrupted: false, startWindow: window, stopWindow: window) { stage in
                if case .rawSaved(let entry) = stage, entry.trustedAppName == "Echo" { rawSaved.set() }
                if case .polishing(let value) = stage, rawSaved.isSet, value == progress { progressed.set() }
            }
            try expect(progressed.isSet && result?.textToOutput == "离线。", "missing or out-of-order progress")
            try expect(try f.diskEntry().trustedAppName == "Echo", "lost app provenance")
        }

        await runTest("automaticFinishOmitsBothAppFallbackAndWindowHistoryFromFirstSave") {
            let f = try RecordingFixture(root, keep: 5)
            let window = sampleWindow()
            let first = f.pipeline { _, _, _, _, _ in PolishResult(text: "EarlierDraft", latencyMs: 1) }
            try await f.record(first)
            _ = try await first.finishAndPolish(captureInterrupted: false, startWindow: window, stopWindow: window)

            for stop in [nil, window] {
                let finishedASR = Flag(), isolatedDraft = Flag()
                let pipe = f.pipeline(asr: TestASR(onFinish: { finishedASR.set() })) { raw, app, history, _, _ in
                    let saved = try f.diskEntry()
                    try expect(saved.status == .rawSaved && saved.activeApp == nil && saved.disableRecentHistory == true,
                               "raw save retained context")
                    try expect(app == nil && history == nil, "automatic polish received private context")
                    return PolishResult(text: "AutomaticDraft", latencyMs: 1)
                }
                try await f.record(pipe)
                let completion = try await pipe.finishAndPolish(captureInterrupted: false, startWindow: window,
                                                                stopWindow: stop, omitContextAndRecentHistory: true) { stage in
                    if case .rawSaved(let entry) = stage, entry.activeApp == nil,
                       entry.disableRecentHistory == true { isolatedDraft.set() }
                }
                let saved = try f.diskEntry()
                try expect(finishedASR.isSet && isolatedDraft.isSet && completion?.textToOutput == "AutomaticDraft",
                           "missing ASR, raw save or isolated polish")
                try expect(saved.activeApp == nil && saved.disableRecentHistory == true &&
                           saved.durationSeconds == Double(f.pcm.count) / Double(AudioFormat.bytesPerSecond),
                           "completion restored context or changed WAV duration")
                try f.verifyAudio(saved)
            }
            let next = f.pipeline { raw, app, history, _, _ in
                try expect(app == "Echo" && history == "EarlierDraft", "automatic draft associated with next window")
                return PolishResult(text: raw, latencyMs: 1)
            }
            try await f.record(next)
            let result = try await next.finishAndPolish(captureInterrupted: false, startWindow: window, stopWindow: window)
            try expect(result?.entry.status == .completed, "unexpected fallback on manual stop")
        }

        await runTest("pipelineOnlyInjectsHistoryForTheSameLiveWindowOnFirstPolish") {
            var f = try RecordingFixture(root, translationReady: true)
            f.config.llm.minCharsToPolish = 0
            let log = RequestLog()
            let window = sampleWindow()
            func record(_ start: WindowSnapshot?, _ stop: WindowSnapshot, mode: OutputMode = .polish,
                        store: HistoryStore? = nil) async throws -> HistoryEntry {
                let pipe = log.pipeline(f, store: store)
                try await f.record(pipe, mode: mode)
                let result = try await pipe.finishAndPolish(outputMode: mode, captureInterrupted: false,
                                                            startWindow: start, stopWindow: stop)
                guard let entry = result?.entry, entry.status == .completed, entry.trustedAppName == "Echo" else {
                    throw TestFailure(description: "failed recording or missing trusted name")
                }
                return entry
            }
            _ = try await record(window, window)
            let next = try await record(sampleWindow(" FixtureRoom "), window)
            let pipe = log.pipeline(f)
            _ = try await pipe.retryPolish(entry: next)
            _ = try await pipe.translateEntry(next)
            let english = try await record(window, window, mode: .translateToEnglish)
            _ = try await pipe.retryPolish(entry: english)
            let other = sampleWindow("OtherRoom")
            _ = try await record(other, other)
            _ = try await record(window, window, store: HistoryStore(fileURL: f.file, recordingsDir: f.recordings))
            let bodies = await log.bodies
            try expect(bodies.count == 8, "unexpected LLM request count")
            for (index, body) in bodies.enumerated() {
                let label = (3...5).contains(index) ? "Active app context: Echo" : "当前输入场景（前台应用）：Echo"
                try expect(body.contains(label) && !body.contains("FixtureRoom") && !body.contains("OtherRoom") &&
                           !body.contains("test.echo"), "wrong app or private window data in HTTP body")
                try expect(body.contains("<recent_history>") == (index == 1) && body.contains("FixtureDraft") == (index == 1),
                           "wrong history on request \(index)")
            }
            let disk = try String(contentsOf: f.file, encoding: .utf8)
            try expect(!disk.contains("FixtureRoom") && !disk.contains("OtherRoom") && !disk.contains("test.echo"),
                       "window session leaked to JSONL")
        }

        await runTest("sameTitleWindowsOnlyInjectTheirOwnDrafts") {
            var f = try RecordingFixture(root, translationReady: true)
            f.config.llm.minCharsToPolish = 0
            let a = UUID(), b = UUID()
            let http = try ScriptedHTTP([.reply("DraftA"), .reply("DraftB"), .reply("NextA"), .reply("NextB")])
            for token in [a, b, a, b] {
                let pipe = http.pipeline(f)
                try await f.record(pipe)
                let result = try await pipe.finishAndPolish(captureInterrupted: false,
                                                            startWindow: sampleWindow(windowToken: token),
                                                            stopWindow: sampleWindow(windowToken: token))
                try expect(result?.entry.status == .completed, "window fixture fell back")
            }
            let requests = await http.messages
            try expect(requests.count == 4, "unexpected window request count")
            let disk = try String(contentsOf: f.file, encoding: .utf8)
            for (index, messages) in requests.enumerated() {
                let user = messages[1]["content"] ?? ""
                try expect(user.contains("<recent_history>") == (index >= 2) &&
                           user.contains("DraftA") == (index == 2) && user.contains("DraftB") == (index == 3) &&
                           !user.contains("NextA"), "same-title windows shared a draft")
                for token in [a, b] {
                    try expect(!user.contains(token.uuidString) && !disk.contains(token.uuidString), "window token escaped")
                }
            }
        }

        await runTest("manualRewriteCannotInheritAutomaticWindowBinding") {
            let f = try RecordingFixture(root)
            let window = sampleWindow()
            let first = f.pipeline()
            try await f.record(first)
            guard let original = try await first.finishAndPolish(captureInterrupted: false, startWindow: window,
                                                                 stopWindow: window)?.entry else {
                throw TestFailure(description: "missing initial recording")
            }
            let retry = f.pipeline { _, _, history, _, _ in
                try expect(history == nil, "manual rewrite received recent history")
                return PolishResult(text: "ManualDraft", latencyMs: 1)
            }
            let updated = try await retry.retryPolish(entry: original)
            try expect(updated.polishedText == "ManualDraft", "retry did not commit")
            let next = f.pipeline { raw, _, history, _, _ in
                try expect(history == nil, "manual rewrite inherited automatic binding")
                return PolishResult(text: raw + "。", latencyMs: 1)
            }
            try await f.record(next)
            let result = try await next.finishAndPolish(captureInterrupted: false, startWindow: window, stopWindow: window)
            try expect(result?.entry.status == .completed, "unexpected fallback")
        }

        await runTest("manualRewriteDisablesHistoryAcrossStores") {
            var f = try RecordingFixture(root, translationReady: true)
            f.config.llm.minCharsToPolish = 0
            let window = sampleWindow()
            let http = try ScriptedHTTP([.reply("AutomaticDraft"), .reply("ManualDraft"), .reply("NextDraft")])
            let first = http.pipeline(f)
            try await f.record(first)
            _ = try await first.finishAndPolish(captureInterrupted: false, startWindow: window, stopWindow: window)

            let other = HistoryStore(fileURL: f.file, recordingsDir: f.recordings)
            guard let original = other.recent().first, original.polishedText == "AutomaticDraft",
                  original.disableRecentHistory != true else { throw TestFailure(description: "invalid automatic draft") }
            let updated = try await http.pipeline(f, store: other).retryPolish(entry: original)
            try expect(updated.polishedText == "ManualDraft" && updated.disableRecentHistory == true,
                       "successful manual rewrite did not persist its history policy")
            try expect(f.store.recent().first?.polishedText == "AutomaticDraft", "stores did not start with independent caches")

            let next = http.pipeline(f)
            try await f.record(next)
            let result = try await next.finishAndPolish(captureInterrupted: false, startWindow: window, stopWindow: window)
            let reloaded = f.store.recent().first { $0.id == original.id }
            try expect(result?.entry.polishedText == "NextDraft" && reloaded?.polishedText == "ManualDraft" &&
                       reloaded?.disableRecentHistory == true, "writer did not merge the other store's update")
            let requests = await http.messages
            try expect(requests.count == 3 && requests.allSatisfy {
                guard let user = $0[1]["content"] else { return false }
                return !user.contains("<recent_history>") && !user.contains("ManualDraft")
            }, "a manual rewrite reused another process's live binding")
        }

        await runTest("legacyHistoryRedactsPartialHTTPTranscriptEchoWithoutSendingLabel") {
            let f = try RecordingFixture(root, translationReady: true)
            let row = #"{"id":"old","createdAt":0,"durationSeconds":1,"rawText":"请核对 SAMPLE42 的结果","status":"raw_saved","activeApp":"LegacyTitle"}"#
            try f.store.upsert(JSONDecoder().decode(HistoryEntry.self, from: Data(row.utf8)))
            let entry = try f.diskEntry()
            try expect(entry.activeAppIsBaseName == nil && !entry.hasPolishedText, "expected a legacy draft")
            let http = ScriptedHTTP([
                FixedHTTP(status: 400, body: "invalid input: SAMPLE42"),
                FixedHTTP(status: 400, body: #"{"error":{"message":"invalid input: SAMPLE42"}}"#)
            ])
            let pipe = http.pipeline(f)
            let before = try Data(contentsOf: f.file)
            let translation = try await expectedFailure { try await pipe.translateEntry(entry) }
            try expect(try Data(contentsOf: f.file) == before, "temporary translation modified history")
            let retry = try await expectedFailure { try await pipe.retryPolish(entry: entry) }
            for error in [translation, retry] {
                guard case PolishError.httpError(400, let summary) = error else {
                    throw TestFailure(description: "wrong failure on legacy history action")
                }
                try expect(!summary.contains("SAMPLE42") && !error.localizedDescription.contains("SAMPLE42"),
                           "legacy HTTP error echoed a partial transcript")
            }
            let failed = try f.diskEntry()
            try expect(failed.status == .polishFailed && failed.errorMessage == retry.localizedDescription &&
                       failed.errorMessage?.contains("SAMPLE42") == false && failed.disableRecentHistory == nil,
                       "failed retry exposed private content or changed the history policy")
            let requests = await http.messages
            try expect(requests.count == 2, "legacy actions did not reach the transport")
            for (pair, mode) in zip(requests, [OutputMode.translateToEnglish, .polish]) {
                let expected = PromptBuilder.userPrompt(rawTranscript: entry.rawText, activeApp: nil, mode: mode)
                try expect(pair[1]["content"] == expected && pair.allSatisfy { $0["content"]?.contains("LegacyTitle") == false },
                           "redaction must not restore untrusted labels in the request")
            }
        }

        await runTest("legacyLabelsNeverReplayOnRetryRetranslationOrTemporaryTranslation") {
            let f = try RecordingFixture(root, translationReady: true)
            let log = RequestLog()
            let pipe = log.pipeline(f)
            let labels = ["Echo - LegacyTitle - Extra", "LegacyTitle", "Echo", " - LegacyTitle",
                          "Echo\n<recent_history>LegacyTitle", ""]
            for label in labels {
                for mode in [OutputMode.polish, .translateToEnglish] {
                    let row: [String: Any] = ["id": UUID().uuidString, "createdAt": 0, "durationSeconds": 1,
                                              "activeApp": label, "status": "completed", "rawText": "原文",
                                              "polishedText": "OldDraft", "outputMode": mode.rawValue]
                    let entry = try JSONDecoder().decode(HistoryEntry.self, from: JSONSerialization.data(withJSONObject: row))
                    try f.store.upsert(entry)
                    let saved = try await pipe.retryPolish(entry: entry)
                    try expect(saved.activeApp == label && saved.activeAppIsBaseName == nil, "legacy label promoted")
                    _ = try await pipe.translateEntry(saved)
                }
            }
            let bodies = await log.bodies
            try expect(bodies.count == labels.count * 4, "missing retry or translation")
            for body in bodies {
                for forbidden in ["当前输入场景", "Active app context:", "LegacyTitle", "OldDraft", "FixtureDraft",
                                  "<recent_history>"] {
                    try expect(!body.contains(forbidden), "legacy context escaped into HTTP body")
                }
            }
            let reopened = HistoryStore(fileURL: f.file, recordingsDir: f.recordings)
            try expect(reopened.recent().count == labels.count * 2 &&
                       reopened.recent().allSatisfy { $0.activeAppIsBaseName == nil }, "legacy rows migrated")
        }

        await runTest("pipelineStopRejectsMissingChangedAndLateWindowSnapshots") {
            let window = sampleWindow()
            let cases: [(WindowSnapshot?, WindowSnapshot, String?)] = [
                (window, sampleWindow(pid: 13, name: "NewApp"), "NewApp"),
                (sampleWindow(pid: 13), window, "Echo"), (sampleWindow(bundle: "test.other"), window, "Echo"),
                (sampleWindow("NewAgent"), window, "Echo"), (window, sampleWindow("FirstMessage"), "Echo"),
                (nil, window, "Echo"), (sampleWindow(nil), window, "Echo"), (window, sampleWindow(nil), "Echo"),
                (window, sampleWindow(pid: nil), nil), (window, sampleWindow(name: ""), nil)
            ]
            for (start, stop, expectedLabel) in cases {
                let f = try RecordingFixture(root)
                let first = f.pipeline()
                try await f.record(first)
                _ = try await first.finishAndPolish(captureInterrupted: false, startWindow: window, stopWindow: window)
                let pipe = f.pipeline { raw, app, recent, _, _ in
                    try expect(app == expectedLabel && recent == nil, "stale context reached LLM")
                    return PolishResult(text: raw + "。", latencyMs: 1)
                }
                try await f.record(pipe)
                let result = try await pipe.finishAndPolish(captureInterrupted: false, startWindow: start, stopWindow: stop)
                guard let saved = result?.entry, saved.status == .completed else { throw TestFailure(description: "polish failed") }
                try expect(saved.activeApp == expectedLabel && saved.disableRecentHistory == true,
                           "wrong stop label or history policy")
                let reopened = HistoryStore(fileURL: f.file, recordingsDir: f.recordings)
                guard let draft = reopened.recent().first(where: { $0.id == saved.id }) else {
                    throw TestFailure(description: "missing disk entry")
                }
                let retry = try await RecordingPipeline.retryPolish(
                    entry: draft, config: f.config, historyStore: reopened,
                    polisherFactory: { _, _ in { raw, app, recent, _, _ in
                        try expect(app == expectedLabel && recent == nil, "retry leaked old app history")
                        return PolishResult(text: raw + "重试", latencyMs: 2)
                    } })
                try expect(retry.polishedText == "离线重试" && retry.disableRecentHistory == true,
                           "retry lost the saved history policy")
            }
        }

        await runTest("failedAndLLMDisabledRecordingsNeverPersistWindowData") {
            for failed in [true, false] {
                var f = try RecordingFixture(root)
                f.config.llm.enabled = false
                let asr = TestASR(onFinish: { if failed { throw URLError(.notConnectedToInternet) } })
                let pipe = f.pipeline(asr: asr)
                let window = sampleWindow("FixtureRoom - Hidden")
                try await f.record(pipe)
                do {
                    _ = try await pipe.finishAndPolish(captureInterrupted: false, startWindow: window, stopWindow: window)
                } catch PipelineFailure.asrFailed where failed {}
                let disk = try String(contentsOf: f.file, encoding: .utf8)
                let entry = try f.diskEntry()
                try expect(!disk.contains("FixtureRoom") && !disk.contains("Hidden") && !disk.contains("test.echo") &&
                           entry.activeApp == "Echo" && entry.activeAppIsBaseName == true &&
                           entry.status == (failed ? .asrFailed : .completed) && entry.polishedText == nil,
                           "failure or pass-through persisted private context")
            }
        }

        await runTest("pipelineDefaultsToHistoryStoreRecordingDirectory") {
            let f = try RecordingFixture(root, keep: 1)
            let pipe = RecordingPipeline(
                config: f.config, historyStore: f.store,
                asrFactory: { _, _, _, _ in TestASR() },
                polisherFactory: { _, _ in { raw, _, _, _, _ in PolishResult(text: raw, latencyMs: 0) } }
            )
            try await f.record(pipe)
            _ = try await pipe.finishAndPolish(skipPolish: true)
            let saved = try f.diskEntry()
            let wav = f.recordings.appendingPathComponent(saved.id + ".wav")
            try expect(saved.audioPath == wav.path, "replay escaped its isolated store")
            try f.verifyAudio(saved)
        }

        await runTest("pipelineRetrySessionDoesNotStartRecording") {
            let f = try RecordingFixture(root)
            let started = Flag()
            let pipe = f.pipeline(asr: TestASR(started: started))
            let entry = HistoryEntry(rawText: "原文")
            try f.store.upsert(entry)
            let updated = try await pipe.retryPolish(entry: entry)
            try expect(updated.preferredText == "原文。", "retry used the wrong polisher")
            try expect(!started.isSet && !FileManager.default.fileExists(atPath: f.recordings.path),
                       "history retry started a recording")
        }

        await runTest("pipelineSynchronousTerminationFlush") {
            let f = try RecordingFixture(root)
            let pipe = f.pipeline()
            try await f.record(pipe)
            let tail = Data([5, 6])
            await pipe.appendAudio(tail)
            guard let wav = try f.wavs().first else { throw TestFailure(description: "no active recording") }
            // No await or actor hop between termination and the strict WAV read.
            try pipe.flushActiveWAVForTermination()
            try expect(try AudioFormat.readPCM16(from: wav) == f.pcm + tail, "termination lost the final PCM")
            try pipe.flushActiveWAVForTermination()
            let attrs = try FileManager.default.attributesOfItem(atPath: f.pending.path)
            try expect(attrs[.posixPermissions] as? Int == 0o700, "pending directory must be private")
            try await f.completeAfterRestart(protecting: wav, expected: f.pcm + tail)
            await pipe.cancel(keepingAudio: true)
            try expect(try AudioFormat.readPCM16(from: wav) == f.pcm + tail, "cleanup deleted terminated WAV")
        }

        await runTest("pipelineCaptureInterruptionKeepsAudioEvenWithConfirmedSilence") {
            for text in ["", "中断前的原文"] {
                let f = try RecordingFixture(root)
                let called = Flag()
                let pipe = f.pipeline(asr: TestASR(text: text)) { _, _, _, _, _ in
                    called.set()
                    return PolishResult(text: "unexpected", latencyMs: 0)
                }
                try await f.record(pipe)
                if text.isEmpty {
                    let error = try await expectedFailure { try await pipe.finishAndPolish(captureInterrupted: true) }
                    try expect(error.localizedDescription.contains("采集中断"), "missing interruption reason")
                } else {
                    let result = try await pipe.finishAndPolish(captureInterrupted: true)
                    try expect(result?.entry.asrWarning?.contains("采集中断") == true, "missing capture warning")
                }
                let saved = try f.diskEntry()
                try expect(saved.rawText == text && !called.isSet, "interrupted draft changed")
                try expect(saved.status == (text.isEmpty ? .asrFailed : .completed), "incorrect interrupted status")
                try f.store.upsert(HistoryEntry(rawText: "next"))
                try f.verifyAudio(saved)
            }
        }

        await runTest("pipelineWAVCloseFailureSurvivesRetryAndZeroRetention") {
            let f = try RecordingFixture(root)
            let pipe = RecordingPipeline(
                config: f.config, historyStore: f.store,
                makeWriter: { url in
                    // A read-only handle cannot rewrite the WAV header on close.
                    try Data([1, 2]).write(to: url)
                    return try WAVWriter(url: url, handle: FileHandle(forReadingFrom: url))
                },
                asrFactory: { _, _, _, _ in TestASR() },
                polisherFactory: { _, _ in { _, _, _, _, _ in throw TestFailure(description: "polished damaged audio") } }
            )
            try await pipe.start(activeApp: "Echo")
            let failure = try await expectedFailure { try await pipe.finishAndPolish() }
            let draft = try f.diskEntry()
            try expect(failure is AudioError && draft.status == .rawSaved && draft.rawText == "离线",
                       "close failure hid ASR draft or was not reported")
            try expect(draft.audioWarning == failure.localizedDescription, "close failure not persisted")
            let wav = f.pending.appendingPathComponent(draft.id + ".wav")
            let updated = try await f.pipeline().retryPolish(entry: draft)
            let disk = try f.diskEntry()
            try expect(updated.status == .completed && disk.polishedText == "离线。", "retry failed")
            try expect(disk.audioWarning == draft.audioWarning && disk.errorMessage == draft.audioWarning,
                       "retry erased WAV warning")
            try expect(disk.audioPath == wav.path, "damaged WAV promoted")
            let reopened = HistoryStore(fileURL: f.file, recordingsDir: f.recordings, limit: 1, keepRecordings: 0)
            try reopened.upsert(HistoryEntry(rawText: "下一条"))
            try expect(try Data(contentsOf: wav) == Data([1, 2]), "zero retention pruned damaged WAV")
        }

        await runTest("pipelineRawSavedOnDiskBeforePolishAndLateCancellation") {
            let f = try RecordingFixture(root)
            let stageSeen = Flag()
            let entered = Signal()
            let release = Signal()
            let pipe = f.pipeline { _, _, _, _, _ in
                await entered.signal()
                await release.wait() // Deliberately ignore Task.cancel() until explicitly released.
                return PolishResult(text: "迟到整理稿", latencyMs: 3)
            }
            try await f.record(pipe)
            let task = Task {
                defer { Task { await entered.signal() } }
                return try await pipe.finishAndPolish { stage in
                    if case .rawSaved(let entry) = stage, entry.status == .rawSaved,
                       (try? f.diskEntry().id) == entry.id {
                        stageSeen.set()
                    }
                }
            }
            await entered.wait()
            defer { Task { await release.signal() } }
            let saved = try f.diskEntry()
            try expect(stageSeen.isSet && saved.status == .rawSaved, "polish started before rawSaved callback")
            try expect(saved.rawText == "离线" && saved.polishedText == nil, "wrong persisted raw transcript")
            try f.verifyAudio(saved)
            task.cancel()
            await release.signal()
            let error = try await expectedFailure { try await task.value }
            try expect(error is CancellationError, "ignored cancellation")
            try expect(try f.diskEntry() == saved, "late finish replaced the raw draft")
            try f.verifyAudio(saved)
        }

        for fails in [false, true] {
            await runTest(fails ? "evictedFirstPolishFailure" : "evictedFirstPolishSuccess") {
                var f = try RecordingFixture(root, keep: 0)
                f.config.historyLimit = 1
                f.config.keepAudioRecordings = 0
                f.store.updateRetention(limit: 1, keepRecordings: 0)
                let entered = Signal()
                let release = Signal()
                let pipe = f.pipeline(asr: TestASR(text: "第一条")) { _, _, _, _, _ in
                    await entered.signal()
                    await release.wait()
                    if fails { throw URLError(.timedOut) }
                    return PolishResult(text: "迟到的第一稿", latencyMs: 3)
                }
                try await f.record(pipe)
                let first = Task {
                    defer { Task { await entered.signal() } }
                    return try await pipe.finishAndPolish()
                }
                await entered.wait()
                defer { Task { await release.signal() } }
                let draft = try f.diskEntry()
                try expect(draft.status == .rawSaved && draft.rawText == "第一条", "first draft not saved")
                let pending = f.pending.appendingPathComponent(draft.id + ".wav")
                // A second store commits another recording with limit 1 and zero audio quota.
                try await f.completeAfterRestart(protecting: pending, expected: f.pcm)
                let newer = try f.diskEntry()
                let before = try Data(contentsOf: f.file)
                try expect(newer.id != draft.id && newer.status == .completed, "second recording did not evict first")
                await release.signal()
                let error = try await expectedFailure { try await first.value }
                try expect(error.localizedDescription.contains("历史写入失败"), "missing conditional update error")
                try expect(try Data(contentsOf: f.file) == before && f.store.recent() == [newer],
                           "late first polish displaced newer history")
                try f.verifyAudio(draft)
            }
        }

        await runTest("pipelinePolishFailureFallbackAndRethrow") {
            for fallback in [true, false] {
                var f = try RecordingFixture(root)
                f.config.fallbackToRawOnPolishError = fallback
                let latency = RecordingLatency()
                let pipe = f.pipeline { _, _, _, _, progress in
                    progress?(PolishProgress(generatedChars: 0, totalSourceChars: 2, previewText: "",
                                             chunkCount: 2, completedChunks: 0))
                    throw URLError(.timedOut)
                }
                try await f.record(pipe)
                if fallback {
                    let result = try await pipe.finishAndPolish(captureInterrupted: false, latency: latency)
                    try expect(result?.chunkCount == 2, "fallback lost chunk count")
                    try expect(result?.usedRawFallback == true && result?.textToOutput == "离线", "missing fallback")
                } else {
                    let error = try await expectedFailure {
                        try await pipe.finishAndPolish(captureInterrupted: false, latency: latency)
                    }
                    try expect((error as? URLError)?.code == .timedOut, "wrong polish error")
                }
                let line = latency.finish(fallback ? .fallback : .failed)?.line
                try expect(line?.contains("chunks=2 | asr_end=confirmed") == true && line?.contains("llm=-") == false,
                           "failed LLM attempt not timed")
                let saved = try f.diskEntry()
                try expect(saved.status == .polishFailed && saved.errorMessage != nil, "polish failure not saved")
                try f.verifyAudio(saved)
            }
        }

        await runTest("pipelineReconnectAndEarlyFinishRetention") {
            for (text, afterAudio, early) in [("完整", false, false), ("", false, false),
                                               ("分段", true, false), ("", false, true), ("提前", false, true)] {
                let f = try RecordingFixture(root, keep: 1)
                let pipe = f.pipeline(asr: TestASR(text: text, confirmed: !early, reconnects: early ? 0 : 1,
                                                  end: early ? .unexpectedFinish : .confirmed, afterAudio: afterAudio))
                try await f.record(pipe)
                if text.isEmpty {
                    let error = try await expectedFailure { try await pipe.finishAndPolish() }
                    try expect(error.localizedDescription == (early ? "识别服务提前结束会话" : "识别连接异常"),
                               "unsafe silence accepted or wrong reason")
                } else {
                    _ = try await pipe.finishAndPolish()
                }
                let saved = try f.diskEntry()
                try expect(saved.status == (text.isEmpty ? .asrFailed : .completed), "wrong draft status")
                if !text.isEmpty && !afterAudio && !early {
                    try expect(saved.asrWarning == nil && saved.audioPath == f.recordings.appendingPathComponent(saved.id + ".wav").path,
                               "complete pre-audio recovery left a draft")
                } else if !text.isEmpty {
                    let reason = early ? "识别服务提前结束会话" : "识别连接异常"
                    try expect(saved.asrWarning == reason + "，转写可能不完整，已保留录音", "lost incomplete warning")
                }
                try f.verifyAudio(saved)
            }
        }

        await runTest("pipelineClassifiesTimeoutAndProtocolWarnings") {
            let cases: [(ASRTerminationReason, Int, String, String)] = [
                (.readyTimeout, 96_000, "识别连接超时，未能发送 96000 字节音频", "识别连接超时，未发送 96000 字节音频"),
                (.drainTimeout, 32, "识别时丢失 32 字节音频", "丢失 32 字节音频"),
                (.drainTimeout, 0, "识别收尾发送超时", "识别收尾发送超时"),
                (.paddingSendTimeout, 0, "识别收尾发送超时", "识别收尾发送超时"),
                (.finishSendTimeout, 0, "识别收尾发送超时", "识别收尾发送超时"),
                (.finishAckTimeout, 0, "服务端未及时确认识别结束", "服务端未及时确认结束"),
                (.protocolError, 0, "识别服务返回异常数据", "识别服务返回异常数据")
            ]
            for (end, dropped, failure, prefix) in cases {
                for text in ["", "已识别"] {
                    let f = try RecordingFixture(root)
                    let pipe = f.pipeline(asr: TestASR(text: text, confirmed: end == .protocolError,
                                                      dropped: dropped, end: end))
                    try await f.record(pipe)
                    if text.isEmpty {
                        let error = try await expectedFailure { try await pipe.finishAndPolish() }
                        try expect(error.localizedDescription == failure, "wrong ASR failure: \(end)")
                    } else {
                        let result = try await pipe.finishAndPolish()
                        try expect(result?.entry.asrWarning == prefix + "，转写可能不完整，已保留录音",
                                   "wrong ASR warning: \(end)")
                    }
                    try f.verifyAudio(f.diskEntry())
                }
            }
        }

        await runTest("pipelineOnlyDeletesConfirmedSilence") {
            let f = try RecordingFixture(root)
            let pipe = f.pipeline(asr: TestASR(text: "  \n"))
            let latency = RecordingLatency()
            try await f.record(pipe)
            let result = try await pipe.finishAndPolish(captureInterrupted: false, latency: latency)
            try expect(latency.finish(.noSpeech)?.line.contains("asr=1ms | llm=- | reconnect=0 | chunks=0 | asr_end=confirmed") == true,
                       "silence lost ASR measurements")
            try expect(result == nil && f.store.recent().isEmpty, "silence produced a history record")
            try expect(try f.wavs().isEmpty, "confirmed silence was retained")
        }

        await runTest("pipelineFailedASRRetainsWAVAndHistory") {
            for asr in [
                TestASR(text: "", confirmed: false),
                TestASR(text: "", dropped: 32),
                TestASR(text: "", transportError: true),
                TestASR(onFinish: { throw URLError(.networkConnectionLost) })
            ] {
                let f = try RecordingFixture(root)
                let pipe = f.pipeline(asr: asr)
                try await f.record(pipe)
                let error = try await expectedFailure { try await pipe.finishAndPolish() }
                let saved = try f.diskEntry()
                try expect(error.localizedDescription == saved.errorMessage &&
                           !error.localizedDescription.contains("录音已留底"), "core error promised persistent recovery")
                try expect(saved.status == .asrFailed && saved.errorMessage != nil && saved.rawText.isEmpty,
                           "ASR failure not persisted")
                try f.store.upsert(HistoryEntry(rawText: "后续记录"))
                try f.verifyAudio(saved)
            }
        }

        await runTest("cancellationAtSilentDiscardBoundaryPreservesClosedWAV") {
            let f = try RecordingFixture(root)
            let writer = try WAVWriter(url: f.pending.appendingPathComponent("silent.wav"))
            writer.append(f.pcm)
            try writer.close()
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try RecordingPipeline.discardSilentRecording(writer)
            }
            let error = try await expectedFailure { try await task.value }
            try expect(error is CancellationError, "discard ignored cancellation")
            try expect(try AudioFormat.readPCM16(from: writer.url) == f.pcm, "cancelled discard lost audio")
        }

        await runTest("stopTimeCaptureLossProtectsWAVAndSuppressesPartialOutput") {
            for recovered in [false, true] {
                for transcript in ["", "中断前的残稿"] {
                    let f = try RecordingFixture(root)
                    let finished = Flag(), polished = Flag()
                    let pipe = f.pipeline(asr: TestASR(text: transcript, onFinish: { finished.set() })) { _, _, _, _, _ in
                        polished.set()
                        return PolishResult(text: "unexpected", latencyMs: 1)
                    }
                    try await pipe.start(activeApp: "Echo")
                    var policy = SilenceAutoStop(startedAt: 0, silenceAutoStopSeconds: 60)
                    let first = recovered ? f.pcm.prefix(2) : f.pcm
                    policy.appendPCM(first, at: 100_000_000)
                    await pipe.appendAudio(first)
                    if recovered {
                        let next = f.pcm.suffix(2)
                        policy.appendPCM(next, at: 5_200_000_000)
                        await pipe.appendAudio(next)
                    }
                    let lost = policy.hasCaptureLoss(at: 5_210_000_000)
                    try expect(lost, "stop lost the interruption")
                    let window = sampleWindow()
                    do {
                        let result = try await pipe.finishAndPolish(captureInterrupted: lost, startWindow: window,
                                                                    stopWindow: window, omitContextAndRecentHistory: lost)
                        try expect(!transcript.isEmpty && result?.textToOutput == "" && result?.entry.asrWarning != nil,
                                   "partial draft offered for output or empty ASR treated as normal")
                    } catch PipelineFailure.asrFailed(let reason) {
                        try expect(transcript.isEmpty && reason.contains("采集中断"), "unexpected ASR failure")
                    }
                    let saved = try f.diskEntry()
                    try expect(finished.isSet && !polished.isSet && saved.rawText == transcript, "wrong ASR or LLM path")
                    try expect(saved.activeApp == nil && saved.disableRecentHistory == true, "lost capture retained context")
                    try expect(saved.status == (transcript.isEmpty ? .asrFailed : .completed), "wrong protection status")
                    try f.verifyAudio(saved)
                }
            }
        }

        await runTest("automaticFinishStillProtectsInterruptedEmptyASR") {
            let f = try RecordingFixture(root)
            let finished = Flag()
            let pipe = f.pipeline(asr: TestASR(text: "", onFinish: { finished.set() }))
            try await f.record(pipe)
            let error = try await expectedFailure {
                try await pipe.finishAndPolish(captureInterrupted: true, omitContextAndRecentHistory: true)
            }
            let saved = try f.diskEntry()
            try expect(finished.isSet && error.localizedDescription.contains("中断") && saved.status == .asrFailed,
                       "lost capture treated as safe silence")
            try expect(saved.activeApp == nil && saved.disableRecentHistory == true, "ASR failure retained context")
            try f.verifyAudio(saved)
        }

        await runTest("pipelineCancellationDuringSendOrASRFinishPreservesWAV") {
            for duringSend in [true, false] {
                let f = try RecordingFixture(root)
                let entered = Signal()
                let finalizing = Signal()
                let release = Signal()
                let cancelled = Flag()
                let senderCancelled = Flag()
                let finishCalled = Flag()
                let asr = TestASR(
                    text: "", reconnects: 2, end: .cancelled,
                    send: { _ in
                        guard duringSend else { return }
                        await entered.signal()
                        await release.wait()
                        if Task.isCancelled { senderCancelled.set() }
                    },
                    onFinish: {
                        finishCalled.set()
                        await entered.signal()
                        // Only explicit ASR cancellation releases this non-cooperative wait.
                        await release.wait()
                        throw CancellationError()
                    },
                    onCancel: {
                        cancelled.set()
                        await release.signal()
                    }
                )
                let pipe = f.pipeline(asr: asr)
                try await f.record(pipe)
                let latency = RecordingLatency()
                let task = Task {
                    try await pipe.finishAndPolish(captureInterrupted: false, latency: latency) { stage in
                        if case .finalizingASR = stage { Task { await finalizing.signal() } }
                    }
                }
                await finalizing.wait()
                await entered.wait()
                task.cancel()
                let error = try await expectedFailure { try await task.value }
                try expect(error is CancellationError && cancelled.isSet, "ASR cancellation did not propagate")
                try expect(latency.finish(.cancelled)?.line.contains("reconnect=2 | chunks=0 | asr_end=cancelled") == true,
                           "ASR cancellation lost diagnostics")
                try expect(finishCalled.isSet == !duringSend, "finish ran after sender cancellation")
                try expect(!duringSend || senderCancelled.isSet, "sender task was not cancelled")
                try expect(f.store.recent().isEmpty && !FileManager.default.fileExists(atPath: f.file.path),
                           "cancellation was recorded as ASR failure")
                try f.store.upsert(HistoryEntry(rawText: "next"))
                guard let wav = try f.wavs().first else { throw TestFailure(description: "cancelled WAV pruned") }
                try expect(try AudioFormat.readPCM16(from: wav) == f.pcm, "cancelled WAV was not finalized")
            }
        }

        await runTest("pipelinePreservesASRServerFailureReason") {
            let f = try RecordingFixture(root)
            let failure = ASRError.serverError(code: "QuotaExceeded", message: "测试配额不足")
            let latency = RecordingLatency()
            let pipe = f.pipeline(asr: TestASR(reconnects: 3, end: .serverError, onFinish: { throw failure }))
            try await f.record(pipe)
            let error = try await expectedFailure {
                try await pipe.finishAndPolish(captureInterrupted: false, latency: latency)
            }
            let line = latency.finish(.failed)!.line
            try expect(line.contains("reconnect=3 | chunks=0 | asr_end=server_error") &&
                       !line.contains("QuotaExceeded") && !line.contains("配额"), "lost retry count or leaked error")
            let saved = try f.diskEntry()
            try expect(saved.status == .asrFailed && saved.errorMessage == failure.localizedDescription,
                       "lost ASR server error in history")
            guard case PipelineFailure.asrFailed(let reason) = error else {
                throw TestFailure(description: "app cannot distinguish persisted ASR failures")
            }
            try expect(reason == failure.localizedDescription && error.localizedDescription == reason,
                       "core ASR failure must contain just the reason")
            try f.verifyAudio(saved)
        }

        await runTest("pipelineIncompleteTranscriptSurvivesPolishAndPruning") {
            for asr in [TestASR(dropped: 16), TestASR(transportError: true), TestASR(confirmed: false)] {
                let f = try RecordingFixture(root)
                let pipe = f.pipeline(asr: asr)
                try await f.record(pipe)
                let result = try await pipe.finishAndPolish()
                try expect(result?.entry.asrWarning?.contains("不完整") == true, "missing ASR warning")
                let saved = try f.diskEntry()
                try expect(saved.status == .completed && saved.asrWarning != nil, "polish erased warning")
                let reopened = HistoryStore(fileURL: f.file, recordingsDir: f.recordings, keepRecordings: 0)
                try reopened.upsert(HistoryEntry(rawText: "next"))
                try f.verifyAudio(saved)
            }
        }

        await runTest("pipelineWAVCreationFailureStopsASR") {
            let f = try RecordingFixture(root)
            try Data([1]).write(to: f.recordings)
            let started = Flag()
            let pipe = f.pipeline(asr: TestASR(started: started))
            let error = try await expectedFailure { try await pipe.start(activeApp: nil) }
            try expect(error is AudioError && !started.isSet, "ASR started without a WAV")
        }

        await runTest("pipelineHistoryFailureStopsPolishAndPrune") {
            let f = try RecordingFixture(root)
            let called = Flag()
            let pipe = f.pipeline { _, _, _, _, _ in
                called.set()
                return PolishResult(text: "不应调用", latencyMs: 0)
            }
            try await f.record(pipe)
            try FileManager.default.createDirectory(at: f.file, withIntermediateDirectories: false)
            let error = try await expectedFailure { try await pipe.finishAndPolish() }
            try expect(error.localizedDescription.contains("历史写入失败") && !called.isSet, "polished unsaved transcript")
            try expect(f.store.recent().isEmpty, "failed save published an entry")
            try FileManager.default.removeItem(at: f.file)
            guard let wav = try f.wavs().first else { throw TestFailure(description: "unsaved WAV deleted") }
            try await f.completeAfterRestart(protecting: wav, expected: f.pcm)
        }

        await runTest("pipelineCompletionSaveFailureIsNotPolishFailure") {
            let f = try RecordingFixture(root)
            let pipe = f.pipeline { _, _, _, _, _ in
                try FileManager.default.moveItem(at: f.file, to: f.file.appendingPathExtension("backup"))
                try FileManager.default.createDirectory(at: f.file, withIntermediateDirectories: false)
                return PolishResult(text: "成功", latencyMs: 1)
            }
            try await f.record(pipe)
            let error = try await expectedFailure { try await pipe.finishAndPolish() }
            try expect(error.localizedDescription.contains("历史写入失败"), "unexpected fallback on history error")
            try expect(f.store.recent().first?.status == .rawSaved, "failed final write mutated raw record")
            try expect(try f.wavs().count == 1, "failed final write pruned WAV")
        }

        await runTest("pipelineCancelCleansOnlyUnfinishedWAV") {
            let f = try RecordingFixture(root)
            let pipe = f.pipeline()
            try await f.record(pipe)
            try f.store.upsert(HistoryEntry(rawText: "other"))
            try expect(try f.wavs().count == 1, "active WAV pruned by unrelated upsert")
            await pipe.cancel()
            try expect(try f.wavs().isEmpty, "cancel did not remove unfinished WAV")
            let empty = try await pipe.finishAndPolish()
            try expect(empty == nil && f.store.recent().count == 1, "cancelled session produced history")
        }

        await runTest("pipelineLocalAudioContinuesWhenNetworkStalls") {
            let f = try RecordingFixture(root)
            let entered = Signal()
            let release = Signal()
            let asr = TestASR(send: { _ in
                await entered.signal()
                await release.wait()
            })
            let pipe = f.pipeline(asr: asr)
            try await f.record(pipe)
            await entered.wait()
            defer { Task { await release.signal() } }
            var pcm = f.pcm
            for i in 0..<105 {
                let chunk = Data([UInt8(i), 0])
                await pipe.appendAudio(chunk)
                pcm.append(chunk)
            }
            guard let wav = try f.wavs().first else { throw TestFailure(description: "missing in-flight WAV") }
            try expect(try AudioFormat.readPCM16AllowingUnfinalizedHeader(from: wav) == pcm, "network blocked disk")
            await release.signal()
            let latency = RecordingLatency()
            let result = try await pipe.finishAndPolish(skipPolish: true, captureInterrupted: false, latency: latency)
            try expect(result?.entry.asrWarning != nil, "feed overflow went unreported")
            try expect(latency.finish(.ok)?.line.contains(" | drop=10 | ") == true, "feed loss absent from log")
            try expect(try AudioFormat.readPCM16(from: wav) == pcm, "local WAV lost queued bytes")
        }

        await runTest("pipelineSuccessfulSkipHonoursZeroRetention") {
            let f = try RecordingFixture(root)
            let pipe = f.pipeline()
            try await f.record(pipe)
            let result = try await pipe.finishAndPolish(skipPolish: true)
            try expect(result?.textToOutput == "离线" && result?.entry.status == .completed, "skip failed")
            try expect(result?.chunkCount == 0, "explicit skip counted as a chunk")
            let disk = try f.diskEntry()
            try expect(disk.polishedText == nil && disk.polishLatencyMs == nil && disk.preferredText == "离线",
                       "skipped text became a polished draft")
            try expect(try f.wavs().isEmpty, "completed audio ignored zero retention")
        }

        await runTest("retrySkippedPreservesExistingSuccess") {
            for status in [HistoryStatus.completed, .rawSaved, .polishFailed] {
                for enabled in [false, true] {
                    var f = try RecordingFixture(root)
                    f.config.llm.enabled = enabled
                    let id = UUID().uuidString
                    let wav = f.pending.appendingPathComponent(id + ".wav")
                    let writer = try WAVWriter(url: wav)
                    writer.append(f.pcm)
                    try writer.close()
                    let original = HistoryEntry(id: id, rawText: "口述原文测试",
                                                polishedText: status == .completed ? "原有成功稿" : nil,
                                                audioPath: status == .completed ? nil : wav.path, status: status)
                    try f.store.upsert(original)
                    let before = try Data(contentsOf: f.file)
                    let called = Flag()
                    let pipe = f.pipeline { raw, _, _, _, _ in
                        called.set()
                        return PolishResult(text: raw, latencyMs: 0, skipped: true)
                    }
                    let error = try await expectedFailure { try await pipe.retryPolish(entry: original) }
                    try expect(called.isSet == enabled, "disabled retry reached polisher")
                    try expect(error.localizedDescription.contains(enabled ? "跳过" : "未启用"), "missing retry hint")
                    try expect(try Data(contentsOf: f.file) == before, "skipped retry rewrote history")
                    if status != .completed { try f.verifyAudio(original) }
                }
            }
        }

        await runTest("retryWithoutUsableSourceDoesNotModifyHistory") {
            let f = try RecordingFixture(root)
            let called = Flag()
            let pipe = f.pipeline { _, _, _, _, _ in
                called.set()
                return PolishResult(text: "意外调用", latencyMs: 1)
            }
            for entry in [HistoryEntry(rawText: " \n"), HistoryEntry(rawText: "失败", status: .asrFailed)] {
                try f.store.upsert(entry)
                let before = try Data(contentsOf: f.file)
                let error = try await expectedFailure { try await pipe.retryPolish(entry: entry) }
                try expect(!called.isSet && error.localizedDescription.contains("跳过"), "retried invalid source")
                try expect(try Data(contentsOf: f.file) == before, "invalid source changed history")
            }
        }

        await runTest("manualRetryBypassesAutomaticThresholdAndRejectsPartialOutput") {
            var f = try RecordingFixture(root, keep: 1)
            f.config.llm.minCharsToPolish = 100
            f.config.llm.apiKey = "fixture"
            let factory: PolisherFactory = { config, vocab in
                let http = FixedHTTP(body: #"{"choices":[{"message":{"content":"真正整理稿"},"finish_reason":"stop"}]}"#)
                let polisher = OpenAICompatiblePolisher(config: config, vocab: vocab, transport: http)
                return { raw, app, history, mode, progress in
                    try await polisher.polish(rawTranscript: raw, activeApp: app, recentHistory: history, mode: mode, onProgress: progress)
                }
            }
            let pipe = RecordingPipeline(config: f.config, historyStore: f.store,
                                         asrFactory: { _, _, _, _ in TestASR() }, polisherFactory: factory)
            try await f.record(pipe)
            let latency = RecordingLatency()
            let completion = try await pipe.finishAndPolish(captureInterrupted: false, latency: latency)
            try expect(completion?.chunkCount == 0 &&
                       latency.finish(.ok)?.line.contains("llm=- | reconnect=0 | chunks=0 | asr_end=confirmed") == true,
                       "automatic short-text skip counted as LLM work")
            let skipped = try f.diskEntry()
            try expect(skipped.status == .completed && skipped.polishedText == nil && skipped.preferredText == "离线",
                       "automatic threshold ignored")
            try f.verifyAudio(skipped)
            let retry = try await pipe.retryPolish(entry: skipped)
            try expect(retry.polishedText == "真正整理稿" && retry.polishLatencyMs != nil, "manual retry skipped short text")

            let http = FixedHTTP(contentType: "text/event-stream", body: """
                data: {"choices":[{"delta":{"content":"半稿"}}]}
                data: {"choices":[{"finish_reason":"length"}]}
                """)
            let polisher = OpenAICompatiblePolisher(config: LLMConfig(apiKey: "fixture", minCharsToPolish: 0),
                                                   vocab: Vocab(), transport: http)
            let failing = f.pipeline { raw, _, _, mode, _ in try await polisher.polish(rawTranscript: raw, mode: mode) }
            try await f.record(failing)
            let result = try await failing.finishAndPolish()
            try expect(result?.usedRawFallback == true && result?.textToOutput == "离线", "partial output escaped")
            guard let failed = result?.entry else { throw TestFailure(description: "missing fallback entry") }
            try expect(failed.status == .polishFailed && failed.polishedText == nil, "half draft persisted")
            try f.verifyAudio(failed)
            let recovered = try await pipe.retryPolish(entry: failed)
            try expect(recovered.polishedText == "真正整理稿" && recovered.status == .completed,
                       "manual retry of failed short text did not invoke LLM")
        }

        await runTest("failedRetryProtectsPassThroughWAVAfterHistoryEviction") {
            var f = try RecordingFixture(root, keep: 1)
            f.config.historyLimit = 1
            f.config.keepAudioRecordings = 1
            f.store.updateRetention(limit: f.config.historyLimit, keepRecordings: f.config.keepAudioRecordings)
            f.config.llm.minCharsToPolish = 100
            f.config.llm.apiKey = "fixture"
            let pipe = RecordingPipeline(config: f.config, historyStore: f.store,
                asrFactory: { _, _, _, _ in TestASR() }, polisherFactory: { config, vocab in
                    let polisher = OpenAICompatiblePolisher(config: config, vocab: vocab,
                                                           transport: FixedHTTP(status: 400, body: "invalid"))
                    return { raw, _, _, mode, _ in try await polisher.polish(rawTranscript: raw, mode: mode) }
                })
            try await f.record(pipe)
            _ = try await pipe.finishAndPolish()
            let skipped = try f.diskEntry()
            let top = f.recordings.appendingPathComponent(skipped.id + ".wav")
            try expect(skipped.status == .completed && skipped.polishedText == nil && skipped.audioPath == top.path,
                       "short utterance did not enter the clean quota")
            try f.verifyAudio(skipped)
            let error = try await expectedFailure { try await pipe.retryPolish(entry: skipped) }
            let failed = try f.diskEntry()
            try expect(error.localizedDescription.contains("HTTP 400") && failed.status == .polishFailed &&
                       failed.id == skipped.id && !FileManager.default.fileExists(atPath: top.path),
                       "failed retry left a clean WAV or did not persist its failure")
            try f.verifyAudio(failed)

            let next = f.pipeline()
            try await f.record(next)
            _ = try await next.finishAndPolish()
            let reopened = HistoryStore(fileURL: f.file, recordingsDir: f.recordings)
            let latest = try f.diskEntry()
            try expect(reopened.recent().count == 1 && latest.id != failed.id && latest.status == .completed,
                       "new recording did not evict old history")
            try f.verifyAudio(latest)
            try f.verifyAudio(failed)
            try expect(try f.wavs().count == 2, "quota removed the protected recording")
        }

        await runTest("failedRetryAudioMoveRollsBackAndRecoversAcrossWriters") {
            let f = try RecordingFixture(root, keep: 1)
            let pipe = f.pipeline()
            try await f.record(pipe)
            _ = try await pipe.finishAndPolish(skipPolish: true)
            let clean = try f.diskEntry()
            let top = f.recordings.appendingPathComponent(clean.id + ".wav")
            let pending = f.pending.appendingPathComponent(clean.id + ".wav")
            let marker = f.pending.appendingPathComponent(".promoting")
            let fm = FileManager.default
            var failed = clean
            failed.status = .polishFailed
            failed.durationSeconds = .nan
            do {
                try f.store.commit(failed, replacing: clean)
                throw TestFailure(description: "invalid history was saved")
            } catch is EncodingError {}
            try expect(try f.diskEntry() == clean && !fm.fileExists(atPath: pending.path) &&
                       !fm.fileExists(atPath: marker.path), "failed history commit did not roll back")
            try f.verifyAudio(clean)

            // A second writer must reverse an interrupted demotion before publishing anything.
            try Data(clean.id.utf8).write(to: marker)
            try fm.moveItem(at: top, to: pending)
            let other = HistoryStore(fileURL: f.file, recordingsDir: f.recordings, keepRecordings: 1)
            try other.upsert(HistoryEntry(rawText: "另一条"))
            try f.verifyAudio(clean)
            try expect(!fm.fileExists(atPath: marker.path), "move journal left active")

            try Data([9, 8]).write(to: pending)
            failed.durationSeconds = clean.durationSeconds
            do {
                try f.store.commit(failed, replacing: clean)
                throw TestFailure(description: "overwrote recovery recording")
            } catch let error as POSIXError {
                try expect(error.code == .EEXIST, "wrong return collision diagnostic")
            }
            try f.verifyAudio(clean)
            try expect(try Data(contentsOf: pending) == Data([9, 8]), "overwrote pending WAV")
        }

        await runTest("retryFromRawSnapshotRacingPassThroughKeepsPromotedPath") {
            let f = try RecordingFixture(root, keep: 1)
            let failed = f.pipeline { _, _, _, _, _ in throw CancellationError() }
            try await f.record(failed)
            _ = try await expectedFailure { try await failed.finishAndPolish() }
            let draft = try f.diskEntry()
            var skipped = draft
            skipped.status = .completed
            try f.store.upsert(skipped)
            let retry = try await f.pipeline().retryPolish(entry: draft)
            try expect(retry.polishedText == "离线。" && retry.audioPath == f.recordings.appendingPathComponent(draft.id + ".wav").path,
                       "stale retry lost the promoted WAV")
            try f.verifyAudio(retry)
            try f.store.upsert(skipped)
            try expect(try f.diskEntry().polishedText == retry.polishedText, "pass-through replaced successful retry")
        }

        await runTest("retryLateFailureCancellationOrSuccessCannotReplaceNewerResult") {
            for outcome in ["cancel", "fail", "success"] {
                let f = try RecordingFixture(root, keep: 1)
                let failed = f.pipeline { _, _, _, _, _ in throw URLError(.timedOut) }
                try await f.record(failed)
                _ = try await failed.finishAndPolish()
                let draft = try f.diskEntry()
                try f.verifyAudio(draft)
                let gate = TestGate()
                defer { Task { await gate.open() } }
                let task = Task {
                    try await RecordingPipeline.retryPolish(entry: draft, config: f.config, historyStore: f.store,
                        polisherFactory: { _, _ in { _, _, _, _, _ in
                            await gate.wait()
                            if outcome == "fail" { throw URLError(.timedOut) }
                            return PolishResult(text: "过期重试", latencyMs: 20)
                        } })
                }
                try await eventually("retry A never suspended") { await gate.waiting }
                if outcome == "cancel" { task.cancel() }
                let other = HistoryStore(fileURL: f.file, recordingsDir: f.recordings)
                let winner = try await RecordingPipeline.retryPolish(entry: draft, config: f.config, historyStore: other,
                    polisherFactory: { _, _ in { _, _, _, _, _ in PolishResult(text: "成功稿 B", latencyMs: 4) } })
                try expect(winner.audioPath == f.recordings.appendingPathComponent(draft.id + ".wav").path,
                           "successful retry did not promote WAV")
                try f.verifyAudio(winner)
                let before = try Data(contentsOf: f.file)
                await gate.open()
                if outcome == "success" {
                    let late = try await task.value
                    try expect(late.preferredText == winner.preferredText, "stale result returned to caller")
                } else {
                    let error = try await expectedFailure { try await task.value }
                    try expect((error is CancellationError) == (outcome == "cancel"), "wrong late retry error")
                }
                try expect(try Data(contentsOf: f.file) == before, "late retry overwrote B")
                try expect(try f.diskEntry().preferredText == "成功稿 B", "new successful text lost")
            }
        }

        await runTest("retryCannotReviveEvictedDraftOrDowngradeNewSuccess") {
            let f = try RecordingFixture(root)
            let existing = HistoryEntry(rawText: "原文", polishedText: "较早的整理稿", status: .completed)
            try f.store.upsert(existing)
            let other = HistoryStore(fileURL: f.file, recordingsDir: f.recordings, limit: 1)
            let fresh = try await RecordingPipeline.retryPolish(entry: existing, config: f.config, historyStore: other,
                polisherFactory: { _, _ in { _, _, _, _, _ in PolishResult(text: "新整理稿", latencyMs: 13) } })
            let stale = try await f.pipeline().retryPolish(entry: existing)
            try expect(fresh.preferredText == "新整理稿" && stale.preferredText == fresh.preferredText,
                       "stale success overwrote newer completed entry")
            let next = HistoryEntry(rawText: "替代旧记录")
            try other.upsert(next)
            let error = try await expectedFailure { try await f.pipeline().retryPolish(entry: existing) }
            try expect((error as? CocoaError)?.code == .fileNoSuchFile, "retry silently resurrected evicted history")
            try expect(try f.diskEntry().id == next.id, "stale retry displaced a newer entry")
        }

        await runTest("retryPolishIgnoresLateSuccessAfterCancellation") {
            let f = try RecordingFixture(root)
            let original = HistoryEntry(rawText: "原文", polishedText: "原有整理稿", status: .completed)
            try f.store.upsert(original)
            let task = Task {
                try await RecordingPipeline.retryPolish(
                    entry: original, config: f.config, historyStore: f.store,
                    polisherFactory: { _, _ in
                        { _, _, _, _, _ in
                            withUnsafeCurrentTask { $0?.cancel() }
                            return PolishResult(text: "迟到的结果", latencyMs: 3)
                        }
                    }
                )
            }
            let error = try await expectedFailure { try await task.value }
            try expect(error is CancellationError, "retry ignored cancellation")
            try expect(try f.diskEntry().preferredText == "原有整理稿", "late retry replaced successful text")
        }

        await runTest("retryPolishPreservesSuccessfulTextOnFailureAndCancellation") {
            for previous in [nil, "旧整理稿"] as [String?] {
                for cancelled in [false, true] {
                    let f = try RecordingFixture(root)
                    let original = HistoryEntry(rawText: "原文", polishedText: previous,
                                                status: previous == nil ? .rawSaved : .completed)
                    try f.store.upsert(original)
                    let error = try await expectedFailure {
                        try await RecordingPipeline.retryPolish(
                            entry: original, config: f.config, historyStore: f.store,
                            polisherFactory: { _, _ in
                                { _, _, _, _, _ in
                                    if cancelled { throw CancellationError() }
                                    throw URLError(.timedOut)
                                }
                            }
                        )
                    }
                    try expect((error is CancellationError) == cancelled, "wrong retry failure")
                    let updated = try f.diskEntry()
                    try expect(updated.polishedText == previous && updated.preferredText == original.preferredText,
                               "lost preferred text")
                    let expected: HistoryStatus = previous == nil && !cancelled ? .polishFailed : original.status
                    try expect(updated.status == expected, "wrong retry status")
                    if cancelled { try expect(updated.errorMessage == nil, "cancellation rewrote failure") }
                }
            }
        }
    }
}
