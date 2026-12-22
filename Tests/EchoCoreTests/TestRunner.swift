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
    private static let usage = """
    Usage: echo-tests [--filter <pattern> | --filter=<pattern>] [--list]
           echo-tests -h | --help
    Match a case-insensitive substring of the test name. --list prints names without running tests.
    """

    private var filter: String?
    private var listOnly = false
    private var matched = 0
    private var passed = 0
    private var failed = 0

    private init(arguments: [String]) throws {
        var args = arguments.makeIterator()
        while let arg = args.next() {
            switch arg {
            case "-h", "--help":
                print(Self.usage)
                exit(EXIT_SUCCESS)
            case "--list":
                listOnly = true
            case _ where arg == "--filter" || arg.hasPrefix("--filter="):
                guard filter == nil else { throw TestFailure(description: "--filter may only be specified once") }
                let value = arg == "--filter" ? args.next() : String(arg.dropFirst("--filter=".count))
                guard let value, !value.hasPrefix("-"), !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw TestFailure(description: "--filter requires a non-empty pattern")
                }
                filter = value
            default:
                throw TestFailure(description: "Unknown argument: \(arg)")
            }
        }
    }

    static func main() async {
        let runner: TestRunner
        do {
            runner = try TestRunner(arguments: Array(CommandLine.arguments.dropFirst()))
        } catch {
            FileHandle.standardError.write(Data("Error: \(error)\n\(usage)\n".utf8))
            exit(2)
        }
        do {
            try await runner.runSuite()
        } catch {
            FileHandle.standardError.write(Data("Test setup or cleanup failed: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
        if let filter = runner.filter, runner.matched == 0 {
            FileHandle.standardError.write(Data("No tests matched --filter: \(filter)\n".utf8))
            exit(EXIT_FAILURE)
        }
        if runner.listOnly { return }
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
        if let filter, name.range(of: filter, options: .caseInsensitive) == nil { return }
        matched += 1
        if listOnly {
            print(name)
            return
        }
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
