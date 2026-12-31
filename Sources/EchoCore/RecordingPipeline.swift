import Foundation

public enum PipelineStage: Sendable, Equatable {
    case finalizingASR(liveChars: Int)
    case rawSaved(entry: HistoryEntry)
    case polishing(PolishProgress)
    case translating(PolishProgress)
}

public struct PipelineCompletion: Sendable {
    public let entry: HistoryEntry
    public let textToOutput: String
    public let usedRawFallback: Bool
    public let chunkCount: Int

    public init(entry: HistoryEntry, textToOutput: String, usedRawFallback: Bool, chunkCount: Int = 1) {
        self.entry = entry
        self.textToOutput = textToOutput
        self.usedRawFallback = usedRawFallback
        self.chunkCount = chunkCount
    }
}

package enum PipelineFailure: LocalizedError {
    case alreadyRecording
    case polishDisabled
    case polishSkipped
    case translationDisabled
    case translationMissingKey
    case translationSkipped
    case emptyTranslation
    case noTranslationSource
    case historyUpdatedByOtherMode
    case unknownOutputMode
    case asrFailed(String)
    case history(Error)

    package var errorDescription: String? {
        switch self {
        case .alreadyRecording: return "录音尚未结束"
        case .polishDisabled: return "未启用润色功能"
        case .polishSkipped: return "已跳过润色，未修改历史记录"
        case .translationDisabled: return "英文翻译需要启用 LLM，请设置 llm.enabled=true"
        case .translationMissingKey: return "英文翻译需要 LLM Key，请填写 llm.apiKey 或配置对应环境变量"
        case .translationSkipped: return "英文翻译已跳过，未输出译文"
        case .emptyTranslation: return "未收到有效英文译文，未输出"
        case .noTranslationSource: return "没有可翻译的识别原文"
        case .historyUpdatedByOtherMode: return "历史记录已被其他模式更新，未输出"
        case .unknownOutputMode: return "未知的历史输出模式，无法重试"
        case .asrFailed(let reason): return reason
        case .history(let error): return "历史写入失败：\(error.localizedDescription)"
        }
    }
}

package protocol RealtimeASRSession: Sendable {
    var currentLiveCharCount: Int { get async }
    var currentDiagnostics: ASRDiagnostics { get async }
    func start() async throws
    func sendAudioChunk(_ pcmChunk: Data) async
    func finish(waitTimeoutSeconds: Double) async throws -> ASRResult
    func cancel() async
}

extension DashScopeRealtimeASR: RealtimeASRSession {}

// The synchronous cancellation handler and the throwing path must join the same cleanup.
private actor ASRCleanup {
    private var cancellation: Task<Void, Never>?

    func cancel(_ asr: any RealtimeASRSession) async {
        if cancellation == nil {
            cancellation = Task { await asr.cancel() }
        }
        await cancellation?.value
    }
}

package typealias PolishHandler = @Sendable (
    String, String?, String?, OutputMode, (@Sendable (PolishProgress) -> Void)?
) async throws -> PolishResult

package typealias ASRFactory = @Sendable (
    ASRConfig, Vocab, (@Sendable (String) -> Void)?, (@Sendable (String) -> Void)?
) -> any RealtimeASRSession

package typealias PolisherFactory = @Sendable (LLMConfig, Vocab) -> PolishHandler

/// Keep the writer reachable until close has finished, even if termination races actor cleanup.
private final class ActiveWAV: Sendable {
    private struct State {
        var writer: WAVWriter?
        var terminating = false
    }

    private let state = Locked(State())
    var current: WAVWriter? { state.withLock { $0.writer } }

    func open(_ url: URL, makeWriter: (URL) throws -> WAVWriter) throws {
        try state.withLock { state in
            guard !state.terminating else { throw CancellationError() }
            state.writer = try makeWriter(url)
        }
    }

    func close(_ current: WAVWriter, discard: Bool = false) throws {
        try state.withLock { state in
            defer { state.writer = nil }
            try current.close()
            if discard && !state.terminating { try FileManager.default.removeItem(at: current.url) }
        }
    }

    func flushForTermination() throws {
        try state.withLock { state in
            state.terminating = true
            try state.writer?.close()
        }
    }
}

