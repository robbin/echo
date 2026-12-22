import Foundation

public enum PolishError: Error, LocalizedError {
    case disabledForTranslation
    case missingAPIKey(String)
    case invalidEndpoint(String)
    case httpError(statusCode: Int, body: String)
    case serviceError(String)
    case incompleteResponse
    case responseTooLarge
    case contextLeak
    case emptyResponse

    public var errorDescription: String? {
        switch self {
        case .disabledForTranslation:
            return "LLM 处理已关闭，无法翻译为英文（请启用 llm.enabled）"
        case .missingAPIKey(let env):
            return "未配置 LLM API Key（请在 ~/.config/echo/config.json 填写 llm.apiKey 或设置环境变量 \(env)）"
        case .invalidEndpoint(let url):
            return "无效的 LLM 接口地址：\(ErrorSanitizer.endpointSummary(url))"
        case .httpError(let status, let body):
            return "LLM 接口返回 HTTP \(status)：\(ErrorSanitizer.httpSummary(body))"
        case .serviceError(let summary):
            return "LLM 接口报错：\(summary)"
        case .incompleteResponse:
            return "LLM 处理结果被截断或拦截"
        case .responseTooLarge:
            return "LLM 响应体或流式响应单行超过大小限制，已停止读取"
        case .contextLeak:
            return "检测到疑似上下文重复，已丢弃模型输出"
        case .emptyResponse:
            return "LLM 接口未返回有效文本"
        }
    }
}

public struct PolishResult: Sendable {
    public let text: String
    public let latencyMs: Int
    public let skipped: Bool
    public let chunkCount: Int

    public init(text: String, latencyMs: Int, skipped: Bool = false, chunkCount: Int = 1) {
        self.text = text
        self.latencyMs = latencyMs
        self.skipped = skipped
        self.chunkCount = chunkCount
    }
}

public struct PolishProgress: Sendable, Equatable {
    public let generatedChars: Int
    public let totalSourceChars: Int
    public let previewText: String
    public let chunkCount: Int
    public let completedChunks: Int

    public init(
        generatedChars: Int,
        totalSourceChars: Int,
        previewText: String,
        chunkCount: Int,
        completedChunks: Int
    ) {
        self.generatedChars = generatedChars
        self.totalSourceChars = totalSourceChars
        self.previewText = previewText
        self.chunkCount = chunkCount
        self.completedChunks = completedChunks
    }
}

