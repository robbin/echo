import Foundation

/// Only numeric measurements and a closed set of outcomes cross the logging boundary.
package struct LatencyLog: Sendable {
    package enum Status: String, Sendable {
        case ok, fallback, failed, cancelled, noSpeech = "no_speech"
    }

    let date: Date
    let status: Status
    let duration: Double?
    let totalMs: Int
    let asrMs: Int?
    let llmMs: Int?
    let reconnects: Int
    let chunks: Int
    let diagnostics: ASRDiagnostics?

    package var line: String {
        let posix = Locale(identifier: "en_US_POSIX")
        let formatter = DateFormatter()
        formatter.locale = posix
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let dur = duration.map { String(format: "%.1fs", locale: posix, $0) } ?? "-"
        func ms(_ value: Int?) -> String { value.map { "\($0)ms" } ?? "-" }
        let base = "\(formatter.string(from: date)) | \(status.rawValue) | dur=\(dur) | total=\(totalMs)ms"
            + " | asr=\(ms(asrMs)) | llm=\(ms(llmMs)) | reconnect=\(reconnects) | chunks=\(chunks)"
        guard let d = diagnostics else { return base }
        func number(_ value: Int?) -> String { value.map(String.init) ?? "-" }
        let ready = d.readyMs.map { "\($0)(\(d.readyVia == .ack ? "ack" : "fb"))" } ?? "-"
        let net = d.netError ?? d.httpStatus.map { "http_\($0)" } ?? "-"
        return base + " | asr_end=\(d.endReason.rawValue) | phase=\(d.phase.rawValue) | att=\(d.attempts)"
            + " | open=\(number(d.openMs)) | ready=\(ready) | tx=\(d.sentAudioBytes) | pend=\(d.pendingAudioBytes)"
            + " | drop=\(d.droppedQueueBytes + d.feedDroppedBytes) | fin=\(d.finishTx.rawValue)/\(d.receivedFinished ? 1 : 0)"
            + " | ack=\(number(d.finishAckMs)) | ws=\(number(d.peerCloseCode)) | net=\(net)"
    }

    /// Called only on the App's serial log queue. A broken log must not affect the session.
    package func append(to url: URL = EchoPaths.latencyLogURL) {
        do {
            let dir = url.deletingLastPathComponent()
            let fm = FileManager.default
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  fchmod(fd, 0o600) == 0 else { return }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            // Bound the read even if the log was replaced with an oversized or damaged file.
            let window = 1024 * 1024
            let offset = max(0, info.st_size - off_t(window))
            try file.seek(toOffset: UInt64(offset))
            var data = try file.read(upToCount: window) ?? Data()
            // Discard the truncated prefix before UTF-8 decoding (even a code point may be split).
            if offset > 0 { data = data.drop(while: { $0 != 0x0a }).dropFirst() }
            let old = String(data: data, encoding: .utf8) ?? ""
            let lines = old.split(separator: "\n")
            if offset > 0 || lines.count >= 1000 || (!data.isEmpty && !old.hasSuffix("\n")) {
                let complete = old.hasSuffix("\n") ? lines[...] : lines.dropLast()
                let retained = complete.suffix(999).joined(separator: "\n")
                try file.truncate(atOffset: 0)
                try file.seek(toOffset: 0)
                if !retained.isEmpty { try file.write(contentsOf: Data((retained + "\n").utf8)) }
            }
            try file.write(contentsOf: Data((line + "\n").utf8))
        } catch { /* Best effort only. */ }
    }
}

/// Shared by a single recording's pipeline and main-actor cancellation path. No I/O under the lock.
package final class RecordingLatency: @unchecked Sendable {
    private let lock = NSLock()
    private var stoppedAt: ContinuousClock.Instant?
    private var duration: Double?
    private var asrStart: ContinuousClock.Instant?
    private var llmStart: ContinuousClock.Instant?
    private var asrMs: Int?
    private var llmMs: Int?
    private var reconnects = 0
    private var diagnostics: ASRDiagnostics?
    private var chunks = 0
    private var finished = false

    package init() {}

    private func elapsed(_ start: ContinuousClock.Instant?, to end: ContinuousClock.Instant) -> Int? {
        guard let start else { return nil }
        let parts = start.duration(to: end).components
        return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
    }

    package func stop(duration: Double?, at now: ContinuousClock.Instant = .now) {
        lock.withLock {
            guard stoppedAt == nil else { return }
            stoppedAt = now
            self.duration = duration
        }
    }

    package func startASR(duration: Double, at now: ContinuousClock.Instant = .now) {
        lock.withLock {
            self.duration = duration
            asrStart = now
        }
    }

    // App cancellation (including termination) can freeze the log before finish() unwinds.
    package func observeASR(_ snapshot: ASRDiagnostics) {
        lock.withLock {
            diagnostics = snapshot.withFeedDropped(diagnostics?.feedDroppedBytes ?? 0)
            reconnects = snapshot.reconnects
        }
    }

    func observeFeedDrop(_ bytes: Int) {
        lock.withLock { diagnostics?.feedDroppedBytes = bytes }
    }

    package func endASR(ms: Int? = nil, reconnects: Int = 0, diagnostics: ASRDiagnostics? = nil) {
        lock.withLock {
            asrMs = ms ?? elapsed(asrStart, to: .now)
            self.reconnects = reconnects
            self.diagnostics = diagnostics
        }
    }

    // The initial progress event comes after short-text skips and request validation.
    package func startLLM(chunks: Int, at now: ContinuousClock.Instant = .now) {
        lock.withLock {
            guard llmStart == nil else { return }
            llmStart = now
            self.chunks = chunks
        }
    }

    @discardableResult
    package func endLLM(ms: Int? = nil, chunks: Int? = nil) -> Int {
        lock.withLock {
            llmMs = ms ?? elapsed(llmStart, to: .now)
            if let chunks { self.chunks = chunks }
            return self.chunks
        }
    }

    package func finish(_ status: LatencyLog.Status, at now: ContinuousClock.Instant = .now,
                        date: Date = Date()) -> LatencyLog? {
        lock.withLock {
            guard !finished else { return nil }
            finished = true
            return LatencyLog(date: date, status: status, duration: duration, totalMs: elapsed(stoppedAt, to: now) ?? 0,
                              asrMs: asrMs ?? elapsed(asrStart, to: now), llmMs: llmMs ?? elapsed(llmStart, to: now),
                              reconnects: reconnects, chunks: chunks, diagnostics: diagnostics)
        }
    }
}
