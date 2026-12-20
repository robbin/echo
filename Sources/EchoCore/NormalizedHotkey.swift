import Foundation

package enum HotkeyValidationError: LocalizedError, Equatable {
    case invalidKey(String)
    case missingModifiers
    case unknownModifier(String)
    case translationConflict
    case noValidPrimary

    package var errorDescription: String? {
        switch self {
        case .invalidKey(let key): return "无效的热键按键：\(key)"
        case .missingModifiers: return "热键至少需要一个修饰键"
        case .translationConflict: return "翻译热键与主热键相同，已跳过该组合"
        case .noValidPrimary: return "没有有效的主热键，请至少配置一个带修饰键的组合"
        case .unknownModifier(let name): return "未知热键修饰键：\(name)"
        }
    }
}

/// Canonical names are independent of platform-specific virtual key codes and bit masks.
package struct NormalizedHotkey: Hashable, Sendable {
    package enum Key: String, Sendable {
        case a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q, r, s, t, u, v, w, x, y, z
        case space, `return`, tab
    }

    package enum Modifier: String, CaseIterable, Sendable {
        case control, option, shift, command
    }

    package let key: Key
    package let modifiers: Set<Modifier>

    package init(_ config: HotkeyConfig) throws(HotkeyValidationError) {
        guard let key = Key(rawValue: config.key.lowercased()) else {
            throw HotkeyValidationError.invalidKey(config.key)
        }
        guard !config.modifiers.isEmpty else { throw HotkeyValidationError.missingModifiers }
        var modifiers = Set<Modifier>()
        for name in config.modifiers {
            switch name.lowercased() {
            case "option", "alt": modifiers.insert(.option)
            case "command", "cmd": modifiers.insert(.command)
            case "control", "ctrl": modifiers.insert(.control)
            case "shift": modifiers.insert(.shift)
            default: throw HotkeyValidationError.unknownModifier(name)
            }
        }
        self.key = key
        self.modifiers = modifiers
    }

    package var displayName: String {
        var names = Modifier.allCases.filter(modifiers.contains).map { $0.rawValue.capitalized }
        names.append(key.rawValue.capitalized)
        return names.joined(separator: "+")
    }
}

package typealias HotkeyGroups = (primary: [NormalizedHotkey], translate: [NormalizedHotkey])

/// Resolve the physical event against registrations that survived this press's config reload.
package func resolveHotkeyOutputMode(
    for key: NormalizedHotkey, in active: HotkeyGroups, defaultOutputMode: OutputMode
) -> OutputMode? {
    if active.primary.contains(key) { return defaultOutputMode }
    if active.translate.contains(key) { return .translateToEnglish }
    return nil
}

package struct ValidatedHotkeys: Sendable {
    package struct Issue: Equatable, Sendable {
        /// Zero-based index in the original JSON group, or nil for a group-wide error.
        package let index: Int?
        package let error: HotkeyValidationError
    }

    package let groups: HotkeyGroups
    package let primaryIssues: [Issue]
    package let translateIssues: [Issue]

    package init(_ config: EchoConfig) {
        func validate(_ configs: [HotkeyConfig], excluding primary: Set<NormalizedHotkey> = [])
            -> ([NormalizedHotkey], [Issue]) {
            var seen = Set<NormalizedHotkey>()
            var keys: [NormalizedHotkey] = []
            var issues: [Issue] = []
            for (index, config) in configs.enumerated() {
                do throws(HotkeyValidationError) {
                    let key = try NormalizedHotkey(config)
                    guard seen.insert(key).inserted else { continue }
                    if primary.contains(key) { throw .translationConflict }
                    keys.append(key)
                } catch {
                    issues.append(Issue(index: index, error: error))
                }
            }
            return (keys, issues)
        }

        let (primary, errors) = validate(config.hotkey)
        let (translate, translationErrors) = validate(config.translateHotkey ?? [], excluding: Set(primary))
        groups = (primary, translate)
        primaryIssues = primary.isEmpty ? errors + [Issue(index: nil, error: .noValidPrimary)] : errors
        translateIssues = translationErrors
    }

    /// Invalid groups keep their old slots on reload. An explicit disable or
    /// conflict-only translation group must not resurrect an old shortcut.
    package func registrationTarget(keeping active: HotkeyGroups) -> HotkeyGroups {
        let primary = groups.primary.isEmpty ? active.primary : groups.primary
        let invalidTranslation = translateIssues.contains { $0.error != .translationConflict }
        let translate = groups.translate.isEmpty && invalidTranslation ? active.translate : groups.translate
        let reserved = Set(primary)
        return (primary, translate.filter { !reserved.contains($0) })
    }
}

package enum HotkeyChange {
    package static func plan(from current: HotkeyGroups, to target: HotkeyGroups) -> HotkeyPlan {
        HotkeyPlan(from: current, to: target)
    }
}
