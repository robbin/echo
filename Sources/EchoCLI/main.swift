import EchoCore
import Foundation

@main
struct EchoCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else {
            printUsage()
            return
        }

        do {
            let options = Array(args.dropFirst())
            switch command {
            case "doctor":
                guard options.isEmpty else { usageError("doctor 不接受参数：\(options[0])") }
                try runDoctor()
            case "polish":
                try await runPolish(args: options)
            case "replay":
                try await runReplay(args: options)
            case "history":
                try runHistory(args: options)
            case "-h", "--help", "help":
                printUsage()
            default:
                usageError("未知命令：\(command)")
            }
        } catch DecodingError.dataCorrupted(let context) where context.codingPath.last?.stringValue == "silenceAutoStopSeconds" {
            FileHandle.standardError.write(Data("配置错误：silenceAutoStopSeconds 必须是 0 或 20...600 的整数秒\n".utf8))
            exit(1)
        } catch {
            FileHandle.standardError.write(Data("错误：\(error.localizedDescription)\n".utf8))
            if command == "replay", args.contains("--save-history"), case PipelineFailure.asrFailed = error {
                FileHandle.standardError.write(Data("录音已保留在 recordings/pending/。\n".utf8))
            }
            exit(1)
        }
    }

    static func usageError(_ message: String) -> Never {
        FileHandle.standardError.write(Data("参数错误：\(message)\n".utf8))
        printUsage()
        exit(2)
    }

    static func printUsage() {
        print("""
        echo-cli — Echo 语音转文字命令行调试与回放工具

        用法：
          echo-cli doctor                                 只读检查配置、词表与 API Key 就绪状态
          echo-cli polish [--translate] [--app <应用基础名>] <文本>  测试中文整理或单步英文直译
          echo-cli replay [--fast] [--no-polish | --translate] [--verbose] [--save-history | --no-history] <audio.wav|pcm>
                                                          回放 16kHz 单声道音频，默认隔离历史与录音（同 --no-history）
                                                          --save-history 才写入所选配置目录
          echo-cli history [--all]                        查看最近转写历史记录（默认前 20 条）
        """)
    }

    private static func asrModelSummary(_ model: String, apiKey: String) -> String {
        let clean = model.components(separatedBy: CharacterSet.controlCharacters.union(.newlines))
            .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return "未配置" }
        // A pasted URL or credential is not a model name. Check before truncating secrets.
        if (!apiKey.isEmpty && clean.contains(apiKey)) || clean.contains("://") || clean.contains("?") ||
            clean.contains("@") || clean.lowercased().contains("sk-") { return "***" }
        return clean.count > 100 ? String(clean.prefix(99)) + "…" : clean
    }

    static func runDoctor() throws {
        let saved = try ConfigLoader.readIfPresent()
        let config = saved ?? EchoConfig()
        let vocab = Vocab.load(from: config.resolvedVocabURL)
        let asrKey = config.asr.resolvedAPIKey()
        let llmKey = config.llm.resolvedAPIKey()

        print("配置文件：\(EchoPaths.configFile.path)")
        if saved == nil { print("尚未创建，将使用默认配置") }
        print("词表文件：\(config.resolvedVocabURL.path)（词条 \(vocab.terms.count) 个，纠错映射 \(vocab.mappings.count) 条）")
        let endpoint = config.asr.endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "未配置" : ErrorSanitizer.endpointSummary(config.asr.endpoint, apiKey: asrKey)
        let model = asrModelSummary(config.asr.model, apiKey: asrKey)
        print("ASR 节点：\(endpoint) · 协议 \(config.asr.provider) · 模型 \(model)")
        print("ASR Key：\(asrKey.isEmpty ? "未配置（请填 config.json asr.apiKey 或环境变量 \(config.asr.apiKeyEnv)）" : "已配置（长度 \(asrKey.count)）")")
        print("LLM 节点：\(ErrorSanitizer.endpointSummary(config.llm.baseUrl, apiKey: llmKey)) · 模型 \(config.llm.model)")
        let inheritance = config.llm.translationInheritsReasoningEffort ? "继承基础档位" : "独立档位"
        print("中文整理：\(ReasoningRequest(config: config.llm, mode: .polish).summary)")
        print("英文直译：\(ReasoningRequest(config: config.llm, mode: .translateToEnglish).summary) · \(inheritance)")
        print("LLM Key：\(llmKey.isEmpty ? "未配置（请填 config.json llm.apiKey 或环境变量 \(config.llm.apiKeyEnv)）" : "已配置（长度 \(llmKey.count)）")")
        let keys = HotkeyPresentation(ValidatedHotkeys(config))
        func describe(_ group: HotkeyPresentation.Group) -> String {
            guard !group.messages.isEmpty else { return group.displayName }
            return "\(group.displayName)（\(group.messages.joined(separator: "；"))）"
        }
        print("主热键：\(describe(keys.primary))")
        print("英文直译热键：\(describe(keys.translate))")
        print("热键模式：\(config.hotkeyMode == .hybrid ? "混合模式（短按开关 / 长按松手即停）" : "点按开关")")
        let timeout = config.silenceAutoStopSeconds
        print("静默自动结束：" + (timeout == 0 ? "已关闭" : "\(timeout) 秒（结束前 10 秒提醒）"))
        print("英文翻译：\(config.llm.translationReadinessError()?.localizedDescription ?? "已就绪")")
    }

    static func runPolish(args: [String]) async throws {
        var mode: OutputMode = .polish
        var activeApp: String?
        var textParts: [String] = []
        var arguments = args.makeIterator()
        while let arg = arguments.next() {
            switch arg {
            case "--translate": mode = .translateToEnglish
            case "--app":
                guard let name = arguments.next(), !name.hasPrefix("--"), !name.isEmpty else {
                    usageError("--app 需要应用名称")
                }
                activeApp = name // Both modes sanitize this in PromptBuilder.
            default:
                guard !arg.hasPrefix("--") else { usageError("未知选项：\(arg)") }
                textParts.append(arg)
            }
        }
        let raw = textParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { usageError("请提供待处理文本") }

        let config = try ConfigLoader.readIfPresent() ?? EchoConfig()
        if mode == .translateToEnglish, let error = config.llm.translationReadinessError() { throw error }
        let vocab = Vocab.load(from: config.resolvedVocabURL)
        let polisher = OpenAICompatiblePolisher(config: config.llm, vocab: vocab)
        let result = try await polisher.polish(rawTranscript: raw, activeApp: activeApp, mode: mode)

        let chunkInfo = result.chunkCount > 1 ? "（共 \(result.chunkCount) 段）" : ""
        print("耗时：\(result.latencyMs) ms\(chunkInfo)\(result.skipped ? "（已跳过润色）" : "")")
        print("结果：\n\(result.text)")
    }

    static func runReplay(args: [String]) async throws {
        var fast = false
        var noPolish = false
        var mode: OutputMode = .polish
        var verbose = false
        var saveHistory = false
        var audioPath: String?

        for arg in args {
            switch arg {
            case "--fast": fast = true
            case "--no-polish": noPolish = true
            case "--translate": mode = .translateToEnglish
            case "--verbose": verbose = true
            case "--save-history": saveHistory = true
            case "--no-history": break // Explicit alias for the isolated default.
            default:
                guard !arg.hasPrefix("--") else { usageError("未知选项：\(arg)") }
                guard audioPath == nil else { usageError("只能指定一个音频文件") }
                audioPath = arg
            }
        }

        if mode == .translateToEnglish && noPolish {
            usageError("--translate 与 --no-polish 不能同时指定")
        }
        guard let audioPath, !audioPath.isEmpty else { usageError("请指定 16kHz 单声道 16-bit WAV 或 PCM 文件路径") }

        if saveHistory && args.contains("--no-history") {
            usageError("--save-history 与 --no-history 不能同时指定")
        }
        let config = try saveHistory ? ConfigLoader.load() : (ConfigLoader.readIfPresent() ?? EchoConfig())
        if mode == .translateToEnglish, let error = config.llm.translationReadinessError() { throw error }
        guard !config.asr.resolvedAPIKey().isEmpty else {
            throw ASRError.missingAPIKey(config.asr.apiKeyEnv)
        }
        let url = EchoPaths.expandTilde(audioPath)
        let pcm = try AudioFormat.readPCM16(from: url)
        let durationSec = Double(pcm.count) / Double(AudioFormat.bytesPerSecond)
        print(String(format: "音频：%@（%.2f 秒，%d 字节）", url.lastPathComponent, durationSec, pcm.count))

        let fm = FileManager.default
        let temp = saveHistory ? nil : fm.temporaryDirectory.appendingPathComponent("echo-replay-\(UUID().uuidString)")
        if let temp {
            try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        defer {
            if let temp {
                do { try fm.removeItem(at: temp) }
                catch { FileHandle.standardError.write(Data("无法清理临时回放目录：\(temp.path)\n".utf8)) }
            }
        }
        let historyStore = HistoryStore(
            fileURL: temp?.appendingPathComponent("history/entries.jsonl") ?? EchoPaths.historyFile,
            recordingsDir: temp?.appendingPathComponent("recordings") ?? EchoPaths.recordingsDirectory,
            limit: config.historyLimit, keepRecordings: config.keepAudioRecordings
        )
        var onLiveText: (@Sendable (String) -> Void)?
        var onLog: (@Sendable (String) -> Void)?
        if verbose {
            onLiveText = { text in print("[实时] \(text)") }
            onLog = { msg in print("[ws] \(msg)") }
        }
        let pipeline = RecordingPipeline(
            config: config,
            historyStore: historyStore,
            onLiveText: onLiveText,
            onLog: onLog
        )

        try await pipeline.start(activeApp: "echo-cli", outputMode: mode)

        let chunkSize = (AudioFormat.bytesPerSecond * 100) / 1000 // 100ms = 3200 bytes
        let sleepNs: UInt64 = fast ? 25_000_000 : 100_000_000
        do {
            for offset in stride(from: 0, to: pcm.count, by: chunkSize) {
                try Task.checkCancellation()
                let end = min(pcm.count, offset + chunkSize)
                await pipeline.appendAudio(pcm.subdata(in: offset..<end))
                try await Task.sleep(nanoseconds: sleepNs)
            }
        } catch {
            await pipeline.cancel()
            throw error
        }

        guard let completion = try await pipeline.finishAndPolish(skipPolish: noPolish, outputMode: mode) else {
            print("未识别出有效语音内容。")
            return
        }

        print("\n=== ASR 原文（收尾等待 \(completion.entry.asrLatencyMs ?? 0) ms） ===")
        print(completion.entry.rawText)
        if let warning = completion.entry.asrWarning { print("识别告警：\(warning)") }
        if !noPolish {
            let title = mode == .translateToEnglish ? "英文直译结果" : "润色结果"
            let chunkInfo = completion.chunkCount > 1 ? "，共 \(completion.chunkCount) 段" : ""
            print("\n=== \(title)（耗时 \(completion.entry.polishLatencyMs ?? 0) ms\(chunkInfo)\(completion.usedRawFallback ? "，润色失败已回退原文" : "")） ===")
            print(completion.textToOutput)
            if completion.usedRawFallback, let err = completion.entry.errorMessage {
                print("润色告警：\(err)")
            }
        }
    }

    static func runHistory(args: [String]) throws {
        var showAll = false
        for arg in args {
            switch arg {
            case "--all": showAll = true
            default: usageError("history 不接受参数：\(arg)")
            }
        }
        let config = try ConfigLoader.readIfPresent() ?? EchoConfig()
        let store = HistoryStore(limit: config.historyLimit, keepRecordings: config.keepAudioRecordings)
        let defaultLimit = 20
        let (items, totalCount) = store.recentPage(limit: showAll ? .max : defaultLimit)
        if items.isEmpty {
            print("暂无历史记录。")
            return
        }
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm:ss"
        func latency(_ ms: Int?) -> String { ms.map { "\($0)ms" } ?? "-" }
        for (idx, item) in items.enumerated() {
            let summary = [item.historyBadges, item.preview].filter { !$0.isEmpty }.joined(separator: " ")
            let timing = "ASR收尾 \(latency(item.asrLatencyMs)), LLM \(latency(item.polishLatencyMs))"
            print("[\(idx + 1)] \(fmt.string(from: item.createdAt)) (\(String(format: "%.1fs", item.durationSeconds)), \(item.status.rawValue), \(timing)) \(summary)")
        }
        if !showAll && totalCount > defaultLimit {
            print("仅展示最近 \(defaultLimit) 条（共 \(totalCount) 条），加 --all 查看全部。")
        }
    }
}
