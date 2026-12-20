import Foundation

/// Per-recording policy. Feed capture and timer events serially on the same
/// monotonic clock. A stop requests normal ASR finalization, never WAV deletion.
package struct SilenceAutoStop: Sendable {
    package enum Decision: Equatable, Sendable {
        case recording(noAudioWarning: Bool, countdownSeconds: Int?)
        case stop
        case captureLost
        case finished
    }

    private static let second: UInt64 = 1_000_000_000
    private let timeout: UInt64
    package private(set) var detector: SilenceDetector
    private var graceCandidate: UInt64?
    private var finished = false

    package init(startedAt: UInt64, silenceAutoStopSeconds: Int) {
        precondition(silenceAutoStopSeconds == 0 || (20...600).contains(silenceAutoStopSeconds))
        timeout = UInt64(silenceAutoStopSeconds) * Self.second
        detector = SilenceDetector(startedAt: startedAt)
    }

    package mutating func appendPCM(_ data: Data, at time: UInt64) {
        guard !finished else { return }
        detector.appendPCM(data, at: time)
    }

    /// Stop-time safety check. It latches loss without consuming the one-shot timer decision.
    package mutating func hasCaptureLoss(at time: UInt64) -> Bool {
        detector.hasCaptureLoss(at: time)
    }

    package mutating func check(at time: UInt64, isHoldingInitiatingKey: Bool = false) -> Decision {
        guard !finished else { return .finished }
        if hasCaptureLoss(at: time) {
            finished = true
            return .captureLost
        }
        let now = max(time, detector.lastPCMTime ?? detector.startedAt)
        let quiet = now - (detector.lastSpeechTime ?? detector.startedAt)
        let warning = !detector.hasConfirmedSpeech && quiet >= 4_500_000_000
        guard timeout > 0 else { return .recording(noAudioWarning: warning, countdownSeconds: nil) }

        // A lost key-up cannot exempt a silent session indefinitely. Never shorten
        // a user-selected timeout longer than the five-minute safety interval.
        let limit = isHoldingInitiatingKey ? max(timeout, 300 * Self.second) : timeout
        if quiet < limit {
            graceCandidate = nil
            let remaining = limit - quiet
            let countdown = remaining <= 10 * Self.second ? Int((remaining - 1) / Self.second + 1) : nil
            return .recording(noAudioWarning: warning, countdownSeconds: countdown)
        }

        // Budget is anchored to the original deadline, not the poll or the
        // latest pulse. Silence or a different candidate ends the grace early.
        let overdue = quiet - limit
        if overdue < 300_000_000, let candidate = detector.candidateSince,
           candidate <= now - overdue, let active = detector.lastActiveTime,
           (graceCandidate == candidate || (graceCandidate == nil && now - active <= 150_000_000)) {
            graceCandidate = candidate
            return .recording(noAudioWarning: warning, countdownSeconds: 1)
        }
        finished = true
        return .stop
    }
}
