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
package final class RecordingLatency: Sendable {
    private struct State {
        var stoppedAt: ContinuousClock.Instant?
        var duration: Double?
        var asrStart: ContinuousClock.Instant?
        var llmStart: ContinuousClock.Instant?
        var asrMs: Int?
        var llmMs: Int?
        var reconnects = 0
        var diagnostics: ASRDiagnostics?
        var chunks = 0
        var finished = false
    }

    private let state = Locked(State())

    package init() {}

    private func elapsed(_ start: ContinuousClock.Instant?, to end: ContinuousClock.Instant) -> Int? {
        guard let start else { return nil }
        let parts = start.duration(to: end).components
        return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
    }

    package func stop(duration: Double?, at now: ContinuousClock.Instant = .now) {
        state.withLock { state in
            guard state.stoppedAt == nil else { return }
            state.stoppedAt = now
            state.duration = duration
        }
    }

    package func startASR(duration: Double, at now: ContinuousClock.Instant = .now) {
        state.withLock { state in
            state.duration = duration
            state.asrStart = now
        }
    }

    // App cancellation (including termination) can freeze the log before finish() unwinds.
    package func observeASR(_ snapshot: ASRDiagnostics) {
        state.withLock { state in
            state.diagnostics = snapshot.withFeedDropped(state.diagnostics?.feedDroppedBytes ?? 0)
            state.reconnects = snapshot.reconnects
        }
    }

    func observeFeedDrop(_ bytes: Int) {
        state.withLock { $0.diagnostics?.feedDroppedBytes = bytes }
    }

    package func endASR(ms: Int? = nil, reconnects: Int = 0, diagnostics: ASRDiagnostics? = nil) {
        state.withLock { state in
            state.asrMs = ms ?? elapsed(state.asrStart, to: .now)
            state.reconnects = reconnects
            state.diagnostics = diagnostics
        }
    }

    // The initial progress event comes after short-text skips and request validation.
    package func startLLM(chunks: Int, at now: ContinuousClock.Instant = .now) {
        state.withLock { state in
            guard state.llmStart == nil else { return }
            state.llmStart = now
            state.chunks = chunks
        }
    }

    @discardableResult
    package func endLLM(ms: Int? = nil, chunks: Int? = nil) -> Int {
        state.withLock { state in
            state.llmMs = ms ?? elapsed(state.llmStart, to: .now)
            if let chunks { state.chunks = chunks }
            return state.chunks
        }
    }

    package func finish(_ status: LatencyLog.Status, at now: ContinuousClock.Instant = .now,
                        date: Date = Date()) -> LatencyLog? {
        state.withLock { state in
            guard !state.finished else { return nil }
            state.finished = true
            return LatencyLog(
                date: date, status: status, duration: state.duration, totalMs: elapsed(state.stoppedAt, to: now) ?? 0,
                asrMs: state.asrMs ?? elapsed(state.asrStart, to: now),
                llmMs: state.llmMs ?? elapsed(state.llmStart, to: now),
                reconnects: state.reconnects, chunks: state.chunks, diagnostics: state.diagnostics
            )
        }
    }
}
