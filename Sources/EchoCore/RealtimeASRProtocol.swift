import Foundation

public enum ASRError: Error, LocalizedError {
    case unsupportedProvider
    case missingModel
    case invalidRequestPayload
    case missingAPIKey(String)
    case invalidEndpoint(String)
    case serverError(code: String?, message: String)
    case disconnected(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedProvider:
            return "不支持的 ASR 协议（仅支持 dashscope-inference 或 dashscope-realtime）"
        case .missingModel:
            return "未配置 ASR 模型名称（请在 config.json 填写 asr.model）"
        case .invalidRequestPayload:
            return "ASR 请求报文编码失败"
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
    case completedWithNext(transcript: String, nextPartial: String)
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
            complete(transcript, nextPartial: "")
        case .completedWithNext(let transcript, let nextPartial):
            complete(transcript, nextPartial: nextPartial)
        default:
            break
        }
    }

    private mutating func complete(_ transcript: String, nextPartial: String) {
        let clean = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = nextPartial.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty && next.isEmpty {
            flushPartialAsSegment()
            return
        }
        // A new draft replaces the old stash; don't commit it as part of the previous sentence.
        let segment = clean.isEmpty ? currentText.trimmingCharacters(in: .whitespacesAndNewlines) : clean
        if !segment.isEmpty { completedSegments.append(segment) }
        currentText = next
        currentStash = ""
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
