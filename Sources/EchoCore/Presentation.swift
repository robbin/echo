import Foundation

/// With no live registrations, doctor describes configuration only. A nil
/// validation result means decoding failed; never echo raw configuration values.
package struct HotkeyPresentation: Sendable {
    package enum Severity: Sendable {
        case none, soft, hard
    }

    package struct Group: Sendable {
        package let displayName: String
        package let messages: [String]
        package let severity: Severity

        fileprivate init(requested: [NormalizedHotkey], active: [NormalizedHotkey],
                         peer: [NormalizedHotkey], issues: [ValidatedHotkeys.Issue], disabled: Bool = false) {
            let live = Set(active)
            let missing = requested.filter { !live.contains($0) }
            let desired = Set(requested)
            let retained = active.filter { !desired.contains($0) }
            displayName = active.isEmpty ? (disabled ? "已关闭" : "未注册")
                : active.map(\.displayName).joined(separator: " / ")

            var messages = issues.map { issue in
                guard let index = issue.index else { return "没有有效的主热键" }
                let reason = issue.error == .translationConflict ? "与主热键冲突，已跳过" : "按键或修饰键无效"
                return "第 \(index + 1) 项\(reason)"
            }
            for key in missing {
                let reason = peer.contains(key) ? "与另一组生效热键冲突" : "未注册，可能被其他软件占用"
                messages.append("\(key.displayName) \(reason)")
            }
            for key in retained {
                messages.append("仍使用旧热键 \(key.displayName)")
            }
            self.messages = messages
            let invalid = issues.contains { $0.error != .translationConflict }
            let unavailable = disabled ? !active.isEmpty : desired.isDisjoint(with: live)
            if invalid || unavailable {
                severity = .hard
            } else {
                severity = messages.isEmpty ? .none : .soft
            }
        }
    }

    package let primary: Group
    package let translate: Group
    package let configError: Bool

    package var showsWarningIcon: Bool {
        configError || primary.severity == .hard || translate.severity == .hard
    }

    package init(_ validated: ValidatedHotkeys?, active: HotkeyGroups? = nil) {
        configError = validated == nil
        let requested = validated?.groups ?? active ?? ([], [])
        let live = active ?? requested
        primary = Group(requested: requested.primary, active: live.primary, peer: live.translate,
                        issues: validated?.primaryIssues ?? [])
        translate = Group(requested: requested.translate, active: live.translate, peer: live.primary,
                          issues: validated?.translateIssues ?? [],
                          disabled: requested.translate.isEmpty && validated?.translateIssues.isEmpty == true)
    }
}

package enum RecordingReminder: Equatable, Sendable {
    case warning(String)
    case countdown(Int)
    case noAudio
    case normal

    package init(audioWarning: String?, countdownSeconds: Int?, noAudioWarning: Bool) {
        if let audioWarning, !audioWarning.isEmpty {
            self = .warning(audioWarning)
        } else if let countdownSeconds, (1...10).contains(countdownSeconds) {
            self = .countdown(countdownSeconds)
        } else {
            self = noAudioWarning ? .noAudio : .normal
        }
    }

    package var message: String? {
        switch self {
        case .warning(let text): return text
        case .countdown(let seconds): return "\(seconds) 秒后自动结束"
        case .noAudio: return "未检测到声音"
        case .normal: return nil
        }
    }
}

package enum AutoStopOutcome: Sendable {
    case copied, savedOnly, noSpeech

    package func message(usedRawFallback: Bool = false, asrWarning: String? = nil) -> String {
        let result: String
        switch self {
        case .copied: result = "结果已复制"
        case .savedOnly: result = "已保存至最近记录，未覆盖剪贴板"
        case .noSpeech: result = "未识别到语音内容"
        }
        let fallback = usedRawFallback ? "润色失败，已回退 ASR 原文" : nil
        return ["静默自动结束，" + result, fallback, asrWarning].compactMap { $0 }.joined(separator: "。")
    }
}

package enum ToastSource {
    case session
    case menu
    case clipboardRestore
}

package enum OverlayMode: Equatable {
    case hidden
    case recording
    case polishing
    case toast(message: String, isError: Bool)

    package func allowsToast(from source: ToastSource) -> Bool {
        switch self {
        case .recording, .polishing: return source == .session
        case .toast: return source != .clipboardRestore
        case .hidden: return true
        }
    }
}

