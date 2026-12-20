import Foundation

/// Stage new registrations without touching live slots. Physical keys own the
/// platform handles, so swaps and transfers only change the routing table.
package struct HotkeyPlan: Sendable {
    package struct Commit: Sendable {
        package let active: HotkeyGroups
        package let toPrimary: [NormalizedHotkey]
        package let toTranslate: [NormalizedHotkey]
        package let unregister: [NormalizedHotkey]
    }

    private let current: HotkeyGroups
    private let target: HotkeyGroups
    package let register: [NormalizedHotkey]

    init(from current: HotkeyGroups, to target: HotkeyGroups) {
        self.current = current
        // Recheck collisions after the caller substitutes a previous group for invalid config.
        var seen = Set<NormalizedHotkey>()
        let primary = target.primary.filter { seen.insert($0).inserted }
        let translate = target.translate.filter { seen.insert($0).inserted }
        self.target = (primary, translate)
        let existing = Set(current.primary + current.translate)
        register = (primary + translate).filter { !existing.contains($0) }
    }

    /// Pass only successful additions. Publish active atomically, then retire
    /// obsolete slots. A failed replacement must not strand the donating role.
    package func commit(registered: Set<NormalizedHotkey>) -> Commit {
        let failed = Set(register).subtracting(registered)
        var primary = target.primary.filter { !failed.contains($0) }
        var translate = target.translate.filter { !failed.contains($0) }

        if primary.isEmpty && !target.primary.isEmpty {
            translate.removeAll(where: Set(current.primary).contains)
        }
        if translate.isEmpty && !target.translate.isEmpty {
            primary.removeAll(where: Set(current.translate).contains)
        }

        // Keep the old group on total failure, or one unused slot per missing
        // replacement on partial failure. Explicit removals need no fallback.
        func restore(_ keys: [NormalizedHotkey], requested: Int, old: [NormalizedHotkey],
                     peer: [NormalizedHotkey]) -> [NormalizedHotkey] {
            guard keys.count < requested else { return keys }
            let taken = Set(keys + peer)
            let spare = old.filter { !taken.contains($0) }
            return keys + spare.prefix(keys.isEmpty ? spare.count : requested - keys.count)
        }
        primary = restore(primary, requested: target.primary.count, old: current.primary, peer: translate)
        translate = restore(translate, requested: target.translate.count, old: current.translate, peer: primary)

        let retained = Set(primary + translate)
        let oldPrimary = Set(current.primary)
        let oldTranslate = Set(current.translate)
        return Commit(active: (primary, translate),
                      toPrimary: primary.filter(oldTranslate.contains),
                      toTranslate: translate.filter(oldPrimary.contains),
                      unregister: (current.primary + current.translate).filter { !retained.contains($0) })
    }
}
