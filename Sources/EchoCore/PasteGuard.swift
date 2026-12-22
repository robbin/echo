import Foundation

package enum SecureInputState: Sendable {
    case secure, notSecure, unknown
}

package enum PasteDecision: Equatable {
    case slept, silenceAutoStop
    case copyAfterSwitch, copyNeedsAccessibility
    case secureInput
    case paste(pid_t)

    // Read sleep and focus lazily: a stale task must not inspect the new session's target.
    package static func afterProbe(
        _ input: SecureInputState, targetPID: pid_t, isCurrent: Bool, cancelled: Bool,
        slept: @autoclosure () -> Bool, frontmostPID: @autoclosure () -> pid_t?
    ) -> Self? {
        guard isCurrent, !cancelled else { return nil }
        guard !slept() else { return .slept }
        guard frontmostPID() == targetPID else { return .copyAfterSwitch }
        return input == .secure ? .secureInput : .paste(targetPID)
    }
}

package enum PasteIssue: String {
    case secureInput = "当前为密码输入框，未粘贴，结果已保存至最近记录"
    case unreadable = "无法备份当前剪贴板，未自动粘贴，结果已保存至最近记录"
    case clipboardChanged = "剪贴板已变化，未自动粘贴，结果已保存至最近记录"
    case writeFailed = "无法写入剪贴板或发送粘贴快捷键，请从最近记录复制"
    case rollbackFailed = "写入剪贴板失败，未能恢复原剪贴板，结果已保存至最近记录"

    package var isFailure: Bool {
        switch self {
        case .writeFailed, .rollbackFailed: return true
        case .secureInput, .unreadable, .clipboardChanged: return false
        }
    }

    package func isErrorToast(warning: String?) -> Bool {
        isFailure || warning != nil
    }

    package func message(warning: String?) -> String {
        [warning, rawValue].compactMap { $0 }.joined(separator: "。")
    }
}

package enum PasteOutcome: Equatable {
    case pasted
    case notPasted(PasteIssue)
    case copiedOnlyNeedsAccessibility
    case copiedDueToAppSwitch

    package func logStatus(usedRawFallback: Bool) -> LatencyLog.Status {
        if case .notPasted(let issue) = self, issue.isFailure { return .failed }
        return usedRawFallback ? .fallback : .ok
    }

    package static func warning(usedRawFallback: Bool, asrWarning: String?) -> String? {
        let fallback = usedRawFallback ? "润色失败，已回退 ASR 原文" : nil
        let warnings = [fallback, asrWarning].compactMap { $0 }
        return warnings.isEmpty ? nil : warnings.joined(separator: "。")
    }
}

package enum ClipboardSnapshot {
    // Preserve both item order and the producer's preferred flavor order.
    package typealias Item = [(type: String, data: Data)]
    case empty
    case items([Item])
    case unreadable
}

/// Only the adapter knows about platform pasteboard items and type identifiers.
@MainActor
package protocol ClipboardAccess {
    associatedtype Item
    var changeCount: Int { get }
    var items: [Item]? { get }
    func types(of item: Item) -> [String]
    func data(for type: String, in item: Item) -> Data?
    func makeItem() -> Item
    func setData(_ data: Data, for type: String, on item: Item) -> Bool
    func prepareLocal() -> Int
    func write(_ items: [Item]) -> Bool
    func copy(_ text: String) -> Bool
}

extension ClipboardAccess {
    package func snapshot() -> ClipboardSnapshot {
        guard let items else { return .unreadable }
        guard !items.isEmpty else { return .empty }
        var saved: [ClipboardSnapshot.Item] = []
        for item in items {
            var entry: ClipboardSnapshot.Item = []
            for type in types(of: item) {
                if let data = data(for: type, in: item) { entry.append((type, data)) }
            }
            // A missing auxiliary flavor is tolerable; losing an entire item is not.
            guard !entry.isEmpty else { return .unreadable }
            saved.append(entry)
        }
        return .items(saved)
    }

    fileprivate func restore(_ snapshot: ClipboardSnapshot, ownedCount: Int) -> Bool {
        var restored: [Item] = []
        switch snapshot {
        case .unreadable: return false
        case .empty: break
        case .items(let entries):
            for entry in entries {
                let item = makeItem()
                for (type, data) in entry {
                    guard setData(data, for: type, on: item) else { return false }
                }
                restored.append(item)
            }
        }
        // Rebuilding large items may take time. Only clear after rechecking ownership,
        // even for an empty original, so the transient text does not remain on the board.
        guard changeCount == ownedCount else { return false }
        let prepared = prepareLocal()
        return restored.isEmpty || (changeCount == prepared && write(restored))
    }
}

/// Synchronous by design: no suspension between each PID check and its side effect.
@MainActor
package final class PasteGuard<Board: ClipboardAccess> {
    package enum RestoreResult { case skipped, restored, failed }

    private let board: Board
    private var pending: (changeCount: Int, original: ClipboardSnapshot)?
    package private(set) var generation: UInt64 = 0

    package init(_ board: Board) { self.board = board }

    private func invalidate() {
        generation &+= 1
        pending = nil
    }

    package func copy(_ text: String) -> Bool {
        invalidate()
        return board.copy(text)
    }

    package func commit(
        _ text: String, transient: Board.Item, expectedPID: pid_t,
        frontmostPID: () -> pid_t?, post: () -> Void
    ) -> PasteOutcome {
        let initial = board.changeCount
        let original: ClipboardSnapshot
        if let pending, pending.changeCount == initial {
            original = pending.original
        } else {
            original = board.snapshot()
        }
        if case .unreadable = original { return .notPasted(.unreadable) }

        // Snapshot providers can block. A change takes precedence even over a copy fallback.
        let target = frontmostPID()
        guard board.changeCount == initial else { return .notPasted(.clipboardChanged) }
        guard target == expectedPID else { return copyAfterSwitch(text) }

        invalidate()
        let prepared = board.prepareLocal()
        guard board.changeCount == prepared else { return .notPasted(.clipboardChanged) }
        let written = board.write([transient])
        guard board.changeCount == prepared else { return .notPasted(.clipboardChanged) }
        guard written else {
            return .notPasted(board.restore(original, ownedCount: prepared) ? .writeFailed : .rollbackFailed)
        }

        let current = frontmostPID()
        guard board.changeCount == prepared else { return .notPasted(.clipboardChanged) }
        guard current == expectedPID else { return copyAfterSwitch(text) }
        pending = (prepared, original)
        post()
        return .pasted
    }

    private func copyAfterSwitch(_ text: String) -> PasteOutcome {
        copy(text) ? .copiedDueToAppSwitch : .notPasted(.writeFailed)
    }

    package func restoreIfOwned(generation: UInt64) -> RestoreResult {
        guard generation == self.generation, let pending else { return .skipped }
        self.pending = nil
        guard board.changeCount == pending.changeCount else { return .skipped }
        return board.restore(pending.original, ownedCount: pending.changeCount) ? .restored : .failed
    }
}
