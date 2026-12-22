import Foundation

struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

func expect(
    _ condition: @autoclosure () throws -> Bool,
    _ message: String,
    file: String = #fileID,
    line: Int = #line
) throws {
    guard try condition() else {
        throw TestFailure(description: "[\(file):\(line)] \(message)")
    }
}

func eventually(_ message: String, _ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while !(await condition()) {
        guard ContinuousClock.now < deadline else { throw TestFailure(description: message) }
        try await Task.sleep(for: .milliseconds(1))
    }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

// Deliberately non-cooperative: tests can deliver late completions after cancellation.
actor TestGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    var waiting: Bool { !waiters.isEmpty }

    func wait() async {
        if !opened { await withCheckedContinuation { waiters.append($0) } }
    }

    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

@main
final class TestRunner {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("echo-tests-\(UUID())", isDirectory: true)
    private var passed = 0
    private var failed = 0

    static func main() async {
        let runner = TestRunner()
        do {
            try await runner.runSuite()
        } catch {
            FileHandle.standardError.write(Data("Test setup or cleanup failed: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
        print("EchoCore: \(runner.passed) passed, \(runner.failed) failed, \(runner.passed + runner.failed) total")
        if runner.failed > 0 { exit(EXIT_FAILURE) }
    }

    private func runSuite() async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try await runIsolatedTests()
        } catch {
            try fm.removeItem(at: root)
            throw error
        }
        try fm.removeItem(at: root)
    }

    private func runIsolatedTests() async throws {
        let override = ProcessInfo.processInfo.environment["ECHO_CONFIG_DIR"] ?? ""
        if override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try expect(setenv("ECHO_CONFIG_DIR", root.path, 1) == 0, "cannot isolate config directory")
            try expect(ProcessInfo.processInfo.environment["ECHO_CONFIG_DIR"] == root.path, "override not visible")
        }

        // Run serially: configuration tests temporarily change the process environment.
        await vocabAndConfigTests()
        await clipboardTests()
        await hotkeyTests()
        await audioAndHistoryTests()
        await outputMuteTests()
        await asyncTimeoutTests()
        await waveformMeterTests()
        await silenceTests()
        await polisherTests()
        await contextLeakTests()
        await realtimeASRTests()
        await latencyLogTests()
        await recordingPipelineTests()
    }

    func runTest(_ name: String, _ body: () async throws -> Void) async {
        do {
            try await body()
            passed += 1
            print("PASS \(name)")
        } catch {
            failed += 1
            FileHandle.standardError.write(Data("FAIL \(name): \(error)\n".utf8))
        }
    }
}
