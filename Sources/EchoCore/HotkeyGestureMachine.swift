import Foundation

/// The caller validates registration and session identity, and supplies the
/// live session state at event delivery (startup may finish between events).
package struct HotkeyGestureMachine: Sendable {
    package enum State: Sendable {
        case idle, starting, recording, polishing
    }

    package enum Action: Equatable, Sendable {
        case none
        case start(NormalizedHotkey)
        case stop
        case cancelStart
    }

    private enum Tracking: Sendable {
        case holding(NormalizedHotkey, since: UInt64)
        case ignoringRelease(NormalizedHotkey)
    }

    package var mode: HotkeyMode {
        didSet {
            if mode == .toggle { tracking = nil }
        }
    }

    private let threshold: UInt64
    private var tracking: Tracking?
    private var lastEvent: UInt64 = 0
    private var endedAt: UInt64?

    package var isHoldingInitiatingKey: Bool {
        if case .holding = tracking { return true }
        return false
    }

    package init(mode: HotkeyMode = .hybrid, thresholdNanoseconds: UInt64 = 400_000_000) {
        self.mode = mode
        threshold = thresholdNanoseconds
    }

    /// Event time is in seconds since boot. Round before the checked conversion
    /// so floating-point noise at the hold threshold doesn't truncate a nanosecond.
    package static func nanoseconds(fromEventSeconds seconds: Double) -> UInt64? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        return UInt64(exactly: (seconds * 1_000_000_000).rounded())
    }

    package mutating func press(_ key: NormalizedHotkey, at time: UInt64, state: State) -> Action {
        guard time >= lastEvent, endedAt.map({ time > $0 }) ?? true else { return .none }
        lastEvent = time
        switch state {
        case .idle:
            if mode == .hybrid { tracking = .holding(key, since: time) }
            return .start(key)
        case .recording:
            if mode == .hybrid { tracking = .ignoringRelease(key) }
            return .stop
        case .starting, .polishing:
            return .none
        }
    }

    package mutating func release(_ key: NormalizedHotkey, at time: UInt64, state: State) -> Action {
        guard time >= lastEvent else { return .none }
        lastEvent = time
        switch tracking {
        case .ignoringRelease(key):
            tracking = nil
            return .none
        case .holding(key, let since):
            tracking = nil
            guard time - since >= threshold else { return .none }
            switch state {
            case .recording: return .stop
            case .starting: return .cancelStart
            case .idle, .polishing: return .none
            }
        default:
            return .none
        }
    }

    /// Pass the session end in the event clock domain to reject queued presses
    /// even when no hotkey event caused the stop.
    package mutating func reset(at time: UInt64? = nil) {
        tracking = nil
        lastEvent = max(lastEvent, time ?? lastEvent)
        endedAt = lastEvent
    }
}