package struct URLSessionLLMTransport: LLMHTTPTransport {
    private static let sharedSession = URLSession(configuration: sessionConfiguration())

    package static func sessionConfiguration() -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 120
        cfg.timeoutIntervalForResource = 300
        cfg.httpMaximumConnectionsPerHost = 6
        return cfg
    }

    package func stream(for request: URLRequest) async throws -> LLMHTTPStream {
        let (bytes, response) = try await Self.sharedSession.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            bytes.task.cancel()
            throw PolishError.emptyResponse
        }
        let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        let isSSE = contentType.lowercased().contains("text/event-stream")
        let (chunks, continuation) = AsyncThrowingStream<Data, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(32)
        )
        let reader = Task {
            do {
                var chunk = Data()
                for try await byte in bytes {
                    chunk.append(byte)
                    if chunk.count == 4096 || (isSSE && byte == 0x0A) {
                        try await Self.send(chunk, to: continuation)
                        chunk = Data()
                    }
                }
                if !chunk.isEmpty { try await Self.send(chunk, to: continuation) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        let cancel: @Sendable () -> Void = { [task = bytes.task] in
            reader.cancel()
            task.cancel()
        }
        continuation.onTermination = { _ in cancel() }
        return LLMHTTPStream(statusCode: http.statusCode, contentType: contentType, chunks: chunks, cancel: cancel)
    }

    private static func send(_ chunk: Data, to continuation: AsyncThrowingStream<Data, Error>.Continuation) async throws {
        // bufferingOldest rejects the new chunk when full. Retry it before pulling more bytes.
        while true {
            switch continuation.yield(chunk) {
            case .enqueued: return
            case .dropped: try await Task.sleep(for: .milliseconds(1))
            case .terminated: throw CancellationError()
            @unknown default: throw URLError(.unknown)
            }
        }
    }
}

private actor ChunkProgressTracker {
    private var generatedChars = 0
    private let totalSourceChars: Int
    private let chunkCount: Int
    private var counts: [Int]
    private var completedSet: Set<Int> = []
    private let onProgress: (@Sendable (PolishProgress) -> Void)?

    init(totalSourceChars: Int, chunkCount: Int, onProgress: (@Sendable (PolishProgress) -> Void)?) {
        self.totalSourceChars = totalSourceChars
        self.chunkCount = chunkCount
        self.counts = Array(repeating: 0, count: chunkCount)
        self.onProgress = onProgress
    }

    // The attempt owns the only response buffer. Never publish unverified text.
    func update(chunk index: Int, count: Int) {
        guard !Task.isCancelled else { return }
        counts[index] = count
        publish()
    }

    func reset(chunk index: Int) {
        counts[index] = 0
    }

    func markCompleted(chunk index: Int, count: Int) {
        guard !Task.isCancelled else { return }
        counts[index] = count
        completedSet.insert(index)
        publish()
    }

    // Replacing an attempt or stripping tags may shrink a count. Keep the high-water mark.
    private func publish() {
        generatedChars = max(generatedChars, counts.reduce(0, +))
        onProgress?(PolishProgress(
            generatedChars: generatedChars,
            totalSourceChars: totalSourceChars,
            previewText: "",
            chunkCount: chunkCount,
            completedChunks: completedSet.count
        ))
    }
}

public final class OpenAICompatiblePolisher: Sendable {
    private let config: LLMConfig
    private let vocab: Vocab
    private let transport: any LLMHTTPTransport

    private let strictErrorRedaction: Bool
    private let maxResponseBytes: Int
    private let maxSSELineBytes: Int

    public convenience init(config: LLMConfig, vocab: Vocab) {
        self.init(config: config, vocab: vocab, transport: nil)
    }

    package init(
        config: LLMConfig, vocab: Vocab, transport: (any LLMHTTPTransport)?, strictErrorRedaction: Bool = false,
        maxResponseBytes: Int = 4 << 20, maxSSELineBytes: Int = 1 << 20
    ) {
        self.maxResponseBytes = max(1, maxResponseBytes)
        self.maxSSELineBytes = max(1, maxSSELineBytes)
        self.config = config
        self.vocab = vocab
        self.transport = transport ?? URLSessionLLMTransport()
        self.strictErrorRedaction = strictErrorRedaction
    }

    public static func buildRequestBody(
        config: LLMConfig,
        vocab: Vocab,
        rawTranscript: String,
        activeApp: String?,
        precedingContext: String? = nil,
        recentHistory: String? = nil,
        leadingSeam: ChunkSeamKind? = nil,
        trailingSeam: ChunkSeamKind? = nil,
        mode: OutputMode = .polish
    ) -> [String: Any] {
        var body: [String: Any] = [
            "model": config.model,
            "messages": [
                ["role": "system", "content": PromptBuilder.systemPrompt(vocab: vocab, mode: mode)],
                [
                    "role": "user",
                    "content": PromptBuilder.userPrompt(
                        rawTranscript: rawTranscript,
                        activeApp: activeApp,
                        precedingContext: precedingContext,
                        recentHistory: recentHistory,
                        leadingSeam: leadingSeam,
                        trailingSeam: trailingSeam,
                        mode: mode
                    )
                ]
            ],
            "stream": true
        ]
        ReasoningRequest(config: config, mode: mode).apply(to: &body)
        return body
    }

    public func polish(
        rawTranscript: String,
        activeApp: String? = nil,
        recentHistory: String? = nil,
        mode: OutputMode = .polish,
        onProgress: (@Sendable (PolishProgress) -> Void)? = nil
    ) async throws -> PolishResult {
        try Task.checkCancellation()
        do {
            let result = try await performPolish(rawTranscript, activeApp, recentHistory, onProgress, mode: mode)
            try Task.checkCancellation()
            return result
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw error
        }
    }

    private func performPolish(
        _ rawTranscript: String, _ activeApp: String?, _ recentHistory: String?,
        _ onProgress: (@Sendable (PolishProgress) -> Void)?, mode: OutputMode
    ) async throws -> PolishResult {
        let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return PolishResult(text: "", latencyMs: 0, skipped: true, chunkCount: 1)
        }
        switch mode {
        case .translateToEnglish:
            guard config.enabled else { throw PolishError.disabledForTranslation }
        case .polish:
            if !config.enabled || trimmed.count < config.minCharsToPolish {
                return PolishResult(text: trimmed, latencyMs: 0, skipped: true, chunkCount: 1)
            }
        }

        let apiKey = config.resolvedAPIKey()
        guard !apiKey.isEmpty else {
            throw PolishError.missingAPIKey(config.apiKeyEnv)
        }

        guard let url = config.completionsURL,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else {
            throw PolishError.invalidEndpoint(ErrorSanitizer.endpointSummary(config.baseUrl, apiKey: apiKey))
        }

        let chunks = TranscriptChunker.split(
            trimmed,
            thresholdChars: config.chunkPolishThresholdChars,
            targetChars: config.chunkTargetChars
        )
        let startedAt = Date()
        let tracker = ChunkProgressTracker(
            totalSourceChars: trimmed.count,
            chunkCount: chunks.count,
            onProgress: onProgress
        )

        onProgress?(PolishProgress(
            generatedChars: 0,
            totalSourceChars: trimmed.count,
            previewText: "",
            chunkCount: chunks.count,
            completedChunks: 0
        ))

        if chunks.count == 1 {
            let text = try await polishSingleChunk(
                chunks[0],
                url: url,
                apiKey: apiKey,
                activeApp: activeApp,
                recentHistory: mode == .polish ? recentHistory : nil,
                mode: mode,
                tracker: tracker
            )
            let latencyMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            return PolishResult(text: text, latencyMs: latencyMs, skipped: false, chunkCount: 1)
        }

        let maxConcurrency = max(1, min(config.maxConcurrentChunks, chunks.count))
        var orderedResults = Array(repeating: "", count: chunks.count)

        try await withThrowingTaskGroup(of: (Int, String).self) { group in
            var nextIndex = 0

            func enqueueNext() {
                guard !Task.isCancelled, nextIndex < chunks.count else { return }
                let chunk = chunks[nextIndex]
                nextIndex += 1
                group.addTask { [self] in
                    let polished = try await self.polishSingleChunk(
                        chunk,
                        url: url,
                        apiKey: apiKey,
                        activeApp: activeApp,
                        recentHistory: nil,
                        mode: mode,
                        tracker: tracker
                    )
                    return (chunk.index, polished)
                }
            }

            for _ in 0..<maxConcurrency {
                enqueueNext()
            }

            while let (idx, text) = try await group.next() {
                try Task.checkCancellation()
                orderedResults[idx] = text
                enqueueNext()
            }
        }

        try Task.checkCancellation()
        // polishSingleChunk already trimmed each result. Never drop a slot and shift the seams.
        guard !orderedResults.contains(where: \.isEmpty) else { throw PolishError.emptyResponse }
        var combined = orderedResults[0]
        for i in orderedResults.indices.dropFirst() {
            let seam = chunks[i].leadingSeam ?? .sentence
            combined += seam.separator(between: orderedResults[i - 1], and: orderedResults[i], mode: mode)
            combined += orderedResults[i]
        }

        let latencyMs = Int(Date().timeIntervalSince(startedAt) * 1000)
        return PolishResult(text: combined, latencyMs: latencyMs, skipped: false, chunkCount: chunks.count)
    }

    private func polishSingleChunk(
        _ chunk: TranscriptChunk,
        url: URL,
        apiKey: String,
        activeApp: String?,
        recentHistory: String?,
        mode: OutputMode,
        tracker: ChunkProgressTracker
    ) async throws -> String {
        try Task.checkCancellation()
        let detector = ContextLeakDetector(chunk: chunk, recentHistory: recentHistory)
        var retry = false
        while true {
            try Task.checkCancellation()
            let cleaned = try await requestChunk(
                chunk, url: url, apiKey: apiKey, activeApp: activeApp, recentHistory: recentHistory,
                mode: mode, tracker: tracker, withoutContext: retry
            )
            try Task.checkCancellation()
            // Both attempts are checked against the same original references.
            if !detector.detectsLeak(in: cleaned) {
                await tracker.markCompleted(chunk: chunk.index, count: cleaned.count)
                return cleaned
            }
            try Task.checkCancellation()
            guard !retry else { throw PolishError.contextLeak }
            retry = true
            await tracker.reset(chunk: chunk.index)
        }
    }

    private func requestChunk(
        _ chunk: TranscriptChunk, url: URL, apiKey: String,
        activeApp: String?, recentHistory: String?, mode: OutputMode,
        tracker: ChunkProgressTracker, withoutContext: Bool
    ) async throws -> String {
        let body = Self.buildRequestBody(
            config: config,
            vocab: vocab,
            rawTranscript: chunk.text,
            activeApp: withoutContext ? nil : activeApp,
            precedingContext: withoutContext ? nil : chunk.precedingContext,
            recentHistory: withoutContext ? nil : recentHistory,
            leadingSeam: chunk.leadingSeam,
            trailingSeam: chunk.trailingSeam,
            mode: mode
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = config.timeoutSeconds
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])

        try Task.checkCancellation()
        let response = try await transport.stream(for: request)
        defer { response.cancel() }
        try Task.checkCancellation()
        guard response.statusCode == 200 else {
            var errorBody = Data()
            do {
                for try await data in response.chunks {
                    try Task.checkCancellation()
                    errorBody.append(data.prefix(4096 - errorBody.count))
                    if errorBody.count == 4096 { break }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // The body is optional diagnostic context. A broken stream must not mask the HTTP status.
            }
            try Task.checkCancellation()
            // Even a stripped retry may receive an error echoing the first request.
            let summary = ErrorSanitizer.httpSummary(
                String(decoding: errorBody, as: UTF8.self), apiKey: apiKey, transcript: chunk.text,
                hasPrivateContext: strictErrorRedaction || withoutContext || activeApp != nil ||
                    recentHistory != nil || chunk.precedingContext != nil
            )
            throw PolishError.httpError(statusCode: response.statusCode, body: summary)
        }

        var collected = ""
        if response.contentType.lowercased().contains("text/event-stream") {
            try await consumeSSE(response.chunks) { piece in
                collected += piece
                await tracker.update(chunk: chunk.index, count: collected.count)
            }
        } else {
            var fullData = Data()
            for try await data in response.chunks {
                try Task.checkCancellation()
                guard data.count <= maxResponseBytes - fullData.count else { throw PolishError.responseTooLarge }
                fullData.append(data)
            }
            if let first = try SSEChunkParser.firstChoice(in: fullData),
               let message = first["message"] as? [String: Any],
               let content = message["content"] as? String {
                collected = content
                await tracker.update(chunk: chunk.index, count: collected.count)
            }
        }

        try Task.checkCancellation()
        let cleaned = stripWrappingTranscriptTags(collected)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            throw PolishError.emptyResponse
        }

        return cleaned
    }

    private func consumeSSE(
        _ chunks: AsyncThrowingStream<Data, Error>,
        onDelta: (String) async -> Void
    ) async throws {
        var buffer = SSELineBuffer(maxLineBytes: maxSSELineBytes)
        var remaining = maxResponseBytes
        for try await data in chunks {
            try Task.checkCancellation()
            guard data.count <= remaining else { throw PolishError.responseTooLarge }
            remaining -= data.count
            for line in try buffer.append(data) {
                try Task.checkCancellation()
                switch try SSEChunkParser.parse(line) {
                case .delta(let piece): await onDelta(piece)
                case .done: return
                case .ignore: continue
                }
            }
        }
        if let last = buffer.finish(), case .delta(let piece) = try SSEChunkParser.parse(last) {
            await onDelta(piece)
        }
    }

    private func stripWrappingTranscriptTags(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.hasPrefix("<transcript>") && result.hasSuffix("</transcript>") {
            result = String(result.dropFirst("<transcript>".count).dropLast("</transcript>".count))
        }
        return result
    }
}
