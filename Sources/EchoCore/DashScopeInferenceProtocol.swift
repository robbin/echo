import Foundation

public enum InferenceEventParser {
    private struct EmptyObject: Encodable {}

    private struct Request<Payload: Encodable>: Encodable {
        let header: RequestHeader
        let payload: Payload
    }

    private struct RequestHeader: Encodable {
        let action: String
        let task_id: String
        let streaming = "duplex"
    }

    private struct RunTask: Encodable {
        let task_group = "audio"
        let task = "asr"
        let function = "recognition"
        let model: String
        let input = EmptyObject()
        let parameters: Parameters
    }

    private struct Parameters: Encodable {
        let format = "pcm"
        let sample_rate = AudioFormat.sampleRate
        let max_sentence_silence: Int
        let disfluency_removal_enabled = false
        let vocabulary: [String: Int]?
    }

    private struct FinishTask: Encodable {
        let input = EmptyObject()
    }

    private static func encode(_ request: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            return String(decoding: try encoder.encode(request), as: UTF8.self)
        } catch {
            throw ASRError.invalidRequestPayload
        }
    }

    public static func buildRunTaskPayload(config: ASRConfig, hotwords: [String: Int], taskID: String) throws -> String {
        let model = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw ASRError.missingModel }
        let parameters = Parameters(max_sentence_silence: config.vadSilenceMs,
                                    vocabulary: hotwords.isEmpty ? nil : hotwords)
        return try encode(Request(header: RequestHeader(action: "run-task", task_id: taskID),
                                  payload: RunTask(model: model, parameters: parameters)))
    }

    public static func buildFinishTaskPayload(taskID: String) throws -> String {
        try encode(Request(header: RequestHeader(action: "finish-task", task_id: taskID), payload: FinishTask()))
    }

    private enum Event: String {
        case started = "task-started"
        case finished = "task-finished"
        case failed = "task-failed"
        case result = "result-generated"
    }

    private struct Response: Decodable {
        struct Header: Decodable {
            let event: String
            let task_id: String?
            let error_code: String?
        }

        struct ResultPayload: Decodable {
            struct Output: Decodable {
                let sentence: Sentence
            }
            let output: Output
        }

        let header: Header
        let sentence: Sentence?

        private enum CodingKeys: CodingKey { case header, payload }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            header = try c.decode(Header.self, forKey: .header)
            // Other events have unrelated payloads. A missing or malformed result is rejected after task validation.
            if header.event == Event.result.rawValue {
                sentence = try? c.decode(ResultPayload.self, forKey: .payload).output.sentence
            } else {
                sentence = nil
            }
        }
    }

    private struct Sentence: Decodable {
        struct Stash: Decodable {
            let text: String?
        }
        let heartbeat: Bool?
        let sentence_begin: Bool?
        let sentence_end: Bool?
        let text: String?
        let stash: Stash?

        var event: RealtimeServerEvent {
            if heartbeat == true { return .ignored(type: "heartbeat") }
            guard let text else { return .protocolError("缺少转写文本") }
            let draft = stash?.text ?? ""
            if sentence_end == true {
                return draft.isEmpty ? .completed(transcript: text) : .completedWithNext(transcript: text, nextPartial: draft)
            }
            if sentence_begin == true && text.isEmpty && draft.isEmpty { return .speechStarted }
            return .partialText(text: text, stash: draft)
        }
    }

    public static func parse(jsonString: String, expectedTaskID: String) -> RealtimeServerEvent {
        guard let response = try? JSONDecoder().decode(Response.self, from: Data(jsonString.utf8)),
              !response.header.event.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .protocolError("无效的 JSON 或缺少事件类型")
        }
        let header = response.header
        guard let event = Event(rawValue: header.event) else { return .ignored(type: header.event) }
        guard header.task_id == expectedTaskID else { return .protocolError("任务 ID 不匹配") }
        switch event {
        case .started: return .sessionUpdated
        case .finished: return .sessionFinished
        case .failed:
            return .serverError(code: nil, message: ErrorSanitizer.asrInferenceErrorSummary(code: header.error_code))
        case .result:
            return response.sentence?.event ?? .protocolError("无效的转写结果")
        }
    }
}
