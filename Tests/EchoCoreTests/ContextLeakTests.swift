import EchoCore
import Foundation

enum LeakFixture {
    static let passage = "春天的图书馆在每周三下午安排一场小型读书会志愿者会提前准备桌椅和纸笔并在活动结束后整理书架方便第二天来访的小朋友阅读新书"
    static let english = "orange silver meadows gentle morning lanterns"
    static let first = String(repeating: "甲", count: 139) + passage + "，"
    static let second = String(repeating: "乙", count: 199) + "。"
    static let source = first + second
}

extension FixedHTTP {
    static func reply(_ text: String, sse: Bool = false) throws -> FixedHTTP {
        func encode(_ text: String) throws -> String {
            let choice = [sse ? "delta" : "message": ["content": text]]
            let data = try JSONSerialization.data(withJSONObject: ["choices": [choice]])
            return String(decoding: data, as: UTF8.self)
        }
        if !sse { return try FixedHTTP(body: encode(text)) }
        let mid = text.index(text.startIndex, offsetBy: text.count / 2)
        let lines = try [text[..<mid], text[mid...]].map { "data: " + (try encode(String($0))) + "\n" }
        return FixedHTTP(contentType: "text/event-stream", body: lines.joined() + "data: [DONE]\n")
    }
}

/// Ordered replies for a single worker. Inspect the final serialized messages.
actor ScriptedHTTP: LLMHTTPTransport {
    private let replies: [FixedHTTP]
    private(set) var messages: [[[String: String]]] = []

    init(_ replies: [FixedHTTP]) { self.replies = replies }

    func stream(for request: URLRequest) async throws -> LLMHTTPStream {
        let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
        guard let pair = body?["messages"] as? [[String: String]], pair.count == 2 else {
            throw TestFailure(description: "invalid request")
        }
        let index = messages.count
        messages.append(pair)
        guard index < replies.count else { throw TestFailure(description: "extra request") }
        return try await replies[index].stream(for: request)
    }
}

