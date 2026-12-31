import Foundation

/// Reduce upstream errors before they can reach a log, menu, or history entry.
package enum ErrorSanitizer {
    package static func endpointSummary(_ rawURL: String, apiKey: String = "") -> String {
        compact(redactSecrets(sanitizedEndpoint(rawURL, apiKey: apiKey), apiKey: apiKey))
    }

    private static func sanitizedEndpoint(_ rawURL: String, apiKey: String) -> String {
        guard var parts = URLComponents(string: rawURL, encodingInvalidCharacters: false),
              parts.scheme != nil, let host = parts.host, !host.isEmpty, parts.url != nil else {
            return "无效地址"
        }
        parts.user = nil
        parts.password = nil
        parts.query = nil
        parts.fragment = nil
        // Inspect decoded path separators and whitespace too (e.g. Bearer%20…).
        guard let path = parts.percentEncodedPath.removingPercentEncoding else { return "无效地址" }
        let credential = #"(?i)sk-|/(?:bearer|(?:api[ _-]?)?key|(?:access[ _-]?)?token|authorization|password)[/\s:=_-]"#
        // Adjacent URLs without whitespace can otherwise leave the second userinfo in the first path.
        if path.contains("://") || (!apiKey.isEmpty && path.contains(apiKey))
            || path.range(of: credential, options: .regularExpression) != nil {
            parts.path = "/***"
        }
        return parts.string ?? "无效地址"
    }

    // Both error_code and error_message can echo private vocabulary.
    static func asrInferenceErrorSummary(code: String?) -> String {
        switch code {
        case "InvalidApiKey", "AuthenticationError": return "百炼 API Key 无效或鉴权失败"
        case "AccessDenied", "Forbidden": return "无权访问该模型或服务未开通"
        case "Throttling", "RateLimitExceeded": return "请求频率超限"
        case "InvalidParameter": return "请求参数无效"
        case "ModelNotFound", "InvalidModel": return "指定的语音模型不可用"
        case "QuotaExceeded", "InsufficientQuota": return "服务额度不足"
        default: return "上游语音服务返回错误"
        }
    }

    private static let fallback = "上游服务未提供可显示的错误摘要"

    // In-band errors can echo the entire prompt, including the app name and history.
    // Keep only known diagnostic labels, never arbitrary messages or provider-specific codes.
    static func llmErrorSummary(_ error: Any) -> String {
        let fields = error as? [String: Any]
        for key in ["code", "type"] {
            switch fields?[key] as? String {
            case "rate_limit_exceeded": return "请求频率超限"
            case "insufficient_quota": return "服务额度不足"
            case "invalid_request_error": return "请求无效"
            default: continue
            }
        }
        return fallback
    }

    package static func httpSummary(
        _ body: String, apiKey: String = "", transcript: String = "", hasPrivateContext: Bool = false
    ) -> String {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary: String
        if let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
            let fields = json["error"] as? [String: Any] ?? json
            // A provider may quote just one history line, an app name, or part of a chunk.
            // Substring replacement cannot reliably remove these, so only return local labels.
            if hasPrivateContext { return llmErrorSummary(fields) }
            summary = ["type", "code", "message"].compactMap { key -> String? in
                if let value = fields[key] as? String { return value }
                return (fields[key] as? NSNumber)?.stringValue
            }.joined(separator: " · ")
        } else {
            // Never preview a truncated JSON object, HTML page, or long unstructured response.
            guard !hasPrivateContext, text.count <= 120,
                  !text.hasPrefix("{"), !text.hasPrefix("["), !text.hasPrefix("<") else {
                return fallback
            }
            summary = text
        }
        let fence = summary.range(of: #"(?i)<\s*/?\s*(?:recent_history|context|transcript)"#, options: .regularExpression)
        let prefix = String(summary[..<(fence?.lowerBound ?? summary.endIndex)])
        // A one-character transcript can break a URL scheme or a credential marker.
        // Sanitize both sides of an echoed transcript before masking, then truncate once.
        var safe = redactedContent(prefix, apiKey: apiKey)
        if !transcript.isEmpty {
            let needle = redactedContent(transcript, apiKey: apiKey)
            if !needle.isEmpty { safe = safe.replacingOccurrences(of: needle, with: "***") }
        }
        return compact(safe)
    }

    private static let embeddedURL = try? NSRegularExpression(pattern: #"(?i)(?:https?|wss?)://[^\s<>"]+"#)

    static func redact(_ message: String, apiKey: String = "") -> String {
        compact(redactedContent(message, apiKey: apiKey))
    }

    private static func redactedContent(_ message: String, apiKey: String) -> String {
        guard let embeddedURL else { return fallback }
        let text = NSMutableString(string: message)
        let matches = embeddedURL.matches(in: message, range: NSRange(location: 0, length: text.length))
        for match in matches.reversed() {
            let summary = sanitizedEndpoint(text.substring(with: match.range), apiKey: apiKey)
            text.replaceCharacters(in: match.range, with: summary)
        }
        return redactSecrets(text as String, apiKey: apiKey)
    }

    // endpointSummary also uses this pass; do not scan the sanitized URL recursively.
    private static func redactSecrets(_ message: String, apiKey: String) -> String {
        var text = message
        for pattern in [
            #"(?i)bearer\s+["']?[^\s,;"']+"#,
            #"(?i)sk-[a-z0-9_./+=-]+"#,
            #"(?i)(api[ _-]?key|(?:access[_-]?)?token|authorization|password)\b["']?\s*[:=]\s*["']?[^\s,;"']+"#
        ] {
            text = text.replacingOccurrences(of: pattern, with: "***", options: .regularExpression)
        }
        if !apiKey.isEmpty { text = text.replacingOccurrences(of: apiKey, with: "***") }
        if let fence = text.range(of: "<transcript", options: .caseInsensitive) {
            text.removeSubrange(fence.lowerBound...)
        }
        return text
    }

    private static func compact(_ text: String) -> String {
        let clean = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !clean.isEmpty else { return fallback }
        return clean.count > 120 ? String(clean.prefix(119)) + "…" : clean
    }
}
