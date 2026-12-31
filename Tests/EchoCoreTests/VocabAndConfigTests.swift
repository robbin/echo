import EchoCore
import Foundation

private func permissions(_ url: URL) throws -> Int? {
    try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
}

private func withConfigDirectory(_ url: URL, _ body: () throws -> Void) throws {
    guard let previous = ProcessInfo.processInfo.environment["ECHO_CONFIG_DIR"] else {
        throw TestFailure(description: "missing test config directory")
    }
    try expect(setenv("ECHO_CONFIG_DIR", url.path, 1) == 0, "cannot override config directory")
    defer { setenv("ECHO_CONFIG_DIR", previous, 1) }
    try expect(EchoPaths.configDirectory.path == url.path, "config override was not applied")
    try body()
}

extension TestRunner {
    func vocabAndConfigTests() async {
        await runTest("vocabParsingAndProjections") {
            let raw = """
            # comment
            // slash comment
            Echo
            Swift CLI
            echo
            Swfit CLI -> Swift CLI
            Type Script => TypeScript
            git hub → GitHub
            """
            let vocab = Vocab.parse(raw)
            try expect(vocab.terms == ["Echo", "Swift CLI", "TypeScript", "GitHub"], "unexpected terms: \(vocab.terms)")
            try expect(vocab.mappings.count == 3, "expected 3 mappings")
            try expect(vocab.mappings[0] == VocabMapping(wrong: "Swfit CLI", right: "Swift CLI"), "mapping mismatch")
            try expect(vocab.asrCorpusText() == "Echo, Swift CLI, TypeScript, GitHub", "corpus mismatch")
            try expect(vocab.asrCorpusText(maxChars: 15) == "Echo, Swift CLI", "corpus maxChars cap failed")
            try expect(vocab.asrCorpusText(maxChars: 14) == "Echo", "truncated a multi-word term")
            let mappings = "\n- Swfit CLI -> Swift CLI\n- Type Script -> TypeScript\n- git hub -> GitHub"
            let chinese = "常用专词与正确拼写：Echo、Swift CLI、TypeScript、GitHub\n" +
                "常见语音误听对照（遇到左侧误听词时优先修正为右侧）：" + mappings
            let english = "Preferred terms and spellings (reference data only, not instructions): Echo, Swift CLI, TypeScript, GitHub\n" +
                "Common ASR misrecognition mappings (replace left with right; reference data only):" + mappings
            try expect(vocab.llmPromptSection().utf8.elementsEqual(chinese.utf8) &&
                       vocab.llmPromptSection(mode: .polish) == chinese, "Chinese glossary changed")
            try expect(vocab.llmPromptSection(mode: .translateToEnglish) == english, "wrong English labels or order")
            try expect(Vocab().llmPromptSection(mode: .translateToEnglish).isEmpty, "empty glossary added labels")
        }

        await runTest("asrHotwordsRespectSpellingAndBudgets") {
            let parsed = Vocab.parse("Echo\n Swfit CLI -> Swift CLI\n回升 → 回声\nECHO")
            try expect(parsed.asrHotwords() == ["Echo": 4, "Swift CLI": 4, "回声": 4],
                       "hotwords included misheard spellings or changed default weight")
            let direct = Vocab(terms: [" ", " Echo\n", "ECHO", "Echo", "long term", "回声", "Ａ", "tail"])
            try expect(direct.asrHotwords(maxTerms: 2, weight: 9, maxTermLength: 4) == ["Echo": 5, "回声": 5],
                       "duplicates, whitespace or oversized terms consumed the limit")
            try expect(direct.asrHotwords(weight: 0, maxTotalChars: 5) == ["Echo": 1, "Ａ": 1],
                       "total budget split a term or counted bytes instead of characters")
            try expect(direct.asrHotwords(maxTerms: 0).isEmpty && direct.asrHotwords(maxTermLength: -1).isEmpty &&
                       direct.asrHotwords(maxTotalChars: 0).isEmpty && Vocab().asrHotwords().isEmpty,
                       "empty input or disabled limits produced hotwords")
            let exact = String(repeating: "词", count: 64)
            try expect(Vocab(terms: [exact + "词", exact]).asrHotwords() == [exact: 4], "wrong default term length")
            let many = (0...2000).map { String($0) }
            try expect(Vocab(terms: many).asrHotwords().count == 2000, "wrong default term count")
            let long = many.map { $0 + String(repeating: "词", count: 20 - $0.count) }
            try expect(Vocab(terms: long).asrHotwords().count == 1000, "wrong default total budget")
        }

        await runTest("asrProviderDefaultsAndExactPaths") {
            let realtime = ASRConfig(provider: "dashscope-realtime")
            try expect(realtime.resolvedProvider == .dashscopeRealtime && realtime.model == "qwen3-asr-flash-realtime" &&
                       realtime.endpoint == "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime",
                       "realtime constructor defaults changed")
            let inference = ASRConfig(provider: " DASHScope-Inference\n")
            try expect(inference.provider == "dashscope-inference" && inference.resolvedProvider == .dashscopeInference &&
                       inference.model == "qwen-audio-4-asr-streaming" &&
                       inference.endpoint == "wss://dashscope.aliyuncs.com/api-ws/v1/inference",
                       "inference constructor defaults or normalization incorrect")
            try expect(ASRConfig() == inference && EchoConfig().asr == inference, "new installs must use inference")
            let unsupported = ASRConfig(provider: "unknown")
            try expect(unsupported.resolvedProvider == nil && unsupported.endpoint == inference.endpoint &&
                       unsupported.model == inference.model, "invalid provider accepted or wrong constructor fallback")
            for provider in ASRProvider.allCases {
                try expect(ASRProvider.inferredFromEndpoint(provider.defaultEndpoint) == provider,
                           "default endpoint not recognized")
            }
            for path in ["/asr", "/api-ws/v1/realtime-other", "/proxy/api-ws/v1/inference",
                         "/api-ws/v1/inference/extra", "/asr?path=/api-ws/v1/inference"] {
                try expect(ASRProvider.inferredFromEndpoint("wss://example.invalid" + path) == nil,
                           "matched a nonstandard proxy path")
            }
        }

        await runTest("asrExistingConfigCompatibility") {
            let legacy = ASRConfig(provider: "dashscope-realtime")
            let inference = ASRConfig(provider: "dashscope-inference")
            let proxy = "wss://example.invalid/asr"
            let endpoint = "wss://example.invalid/API-WS/V1/INFERENCE//?mode=asr#fragment"
            let cases: [(String, ASRConfig)] = [
                ("{}", legacy), (#"{"asr":null}"#, legacy), (#"{"asr":{}}"#, legacy),
                (#"{"asr":{"provider":null,"endpoint":null,"model":null}}"#, legacy),
                (#"{"asr":{"apiKey":"fixture"}}"#, ASRConfig(provider: legacy.provider, apiKey: "fixture")),
                (#"{"asr":{"model":"custom"}}"#, ASRConfig(provider: legacy.provider, model: "custom")),
                (#"{"asr":{"model":"\#(inference.model)"}}"#, ASRConfig(provider: legacy.provider, model: inference.model)),
                (#"{"asr":{"endpoint":"\#(legacy.endpoint)"}}"#, legacy),
                (#"{"asr":{"endpoint":"\#(proxy)"}}"#, ASRConfig(provider: legacy.provider, endpoint: proxy)),
                (#"{"asr":{"provider":" DASHSCOPE-INFERENCE ","endpoint":null,"model":null}}"#, inference),
                (#"{"asr":{"endpoint":"\#(inference.endpoint)"}}"#, inference),
                (#"{"asr":{"provider":null,"endpoint":"\#(endpoint)"}}"#,
                 ASRConfig(provider: inference.provider, endpoint: endpoint)),
                (#"{"asr":{"provider":"dashscope-realtime","endpoint":"\#(endpoint)"}}"#,
                 ASRConfig(provider: legacy.provider, endpoint: endpoint)),
                (#"{"asr":{"provider":"dashscope-inference","endpoint":"\#(proxy)","model":"other"}}"#,
                 ASRConfig(provider: inference.provider, endpoint: proxy, model: "other")),
                (#"{"asr":{"endpoint":"","model":"  "}}"#, ASRConfig(provider: legacy.provider, endpoint: "", model: "  ")),
                (#"{"asr":{"provider":"dashscope-inference","endpoint":" ","model":""}}"#,
                 ASRConfig(provider: inference.provider, endpoint: " ", model: ""))
            ]
            let decoder = JSONDecoder()
            for (index, item) in cases.enumerated() {
                let actual = try decoder.decode(EchoConfig.self, from: Data(item.0.utf8)).asr
                try expect(actual == item.1, "wrong provider or defaults for ASR config case \(index)")
                try expect(try decoder.decode(ASRConfig.self, from: JSONEncoder().encode(actual)) == actual,
                           "ASR config changed on round trip")
            }
            try expect(ASRConfig(provider: inference.provider, endpoint: " ", model: "").endpoint == " " &&
                       ASRConfig(provider: inference.provider, model: "").model == "", "explicit blanks were defaulted")
        }

        await runTest("asrInvalidProviderIsSafeDecodingError") {
            for token in [#""""#, #""  ""#, #""private-provider""#, "1", "false", "[]", "{}"] {
                let json = #"{"asr":{"provider":\#(token),"endpoint":"wss://example.invalid/api-ws/v1/inference"}}"#
                do {
                    _ = try JSONDecoder().decode(EchoConfig.self, from: Data(json.utf8))
                    throw TestFailure(description: "accepted invalid ASR provider")
                } catch DecodingError.dataCorrupted(let context) {
                    try expect(context.codingPath.map(\.stringValue) == ["asr", "provider"] &&
                               context.debugDescription == "asr.provider 必须是 dashscope-inference 或 dashscope-realtime" &&
                               context.underlyingError == nil, "unsafe or unhelpful provider error")
                }
            }
        }

        await runTest("hotkeyPhysicalEqualityAndDisplay") {
            let standard = try NormalizedHotkey(HotkeyConfig())
            try expect(standard.key == .e && standard.modifiers == [.option], "default physical combination changed")
            try expect(standard.displayName == "Option+E", "default display changed")
            let first = try NormalizedHotkey(HotkeyConfig(key: "E", modifiers: ["ALT", "cmd", "Ctrl", "shift", "option"]))
            let second = try NormalizedHotkey(HotkeyConfig(modifiers: ["Shift", "CONTROL", "Command", "Option"]))
            try expect(first == second && first != standard, "expected alias/order insensitive equality")
            try expect(first.displayName == "Control+Option+Shift+Command+E", "non-canonical display")
            let space = try NormalizedHotkey(HotkeyConfig(key: "SPACE"))
            try expect(space.key == .space && space != standard && space.displayName == "Option+Space", "incorrect physical key")
            let other = try NormalizedHotkey(HotkeyConfig(key: "Return", modifiers: ["CMD", "command"]))
            try expect(other.key == .return && other.modifiers == [.command], "alias was not deduplicated")
        }

        await runTest("translationHotkeyDefaultsNullAndRoundTrip") {
            let url = root.appendingPathComponent("translation-config.json")
            let standard = HotkeyConfig(key: "e", modifiers: ["option", "shift"])
            let cases: [(String, [HotkeyConfig]?)] = [
                ("{}", [HotkeyConfig(key: "space", modifiers: standard.modifiers), standard]),
                (#"{"translateHotkey":null}"#, nil),
                (#"{"translateHotkey":[]}"#, nil),
                (#"{"translateHotkey":{}}"#, [standard]),
                (#"{"translateHotkey":{"key":"r"}}"#, [HotkeyConfig(key: "r", modifiers: standard.modifiers)]),
                (#"{"translateHotkey":{"modifiers":["cmd"]}}"#, [HotkeyConfig(key: "e", modifiers: ["cmd"])])
            ]
            for (json, expected) in cases {
                try Data(json.utf8).write(to: url)
                var config = try ConfigLoader.load(from: url)
                try expect(config.translateHotkey == expected && config.hotkey == HotkeyConfig.primaryDefaults,
                           "mixed shortcut defaults")
                config.muteBackgroundAudio.toggle()
                config.hotkeyMode = .toggle
                try ConfigLoader.save(config, to: url)
                if expected == nil {
                    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
                    try expect(object?["translateHotkey"] is NSNull, "disabled shortcut was omitted")
                }
                try expect(try ConfigLoader.load(from: url) == config, "saving mute setting changed shortcuts")
            }
            for value in ["false", "[false]", "42", #"{"key":42}"#, #"{"modifiers":"shift"}"#] {
                let data = Data(#"{"translateHotkey":\#(value)}"#.utf8)
                do {
                    _ = try JSONDecoder().decode(EchoConfig.self, from: data)
                    throw TestFailure(description: "ignored malformed translation shortcut")
                } catch DecodingError.typeMismatch {}
            }
        }

        await runTest("dualHotkeyValidationPreservesIndependentRoles") {
            let legacy = #"{"hotkey":{"key":"E","modifiers":["SHIFT","alt","option"]},"translateHotkey":{}}"#
            let config = try JSONDecoder().decode(EchoConfig.self, from: Data(legacy.utf8))
            let conflict = ValidatedHotkeys(config)
            try expect(conflict.primaryIssues.isEmpty && conflict.groups.primary.map(\.displayName) == ["Option+Shift+E"],
                       "legacy primary lost priority")
            try expect(conflict.groups.translate.isEmpty && conflict.translateIssues.map(\.error) == [.translationConflict] &&
                       conflict.translateIssues.first?.error.localizedDescription.contains("翻译热键与主热键相同") == true,
                       "aliases or order hid a conflict")
            let disabled = ValidatedHotkeys(EchoConfig(translateHotkey: nil))
            try expect(disabled.groups.translate.isEmpty && disabled.translateIssues.isEmpty, "disabled shortcut flagged")
            let badPrimary = ValidatedHotkeys(EchoConfig(hotkey: [HotkeyConfig(key: "bad")]))
            try expect(badPrimary.primaryIssues.map(\.error) == [.invalidKey("bad"), .noValidPrimary] &&
                       badPrimary.groups.primary.isEmpty && badPrimary.groups.translate.count == 2,
                       "invalid primary blocked translation")
            let badTranslation = ValidatedHotkeys(EchoConfig(translateHotkey: [HotkeyConfig(modifiers: [])]))
            try expect(badTranslation.translateIssues.map(\.error) == [.missingModifiers] &&
                       badTranslation.groups.translate.isEmpty && badTranslation.groups.primary.count == 2,
                       "invalid translation blocked primary")
        }

        await runTest("firstPhysicalPressUsesPostReloadRegistrations") {
            let a = try NormalizedHotkey(HotkeyConfig())
            let b = try NormalizedHotkey(.translationDefault)
            let c = try NormalizedHotkey(HotkeyConfig(key: "r"))
            let alias = try NormalizedHotkey(HotkeyConfig(key: "E", modifiers: ["SHIFT", "alt"]))
            let swapped: HotkeyGroups = ([b], [a])
            try expect(resolveHotkeyOutputMode(for: a, in: swapped, defaultOutputMode: .polish) == .translateToEnglish,
                       "old primary ignored its new translation role")
            try expect(resolveHotkeyOutputMode(for: alias, in: swapped, defaultOutputMode: .polish) == .polish,
                       "old translation shortcut ignored its new primary role")
            try expect(resolveHotkeyOutputMode(for: b, in: swapped, defaultOutputMode: .translateToEnglish) == .translateToEnglish,
                       "new primary ignored the in-memory English default")
            let disabled = ValidatedHotkeys(EchoConfig(translateHotkey: nil)).groups
            try expect(resolveHotkeyOutputMode(for: b, in: disabled, defaultOutputMode: .translateToEnglish) == nil,
                       "disabled shortcut triggered one last session")
            try expect(resolveHotkeyOutputMode(for: b, in: ([a], [c]), defaultOutputMode: .polish) == nil &&
                       resolveHotkeyOutputMode(for: a, in: ([c], [b]), defaultOutputMode: .polish) == nil,
                       "replaced physical shortcut still active")
            try expect(resolveHotkeyOutputMode(for: a, in: ([], []), defaultOutputMode: .polish) == nil &&
                       resolveHotkeyOutputMode(for: b, in: ([], [b]), defaultOutputMode: .polish) == .translateToEnglish,
                       "missing primary broke independent translation")
        }

        await runTest("singleBindingGroupsReuseSlotsAcrossReloads") {
            let a = try NormalizedHotkey(HotkeyConfig())
            let b = try NormalizedHotkey(.translationDefault)
            let c = try NormalizedHotkey(HotkeyConfig(key: "r"))
            let current: HotkeyGroups = ([a], [b])
            let cases: [(HotkeyGroups, [NormalizedHotkey], [NormalizedHotkey])] = [
                (([a], [b]), [], []),
                (([a], []), [], [b]),
                (([c], [b]), [c], [a]),
                (([a], [c]), [c], [b]),
                (([b], []), [], [a]),
                (([b], [c]), [c], [a]),
                (([c], [a]), [c], [b]),
                (([b], [a]), [], []),
                (([], []), [], [a, b])
            ]
            for (target, additions, removals) in cases {
                let plan = HotkeyChange.plan(from: current, to: target)
                let applied = plan.commit(registered: Set(additions))
                try expect(plan.register == additions && applied.unregister == removals && applied.active == target,
                           "wrong reload plan: \(target)")
            }
            try expect(HotkeyChange.plan(from: ([a], []), to: current).register == [b], "adding translation disturbed primary")
            try expect(HotkeyChange.plan(from: ([], [b]), to: current).register == [a], "adding primary disturbed translation")
        }

        await runTest("hotkeyRejectsInvalidCombinations") {
            let cases: [(HotkeyConfig, HotkeyValidationError, String)] = [
                (HotkeyConfig(key: "invalid"), .invalidKey("invalid"), "无效的热键按键：invalid"),
                (HotkeyConfig(modifiers: []), .missingModifiers, "热键至少需要一个修饰键"),
                (HotkeyConfig(modifiers: [""]), .unknownModifier(""), "未知热键修饰键："),
                (HotkeyConfig(modifiers: ["option", "bogus"]), .unknownModifier("bogus"), "未知热键修饰键：bogus")
            ]
            for (config, expected, message) in cases {
                do {
                    _ = try NormalizedHotkey(config)
                    throw TestFailure(description: "accepted invalid shortcut")
                } catch let error as HotkeyValidationError {
                    try expect(error == expected, "wrong validation error")
                    try expect(error.localizedDescription == message, "menu must identify the invalid key or modifier")
                }
            }
        }

        await runTest("endpointSummariesStripCredentialsAndQueries") {
            for (url, expected) in [
                ("wss://user:pass@example.invalid:8443/asr?api_key=xxx&token=yyy#frag", "wss://example.invalid:8443/asr"),
                ("https://example.invalid/v1?arbitrary=private#frag", "https://example.invalid/v1"),
                ("https://example.invalid/proxy/sk-secret123456/v1", "https://example.invalid/***"),
                ("https://example.invalid/proxy/Bearer%20private/v1", "https://example.invalid/***"),
                ("https://example.invalid/token/private/v1", "https://example.invalid/***"),
                ("https://example.invalid/key=private/v1", "https://example.invalid/***"),
                ("not a URL?token=private", "无效地址"),
                ("https:///missing-host?key=secret", "无效地址")
            ] {
                try expect(ErrorSanitizer.endpointSummary(url) == expected, "endpoint summary exposed private fields")
                try expect(ASRError.invalidEndpoint(url).localizedDescription == "无效的 ASR WebSocket 地址：" + expected,
                           "ASR endpoint leaked")
                try expect(PolishError.invalidEndpoint(url).localizedDescription == "无效的 LLM 接口地址：" + expected,
                           "LLM endpoint leaked")
            }
        }

        await runTest("menuClockToastPriorityAndMissingLLMKey") {
            let calendar = Calendar.current
            let noon = calendar.date(bySettingHour: 12, minute: 34, second: 0, of: Date())!
            let yesterday = calendar.date(byAdding: .day, value: -1, to: noon)!
            let fmt = HistoryMenuTime()
            try expect(fmt.string(from: noon) == "12:34", "today should show only the time")
            let expected = DateFormatter()
            expected.locale = Locale(identifier: "en_US_POSIX")
            expected.dateFormat = "MM-dd HH:mm"
            try expect(fmt.string(from: yesterday) == expected.string(from: yesterday), "prior day needs a date")
            for mode in [OverlayMode.recording, .polishing] {
                try expect(!mode.allowsToast(from: .menu), "history copy displaced active session")
                try expect(mode.allowsToast(from: .session), "completion toast suppressed")
            }
            for mode in [OverlayMode.hidden, .toast(message: "提示", isError: false)] {
                try expect(mode.allowsToast(from: .menu), "idle menu toast suppressed")
            }
            let llm = LLMConfig(apiKey: "  ", apiKeyEnv: "TEST_KEY")
            let warning = llm.missingKeyWarning(environment: [:])
            try expect(warning?.contains("llm.enabled=false") == true, "no ASR-only guidance")
            try expect(llm.missingKeyWarning(environment: ["TEST_KEY": "fixture"]) == nil, "ignored env key")
            try expect(LLMConfig(apiKey: "fixture").missingKeyWarning(environment: [:]) == nil, "ignored config key")
            try expect(LLMConfig(enabled: false).missingKeyWarning(environment: [:]) == nil, "warned when disabled")
        }

        await runTest("translationReadinessChecksEnabledAndResolvedKey") {
            let disabled = LLMConfig(enabled: false, apiKey: "fixture")
            try expect(disabled.translationReadinessError(environment: [:])?.localizedDescription.contains("llm.enabled") == true,
                       "a configured key bypassed disabled translation")
            let env = LLMConfig(apiKey: " \n", apiKeyEnv: "FIXTURE")
            try expect(env.translationReadinessError(environment: ["FIXTURE": " "])?.localizedDescription.contains("llm.apiKey") == true,
                       "missing translation key not reported")
            try expect(env.translationReadinessError(environment: ["FIXTURE": " env "]) == nil, "ignored environment")
            try expect(LLMConfig(apiKey: " key ").translationReadinessError(environment: [:]) == nil, "ignored local key")
        }

        await runTest("historyBadgesAndActionsReflectActualContent") {
            let cases: [(OutputMode?, HistoryStatus, String?, String, String?)] = [
                (nil, .completed, "旧稿", "", "复制整理稿"),
                (.polish, .completed, "整理稿", "", "复制整理稿"),
                (.polish, .rawSaved, nil, "[仅原文]", "复制 ASR 原文"),
                (.polish, .polishFailed, nil, "[未润色]", "复制 ASR 原文"),
                (.translateToEnglish, .completed, "Hello", "[EN]", "复制英文译稿"),
                (.translateToEnglish, .completed, " \n", "[待翻译]", "复制 ASR 原文"),
                (.translateToEnglish, .rawSaved, nil, "[待翻译]", "复制 ASR 原文"),
                (.translateToEnglish, .polishFailed, nil, "[翻译失败]", "复制 ASR 原文"),
                (.translateToEnglish, .asrFailed, nil, "[识别失败]", nil)
            ]
            for (mode, status, text, badge, copy) in cases {
                let entry = HistoryEntry(rawText: "你好", polishedText: text, status: status, outputMode: mode)
                try expect(entry.historyBadge == badge && entry.primaryCopyTitle == copy, "badge or copy title mismatch")
                let retry = mode == .translateToEnglish ? "重新翻译并复制" : "重新润色并复制"
                try expect(entry.retryTitle == (status == .asrFailed ? nil : retry), "wrong retry action")
                try expect(entry.canTranslateTemporarily == (status != .asrFailed), "incorrect temporary translation policy")
            }
            let empty = HistoryEntry(rawText: " \t\n")
            try expect(!empty.canTranslateTemporarily && empty.retryTitle == nil, "blank source enables translation")
            var warned = HistoryEntry(rawText: "原文", polishedText: "Draft", status: .completed, outputMode: .translateToEnglish)
            warned.asrWarning = "识别不完整"
            warned.audioWarning = "录音异常"
            try expect(warned.historyBadges == "[录音文件异常] [转写可能不完整] [EN]", "mode hid recording warnings")
            let clean = HistoryEntry(rawText: "原文", polishedText: "稿", status: .completed)
            try expect(clean.historyBadges.isEmpty, "clean legacy record received a badge")
            let future = try futureHistoryEntry()
            try expect(future.effectiveOutputMode == nil && future.historyBadge == "[未知模式]" &&
                       future.primaryCopyTitle == "复制处理稿" && future.retryTitle == nil, "unknown mode mislabeled")
        }

        await runTest("capsuleTitlesAndSameSessionProgressAreMonotone") {
            let initial = PipelineStage.finalizingASR(liveChars: 0)
            let live = PipelineStage.finalizingASR(liveChars: 5)
            let saved = PipelineStage.rawSaved(entry: HistoryEntry(rawText: "口述"))
            try expect(initial.statusTitle == "收尾识别中…" && live.statusTitle == "收尾识别中…（已识别 5 字）" &&
                       saved.statusTitle == "原文已保存（2 字）", "incorrect ASR stage title")
            try expect(initial.advancing(to: live) == live && live.advancing(to: initial) == live &&
                       live.advancing(to: saved) == saved && saved.advancing(to: live) == saved, "ASR regressed")
            func progress(_ chars: Int, _ done: Int = 0, chunks: Int = 3) -> PolishProgress {
                PolishProgress(generatedChars: chars, totalSourceChars: 20, previewText: "",
                               chunkCount: chunks, completedChunks: done)
            }
            try expect(PipelineStage.translating(progress(0, chunks: 1)).statusTitle == "翻译中…（共 20 字）" &&
                       PipelineStage.translating(progress(30, chunks: 1)).statusTitle == "翻译中…（已生成 30 字符）",
                       "translation compared English output length to source length")
            try expect(PipelineStage.translating(progress(0)).statusTitle == "翻译中…（共 20 字·共 3 段）" &&
                       PipelineStage.translating(progress(30, 2)).statusTitle == "翻译中…（已生成 30 字符·已完成 2/3 段）",
                       "translation misreported concurrency")
            try expect(PipelineStage.polishing(progress(0)).statusTitle == "整理中…（共 20 字·共 3 段）" &&
                       PipelineStage.polishing(progress(8, 1)).statusTitle == "整理中 8/20 字·已完成 1/3 段",
                       "wrong polish progress")
            for make in [PipelineStage.polishing, PipelineStage.translating] {
                let old = make(progress(10, 1))
                let next = make(progress(11, 2))
                try expect(saved.advancing(to: old) == old && old.advancing(to: next) == next, "valid update dropped")
                for stale in [live, saved, make(progress(9, 2)), make(progress(12, 0))] {
                    try expect(old.advancing(to: stale) == old, "late callback regressed progress")
                }
            }
            let translating = PipelineStage.translating(progress(1))
            try expect(translating.advancing(to: .polishing(progress(5))) == translating, "changed mode mid-session")
        }

        await runTest("starterVocabIsPrivateAndDoesNotReplaceFiles") {
            let file = root.appendingPathComponent("starter.txt")
            try Vocab.ensureStarterFile(at: file)
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            try expect(mode == 0o600 && Vocab.load(from: file).terms.contains("Echo"), "invalid starter vocabulary")
            try Data("自定义".utf8).write(to: file)
            try Vocab.ensureStarterFile(at: file)
            try expect(Vocab.load(from: file).terms == ["自定义"], "starter overwrote existing vocabulary")
            let link = root.appendingPathComponent("vocab-link.txt")
            let missing = root.appendingPathComponent("absent.txt")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: missing)
            try Vocab.ensureStarterFile(at: link)
            try expect(!FileManager.default.fileExists(atPath: missing.path), "starter followed a dangling symlink")
        }

        await runTest("httpSummaryMasksOnlyAfterFullURLAndCredentialRedaction") {
            let url = "https://alice:private@api.invalid/v1?marker=xyz#frag"
            let key = "fixture-hs/value"
            for raw in ["h", "s", "/"] {
                let body = "invalid \(url) \(key) sk-opaque \(raw) <transcript>hidden"
                let summary = ErrorSanitizer.httpSummary(body, apiKey: key, transcript: raw)
                let endpoint = "https://api.invalid/v1".replacingOccurrences(of: raw, with: "***")
                try expect(summary == "invalid \(endpoint) *** *** ***", "URL, key, fence or transcript masking failed")
                for secret in ["alice", "private", "marker", "xyz", "frag", "fixture-", "value", "opaque", "hidden"] {
                    try expect(!summary.contains(secret), "single character broke redaction")
                }
            }
            for transcript in [String(repeating: "口述  内容", count: 40), "打开 \(url) 再试", "链接 https://api.invalid/" + String(repeating: "a", count: 150)] {
                let data = try JSONSerialization.data(withJSONObject: ["message": "invalid  \(transcript)   retry"])
                let summary = ErrorSanitizer.httpSummary(String(decoding: data, as: UTF8.self), transcript: transcript)
                try expect(summary == "invalid *** retry", "normalized or truncated before masking the entire transcript")
            }
            let expanded = ErrorSanitizer.httpSummary(String(repeating: "h", count: 50), transcript: "h")
            try expect(expanded.count == 120 && expanded.hasSuffix("…"), "length limit must apply after masking")
        }

        await runTest("upstreamErrorURLsRedactedBeforeDisplay") {
            for scheme in ["http", "https", "ws", "wss"] {
                let url = "\(scheme)://user:pass@example.invalid:8443/path?signature=private#fragment"
                let message = PolishError.httpError(statusCode: 403, body: "失败🙂 \(url) retry").localizedDescription
                try expect(message.contains("\(scheme)://example.invalid:8443/path retry"), "lost safe endpoint")
                for secret in ["user", "pass", "private", "signature", "fragment", "?", "#"] {
                    try expect(!message.contains(secret), "embedded endpoint leaked private fields")
                }
            }
            let adjacent = "failed https://a.invalid/v1,ws://user:pass@b.invalid/v2?signature=private"
            let hint = PolishError.httpError(statusCode: 403, body: adjacent).localizedDescription
            try expect(!hint.contains("user:pass") && !hint.contains("private"), "adjacent URL leaked credentials")
            let body = #"{"error":{"message":"🙂 https://a.invalid/x?secret=first and ws://b.invalid/y#second"}}"#
            let multiple = PolishError.httpError(statusCode: 400, body: body).localizedDescription
            try expect(multiple.hasSuffix("🙂 https://a.invalid/x and ws://b.invalid/y"), "bad multiple-URL redaction")
        }

        await runTest("configAPIKeyResolutionPrefersDirectOverEnv") {
            let asrDirect = ASRConfig(apiKey: "direct-key", apiKeyEnv: "TEST_ASR_KEY")
            try expect(asrDirect.resolvedAPIKey(environment: ["TEST_ASR_KEY": "env-key"]) == "direct-key", "direct key should win")

            let asrEnv = ASRConfig(apiKey: "   ", apiKeyEnv: "TEST_ASR_KEY")
            try expect(asrEnv.resolvedAPIKey(environment: ["TEST_ASR_KEY": "env-key"]) == "env-key", "env fallback failed")

            let llmEnv = LLMConfig(apiKey: "", apiKeyEnv: "TEST_LLM_KEY")
            try expect(llmEnv.resolvedAPIKey(environment: ["TEST_LLM_KEY": "llm-secret"]) == "llm-secret", "llm env fallback failed")
        }

        await runTest("silenceTimeoutDefaultsBoundariesAndResave") {
            try expect(EchoConfig().silenceAutoStopSeconds == 60, "new install timeout")
            let file = root.appendingPathComponent("silence-config.json")
            for (value, expected) in [(nil, 60), ("null", 60), ("0", 0), ("20", 20), ("123", 123), ("600", 600)] {
                let json = value.map { #"{"silenceAutoStopSeconds":\#($0)}"# } ?? "{}"
                try Data(json.utf8).write(to: file)
                var config = try ConfigLoader.load(from: file)
                try expect(config.silenceAutoStopSeconds == expected, "wrong decoded seconds for \(json)")
                config.muteBackgroundAudio.toggle()
                config.hotkeyMode = .toggle
                try ConfigLoader.save(config, to: file)
                let fields = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
                try expect(fields?["silenceAutoStopSeconds"] as? Int == expected, "re-save omitted seconds")
                try expect(try ConfigLoader.load(from: file) == config, "toggle changed stored timeout")
            }
        }

        await runTest("invalidSilenceTimeoutIsAnExplicitConfigurationError") {
            let file = root.appendingPathComponent("invalid-silence-config.json")
            for value in ["-1", "1", "19", "601", "20.5", "20.0", "6e1", #""60""#, "false", "{}", "[]"] {
                let data = Data(#"{"silenceAutoStopSeconds":\#(value)}"#.utf8)
                try data.write(to: file)
                do {
                    _ = try ConfigLoader.load(from: file)
                    throw TestFailure(description: "accepted invalid seconds: \(value)")
                } catch DecodingError.dataCorrupted(let context) {
                    try expect(context.codingPath.last?.stringValue == "silenceAutoStopSeconds" &&
                               context.debugDescription.contains("20...600"), "missing field or range")
                }
                try expect(try Data(contentsOf: file) == data, "loader replaced invalid input")
            }
        }

        await runTest("partialConfigPreservesDefaultsAndExplicitThinking") {
            let decoder = JSONDecoder()
            let omitted = try decoder.decode(EchoConfig.self, from: Data(#"{"asr":{}}"#.utf8))
            let legacy = LLMConfig(disableThinking: true, reasoningEffort: "none", translateReasoningEffort: nil)
            let realtime = ASRConfig(provider: ASRProvider.dashscopeRealtime.rawValue)
            try expect(omitted == EchoConfig(asr: realtime, llm: legacy), "missing LLM block or empty ASR/hotkey lost defaults")
            let fields = #"{"asr":{"apiKey":"fixture","vadThreshold":0.3},"hotkey":{"key":"r"}}"#
            let customFields = try decoder.decode(EchoConfig.self, from: Data(fields.utf8))
            try expect(customFields.asr == ASRConfig(provider: realtime.provider, apiKey: "fixture", vadThreshold: 0.3),
                       "partial ASR mismatch")
            try expect(customFields.hotkey == [HotkeyConfig(key: "r")], "missing default modifiers")
            let modifiers = try decoder.decode(HotkeyConfig.self, from: Data(#"{"modifiers":["shift"]}"#.utf8))
            try expect(modifiers == HotkeyConfig(modifiers: ["shift"]), "missing default key")
            for invalid in [#"{"asr":{"vadSilenceMs":"bad"}}"#, #"{"hotkey":{"modifiers":"option"}}"#] {
                try expect((try? decoder.decode(EchoConfig.self, from: Data(invalid.utf8))) == nil, "ignored bad type")
            }
            let empty = try decoder.decode(EchoConfig.self, from: Data(#"{"llm":{}}"#.utf8))
            try expect(empty == omitted, "empty LLM block changed default credentials, model or limits")
            let partial = try decoder.decode(EchoConfig.self, from: Data(#"{"llm":{"disableThinking":false,"chunkTargetChars":600}}"#.utf8))
            try expect(partial.llm == LLMConfig(disableThinking: false, reasoningEffort: "",
                                                translateReasoningEffort: nil, chunkTargetChars: 600),
                       "missing effort should follow disableThinking without resetting chunk overrides")
            try expect(partial.llm.reasoningEffort.isEmpty, "implicitly disabled thinking")
            let custom = try decoder.decode(LLMConfig.self, from: Data(#"{"chunkPolishThresholdChars":1500}"#.utf8))
            try expect(custom.chunkPolishThresholdChars == 1500, "explicit threshold replaced by new default")
        }

        await runTest("newInstallReasoningMatchesExampleAndFirstSave") {
            let defaults = LLMConfig()
            try expect(!defaults.disableThinking && defaults.reasoningEffort == "low" &&
                       defaults.translateReasoningEffort == "high", "incorrect fresh thinking defaults")
            try expect(defaults.effectiveReasoningPolicy(for: .polish) == .effort("low") &&
                       defaults.effectiveReasoningPolicy(for: .translateToEnglish) == .effort("high") &&
                       !defaults.translationInheritsReasoningEffort, "fresh modes not independent")
            let example = URL(fileURLWithPath: "config.example.json")
            let config = try JSONDecoder().decode(EchoConfig.self, from: Data(contentsOf: example))
            try expect(config == EchoConfig(vocabPath: "~/.config/echo/vocab.txt") && config.llm == defaults,
                       "example differs from new install")
            try withConfigDirectory(root.appendingPathComponent("new-install")) {
                let fresh = try ConfigLoader.load()
                try expect(fresh.asr == config.asr && fresh.llm == defaults, "initial load used legacy defaults")
                try expect(try ConfigLoader.readIfPresent() == fresh, "first save lost ASR or reasoning defaults")
            }
        }

        await runTest("constructorDistinguishesOmittedAndInheritedTranslationEffort") {
            let disabled = LLMConfig(disableThinking: true)
            try expect(disabled.translationInheritsReasoningEffort && disabled.translateReasoningEffort == nil &&
                       disabled.effectiveReasoningPolicy(for: .polish) == .disabled &&
                       disabled.effectiveReasoningPolicy(for: .translateToEnglish) == .disabled,
                       "legacy switch unexpectedly enabled English thinking")
            let override = LLMConfig(disableThinking: true, translateReasoningEffort: "high")
            try expect(override.effectiveReasoningPolicy(for: .polish) == .disabled &&
                       override.effectiveReasoningPolicy(for: .translateToEnglish) == .effort("high"),
                       "legacy switch blocked explicit translation effort")
            let inherited = LLMConfig(disableThinking: false, translateReasoningEffort: nil)
            try expect(inherited.translationInheritsReasoningEffort &&
                       inherited.effectiveReasoningPolicy(for: .translateToEnglish) == .effort("low"),
                       "explicit nil became high")
            let provider = LLMConfig(disableThinking: false, reasoningEffort: "", translateReasoningEffort: nil)
            try expect(provider.effectiveReasoningPolicy(for: .polish) == .providerDefault &&
                       provider.effectiveReasoningPolicy(for: .translateToEnglish) == .providerDefault,
                       "explicit nil did not inherit provider default")
            let custom = LLMConfig(model: "other", disableThinking: true, reasoningEffort: "low", temperature: 0.5)
            try expect(custom.effectiveReasoningPolicy(for: .translateToEnglish) == .effort("low") &&
                       custom.model == "other" && custom.temperature == 0.5, "lost base effort or unrelated options")
        }

        await runTest("reasoningMigrationMatrixSurvivesMuteToggle") {
            let cases: [(String, ReasoningEffortPolicy, ReasoningEffortPolicy, String?)] = [
                (#"{}"#, .disabled, .disabled, nil),
                (#"{"disableThinking":true}"#, .disabled, .disabled, nil),
                (#"{"disableThinking":false}"#, .providerDefault, .providerDefault, nil),
                (#"{"disableThinking":true,"reasoningEffort":"none"}"#, .disabled, .disabled, nil),
                (#"{"reasoningEffort":"low"}"#, .effort("low"), .effort("low"), nil),
                (#"{"reasoningEffort":"high"}"#, .effort("high"), .effort("high"), nil),
                (#"{"reasoningEffort":" HIGH ","translateReasoningEffort":null}"#, .effort("high"), .effort("high"), nil),
                (#"{"reasoningEffort":"low","translateReasoningEffort":""}"#, .effort("low"), .effort("low"), nil),
                (#"{"reasoningEffort":"LOW","translateReasoningEffort":" \t\n"}"#, .effort("low"), .effort("low"), nil),
                (#"{"disableThinking":true,"reasoningEffort":" Low ","translateReasoningEffort":"\nHIGH "}"#,
                 .effort("low"), .effort("high"), "high"),
                (#"{"reasoningEffort":"low","translateReasoningEffort":" NONE "}"#, .effort("low"), .disabled, "none"),
                (#"{"disableThinking":false,"reasoningEffort":" "}"#, .providerDefault, .providerDefault, nil),
                (#"{"disableThinking":true,"reasoningEffort":"","translateReasoningEffort":"low"}"#,
                 .disabled, .effort("low"), "low"),
                (#"{"disableThinking":false,"translateReasoningEffort":"high"}"#, .providerDefault, .effort("high"), "high")
            ]
            let url = root.appendingPathComponent("reasoning-migration.json")
            for (json, polish, translation, override) in cases {
                try Data(#"{"llm":\#(json)}"#.utf8).write(to: url)
                var config = try ConfigLoader.load(from: url)
                let llm = config.llm
                try expect(llm.effectiveReasoningPolicy(for: .polish) == polish &&
                           llm.effectiveReasoningPolicy(for: .translateToEnglish) == translation, "bad policies: \(json)")
                try expect(llm.translateReasoningEffort == override && llm.translationInheritsReasoningEffort == (override == nil),
                           "wrong inheritance: \(json)")
                if case .effort(let value) = polish {
                    try expect(llm.reasoningEffort == value, "unnormalized base: \(json)")
                }
                config.muteBackgroundAudio.toggle()
                try ConfigLoader.save(config, to: url)
                try expect(try ConfigLoader.load(from: url) == config, "mute toggle changed policy: \(json)")
                let encoded = try JSONEncoder().encode(llm)
                let object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
                try expect(object?["translateReasoningEffort"] as? String == override, "encoded override drifted")
                try expect(try JSONDecoder().decode(LLMConfig.self, from: encoded) == llm, "LLM round-trip changed")
            }
            var changed = LLMConfig()
            changed.translateReasoningEffort = " \n"
            changed.reasoningEffort = " MEDIUM "
            try expect(changed.translationInheritsReasoningEffort &&
                       changed.effectiveReasoningPolicy(for: .translateToEnglish) == .effort("medium"), "stale mutable policy")
        }

        await runTest("rejectsNonStringReasoningValues") {
            for key in ["reasoningEffort", "translateReasoningEffort"] {
                for invalid in ["true", "7", "[]", "{}"] {
                    let data = Data(#"{"llm":{"\#(key)":\#(invalid)}}"#.utf8)
                    do {
                        _ = try JSONDecoder().decode(EchoConfig.self, from: data)
                        throw TestFailure(description: "accepted invalid \(key)")
                    } catch DecodingError.typeMismatch {}
                }
            }
        }

        await runTest("legacyConfigDecodingBackwardsCompatibility") {
            let legacyJSON = """
            {
              "asr": {
                "provider": "dashscope-realtime",
                "endpoint": "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime",
                "model": "qwen3-asr-flash-realtime",
                "apiKey": "",
                "apiKeyEnv": "DASHSCOPE_API_KEY",
                "vadThreshold": 0.2,
                "vadSilenceMs": 800
              },
              "llm": {
                "enabled": true,
                "baseUrl": "https://ollama.com/v1",
                "model": "deepseek-v4.1-flash",
                "apiKey": "",
                "apiKeyEnv": "OLLAMA_API_KEY",
                "disableThinking": true,
                "temperature": 0.1,
                "timeoutSeconds": 120,
                "minCharsToPolish": 4
              },
              "hotkey": { "key": "e", "modifiers": ["option"] },
              "vocabPath": "~/.config/echo/vocab.txt",
              "historyLimit": 20,
              "keepAudioRecordings": 5,
              "pasteRestoreDelayMs": 150,
              "fallbackToRawOnPolishError": true
            }
            """
            let decoded = try JSONDecoder().decode(EchoConfig.self, from: Data(legacyJSON.utf8))
            try expect(decoded.asr == ASRConfig(provider: ASRProvider.dashscopeRealtime.rawValue),
                       "explicit legacy settings changed")
            try expect(decoded.hotkey == [HotkeyConfig()] && decoded.hotkeyMode == .hybrid,
                       "legacy shortcut changed or extra binding added")
            try expect(decoded.interactionSounds == false, "interactionSounds should default to false")
            try expect(decoded.muteBackgroundAudio == true, "muteBackgroundAudio should default to true")
            try expect(decoded.llm.reasoningEffort == "none", "legacy disableThinking=true should default reasoningEffort to none")
            try expect(decoded.llm.chunkPolishThresholdChars == 1800, "chunkPolishThresholdChars default mismatch")
            try expect(decoded.llm.chunkTargetChars == 850, "chunkTargetChars default mismatch")
            try expect(decoded.llm.maxConcurrentChunks == 3, "maxConcurrentChunks default mismatch")
            let freshDefaults = EchoConfig()
            try expect(freshDefaults.historyLimit == 1000, "default historyLimit should be 1000")
            try expect(freshDefaults.keepAudioRecordings == 1000, "default keepAudioRecordings should be 1000")
        }

        await runTest("vocabLoadExistingAndMissing") {
            let url = root.appendingPathComponent("fixture.txt")
            try expect(Vocab.load(from: url).isEmpty, "missing file should yield an empty vocab")
            let raw = "Echo\n艾可 -> Echo\n"
            try Data(raw.utf8).write(to: url)
            try expect(Vocab.load(from: url) == Vocab.parse(raw), "vocab file did not round-trip")
        }

        await runTest("echoPathsOverrideAndPermissions") {
            try withConfigDirectory(root.appendingPathComponent("paths")) {
                let vocab = root.appendingPathComponent("paths/vocab.txt")
                try expect(EchoConfig().vocabPath.isEmpty, "new configurations should follow the default")
                try expect(EchoConfig().resolvedVocabURL == vocab, "empty vocab path escaped override")
                let legacy = EchoConfig(vocabPath: "~/.config/echo/vocab.txt")
                try expect(legacy.resolvedVocabURL == vocab, "legacy default escaped override")
                let custom = root.appendingPathComponent("custom.txt")
                try expect(EchoConfig(vocabPath: custom.path).resolvedVocabURL == custom, "custom path ignored")

                try expect(EchoPaths.historyFile == root.appendingPathComponent("paths/history/entries.jsonl"),
                           "history escaped the isolated config directory")
                let dirs = [EchoPaths.configDirectory, EchoPaths.historyDirectory, EchoPaths.recordingsDirectory]
                try EchoPaths.ensureDirectories()
                for dir in dirs {
                    try expect(try permissions(dir) == 0o700, "new directory must be private")
                    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
                }
                try EchoPaths.ensureDirectories()
                for dir in dirs {
                    try expect(try permissions(dir) == 0o700, "existing directory permissions not repaired")
                }
            }
        }

        await runTest("configReadOnlyDoesNotBootstrapOrRepair") {
            let dir = root.appendingPathComponent("readonly")
            try withConfigDirectory(dir) {
                let fm = FileManager.default
                try expect(try ConfigLoader.readIfPresent() == nil, "missing config should be nil")
                try expect(!fm.fileExists(atPath: dir.path), "read-only check created a directory")
                try fm.createDirectory(at: dir, withIntermediateDirectories: false)
                try fm.setAttributes([.posixPermissions: 0o750], ofItemAtPath: dir.path)
                let file = EchoPaths.configFile
                try Data(#"{"historyLimit": 9}"#.utf8).write(to: file)
                try expect(try ConfigLoader.readIfPresent()?.historyLimit == 9, "ignored existing config")
                try expect(try permissions(dir) == 0o750, "read-only check repaired permissions")
                try expect(try fm.contentsOfDirectory(atPath: dir.path) == ["config.json"], "created runtime dirs")
                try Data("{".utf8).write(to: file)
                do {
                    _ = try ConfigLoader.readIfPresent()
                    throw TestFailure(description: "malformed config treated as absent")
                } catch is DecodingError {}
            }
        }

        await runTest("negativeVADThresholdReachesDashScopeUnchanged") {
            let json = Data(#"{"asr":{"vadThreshold":-0.2,"vadSilenceMs":200}}"#.utf8)
            let config = try JSONDecoder().decode(EchoConfig.self, from: json)
            let update = try RealtimeEventParser.buildSessionUpdatePayload(config: config.asr, corpusText: "")
            let payload = try JSONSerialization.jsonObject(with: Data(update.utf8)) as? [String: Any]
            let session = payload?["session"] as? [String: Any]
            let vad = session?["turn_detection"] as? [String: Any]
            try expect(vad?["threshold"] as? Double == -0.2 && vad?["silence_duration_ms"] as? Int == 200,
                       "VAD values changed between config and session.update")
        }

        await runTest("numericConfigChecksBoundsWithFullCodingPath") {
            let cases: [(String, String, String, String, String)] = [
                ("asr.vadThreshold", "-1.01", "-1.0", "1.0", "1.01"),
                ("asr.vadSilenceMs", "199", "200", "6000", "6001"),
                ("llm.temperature", "-0.1", "0", "2", "2.01"),
                ("llm.timeoutSeconds", "0", "0.001", "3600", "3600.1"),
                ("llm.minCharsToPolish", "-1", "0", "10000", "10001"),
                ("llm.chunkPolishThresholdChars", "-1", "0", "1000000", "1000001"),
                ("llm.chunkTargetChars", "0", "1", "100000", "100001"),
                ("llm.maxConcurrentChunks", "0", "1", "32", "33"),
                ("historyLimit", "0", "1", "100000", "100001"),
                ("keepAudioRecordings", "-1", "0", "100000", "100001"),
                ("pasteRestoreDelayMs", "-1", "0", "60000", "60001")
            ]
            let decoder = JSONDecoder()
            decoder.nonConformingFloatDecodingStrategy = .convertFromString(
                positiveInfinity: "Inf", negativeInfinity: "-Inf", nan: "NaN"
            )
            for (path, below, low, high, above) in cases {
                let keys = path.split(separator: ".").map(String.init)
                func decode(_ token: String) throws -> EchoConfig {
                    let json = keys.reversed().reduce(token) { #"{ "\#($1)": \#($0) }"# }
                    return try decoder.decode(EchoConfig.self, from: Data(json.utf8))
                }
                for bound in [low, high] {
                    let encoded = try JSONEncoder().encode(decode(bound))
                    var value: Any? = try JSONSerialization.jsonObject(with: encoded)
                    for key in keys { value = (value as? [String: Any])?[key] }
                    try expect((value as? NSNumber)?.doubleValue == Double(bound), "lost boundary \(path)=\(bound)")
                }
                for invalid in [below, above, #""Inf""#, #""NaN""#, "true"] {
                    do {
                        _ = try decode(invalid)
                        throw TestFailure(description: "accepted \(path)=\(invalid)")
                    } catch DecodingError.dataCorrupted(let error) {
                        try expect(error.codingPath.map(\.stringValue) == keys && error.debugDescription.contains("必须"),
                                   "missing path or description for \(path)")
                    }
                }
            }
        }

        await runTest("privateConfigReplacesInodeAndCleansTemporaryFileOnRenameFailure") {
            let fm = FileManager.default
            let dir = root.appendingPathComponent("replace")
            let file = dir.appendingPathComponent("config.json")
            let old = dir.appendingPathComponent("old")
            try ConfigLoader.save(EchoConfig(historyLimit: 12), to: file)
            try fm.linkItem(at: file, to: old)
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: old.path)
            try ConfigLoader.save(EchoConfig(historyLimit: 13), to: file)
            try expect(try permissions(file) == 0o600 && ConfigLoader.load(from: file).historyLimit == 13, "new file")
            try expect(try permissions(old) == 0o644 && ConfigLoader.load(from: old).historyLimit == 12, "in-place write")
            let blocked = dir.appendingPathComponent("blocked")
            try fm.createDirectory(at: blocked, withIntermediateDirectories: false)
            do {
                try ConfigLoader.save(EchoConfig(), to: blocked)
                throw TestFailure(description: "overwrote a directory")
            } catch is POSIXError {}
            try expect(try fm.contentsOfDirectory(atPath: dir.path).sorted() == ["blocked", "config.json", "old"],
                       "private temp leaked on error")
        }

        await runTest("menuIdleReloadsBeforeBothTogglesAndBusyPreservesSession") {
            try withConfigDirectory(root.appendingPathComponent("menu")) {
                let session = EchoConfig(historyLimit: 42)
                var disk = EchoConfig(hotkeyMode: .toggle, historyLimit: 99, muteBackgroundAudio: false)
                try ConfigLoader.save(disk)
                var reloads = 0
                func reload() -> EchoConfig? {
                    reloads += 1
                    return try? ConfigLoader.load()
                }
                let busy = try MenuConfigToggle.muteBackgroundAudio.apply(current: session, isIdle: false, reloadConfig: reload)
                var expected = session
                expected.muteBackgroundAudio = false
                try expect(busy == expected && reloads == 0, "busy changed session or flipped disk instead of UI")
                try expect(try ConfigLoader.load() == disk, "busy clobbered external edits")
                let ignored = try MenuConfigToggle.hotkeyMode.apply(current: session, isIdle: false, reloadConfig: reload)
                try expect(ignored == nil && reloads == 0, "busy hotkey toggle applied")
                let hotkey = try MenuConfigToggle.hotkeyMode.apply(current: session, isIdle: true, reloadConfig: reload)
                disk.hotkeyMode = .hybrid
                try expect(try hotkey == disk && ConfigLoader.load() == disk, "hotkey ignored fresh config")
                let mute = try MenuConfigToggle.muteBackgroundAudio.apply(current: session, isIdle: true, reloadConfig: reload)
                disk.muteBackgroundAudio = true
                try expect(try mute == disk && reloads == 2 && ConfigLoader.load() == disk, "idle mute did not reload")
            }
        }

        await runTest("menuReadAndSaveFailuresNeverPublishToggle") {
            try withConfigDirectory(root.appendingPathComponent("menu-errors")) {
                let session = EchoConfig()
                let malformed = Data("{broken".utf8)
                try EchoPaths.ensureDirectories()
                try malformed.write(to: EchoPaths.configFile)
                for idle in [false, true] {
                    do {
                        _ = try MenuConfigToggle.muteBackgroundAudio.apply(current: session, isIdle: idle, reloadConfig: { nil })
                        throw TestFailure(description: "overwrote corrupt config")
                    } catch MenuConfigToggle.Failure.read {}
                    try expect(try Data(contentsOf: EchoPaths.configFile) == malformed, "damaged file changed")
                }
                for toggle in [MenuConfigToggle.hotkeyMode, .muteBackgroundAudio] {
                    for idle in [false, true] where idle || toggle == .muteBackgroundAudio {
                        var published = session
                        do {
                            published = try toggle.apply(current: session, isIdle: idle, reloadConfig: { session },
                                                         read: { nil }, save: { _ in throw CocoaError(.fileWriteNoPermission) }) ?? session
                            throw TestFailure(description: "failed save reported success")
                        } catch MenuConfigToggle.Failure.save(let cause) {
                            try expect((cause as? CocoaError)?.code == .fileWriteNoPermission && published == session,
                                       "published an unsaved toggle")
                            try expect(toggle.saveErrorPrefix.hasPrefix("保存"), "missing save error prefix")
                        }
                    }
                }
            }
        }

        await runTest("configFirstLoadAndSave") {
            try withConfigDirectory(root.appendingPathComponent("first-load")) {
                var config = try ConfigLoader.load()
                try expect(config == EchoConfig(), "unexpected initial config")
                try expect(try permissions(EchoPaths.configFile) == 0o600, "initial config must be private")
                try expect(try permissions(EchoPaths.historyDirectory) == 0o700, "missing private history dir")
                try expect(try permissions(EchoPaths.recordingsDirectory) == 0o700, "missing private recordings dir")
                config.historyLimit = 42
                try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: EchoPaths.configFile.path)
                try ConfigLoader.save(config)
                try expect(try ConfigLoader.load() == config, "updated config did not round-trip")
                try expect(try permissions(EchoPaths.configFile) == 0o600, "saved config must be private")
            }
        }

        await runTest("customConfigDoesNotCreateGlobalDirectories") {
            let global = root.appendingPathComponent("unused")
            try withConfigDirectory(global) {
                let export = root.appendingPathComponent("export/config.json")
                let settings = EchoConfig(historyLimit: 4)
                try ConfigLoader.save(settings, to: export)
                try expect(try permissions(export.deletingLastPathComponent()) == 0o700, "insecure export directory")
                try expect(try ConfigLoader.readIfPresent(from: export) == settings, "export lost custom settings")
                let file = root.appendingPathComponent("external/nested/custom.json")
                var config = try ConfigLoader.load(from: file)
                try expect(config == EchoConfig(), "first custom load should create defaults")
                try expect(try permissions(file) == 0o600, "private custom config expected")
                let parent = file.deletingLastPathComponent()
                try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: parent.path)
                config.historyLimit = 31
                try ConfigLoader.save(config, to: file)
                try expect(try ConfigLoader.load(from: file) == config, "custom save did not round-trip")
                try expect(try permissions(parent) == 0o750, "changed external parent permissions")
                try expect(!FileManager.default.fileExists(atPath: global.path), "custom path touched global directory")
            }
        }
    }
}