/// Manages one recording -> realtime ASR -> raw persistence -> optional LLM processing lifecycle.
public actor RecordingPipeline {
    private let config: EchoConfig
    private let historyStore: HistoryStore
    private let onLiveText: (@Sendable (String) -> Void)?
    private let onLog: (@Sendable (String) -> Void)?

    private let recordingsDirectory: URL
    private let makeWriter: @Sendable (URL) throws -> WAVWriter
    private let asrFactory: ASRFactory
    private let polisherFactory: PolisherFactory

    private var asrClient: (any RealtimeASRSession)?
    private nonisolated let activeWAV = ActiveWAV()
    private var audioFeed: AsyncStream<Data>.Continuation?
    private var sender: Task<Void, Never>?
    private let liveLatency: RecordingLatency?
    private var droppedBytes = 0 {
        didSet { liveLatency?.observeFeedDrop(droppedBytes) }
    }
    private var currentVocab: Vocab = Vocab()
    private var currentActiveApp: String?
    private var currentEntryID: String = ""
    private var startedAt: Date?

    public init(
        config: EchoConfig,
        historyStore: HistoryStore,
        onLiveText: (@Sendable (String) -> Void)? = nil,
        onLog: (@Sendable (String) -> Void)? = nil
    ) {
        self.init(config: config, historyStore: historyStore, liveLatency: nil, onLiveText: onLiveText, onLog: onLog)
    }

    package init(
        config: EchoConfig, historyStore: HistoryStore, liveLatency: RecordingLatency?,
        onLiveText: (@Sendable (String) -> Void)? = nil, onLog: (@Sendable (String) -> Void)? = nil
    ) {
        self.init(
            config: config, historyStore: historyStore, liveLatency: liveLatency, onLiveText: onLiveText, onLog: onLog,
            asrFactory: { config, vocab, onUpdate, onLog in
                let provider = config.resolvedProvider
                return DashScopeRealtimeASR(
                    config: config,
                    corpusText: provider == .dashscopeRealtime ? vocab.asrCorpusText() : "",
                    hotwords: provider == .dashscopeInference ? vocab.asrHotwords() : [:],
                    onUpdate: onUpdate, onLog: onLog, webSocketFactory: nil,
                    onDiagnostics: { liveLatency?.observeASR($0) }
                )
            },
            polisherFactory: Self.defaultPolisherFactory
        )
    }

    private static let defaultPolisherFactory = makePolisherFactory(transport: nil)

    // A history-backed transcript is private even if the app label must be omitted.
    package static func makePolisherFactory(transport: (any LLMHTTPTransport)?) -> PolisherFactory {
        { config, vocab in
            let polisher = OpenAICompatiblePolisher(config: config, vocab: vocab, transport: transport,
                                                   strictErrorRedaction: true)
            return { raw, app, history, mode, progress in
                try await polisher.polish(rawTranscript: raw, activeApp: app, recentHistory: history,
                                          mode: mode, onProgress: progress)
            }
        }
    }

    package init(
        config: EchoConfig,
        historyStore: HistoryStore,
        recordingsDirectory: URL? = nil,
        liveLatency: RecordingLatency? = nil,
        onLiveText: (@Sendable (String) -> Void)? = nil,
        onLog: (@Sendable (String) -> Void)? = nil,
        makeWriter: @escaping @Sendable (URL) throws -> WAVWriter = { try WAVWriter(url: $0) },
        asrFactory: @escaping ASRFactory,
        polisherFactory: @escaping PolisherFactory
    ) {
        self.liveLatency = liveLatency
        self.recordingsDirectory = recordingsDirectory ?? historyStore.recordingsDir
        self.makeWriter = makeWriter
        self.asrFactory = asrFactory
        self.polisherFactory = polisherFactory
        self.config = config
        self.historyStore = historyStore
        self.onLiveText = onLiveText
        self.onLog = onLog
    }

    public func start(activeApp: String?, outputMode: OutputMode = .polish) async throws {
        guard asrClient == nil else { throw PipelineFailure.alreadyRecording }
        if outputMode == .translateToEnglish, let error = config.llm.translationReadinessError() { throw error }
        let vocab = Vocab.load(from: config.resolvedVocabURL)
        self.currentVocab = vocab
        self.currentActiveApp = PromptBuilder.appName(activeApp)
        self.currentEntryID = UUID().uuidString
        self.startedAt = Date()

        let pending = recordingsDirectory.appendingPathComponent("pending", isDirectory: true)
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: pending, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fd = open(pending.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
            defer { close(fd) }
            guard fchmod(fd, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        } catch {
            throw AudioError.ioFailed("无法准备录音留底目录：\(error.localizedDescription)")
        }
        try activeWAV.open(pending.appendingPathComponent("\(currentEntryID).wav"), makeWriter: makeWriter)

        let asr = asrFactory(config.asr, vocab, onLiveText, onLog)
        asrClient = asr
        do {
            try await asr.start()
            try Task.checkCancellation()
        } catch {
            await cancel()
            throw error
        }
        guard activeWAV.current != nil else { throw CancellationError() }

        // Keep WebSocket latency off the local write path. 100 normal 100 ms chunks = 10 s.
        let (stream, feed) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(100))
        audioFeed = feed
        droppedBytes = 0
        sender = Task {
            for await chunk in stream {
                guard !Task.isCancelled else { break }
                await asr.sendAudioChunk(chunk)
            }
        }
    }

    public func appendAudio(_ pcmChunk: Data) async {
        guard let writer = activeWAV.current, let feed = audioFeed, !pcmChunk.isEmpty else { return }
        writer.append(pcmChunk)
        switch feed.yield(pcmChunk) {
        case .dropped(let lost): droppedBytes += lost.count
        case .enqueued: break
        default: droppedBytes += pcmChunk.count
        }
    }

    /// The app stops capture and drains its stream first. No actor hop is required during termination.
    public nonisolated func flushActiveWAVForTermination() throws {
        try activeWAV.flushForTermination()
    }

    public func cancel() async {
        await cancel(keepingAudio: false)
    }

    package func cancel(keepingAudio: Bool) async {
        guard let writer = activeWAV.current else { return }
        audioFeed?.finish()
        audioFeed = nil
        sender?.cancel()
        sender = nil
        let asr = asrClient
        asrClient = nil
        do {
            try activeWAV.close(writer, discard: !keepingAudio)
        } catch {
            onLog?("取消录音时清理失败：\(error.localizedDescription)")
        }
        await asr?.cancel()
    }

    @discardableResult
    private func persist(
        _ entry: HistoryEntry, replacing original: HistoryEntry? = nil, recordingSession: WindowSnapshot.Session? = nil
    ) throws -> HistoryEntry {
        do { return try historyStore.commit(entry, replacing: original, recordingSession: recordingSession) }
        catch is CancellationError { throw CancellationError() }
        catch { throw PipelineFailure.history(error) }
    }

    public func finishAndPolish(
        skipPolish: Bool = false,
        outputMode: OutputMode = .polish,
        onStage: (@Sendable (PipelineStage) -> Void)? = nil
    ) async throws -> PipelineCompletion? {
        try await finishAndPolish(skipPolish: skipPolish, outputMode: outputMode,
                                  captureInterrupted: false, onStage: onStage)
    }

    package func finishAndPolish(
        skipPolish: Bool = false,
        outputMode: OutputMode = .polish,
        captureInterrupted: Bool,
        startWindow: WindowSnapshot? = nil,
        stopWindow: WindowSnapshot? = nil,
        omitContextAndRecentHistory: Bool = false,
        latency: RecordingLatency = RecordingLatency(),
        onStage: (@Sendable (PipelineStage) -> Void)? = nil
    ) async throws -> PipelineCompletion? {
        guard let asr = asrClient, let writer = activeWAV.current else { return nil }
        audioFeed?.finish()
        audioFeed = nil
        let audioPath = writer.url.path
        defer {
            sender = nil
            asrClient = nil
        }

        // Even if the disk failed, salvage any server transcript before reporting the error.
        var closeFailure: Error?
        do { try activeWAV.close(writer) } catch { closeFailure = error }
        let pendingSender = sender
        let cleanup = ASRCleanup()
        let session = omitContextAndRecentHistory ? nil : stopWindow?.matchingSession(start: startWindow)
        let appName = omitContextAndRecentHistory ? nil : (stopWindow == nil ? currentActiveApp : stopWindow?.appName)
        var entry = HistoryEntry(
            id: currentEntryID, createdAt: startedAt ?? Date(), durationSeconds: writer.durationSeconds,
            activeApp: appName, rawText: "", audioPath: audioPath, outputMode: outputMode
        )
        if session == nil { entry.disableRecentHistory = true }
        entry.audioWarning = closeFailure?.localizedDescription
        let result: ASRResult
        do {
            result = try await withTaskCancellationHandler {
                onStage?(.finalizingASR(liveChars: await asr.currentLiveCharCount))
                await pendingSender?.value
                try Task.checkCancellation()
                latency.startASR(duration: writer.durationSeconds)
                return try await asr.finish(waitTimeoutSeconds: 8.0)
            } onCancel: {
                pendingSender?.cancel()
                Task { await cleanup.cancel(asr) }
            }
            // An interrupted ASR may return empty text instead of throwing.
            try Task.checkCancellation()
        } catch {
            await cleanup.cancel(asr)
            let diag = await asr.currentDiagnostics
            latency.endASR(ms: nil, reconnects: diag.reconnects, diagnostics: diag.withFeedDropped(droppedBytes))
            if Task.isCancelled || error is CancellationError {
                throw CancellationError()
            }
            let description = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            let reason = description.isEmpty ? "语音识别失败" : description
            entry.status = .asrFailed
            entry.errorMessage = reason
            try persist(entry)
            if let closeFailure { throw closeFailure }
            throw PipelineFailure.asrFailed(reason)
        }

        let diag = result.diagnostics.withFeedDropped(droppedBytes)
        latency.endASR(ms: result.finishLatencyMs, reconnects: result.reconnectCount, diagnostics: diag)
        let raw = result.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let lostBytes = result.droppedAudioBytes + droppedBytes
        // Speech events span connections. Even confirmed replay cannot certify silence after a retry.
        let uncertainSilence = raw.isEmpty && diag.reconnects > 0
        let incomplete = captureInterrupted || !result.serverConfirmedFinish || diag.protocolError
            || diag.unexpectedEarlyFinish || diag.reconnectedAfterAudio || result.encounteredTransportError
            || uncertainSilence || lostBytes > 0
        let reason = Self.asrReason(diag.endReason, captureInterrupted: captureInterrupted,
                                    lostBytes: lostBytes, hasText: !raw.isEmpty)
        entry.rawText = raw
        entry.asrLatencyMs = result.finishLatencyMs
        guard !raw.isEmpty else {
            if !incomplete && closeFailure == nil {
                try Self.discardSilentRecording(writer)
                return nil
            }
            entry.status = .asrFailed
            entry.errorMessage = entry.audioWarning ?? reason
            try persist(entry)
            if let closeFailure { throw closeFailure }
            throw PipelineFailure.asrFailed(reason)
        }

        if incomplete {
            entry.asrWarning = "\(reason)，转写可能不完整，已保留录音"
        }
        entry.errorMessage = entry.audioWarning ?? entry.asrWarning
        let rawSavedEntry = try persist(entry)
        onStage?(.rawSaved(entry: rawSavedEntry))
        if let closeFailure { throw closeFailure }
        try Task.checkCancellation()

        // Keep the warning and the pending draft, but never offer Chinese as translated output.
        if captureInterrupted && outputMode == .translateToEnglish {
            return PipelineCompletion(entry: rawSavedEntry, textToOutput: "", usedRawFallback: false, chunkCount: 0)
        }

        let polished: PolishResult
        if outputMode == .polish && (captureInterrupted || skipPolish || !config.llm.enabled) {
            polished = PolishResult(text: raw, latencyMs: 0, skipped: true)
        } else {
            do {
                guard !skipPolish else { throw PipelineFailure.translationSkipped }
                polished = try await Self.process(
                    entry, mode: outputMode, llm: config.llm, vocab: currentVocab,
                    recentHistory: session.flatMap { historyStore.recentContext(for: rawSavedEntry, session: $0) },
                    polisherFactory: polisherFactory
                ) { progress in
                    latency.startLLM(chunks: progress.chunkCount)
                    onStage?(outputMode == .translateToEnglish ? .translating(progress) : .polishing(progress))
                }
                if !polished.skipped { latency.endLLM(ms: polished.latencyMs, chunks: polished.chunkCount) }
            } catch {
                let chunks = latency.endLLM()
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                entry.status = .polishFailed
                entry.errorMessage = error.localizedDescription
                entry = try persist(entry, replacing: rawSavedEntry)
                try Self.checkWinner(entry, mode: outputMode, allowFailure: true)
                guard outputMode == .polish && config.fallbackToRawOnPolishError else { throw error }
                return PipelineCompletion(entry: entry, textToOutput: entry.preferredText,
                                          usedRawFallback: !entry.hasPolishedText, chunkCount: chunks)
            }
        }

        try Task.checkCancellation()
        entry.polishedText = polished.skipped ? nil : polished.text
        entry.polishLatencyMs = polished.skipped ? nil : polished.latencyMs
        entry.status = .completed
        entry = try persist(entry, replacing: rawSavedEntry, recordingSession: session)
        try Self.checkWinner(entry, mode: outputMode)
        return PipelineCompletion(
            entry: entry, textToOutput: captureInterrupted ? "" : entry.preferredText, usedRawFallback: false,
            chunkCount: polished.skipped ? 0 : polished.chunkCount
        )
    }

    private static func asrReason(_ end: ASRTerminationReason, captureInterrupted: Bool,
                                  lostBytes: Int, hasText: Bool) -> String {
        if captureInterrupted { return "麦克风采集中断" }
        if lostBytes > 0 {
            if end == .readyTimeout {
                return hasText ? "识别连接超时，未发送 \(lostBytes) 字节音频" : "识别连接超时，未能发送 \(lostBytes) 字节音频"
            }
            return hasText ? "丢失 \(lostBytes) 字节音频" : "识别时丢失 \(lostBytes) 字节音频"
        }
        switch end {
        case .finishAckTimeout: return hasText ? "服务端未及时确认结束" : "服务端未及时确认识别结束"
        case .paddingSendTimeout, .finishSendTimeout, .drainTimeout: return "识别收尾发送超时"
        case .unexpectedFinish: return "识别服务提前结束会话"
        case .protocolError: return "识别服务返回异常数据"
        default: return "识别连接异常"
        }
    }

    // Recheck after ASR result processing, immediately before the irreversible operation.
    package static func discardSilentRecording(_ writer: WAVWriter) throws {
        try Task.checkCancellation()
        try FileManager.default.removeItem(at: writer.url)
    }

    // commit can return a different writer's winning snapshot, including on the fallback path.
    private static func checkWinner(_ entry: HistoryEntry, mode: OutputMode, allowFailure: Bool = false) throws {
        try Task.checkCancellation()
        guard entry.effectiveOutputMode == mode else { throw PipelineFailure.historyUpdatedByOtherMode }
        if allowFailure && entry.status == .polishFailed { return }
        guard entry.status == .completed, mode == .polish || entry.hasPolishedText else {
            throw PipelineFailure.historyUpdatedByOtherMode
        }
    }

    /// The only LLM invocation for recording, retry and read-only translation. No store or WAV access.
    private static func process(
        _ entry: HistoryEntry, mode: OutputMode, llm: LLMConfig, vocab: Vocab, recentHistory: String?,
        polisherFactory: PolisherFactory, onProgress: (@Sendable (PolishProgress) -> Void)?
    ) async throws -> PolishResult {
        try Task.checkCancellation()
        if mode == .translateToEnglish {
            if let error = llm.translationReadinessError() { throw error }
            guard entry.hasUsableTranscript else { throw PipelineFailure.noTranslationSource }
        }
        let polish = polisherFactory(llm, vocab)
        let result: PolishResult
        do {
            result = try await polish(entry.rawText, entry.trustedAppName, mode == .polish ? recentHistory : nil, mode, onProgress)
        } catch {
            try Task.checkCancellation()
            throw error
        }
        try Task.checkCancellation()
        if mode == .translateToEnglish {
            guard !result.skipped else { throw PipelineFailure.translationSkipped }
            guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw PipelineFailure.emptyTranslation
            }
        }
        return result
    }

    package func translateEntry(
        _ entry: HistoryEntry, onProgress: (@Sendable (PolishProgress) -> Void)? = nil
    ) async throws -> String {
        try await Self.translateEntry(entry: entry, config: config, onProgress: onProgress, polisherFactory: polisherFactory)
    }

    public static func translateEntry(
        entry: HistoryEntry, config: EchoConfig, onProgress: (@Sendable (PolishProgress) -> Void)? = nil
    ) async throws -> String {
        try await translateEntry(entry: entry, config: config, onProgress: onProgress, polisherFactory: defaultPolisherFactory)
    }

    package static func translateEntry(
        entry: HistoryEntry, config: EchoConfig, onProgress: (@Sendable (PolishProgress) -> Void)? = nil,
        polisherFactory: PolisherFactory
    ) async throws -> String {
        try Task.checkCancellation()
        return try await process(
            entry, mode: .translateToEnglish, llm: config.llm, vocab: Vocab.load(from: config.resolvedVocabURL),
            recentHistory: nil, polisherFactory: polisherFactory, onProgress: onProgress
        ).text
    }

    /// Reuse this session's config, history and polisher without starting capture or ASR.
    package func retryPolish(
        entry: HistoryEntry,
        onProgress: (@Sendable (PolishProgress) -> Void)? = nil
    ) async throws -> HistoryEntry {
        try await Self.retryPolish(
            entry: entry, config: config, historyStore: historyStore, onProgress: onProgress,
            polisherFactory: polisherFactory
        )
    }

    public static func retryPolish(
        entry: HistoryEntry,
        config: EchoConfig,
        historyStore: HistoryStore,
        onProgress: (@Sendable (PolishProgress) -> Void)? = nil
    ) async throws -> HistoryEntry {
        try await retryPolish(
            entry: entry, config: config, historyStore: historyStore, onProgress: onProgress,
            polisherFactory: defaultPolisherFactory
        )
    }

    package static func retryPolish(
        entry: HistoryEntry,
        config: EchoConfig,
        historyStore: HistoryStore,
        onProgress: (@Sendable (PolishProgress) -> Void)? = nil,
        polisherFactory: PolisherFactory
    ) async throws -> HistoryEntry {
        try Task.checkCancellation()
        guard let mode = entry.effectiveOutputMode else { throw PipelineFailure.unknownOutputMode }
        switch mode {
        case .polish:
            guard config.llm.enabled else { throw PipelineFailure.polishDisabled }
        case .translateToEnglish:
            // An unavailable manual action is not a new attempt; preserve the previous diagnostic.
            if let error = config.llm.translationReadinessError() { throw error }
        }
        guard entry.hasUsableTranscript else {
            throw mode == .translateToEnglish ? PipelineFailure.noTranslationSource : PipelineFailure.polishSkipped
        }
        var llm = config.llm
        llm.minCharsToPolish = 0 // The short-utterance threshold only applies to automatic polishing.
        var updated = entry
        let result: PolishResult
        do {
            result = try await process(
                entry, mode: mode, llm: llm, vocab: Vocab.load(from: config.resolvedVocabURL),
                recentHistory: nil,
                polisherFactory: polisherFactory, onProgress: onProgress
            )
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if !entry.hasPolishedText {
                updated.status = .polishFailed
                updated.errorMessage = error.localizedDescription
                let saved = try historyStore.commit(updated, replacing: entry)
                try checkWinner(saved, mode: mode, allowFailure: true)
            }
            throw error
        }
        guard !result.skipped, !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PipelineFailure.polishSkipped
        }
        updated.polishedText = result.text
        updated.polishLatencyMs = result.latencyMs
        updated.status = .completed
        // Another process can still have a window binding for this ID.
        updated.disableRecentHistory = true
        updated.errorMessage = entry.audioWarning ?? entry.asrWarning
        let saved = try historyStore.commit(updated, replacing: entry)
        try checkWinner(saved, mode: mode)
        return saved
    }
}
