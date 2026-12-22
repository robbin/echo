import Foundation

private struct TimeoutRace<Value: Sendable> {
    var finished = false
    var continuation: CheckedContinuation<Value, Never>?
    var probe: Task<Void, Never>?
    var timer: Task<Void, Never>?
}

/// A task group would wait for non-cooperative IPC even after cancelling its children.
package func raceWithTimeout<Value: Sendable>(
    deadline: ContinuousClock.Instant, fallback: Value,
    operation: @escaping @Sendable () async -> Value
) async -> Value {
    let race = Locked(TimeoutRace<Value>())
    @Sendable func finish(_ value: Value) {
        let winner = race.withLock { state -> TimeoutRace<Value>? in
            guard !state.finished else { return nil }
            // Cancellation may win before the continuation is installed.
            defer { state = TimeoutRace(finished: true) }
            return state
        }
        // Cancelling can run arbitrary cancellation handlers; never hold the lock here.
        winner?.timer?.cancel()
        winner?.probe?.cancel()
        winner?.continuation?.resume(returning: value)
    }

    return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
            race.withLock { state in
                guard !state.finished, ContinuousClock.now < deadline else {
                    continuation.resume(returning: fallback)
                    return
                }
                state.continuation = continuation
                state.timer = Task.detached(priority: .userInitiated) {
                    do { try await Task.sleep(until: deadline, tolerance: .zero, clock: .continuous) }
                    catch { return }
                    finish(fallback)
                }
                state.probe = Task.detached(priority: .userInitiated) {
                    guard !Task.isCancelled, ContinuousClock.now < deadline else { return }
                    let value = await operation()
                    finish(ContinuousClock.now < deadline ? value : fallback)
                }
            }
        }
    } onCancel: {
        finish(fallback)
    }
}
