import Foundation

/// One ordered stream of 16 kHz mono PCM16LE. Times are monotonic nanoseconds;
/// each callback is stamped at the end of its audio, not when a UI timer reads it.
package struct SilenceDetector: Sendable {
    private static let windowBytes = 320 * AudioFormat.bytesPerSample
    private static let nsPerByte: UInt64 = 1_000_000_000 / UInt64(AudioFormat.bytesPerSecond)
    private static let windowDuration = UInt64(windowBytes) * nsPerByte

    package let startedAt: UInt64
    package private(set) var lastPCMTime: UInt64?
    package private(set) var lastSpeechTime: UInt64?
    package var hasConfirmedSpeech: Bool { lastSpeechTime != nil }

    private var captureLost = false
    private var tail = Data()
    private var activeWindows = 0
    private(set) var candidateSince: UInt64?
    private(set) var lastActiveTime: UInt64?
    private var noise = NoiseFloor()

    package init(startedAt: UInt64) {
        self.startedAt = startedAt
    }

    /// All observations share one irreversible loss flag, including a stop between timer ticks.
    @discardableResult
    mutating func hasCaptureLoss(at time: UInt64) -> Bool {
        let last = lastPCMTime ?? startedAt
        if max(time, last) - last >= 5_000_000_000 { captureLost = true }
        return captureLost
    }

    package mutating func appendPCM(_ data: Data, at time: UInt64) {
        guard !data.isEmpty, time >= (lastPCMTime ?? startedAt) else { return }
        // Only the gap BEFORE this packet is missing audio. Check before advancing lastPCMTime.
        let duration = UInt64(data.count) * Self.nsPerByte
        let packetStart = time - min(time, duration)
        hasCaptureLoss(at: packetStart)
        if let lastPCMTime, packetStart > lastPCMTime, packetStart - lastPCMTime > 120_000_000 {
            // A missing span cannot complete either a partial window or an utterance.
            tail.removeAll()
            resetActivity()
            noise.resetStability()
        }
        lastPCMTime = time

        let pcm = tail.isEmpty ? data : tail + data
        let complete = pcm.count / Self.windowBytes * Self.windowBytes
        pcm.withUnsafeBytes { bytes in
            for offset in stride(from: 0, to: complete, by: Self.windowBytes) {
                // Backdate each window by the audio that followed it in this callback.
                let trailing = UInt64(bytes.count - offset - Self.windowBytes) * Self.nsPerByte
                guard time - startedAt >= trailing + Self.windowDuration + 220_000_000 else { continue }
                var energy = 0.0
                for i in stride(from: offset, to: offset + Self.windowBytes, by: AudioFormat.bytesPerSample) {
                    let sample = Double(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: Int16.self)))
                    energy += sample * sample
                }
                // 20 log10(RMS / full scale), with no display curve or peak assistance.
                let db = 10 * log10(max(1, energy / 320) / (32768 * 32768))
                observe(db, at: time - trailing)
            }
        }
        tail = Data(pcm.dropFirst(complete))
    }

    private mutating func resetActivity() {
        activeWindows = 0
        candidateSince = nil
        lastActiveTime = nil
    }

    private mutating func observe(_ db: Double, at time: UInt64) {
        let threshold = activeWindows == 0 ? max(-48, noise.db + 5) : max(-51, noise.db + 2.5)
        let active = db >= threshold
        noise.update(db, active: active)
        guard active else {
            resetActivity()
            return
        }
        if activeWindows == 0 { candidateSince = time }
        lastActiveTime = time
        activeWindows += 1
        if activeWindows >= 5 {
            candidateSince = nil
            lastSpeechTime = max(lastSpeechTime ?? startedAt, time)
        }
    }

    private struct NoiseFloor: Sendable {
        private(set) var db = -55.0
        private var low = Double.infinity
        private var high = -Double.infinity
        private var steadyWindows = 0

        mutating func resetStability() {
            low = .infinity
            high = -.infinity
            steadyWindows = 0
        }

        mutating func update(_ level: Double, active: Bool) {
            // Allow even an above-threshold fan to become background after 1.5 s
            // in a narrow band. Varying speech must not drag the floor up with it.
            if level > low + 2 || level < high - 2 { resetStability() }
            low = min(low, level)
            high = max(high, level)
            steadyWindows += 1
            let target = max(-60, level)
            if target < db {
                db += (target - db) * 0.12
            } else if !active || steadyWindows >= 75 {
                db += (target - db) * 0.015
            }
        }
    }
}
