import Foundation

package struct LLMHTTPStream: Sendable {
    package let statusCode: Int
    package let contentType: String
    package let chunks: AsyncThrowingStream<Data, Error>

    package let cancel: @Sendable () -> Void

    package init(
        statusCode: Int, contentType: String, chunks: AsyncThrowingStream<Data, Error>,
        cancel: @escaping @Sendable () -> Void = {}
    ) {
        self.statusCode = statusCode
        self.contentType = contentType
        self.chunks = chunks
        self.cancel = cancel
    }
}

package protocol LLMHTTPTransport: Sendable {
    func stream(for request: URLRequest) async throws -> LLMHTTPStream
}

package struct SSELineBuffer {
    private var pending: [UInt8] = []

    private let maxLineBytes: Int

    package init(maxLineBytes: Int = 1 << 20) {
        self.maxLineBytes = max(1, maxLineBytes)
    }

    package mutating func append(_ chunk: Data) throws -> [String] {
        var lines: [String] = []
        for byte in chunk {
            if byte == 0x0A {
                lines.append(takeLine())
            } else {
                guard pending.count < maxLineBytes else { throw PolishError.responseTooLarge }
                pending.append(byte)
            }
        }
        return lines
    }

    package mutating func finish() -> String? {
        pending.isEmpty ? nil : takeLine()
    }

    private mutating func takeLine() -> String {
        if pending.last == 0x0D { pending.removeLast() }
        defer { pending.removeAll(keepingCapacity: true) }
        return String(decoding: pending, as: UTF8.self)
    }
}

package enum SSEEvent: Sendable, Equatable {
    case delta(String)
    case done
    case ignore
}

public enum SSEChunkParser {
    /// Returns visible content only, preserving the original nil result for [DONE] and reasoning.
    public static func extractDeltaContent(from line: String) -> String? {
        guard case .delta(let content) = try? parse(line) else { return nil }
        return content
    }

    static func firstChoice(in data: Data) throws -> [String: Any]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PolishError.emptyResponse
        }
        if let error = json["error"], !(error is NSNull) {
            throw PolishError.serviceError(ErrorSanitizer.llmErrorSummary(error))
        }
        guard let first = (json["choices"] as? [[String: Any]])?.first else { return nil }
        // Some streaming providers serialize an unset finish reason as "" instead of null.
        if let reason = first["finish_reason"], !(reason is NSNull) {
            guard let value = reason as? String, value.isEmpty || value == "stop" else {
                throw PolishError.incompleteResponse
            }
        }
        return first
    }

    package static func parse(_ line: String) throws -> SSEEvent {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("data:") else { return .ignore }
        let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { return .done }

        guard !payload.isEmpty, let first = try firstChoice(in: Data(payload.utf8)) else { return .ignore }

        if let delta = first["delta"] as? [String: Any],
           let content = delta["content"] as? String {
            return content.isEmpty ? .ignore : .delta(content)
        }
        if let message = first["message"] as? [String: Any],
           let content = message["content"] as? String {
            return .delta(content)
        }
        return .ignore
    }
}

extension LLMConfig {
    var completionsURL: URL? {
        let base = baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        return URL(string: "\(base)/chat/completions", encodingInvalidCharacters: false)
    }
}

/// Resolve once per request. Doctor describes the same fields that go on the wire.
package struct ReasoningRequest {
    private static let dashScopeHosts: Set<String> = [
        "dashscope.aliyuncs.com", "dashscope-intl.aliyuncs.com",
        "dashscope-us.aliyuncs.com", "cn-hongkong.dashscope.aliyuncs.com"
    ]

    private let provider: String
    private let switchOnly: Bool
    private let requestedEffort: String?
    private var effort: String?
    private var thinking: String?
    private var enableThinking: Bool?
    private var temperature: Double?

    package init(config: LLMConfig, mode: OutputMode) {
        let enabled: Bool
        switch config.effectiveReasoningPolicy(for: mode) {
        case .disabled:
            requestedEffort = "none"
            enabled = false
        case .effort(let value):
            requestedEffort = value
            enabled = true
        case .providerDefault:
            requestedEffort = nil
            enabled = false
        }
        temperature = enabled ? nil : config.temperature

        let host = config.completionsURL?.host?.lowercased() ?? ""
        if Self.dashScopeHosts.contains(host) {
            provider = "百炼"
            let model = config.model.lowercased()
            switchOnly = model == "qwen-flash" || model.hasPrefix("qwen-flash-")
            if requestedEffort != nil { enableThinking = enabled }
            if enabled && !switchOnly { effort = requestedEffort }
        } else {
            switchOnly = false
            effort = requestedEffort
            if host == "deepseek.com" || host.hasSuffix(".deepseek.com") {
                provider = "DeepSeek"
                if requestedEffort != nil { thinking = enabled ? "enabled" : "disabled" }
            } else {
                provider = host == "ollama.com" || host.hasSuffix(".ollama.com") ? "Ollama Cloud" : "OpenAI 兼容"
            }
        }
    }

    func apply(to body: inout [String: Any]) {
        if let temperature { body["temperature"] = temperature }
        if let effort { body["reasoning_effort"] = effort }
        if let thinking { body["thinking"] = ["type": thinking] }
        if let enableThinking { body["enable_thinking"] = enableThinking }
    }

    package var summary: String {
        var details = [provider]
        if switchOnly { details.append("仅支持思考开关") }
        if let enableThinking { details.append("enable_thinking=\(enableThinking)") }
        if let thinking { details.append("thinking.type=\(thinking)") }
        if let effort { details.append("reasoning_effort=\(effort)") }
        if requestedEffort == nil { details.append("沿用服务商默认值，不发送推理参数") }
        return "推理档位=\(requestedEffort ?? "default")（\(details.joined(separator: "，"))）"
    }
}
