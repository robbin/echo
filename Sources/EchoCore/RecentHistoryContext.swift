import Foundation

/// A sample with no usable window can still supply a trusted application name.
/// Neither the sample nor its session key is Codable.
package struct WindowSnapshot: Sendable {
    package struct Session: Equatable, Sendable {
        fileprivate let pid: pid_t
        fileprivate let bundleIdentifier: String
        fileprivate let appName: String
        fileprivate let title: String
        fileprivate let windowToken: UUID
    }

    let appName: String?
    private let session: Session?

    package init(pid: pid_t?, bundleIdentifier: String?, appName: String?, windowTitle: String?, windowToken: UUID?) {
        self.appName = (pid ?? 0) > 0 ? PromptBuilder.appName(appName) : nil
        guard let windowToken, let pid, let appName, let name = self.appName,
              let bundleIdentifier, !bundleIdentifier.isEmpty,
              bundleIdentifier.utf8.count <= 255,
              bundleIdentifier.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.union(.controlCharacters)) == nil,
              let title = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty, title.utf8.count <= 1024,
              title.rangeOfCharacter(from: .controlCharacters) == nil,
              !Self.isGenericTitle(title, appName: appName, baseName: name) else {
            session = nil
            return
        }
        // Never truncate or case-fold a key: two tabs may differ only at the end.
        session = Session(pid: pid, bundleIdentifier: bundleIdentifier, appName: name, title: title, windowToken: windowToken)
    }

    private static func isGenericTitle(_ title: String, appName: String, baseName: String) -> Bool {
        let label = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let displayName = appName.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return label.caseInsensitiveCompare(baseName) == .orderedSame ||
            label.caseInsensitiveCompare(displayName) == .orderedSame
    }

    package func matchingSession(start: WindowSnapshot?) -> Session? {
        guard let session, session == start?.session else { return nil }
        return session
    }
}

/// Owned by one in-process HistoryStore. Keep IDs, never a second copy of drafts.
package final class RecentHistoryContext: @unchecked Sendable {
    private let lock = NSLock()
    private var bindings: [(id: String, session: WindowSnapshot.Session)] = []
    private static let lifetime: TimeInterval = 180

    package init() {}

    package func remember(id: String, session: WindowSnapshot.Session) {
        lock.withLock {
            bindings.removeAll { $0.id == id }
            if bindings.count == 20 { bindings.removeFirst() }
            bindings.append((id, session))
        }
        // Expire even when idle. The delayed closure must not retain the title.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.lifetime) { [weak self] in
            self?.forget(id: id)
        }
    }

    func forget(id: String) {
        lock.withLock { bindings.removeAll { $0.id == id } }
    }

    package func build(
        for current: HistoryEntry, session: WindowSnapshot.Session?, entries: [HistoryEntry],
        now: Date = Date()
    ) -> String? {
        guard let session, current.trustedAppName == session.appName, current.outputMode == .polish,
              current.disableRecentHistory != true, current.status == .rawSaved,
              current.asrWarning == nil, current.audioWarning == nil, current.errorMessage == nil else { return nil }
        let raw = current.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.count <= 120 else { return nil }
        let ids = lock.withLock { Set(bindings.compactMap { $0.session == session ? $0.id : nil }) }
        var matched: [String] = []
        for entry in entries {
            guard entry.id != current.id, ids.contains(entry.id), entry.trustedAppName == session.appName,
                  entry.outputMode == .polish, entry.disableRecentHistory != true,
                  entry.isCleanCompletion, let polished = entry.polishedText,
                  polished != entry.rawText || (entry.polishLatencyMs ?? 0) > 0 else { continue }
            let finishedAt = entry.createdAt.addingTimeInterval(max(0, entry.durationSeconds))
            let age = now.timeIntervalSince(finishedAt)
            guard age >= -5, age <= Self.lifetime else { continue }
            let text = polished.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !text.isEmpty else { continue }
            matched.append(text)
            if matched.count == 2 { break }
        }
        guard !matched.isEmpty else { return nil }
        let combined = matched.reversed().joined(separator: "\n")
        guard combined.count > 200 else { return combined }
        let suffix = String(combined.suffix(200))
        for sep in ["\n", "。", "！", "？", "，", ", "] {
            if let range = suffix.range(of: sep) {
                let candidate = String(suffix[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if candidate.count >= 40 { return candidate }
            }
        }
        return suffix.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