package struct HistoryMenuTime {
    private let today = DateFormatter()
    private let otherDay = DateFormatter()

    package init() {
        today.locale = Locale(identifier: "en_US_POSIX")
        otherDay.locale = today.locale
        today.dateFormat = "HH:mm"
        otherDay.dateFormat = "MM-dd HH:mm"
    }

    package func string(from date: Date) -> String {
        let formatter = Calendar.current.isDateInToday(date) ? today : otherDay
        return formatter.string(from: date)
    }
}

extension LLMConfig {
    package func translationReadinessError(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> PipelineFailure? {
        guard enabled else { return .translationDisabled }
        guard !resolvedAPIKey(environment: environment).isEmpty else { return .translationMissingKey }
        return nil
    }

    package func missingKeyWarning(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard enabled, resolvedAPIKey(environment: environment).isEmpty else { return nil }
        return "已开启润色但未配置 LLM Key，请在 config.json 填写 llm.apiKey 或设 llm.enabled=false"
    }
}

extension HistoryEntry {
    package var canTranslateTemporarily: Bool { hasUsableTranscript }

    package var historyBadge: String {
        if status == .asrFailed { return "[识别失败]" }
        switch effectiveOutputMode {
        case nil: return "[未知模式]"
        case .translateToEnglish:
            if status == .polishFailed { return "[翻译失败]" }
            return status == .completed && hasPolishedText ? "[EN]" : "[待翻译]"
        case .polish:
            if status == .polishFailed { return "[未润色]" }
            return hasPolishedText ? "" : "[仅原文]"
        }
    }

    package var historyBadges: String {
        var badges: [String] = []
        if audioWarning != nil { badges.append("[录音文件异常]") }
        if asrWarning != nil { badges.append("[转写可能不完整]") }
        let badge = historyBadge
        if !badge.isEmpty { badges.append(badge) }
        return badges.joined(separator: " ")
    }

    package var primaryCopyTitle: String? {
        guard status != .asrFailed else { return nil }
        guard hasPolishedText else { return "复制 ASR 原文" }
        switch effectiveOutputMode {
        case .polish: return "复制整理稿"
        case .translateToEnglish: return "复制英文译稿"
        case nil: return "复制处理稿"
        }
    }

    package var retryTitle: String? {
        guard hasUsableTranscript, let mode = effectiveOutputMode else { return nil }
        return mode == .translateToEnglish ? "重新翻译并复制" : "重新润色并复制"
    }
}

extension PipelineStage {
    package var statusTitle: String {
        switch self {
        case .finalizingASR(let chars):
            return chars > 0 ? "收尾识别中…（已识别 \(chars) 字）" : "收尾识别中…"
        case .rawSaved(let entry):
            return "原文已保存（\(entry.rawText.count) 字）"
        case .polishing(let progress), .translating(let progress):
            let tag: String
            if progress.chunkCount <= 1 {
                tag = ""
            } else if progress.completedChunks > 0 {
                tag = "·已完成 \(progress.completedChunks)/\(progress.chunkCount) 段"
            } else {
                tag = "·共 \(progress.chunkCount) 段"
            }
            if case .translating = self {
                let count = progress.generatedChars > 0
                    ? "已生成 \(progress.generatedChars) 字符" : "共 \(progress.totalSourceChars) 字"
                return "翻译中…（\(count)\(tag)）"
            }
            if progress.generatedChars == 0 {
                return "整理中…（共 \(progress.totalSourceChars) 字\(tag)）"
            }
            return "整理中 \(progress.generatedChars)/\(progress.totalSourceChars) 字\(tag)"
        }
    }

    /// The session owner checks identity first; reject callbacks delivered out of order.
    package func advancing(to next: PipelineStage) -> PipelineStage {
        switch (self, next) {
        case let (.finalizingASR(old), .finalizingASR(new)):
            return new >= old ? next : self
        case (.finalizingASR, _), (.rawSaved, .polishing), (.rawSaved, .translating):
            return next
        case let (.polishing(old), .polishing(new)), let (.translating(old), .translating(new)):
            return new.generatedChars >= old.generatedChars && new.completedChunks >= old.completedChunks ? next : self
        default:
            return self
        }
    }
}
