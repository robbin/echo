import EchoCore
import Foundation

extension TestRunner {
    func asyncTimeoutTests() async {
        await runTest("timeoutDoesNotJoinBlockedProbeAndCancelsLateCompletion") {
            let release = DispatchSemaphore(value: 0)
            let started = Flag()
            let cancelled = Flag()
            // Simulate synchronous IPC ignoring task cancellation.
            @Sendable func blockingProbe() -> String {
                started.set()
                _ = release.wait(timeout: .now() + 2)
                if Task.isCancelled { cancelled.set() }
                return "late"
            }
            let start = ContinuousClock.now
            let result = await raceWithTimeout(deadline: start + .milliseconds(50), fallback: "unknown") {
                blockingProbe()
            }
            let elapsed = ContinuousClock.now - start
            release.signal()
            try expect(started.isSet && result == "unknown", "probe was skipped or late value accepted")
            try expect(elapsed >= .milliseconds(50) && elapsed < .milliseconds(300), "timeout took \(elapsed)")
            try await eventually("blocked probe was not cancelled") { cancelled.isSet }
        }

        await runTest("timeoutOuterCancellationWinsAgainstSuspendedProbe") {
            let gate = TestGate()
            let cancelled = Flag()
            let task = Task {
                await raceWithTimeout(deadline: .now + .seconds(5), fallback: -1) {
                    await gate.wait()
                    if Task.isCancelled { cancelled.set() }
                    return 1
                }
            }
            try await eventually("probe did not start") { await gate.waiting }
            task.cancel()
            let result = await task.value
            await gate.open()
            try expect(result == -1, "cancellation did not return fallback")
            try await eventually("cancellation did not reach probe") { cancelled.isSet }
        }

        await runTest("timeoutFastProbeExpiredDeadlineAndPreCancelledCaller") {
            let fast = await raceWithTimeout(deadline: .now + .seconds(1), fallback: 0) { 1 }
            try expect(fast == 1, "lost fast result")
            let attempted = Flag()
            let expired = await raceWithTimeout(deadline: .now, fallback: 0) { attempted.set(); return 1 }
            let cancelled = await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return await raceWithTimeout(deadline: .now + .seconds(1), fallback: 0) { attempted.set(); return 1 }
            }.value
            try expect(expired == 0 && cancelled == 0 && !attempted.isSet, "expired or cancelled probe ran")
        }
    }
}
