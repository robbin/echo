import EchoCore
import Foundation

extension TestRunner {
    func latencyLogTests() async {
        await runTest("latencyFormatAndMonotonicStopBoundary") {
            let date = Calendar(identifier: .gregorian).date(from: DateComponents(
                year: 2026, month: 12, day: 19, hour: 17, minute: 30, second: 12
            ))!
            let start = ContinuousClock.now
            let timing = RecordingLatency()
            timing.stop(duration: 12, at: start)
            timing.startASR(duration: 12.43, at: start)
            timing.endASR(ms: 340, reconnects: 2)
            timing.endLLM(ms: 790, chunks: 3)
            let record = timing.finish(.ok, at: start + .milliseconds(1180), date: date)
            try expect(record?.line == "2026-12-19 17:30:12 | ok | dur=12.4s | total=1180ms | asr=340ms | llm=790ms | reconnect=2 | chunks=3",
                       "expected fixed local time, one decimal, numeric metrics only")
            let failed = RecordingLatency().finish(.failed, date: date)
            try expect(failed?.line == "2026-12-19 17:30:12 | failed | dur=- | total=0ms | asr=- | llm=- | reconnect=0 | chunks=0",
                       "unstarted stages should have no duration")
        }

        await runTest("latencyCancelFreezesOneSnapshotPerSession") {
            let start = ContinuousClock.now
            let timing = RecordingLatency()
            timing.stop(duration: 5, at: start)
            timing.startASR(duration: 5, at: start)
            timing.endASR(ms: 100, reconnects: 1)
            timing.startLLM(chunks: 2, at: start + .milliseconds(200))
            timing.startLLM(chunks: 2, at: start + .seconds(1))
            timing.stop(duration: 8, at: start + .seconds(3))
            let cancelled = timing.finish(.cancelled, at: start + .milliseconds(3200))
            let next = RecordingLatency()
            timing.endLLM(ms: 9999, chunks: 4)
            try expect(timing.finish(.ok) == nil, "late result logged a second line")
            try expect(cancelled?.line.hasSuffix("cancelled | dur=5.0s | total=3200ms | asr=100ms | llm=3000ms | reconnect=1 | chunks=2") == true,
                       "late progress or cancellation reset the clocks")
            next.stop(duration: 1, at: start)
            next.startASR(duration: 1, at: start)
            let early = next.finish(.cancelled, at: start + .milliseconds(50))
            try expect(early?.line.hasSuffix("total=50ms | asr=50ms | llm=- | reconnect=0 | chunks=0") == true,
                       "in-flight ASR missing or old session interfered")
        }

        await runTest("latencyDiagnosticsAreNumericOrClosedCodesOnly") {
            var d = ASRDiagnostics()
            d.endReason = .confirmed
            d.phase = .awaitFinished
            d.attempts = 2
            d.reconnects = 1
            d.openMs = 71
            d.readyMs = 248
            d.readyVia = .ack
            d.sentAudioBytes = 96000
            d.droppedQueueBytes = 20
            d.finishTx = .sent
            d.receivedFinished = true
            d.finishAckMs = 44
            d.peerCloseCode = 1000
            d.netError = "url_-1005"
            func line(_ snapshot: ASRDiagnostics) -> String {
                let timing = RecordingLatency()
                timing.endASR(ms: 300, reconnects: snapshot.reconnects, diagnostics: snapshot)
                return timing.finish(.ok)!.line
            }
            let sample = line(d.withFeedDropped(12))
            try expect(sample.hasSuffix(" | reconnect=1 | chunks=0 | asr_end=confirmed | phase=await_finished | att=2"
                + " | open=71 | ready=248(ack) | tx=96000 | pend=0 | drop=32 | fin=sent/1 | ack=44 | ws=1000 | net=url_-1005")
                && sample.utf8.count <= 260, "unexpected diagnostics fields or size")
            d.readyVia = .fallback
            d.netError = nil
            d.httpStatus = 403
            try expect(line(d).contains("ready=248(fb)") && line(d).hasSuffix("net=http_403"), "missing fallback/status")
            for unsafe in ["url_123\nforged", "https://example.invalid?token=hidden", "posix_-1 | secret", "http_403/header"] {
                d.netError = unsafe
                try expect(d.netError == "other" && line(d).hasSuffix("net=other"), "arbitrary string reached log")
            }
            try expect(line(ASRDiagnostics()).hasSuffix("open=- | ready=- | tx=0 | pend=0 | drop=0 | fin=none/0 | ack=- | ws=- | net=-"),
                       "missing metrics fabricated")
        }

        await runTest("latencyBoundedReadNeverKeepsTruncatedFirstLine") {
            let file = root.appendingPathComponent("large-latency.log")
            let timing = RecordingLatency()
            timing.endASR(diagnostics: ASRDiagnostics())
            let record = timing.finish(.failed)!
            let line = record.line + "\n"
            for prefix in [String(repeating: "x", count: 1_100_000), String(repeating: "界", count: 400_000)] {
                try Data((prefix + "\n" + line).utf8).write(to: file)
                record.append(to: file)
                try expect(try String(contentsOf: file, encoding: .utf8) == line + line, "partial prefix survived tail read")
            }
            let retained = String(repeating: line, count: 1000)
            try Data((line + retained).utf8).write(to: file)
            record.append(to: file)
            try expect(try String(contentsOf: file, encoding: .utf8) == retained, "extended log rotation broke")
        }

        await runTest("latencyPrivateAppendAndRetention") {
            let fm = FileManager.default
            let dir = root.appendingPathComponent("latency-private")
            let file = dir.appendingPathComponent("latency.log")
            try expect(EchoPaths.latencyLogURL == EchoPaths.configDirectory.appendingPathComponent("latency.log"),
                       "log ignored the isolated config directory")
            let first = RecordingLatency().finish(.ok)!
            let last = RecordingLatency().finish(.noSpeech)!
            first.append(to: file)
            try expect(try String(contentsOf: file, encoding: .utf8) == first.line + "\n", "first append failed")
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            last.append(to: file)
            try expect(try String(contentsOf: file, encoding: .utf8) == first.line + "\n" + last.line + "\n", "bad append order")
            for (url, mode) in [(dir, 0o700), (file, 0o600)] {
                try expect(try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == mode, "insecure log permissions")
            }
            let middle = RecordingLatency().finish(.fallback)!
            let retained = String(repeating: middle.line + "\n", count: 999)
            try Data((first.line + "\n" + retained).utf8).write(to: file)
            last.append(to: file)
            try expect(try String(contentsOf: file, encoding: .utf8) == retained + last.line + "\n", "did not retain newest 1000 rows")
        }

        await runTest("latencyDamagedOrUnavailableFileIsNonfatal") {
            let file = root.appendingPathComponent("broken-latency.log")
            let record = RecordingLatency().finish(.failed)!
            try Data([0xff, 0xfe, 0x80]).write(to: file)
            record.append(to: file)
            let expected = Data((record.line + "\n").utf8)
            try expect(try Data(contentsOf: file) == expected, "invalid UTF-8 prevented recovery")
            record.append(to: file.appendingPathComponent("latency.log"))
            let link = root.appendingPathComponent("latency-link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            record.append(to: link)
            try expect(try Data(contentsOf: file) == expected, "log followed a link or modified a non-directory parent")
        }
    }
}
