import Foundation

public enum HistoryStatus: String, Codable, Sendable {
    case asrFailed = "asr_failed"
    case rawSaved = "raw_saved"
    case completed = "completed"
    case polishFailed = "polish_failed"
}

public struct HistoryEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let createdAt: Date
    public var durationSeconds: Double
    /// Missing provenance means the legacy label could be a bare window title.
    public let activeApp: String?
    public let activeAppIsBaseName: Bool?

    package var trustedAppName: String? {
        activeAppIsBaseName == true ? PromptBuilder.appName(activeApp) : nil
    }

    public var rawText: String
    public var polishedText: String?
    public var audioPath: String?
    public var asrLatencyMs: Int?
    public var polishLatencyMs: Int?
    public var status: HistoryStatus
    public var errorMessage: String?
    /// Persists independently of polish success, including after retries.
    public var asrWarning: String?
    public var audioWarning: String?
    /// A display name cannot re-establish PID identity on a later retry.
    public var disableRecentHistory: Bool?

    // Preserve future wire values when unrelated entries are written back to JSONL.
    private var rawOutputMode: String?
    private enum CodingKeys: String, CodingKey {
        case id, createdAt, durationSeconds, activeApp, activeAppIsBaseName, rawText, polishedText, audioPath
        case asrLatencyMs, polishLatencyMs, status, errorMessage, asrWarning, audioWarning, disableRecentHistory
        case rawOutputMode = "outputMode"
    }

    public var outputMode: OutputMode? {
        get { rawOutputMode.flatMap(OutputMode.init(rawValue:)) }
        set { rawOutputMode = newValue?.rawValue }
    }

    public var hasUnknownOutputMode: Bool {
        rawOutputMode != nil && outputMode == nil
    }

    // A clean pass-through can enter the WAV quota without having a polished draft.
    var isCleanCompletion: Bool {
        status == .completed && asrWarning == nil && audioWarning == nil && errorMessage == nil
    }

    public init(
        id: String = UUID().uuidString,
        createdAt: Date = Date(),
        durationSeconds: Double = 0,
        activeApp: String? = nil,
        rawText: String,
        polishedText: String? = nil,
        audioPath: String? = nil,
        asrLatencyMs: Int? = nil,
        polishLatencyMs: Int? = nil,
        status: HistoryStatus = .rawSaved,
        errorMessage: String? = nil,
        outputMode: OutputMode? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.durationSeconds = durationSeconds
        self.activeApp = PromptBuilder.appName(activeApp)
        self.activeAppIsBaseName = true
        self.rawText = rawText
        self.polishedText = polishedText
        self.audioPath = audioPath
        self.asrLatencyMs = asrLatencyMs
        self.polishLatencyMs = polishLatencyMs
        self.status = status
        self.errorMessage = errorMessage
        self.rawOutputMode = outputMode?.rawValue
    }

    /// Missing mode is a legacy Chinese entry. Unknown wire values have no safe default.
    public var effectiveOutputMode: OutputMode? {
        hasUnknownOutputMode ? nil : (outputMode ?? .polish)
    }

    package var hasUsableTranscript: Bool {
        status != .asrFailed && !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var hasPolishedText: Bool {
        !(polishedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // Compare mutable fields, not createdAt: ISO 8601 persistence drops fractional seconds.
    func matchesSnapshot(_ other: HistoryEntry) -> Bool {
        rawOutputMode == other.rawOutputMode &&
        rawText == other.rawText && polishedText == other.polishedText && status == other.status &&
        activeApp == other.activeApp && activeAppIsBaseName == other.activeAppIsBaseName &&
        audioPath == other.audioPath && asrWarning == other.asrWarning &&
        audioWarning == other.audioWarning && errorMessage == other.errorMessage &&
        disableRecentHistory == other.disableRecentHistory && polishLatencyMs == other.polishLatencyMs &&
        asrLatencyMs == other.asrLatencyMs && durationSeconds == other.durationSeconds
    }

    public var preferredText: String {
        if let polished = polishedText, !polished.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return polished
        }
        return rawText
    }

    public var preview: String {
        let oneLine = preferredText
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if oneLine.count <= 36 { return oneLine }
        return String(oneLine.prefix(36)) + "…"
    }
}

public final class HistoryStore: Sendable {
    private struct Transaction {
        var activeAudioPaths: Set<String> = []
        let encoder: JSONEncoder = {
            let e = JSONEncoder()
            e.dateEncodingStrategy = .iso8601
            return e
        }()

        let decoder: JSONDecoder = {
            let d = JSONDecoder()
            d.dateDecodingStrategy = .iso8601
            return d
        }()
    }

    private struct Snapshot {
        var entries: [HistoryEntry] = []
        var limit: Int
        var keepRecordings: Int
    }

    private let fileURL: URL
    let recordingsDir: URL
    // Writers may briefly take the snapshot lock, never the reverse. No I/O under the snapshot lock.
    private let transaction = Locked(Transaction())
    private let snapshot: Locked<Snapshot>
    private let recentHistory = RecentHistoryContext()

    public init(
        fileURL: URL = EchoPaths.historyFile,
        recordingsDir: URL = EchoPaths.recordingsDirectory,
        limit: Int = 1000,
        keepRecordings: Int = 1000
    ) {
        self.fileURL = fileURL
        self.recordingsDir = recordingsDir
        snapshot = Locked(Snapshot(limit: max(1, limit), keepRecordings: max(0, keepRecordings)))
        // Writes always reload under flock and propagate read errors before replacing anything.
        publish(transaction.withLock { (try? loadFromDisk(decoder: $0.decoder)) ?? [] })
    }

    func recentContext(for draft: HistoryEntry, session: WindowSnapshot.Session?) -> String? {
        guard let session, draft.outputMode == .polish else { return nil }
        return recentHistory.build(for: draft, session: session, entries: recent(limit: 20))
    }

    public func recent(limit maxCount: Int? = nil) -> [HistoryEntry] {
        recentPage(limit: maxCount ?? .max).items
    }

    public func recentPage(limit pageSize: Int) -> (items: [HistoryEntry], totalCount: Int) {
        let (entries, cap) = snapshot.withLock { ($0.entries, $0.limit) }
        let total = min(entries.count, cap)
        return (Array(entries.prefix(min(total, max(0, pageSize)))), total)
    }

    private func publish(_ entries: [HistoryEntry]) {
        snapshot.withLock { $0.entries = entries }
    }

    public func updateRetention(limit: Int, keepRecordings: Int) {
        snapshot.withLock {
            $0.limit = max(1, limit)
            $0.keepRecordings = max(0, keepRecordings)
        }
    }

    public func registerActiveAudioPath(_ path: String) {
        transaction.withLock { _ = $0.activeAudioPaths.insert(path) }
    }

    public func unregisterActiveAudioPath(_ path: String) {
        transaction.withLock { _ = $0.activeAudioPaths.remove(path) }
    }

    public func upsert(_ entry: HistoryEntry) throws {
        _ = try commit(entry)
    }

    // The sibling lock survives atomic replacement of entries.jsonl. No network work under either lock.
    @discardableResult
    package func commit(
        _ proposed: HistoryEntry, replacing original: HistoryEntry? = nil,
        recordingSession: WindowSnapshot.Session? = nil, beforeFileLock: (() -> Void)? = nil
    ) throws -> HistoryEntry {
        try transaction.withLock {
            try commitLocked(proposed, replacing: original, recordingSession: recordingSession,
                             beforeFileLock: beforeFileLock, transaction: $0)
        }
    }

    private func commitLocked(
        _ proposed: HistoryEntry, replacing original: HistoryEntry?, recordingSession: WindowSnapshot.Session?,
        beforeFileLock: (() -> Void)?, transaction: Transaction
    ) throws -> HistoryEntry {
        let fm = FileManager.default
        try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let fd = open(fileURL.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        guard fchmod(fd, 0o600) == 0 else { throw posixError() }
        beforeFileLock?()
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { throw posixError() }
        }
        defer { flock(fd, LOCK_UN) }

        if original != nil { try Task.checkCancellation() }
        let (entries, limit, keepRecordings) = snapshot.withLock { ($0.entries, $0.limit, $0.keepRecordings) }
        var unreadable: [Data] = []
        var disk = try loadFromDisk(decoder: transaction.decoder) { unreadable.append($0) }
        try recoverAudioMoveLocked(disk)
        var entry = proposed
        let index = disk.firstIndex { $0.id == entry.id }
        if let index {
            let current = disk[index]
            let base = original ?? entries.first(where: { $0.id == entry.id })
            let stale = base?.matchesSnapshot(current) != true
            let writesSuccess = entry.status == .completed && entry.hasPolishedText
            // Compare against the input snapshot, even if a concurrent writer refreshed our cache.
            // A fresh draft may change mode. Only a same-mode success can supersede
            // a stale failure, and no stale result may replace an existing draft with text.
            let sameModeSuccess = writesSuccess && current.effectiveOutputMode == entry.effectiveOutputMode
            if current.hasUnknownOutputMode ||
                (current.hasPolishedText && !sameModeSuccess) ||
                (stale && (current.hasPolishedText || !sameModeSuccess)) {
                publish(disk)
                return current
            }
            // A successful retry may race a pass-through that already moved the WAV.
            // Text updates must not undo that move or clear persisted recording warnings.
            if stale && writesSuccess { entry.audioPath = current.audioPath }
            if current.disableRecentHistory == true { entry.disableRecentHistory = true }
            entry.audioWarning = current.audioWarning ?? entry.audioWarning
            entry.asrWarning = current.asrWarning ?? entry.asrWarning
            disk.remove(at: index)
        } else if original != nil {
            // First polish and retries are updates only. Do not promote audio for an evicted draft.
            publish(disk)
            throw CocoaError(.fileNoSuchFile)
        }

        let previousAudio = try moveAudioLocked(&entry)
        disk.insert(entry, at: min(index ?? 0, limit - 1))
        let next = Array(disk.prefix(limit))
        do {
            var data = Data()
            for record in next {
                data.append(try transaction.encoder.encode(record))
                data.append(0x0A)
            }
            if !unreadable.isEmpty {
                if original != nil { try Task.checkCancellation() }
                try archiveUnreadableLocked(unreadable, limit: limit)
            }
            try writePrivateLocked(data, to: fileURL, isConditionalUpdate: original != nil)
            // Only the winning automatic commit can establish a binding. A manual
            // rewrite must not inherit one; a stale writer returning early cannot add one.
            if let recordingSession, entry.outputMode == .polish, entry.isCleanCompletion,
               entry.disableRecentHistory != true, entry.hasPolishedText {
                recentHistory.remember(id: entry.id, session: recordingSession)
            } else if index != nil {
                recentHistory.forget(id: entry.id)
            }
            publish(next)
        } catch {
            if let previousAudio, let path = entry.audioPath {
                // Leave the marker in place if rollback fails; the next writer must recover before pruning.
                if renamex_np(path, previousAudio.path, UInt32(RENAME_EXCL)) == 0 {
                    try? fm.removeItem(at: moveMarker)
                }
            }
            throw error
        }
        if previousAudio != nil { try? fm.removeItem(at: moveMarker) }
        pruneOldRecordingsLocked(entries: next, keepRecordings: keepRecordings, activeAudioPaths: transaction.activeAudioPaths)
        return entry
    }

    private var pendingDir: URL { recordingsDir.appendingPathComponent("pending", isDirectory: true) }
    // Keep the original marker format: the WAV basename without its .wav suffix.
    private var moveMarker: URL { pendingDir.appendingPathComponent(".promoting") }

    private func moveAudioLocked(_ entry: inout HistoryEntry) throws -> URL? {
        guard let path = entry.audioPath, !path.contains("\0") else { return nil }
        let source = URL(fileURLWithPath: path).standardizedFileURL
        let name = source.lastPathComponent
        guard source.pathExtension == "wav", name.count > 4 else { return nil }
        let target: URL
        if entry.isCleanCompletion {
            guard name == entry.id + ".wav",
                  source == pendingDir.appendingPathComponent(name).standardizedFileURL else { return nil }
            target = recordingsDir.appendingPathComponent(name)
        } else {
            // A pass-through can fail a later manual retry after its WAV entered the quota.
            guard source == recordingsDir.appendingPathComponent(name).standardizedFileURL else { return nil }
            var info = stat()
            if lstat(source.path, &info) != 0 {
                if errno == ENOENT { return nil } // Already expired under the clean quota.
                throw posixError()
            }
            guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            try FileManager.default.createDirectory(at: pendingDir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            target = pendingDir.appendingPathComponent(name)
        }
        try Data(name.dropLast(4).utf8).write(to: moveMarker, options: .atomic)
        guard renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            let error = posixError()
            try? FileManager.default.removeItem(at: moveMarker)
            throw error
        }
        entry.audioPath = target.path
        return source
    }

    // A crash between the two atomic renames must not turn the only WAV into a prune candidate.
    private func recoverAudioMoveLocked(_ disk: [HistoryEntry]) throws {
        let stem: String
        do { stem = try String(contentsOf: moveMarker, encoding: .utf8) }
        catch CocoaError.fileReadNoSuchFile { return }
        guard !stem.isEmpty, !stem.contains("/"), !stem.contains("\0") else { throw CocoaError(.fileReadCorruptFile) }
        let pending = pendingDir.appendingPathComponent(stem + ".wav")
        let top = recordingsDir.appendingPathComponent(stem + ".wav")
        let expectsTop = disk.contains {
            guard $0.isCleanCompletion, let path = $0.audioPath else { return false }
            return URL(fileURLWithPath: path).standardizedFileURL == top.standardizedFileURL
        }
        let (source, target) = expectsTop ? (pending, top) : (top, pending)
        let fm = FileManager.default
        // A clean WAV may already have expired if only marker removal failed.
        if !fm.fileExists(atPath: target.path) && (!expectsTop || fm.fileExists(atPath: source.path)) {
            guard renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 else { throw posixError() }
        }
        try fm.removeItem(at: moveMarker)
    }

    private func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private func loadFromDisk(decoder: JSONDecoder, onUnreadable: (Data) -> Void = { _ in }) throws -> [HistoryEntry] {
        let data: Data
        do { data = try Data(contentsOf: fileURL) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        // Decode per line: a damaged record (even invalid UTF-8) must not hide its neighbours.
        return data.split(separator: 0x0A).compactMap { line in
            // JSONDecoder can skip malformed UTF-8 in fields unknown to this version.
            guard String(data: line, encoding: .utf8) != nil,
                  var entry = try? decoder.decode(HistoryEntry.self, from: line) else {
                if !isBlank(line) { onUnreadable(line) }
                return nil
            }
            // Older raw drafts stored WAV close failures only in errorMessage.
            if entry.status == .rawSaved, entry.audioWarning == nil,
               let error = entry.errorMessage, error != entry.asrWarning {
                entry.audioWarning = error
            }
            return entry
        }.sorted { $0.createdAt > $1.createdAt }
    }

    private func isBlank(_ line: Data) -> Bool {
        String(data: line, encoding: .utf8)?.allSatisfy(\.isWhitespace) == true
    }

    // The sibling flock covers both files. Never replace the main history before recovery bytes are safe.
    private func archiveUnreadableLocked(_ lines: [Data], limit: Int) throws {
        let archive = fileURL.deletingPathExtension().appendingPathExtension("unreadable.jsonl")
        var previous: [Data] = []
        var info = stat()
        if lstat(archive.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFREG else { throw CocoaError(.fileWriteInvalidFileName) }
            let fd = open(archive.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw posixError() }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            let data = try handle.readToEnd() ?? Data()
            try handle.close()
            previous = data.split(separator: 0x0A).filter { !isBlank($0) }
        } else if errno != ENOENT {
            throw posixError()
        }
        // A prior commit may have published this batch but not yet replaced the main history.
        let batch = Array(lines.suffix(limit))
        if previous.count >= batch.count && Array(previous.suffix(batch.count)) == batch {
            if previous.count <= limit { return }
        } else {
            previous.append(contentsOf: batch)
        }
        var merged = Data()
        for line in previous.suffix(limit) {
            merged.append(line)
            merged.append(0x0A)
        }
        try writePrivateLocked(merged, to: archive, isConditionalUpdate: false)
    }

    private func writePrivateLocked(_ data: Data, to destination: URL, isConditionalUpdate: Bool) throws {
        // Apply permissions before publishing. A failure must not leave a new snapshot pointing
        // at a WAV that the caller will move back to its previous directory.
        let temp = destination.appendingPathExtension(UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard fchmod(fd, 0o600) == 0 else { throw posixError() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        if isConditionalUpdate { try Task.checkCancellation() }
        guard rename(temp.path, destination.path) == 0 else { throw posixError() }
    }

    private func pruneOldRecordingsLocked(entries: [HistoryEntry], keepRecordings: Int, activeAudioPaths: Set<String>) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: recordingsDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var protected = activeAudioPaths
        for entry in entries where !entry.isCleanCompletion {
            if let path = entry.audioPath { protected.insert(path) }
        }
        // Directory enumeration on macOS can return /private/var/... for /var/... inputs.
        let protectedPaths = Set(protected.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        let wavs = files.filter {
            $0.pathExtension.lowercased() == "wav" && !protectedPaths.contains($0.standardizedFileURL.path)
                && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
        guard wavs.count > keepRecordings else { return }

        let sorted = wavs.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }

        for old in sorted.dropFirst(keepRecordings) {
            try? fm.removeItem(at: old)
        }
    }
}