extension TestRunner {
    func contextLeakTests() async {
        let passage = LeakFixture.passage
        let english = LeakFixture.english
        func leaks(_ output: String, history: String? = nil, source: String = "现在请翻到下一页",
                   preceding: String? = nil, seam: Bool = false) -> Bool {
            let chunk = TranscriptChunk(index: 0, text: source, precedingContext: preceding,
                                        trailingSeam: seam ? .sentence : nil)
            return ContextLeakDetector(chunk: chunk, recentHistory: history).detectsLeak(in: output)
        }

        await runTest("leakDetectorChecksBoundariesAndSeparateHistoryEntries") {
            try expect(passage.count == 60, "wrong synthetic passage length")
            let history = "前言。" + passage + "，这里还有更多内容。"
            try expect(leaks(passage + "，", history: history), "comma-truncated copy accepted")
            try expect(leaks("1." + passage, history: history) && leaks("第二段。\n  ２、" + passage, history: history),
                       "numbered paragraph copy accepted")
            let reformatted = "• " + passage.prefix(15) + "，  \n" + passage.dropFirst(15) + "！"
            try expect(leaks("第一段。\n\n" + reformatted, history: "短条目\n" + history), "paragraph copy accepted")
            try expect(!leaks("正常开头" + passage + "正常结尾", history: history), "scanned arbitrary interior text")
            try expect(leaks("当前内容" + passage, preceding: history, seam: true), "trailing seam missed")
            try expect(!leaks("当前内容" + passage, preceding: history), "non-seam suffix scanned")
            let split = String(passage.prefix(15)) + "\n" + String(passage.dropFirst(15).prefix(15))
            try expect(!leaks(String(passage.prefix(30)), history: split), "stitched two independent entries")
            try expect(leaks(String(passage.prefix(30)), preceding: split), "split a single preceding context")
            try expect(!leaks(passage, history: passage, preceding: english), "checked the unsent history")
            try expect(!leaks(passage), "invented a reference")
        }

        await runTest("formattedParagraphsAndListsCheckCopiesButAllowSupportedText") {
            for (marker, value) in [("", passage), ("1. ", passage), ("• ", passage), ("- ", english), ("2. ", english)] {
                let output = "第一段。\n\n第二段。\n\n\(marker)\(value)\n\n结尾。"
                try expect(leaks(output, preceding: value) && leaks(output, history: value),
                           "formatted paragraph or list hid unsupported text")
                try expect(!leaks(output, source: "要点：" + value, preceding: value), "supported repetition rejected")
            }
            let path = "/src/orange/silver/meadows/gentle/morning/lanterns.txt"
            let identifier = "orange_silver_meadows_gentle_morning_lanterns"
            let terms = "SwiftPM、Echo 和 Qwen3-ASR"
            let reference = "\(terms)。\n\(path)\n\(identifier)"
            let output = "先检查 \(terms)。\n\n1. \(path)\n2. \(identifier)\n\n\(terms) 的配置没有变。"
            try expect(!leaks(output, preceding: reference) && !leaks(output, history: reference),
                       "normal terms or code references mistaken for prose")
            try expect(!leaks("前言。\n\n• \(path)\n• \(identifier)", preceding: english),
                       "code punctuation collapsed into matching English prose")
        }

        await runTest("leakDetectorThresholdsAndLiteralNormalization") {
            let mixed = String(passage.prefix(12)) + "abcdefghijkl"
            for value in [String(passage.prefix(24)), mixed, english] {
                try expect(leaks(value, history: value), "threshold excluded an exact boundary")
                try expect(!leaks(String(value.dropLast()), history: value), "short overlap triggered")
            }
            let narrow = String(passage.prefix(11)) + "abcdefghijklm"
            try expect(!leaks(narrow, history: narrow), "too few Han characters")
            try expect(leaks("ＯＲＡＮＧＥ， SILVER\nMeadows — GENTLE morning... lanterns", preceding: english),
                       "NFKC, punctuation, whitespace or English case mismatch")
            for delimiter in ["/", "_", "::"] {
                let identifier = english.replacingOccurrences(of: " ", with: delimiter)
                try expect(!leaks(identifier, history: english) && !leaks(english, history: identifier),
                           "normalized path or identifier mistaken for prose")
            }
            for value in [String(repeating: "1234567890", count: 6), String(repeating: "一二三四五六七八九零", count: 3),
                          "a verylongword followedbyanother and anotherlongword",
                          "single_identifier_with_many_very_long_segments_without_spaces",
                          "/example/orange/silver/meadows/gentle/morning/lanterns.txt"] {
                try expect(!leaks(value, history: value), "numbers, path, identifier or fewer than six words triggered")
            }
        }

        await runTest("leakDetectorDoesNotExemptChineseTechnicalProseAsAnIdentifier") {
            for value in ["/example/" + passage + "/archive.txt", "test_" + passage] {
                try expect(leaks(value, history: value), "a code delimiter hid an entire Chinese passage")
            }
            for token in ["src/main", "user_name", "Type::member"] {
                let sentence = "请先检查" + token + "对应的配置文件再核对每次构建生成的资源是否完整"
                let plain = sentence.filter { $0.isLetter || $0.isNumber }
                try expect(leaks(sentence, history: sentence) && leaks(plain, history: sentence) &&
                           leaks(sentence, preceding: plain), "Chinese prose was exempted as a code token")
            }
        }

        await runTest("leakDetectorUsesLiteralSupportForNumberRewritesAt24Characters") {
            let spoken = "第一组有两人第二组有三人第三组有四人第四组有五人"
            let digits = "第1组有2人第2组有3人第3组有4人第4组有5人"
            try expect(digits.count == 24, "wrong number rewrite boundary")
            // Dense rewrites share no six-character run with the source, even when the values agree.
            try expect(leaks(digits, history: digits, source: spoken) && leaks(digits, source: spoken, preceding: digits),
                       "semantic equivalence incorrectly counted as literal source support")
            try expect(!leaks(String(digits.dropLast()), history: digits, source: spoken), "23-character match triggered")
            try expect(!leaks(digits, history: spoken, source: spoken), "history matched across numeral systems")
            try expect(!leaks(digits, history: digits, source: digits), "literal repetition rejected")
            let local = digits.replacingOccurrences(of: "第1组", with: "第一组")
            try expect(!leaks(digits, history: digits, source: local), "isolated number rewrite rejected")

            let numbers = "零零一二三四五六七八九零001234567890"
            try expect(numbers.count == 24 && !leaks(numbers, history: numbers), "pure digit string with 12 Han characters rejected")
        }

        await runTest("leakDetectorAllowsRealRepetitionAndLocalCorrections") {
            let short = "本次共有14个小组参加了活动"
            try expect(short.count == 14 && !leaks(short, history: short, source: "本次共有十四个小组参加了活动"),
                       "short number normalization blocked")
            try expect(!leaks("Wanda Voice", history: "Wanda Voice", source: "Wonder Boys"), "glossary correction blocked")
            try expect(!leaks(passage, history: passage, source: "再说一次" + passage), "real repetition rejected")
            let corrected = passage.replacingOccurrences(of: "每周三", with: "每周3")
                .replacingOccurrences(of: "志愿者", with: "自愿者").replacingOccurrences(of: "书架", with: "书价")
            try expect(!leaks(passage, source: corrected, preceding: passage), "local corrections blocked")
            try expect(!leaks(passage, history: passage, source: String(passage.prefix(45))), "mostly supported copy blocked")
            let sparse = passage.prefix(6) + "别的内容" + passage.dropFirst(20).prefix(6) + "再说" + passage.suffix(6)
            try expect(leaks(passage, history: passage, source: String(sparse)), "unsupported continuous addition missed")
            try expect(!leaks(passage, source: String(passage.dropFirst(15).prefix(30)), preceding: passage),
                       "short separated gaps were incorrectly combined")
        }

        await runTest("leakRetryStripsDynamicContextButPreservesSourceGlossaryAndSafeProgress") {
            for sse in [true, false] {
                let suspect = "<transcript>" + passage + "，</transcript>"
                let clean = sse ? "下一页。" : String(repeating: "干净", count: 56)
                let http = try ScriptedHTTP([.reply(suspect, sse: sse), .reply(clean, sse: sse)])
                let log = ProgressLog()
                let polisher = OpenAICompatiblePolisher(config: LLMConfig(apiKey: "fixture"),
                                                       vocab: Vocab.parse("FixtureGlossary"), transport: http)
                let result = try await polisher.polish(rawTranscript: "现在翻到下一页", activeApp: "FixtureApp",
                                                       recentHistory: passage + "\n另一条记录") { log.append($0) }
                let requests = await http.messages
                try expect(requests.count == 2 && result.text == clean && !result.skipped && result.chunkCount == 1,
                           "wrong retry count or leaked output")
                let first = requests[0][1]["content"] ?? "", retry = requests[1][1]["content"] ?? ""
                try expect(first.contains("FixtureApp") && first.contains("<recent_history>") && first.contains(passage),
                           "initial context missing")
                try expect(requests[0][0] == requests[1][0] && requests[1][0]["content"]?.contains("FixtureGlossary") == true &&
                           retry == PromptBuilder.userPrompt(rawTranscript: "现在翻到下一页", activeApp: nil),
                           "unsafe retry body or lost glossary")
                let progress = log.snapshots
                try expect(progress.allSatisfy { $0.previewText.isEmpty && $0.chunkCount == 1 } &&
                           progress.dropLast().allSatisfy { $0.completedChunks == 0 } && progress.last?.completedChunks == 1,
                           "leaked preview or duplicate completion")
                let counts = progress.map(\.generatedChars)
                try expect(counts == counts.sorted() && counts.last == max(suspect.count, clean.count),
                           "progress regressed or attempts were added together")
            }
        }

        await runTest("leakRetryStillChecksOriginalEntriesAndProtectsHTTPErrors") {
            for httpError in [true, false] {
                let second = try httpError ? FixedHTTP(status: 400, body: #"{"error":{"message":"PrivateMarker"}}"#)
                    : FixedHTTP.reply(english, sse: true)
                let http = try ScriptedHTTP([.reply(passage), second])
                let log = ProgressLog()
                let polisher = OpenAICompatiblePolisher(config: LLMConfig(apiKey: "fixture"), vocab: Vocab(), transport: http)
                do {
                    _ = try await polisher.polish(rawTranscript: "现在翻到下一页", recentHistory: passage + "\n" + english) {
                        log.append($0)
                    }
                    throw TestFailure(description: "accepted bad retry")
                } catch let error as PolishError {
                    switch error {
                    case .httpError(400, let summary) where httpError:
                        try expect(!summary.contains("PrivateMarker"), "retry HTTP summary exposed private context")
                    case .contextLeak where !httpError:
                        try expect(!error.localizedDescription.contains(english) && !error.localizedDescription.contains(passage),
                                   "detector returned matching text")
                    default: throw TestFailure(description: "unexpected retry failure")
                    }
                }
                let requests = await http.messages
                try expect(requests.count == 2 && log.snapshots.allSatisfy { $0.previewText.isEmpty && $0.completedChunks == 0 },
                           "unbounded retry or failed chunk published")
            }
        }

        await runTest("leakDetectorIgnoresGlossaryAppAndUnsentTranslationHistory") {
            let http = try ScriptedHTTP([.reply(passage), .reply(passage)])
            let polisher = OpenAICompatiblePolisher(config: LLMConfig(apiKey: "fixture"), vocab: Vocab.parse(passage), transport: http)
            for mode in [OutputMode.polish, .translateToEnglish] {
                let result = try await polisher.polish(rawTranscript: "现在翻到下一页", activeApp: passage,
                                                       recentHistory: mode == .polish ? nil : passage, mode: mode)
                try expect(result.text == passage, "static or unsent context caused rejection")
            }
            let requests = await http.messages
            try expect(requests.count == 2 && requests.allSatisfy { $0[1]["content"]?.contains("<recent_history>") == false },
                       "unnecessary retries or unexpected history")
        }
    }
}
