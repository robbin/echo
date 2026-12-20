import EchoCore
import Foundation

private let ms: UInt64 = 1_000_000
private let start: UInt64 = 987_654_321_000

private func samples(_ amplitude: Int16, count: Int = 320) -> Data {
    Array(repeating: amplitude.littleEndian, count: count).withUnsafeBytes { Data($0) }
}

private let quiet = samples(0)
private let voice = samples(800)

private extension SilenceAutoStop {
    /// Advance a healthy microphone in complete 100 ms packets, independently of timer polls.
    mutating func feedSilence(through time: UInt64) {
        let packet = Data(repeating: 0, count: AudioFormat.bytesPerSecond / 10)
        var end = detector.lastPCMTime ?? detector.startedAt
        while end + 100 * ms <= time {
            end += 100 * ms
            appendPCM(packet, at: end)
        }
    }
}

extension TestRunner {
    func silenceTests() async {
        await runTest("orderedPCMExcludesCueAndDatesEachCompleteWindow") {
            var detector = SilenceDetector(startedAt: start)
            detector.appendPCM(samples(2000, count: 11 * 320), at: start + 220 * ms)
            detector.appendPCM(samples(800, count: 4 * 320), at: start + 300 * ms)
            try expect(!detector.hasConfirmedSpeech, "cue or 80 ms confirmed")
            detector.appendPCM(voice + quiet + quiet, at: start + 360 * ms)
            try expect(detector.lastSpeechTime == start + 320 * ms, "trailing silence advanced speech time")
            try expect(detector.lastPCMTime == start + 360 * ms, "wrong PCM timestamp")

            var batched = SilenceDetector(startedAt: start)
            batched.appendPCM(samples(1000, count: 15 * 320), at: start + 300 * ms)
            try expect(!batched.hasConfirmedSpeech, "batched callback included cue windows")
            batched.appendPCM(voice, at: start + 320 * ms)
            try expect(batched.lastSpeechTime == start + 320 * ms, "post-cue speech missed")
        }

        await runTest("partialWindowsDoNotGainTimeAcrossCallbacks") {
            var detector = SilenceDetector(startedAt: start)
            let data = samples(900, count: 1600)
            detector.appendPCM(data.prefix(639), at: start + 320 * ms)
            detector.appendPCM(data[639..<3198], at: start + 400 * ms)
            try expect(!detector.hasConfirmedSpeech, "1599 samples counted as 100 ms")
            detector.appendPCM(data.suffix(2), at: start + 401 * ms)
            try expect(detector.lastSpeechTime == start + 401 * ms, "lost partial sample or partial window")
            detector.appendPCM(voice, at: start + 421 * ms)
            try expect(detector.lastSpeechTime == start + 421 * ms, "continuous speech did not refresh")
            detector.appendPCM(quiet + samples(800, count: 1280), at: start + 521 * ms)
            try expect(detector.lastSpeechTime == start + 421 * ms, "new 80 ms burst refreshed prior speech")
            detector.appendPCM(Data(), at: start + 600 * ms)
            detector.appendPCM(voice, at: start + 500 * ms)
            try expect(detector.lastPCMTime == start + 521 * ms && detector.lastSpeechTime == start + 421 * ms,
                       "empty or stale callback counted")
        }

        await runTest("pulsesPeaksAndLostCaptureCannotBridgeCandidates") {
            var detector = SilenceDetector(startedAt: start)
            for i in 1...5 {
                detector.appendPCM(voice + quiet, at: start + UInt64(300 + 40 * i) * ms)
            }
            try expect(!detector.hasConfirmedSpeech, "nonadjacent pulses joined")
            let click = samples(1800, count: 1) + samples(0, count: 319)
            for i in 1...5 { detector.appendPCM(click, at: start + UInt64(500 + 20 * i) * ms) }
            try expect(!detector.hasConfirmedSpeech, "peak assistance leaked into RMS")
            detector.appendPCM(samples(500, count: 1599), at: start + 700 * ms)
            detector.appendPCM(samples(500, count: 1281), at: start + 1100 * ms)
            try expect(!detector.hasConfirmedSpeech, "gap retained active count or incomplete window")
            detector.appendPCM(samples(500, count: 319), at: start + 1120 * ms)
            try expect(detector.hasConfirmedSpeech, "continuous candidate after gap lost")
        }

        await runTest("steadyFanIsReestimatedAndQuietSpeechSurvives") {
            var policy = SilenceAutoStop(startedAt: start, silenceAutoStopSeconds: 20)
            let fan = samples(360) + samples(390)
            for i in 1...250 { policy.appendPCM(fan, at: start + UInt64(i) * 40 * ms) }
            guard let last = policy.detector.lastSpeechTime else {
                throw TestFailure(description: "fan fixture never exceeded initial gate")
            }
            try expect(last < start + 8_000 * ms, "constant noise still refreshing")
            for i in 251...750 { policy.appendPCM(fan, at: start + UInt64(i) * 40 * ms) }
            try expect(policy.check(at: start + 30_000 * ms) == .stop, "steady noise kept session alive")

            var detector = SilenceDetector(startedAt: start)
            detector.appendPCM(samples(105, count: 1600), at: start + 400 * ms)
            try expect(!detector.hasConfirmedSpeech, "holding threshold used for onset")
            detector.appendPCM(voice, at: start + 420 * ms)
            detector.appendPCM(samples(105, count: 1280), at: start + 500 * ms)
            try expect(detector.hasConfirmedSpeech, "soft voice lost after onset")
            let soft = samples(145) + samples(215)
            for i in 1...1600 { detector.appendPCM(soft, at: start + UInt64(500 + 40 * i) * ms) }
            try expect(detector.lastSpeechTime == start + 64_500 * ms, "quiet modulation became background")
        }

        await captureLossTests()
        await autoStopTests()
        await recordingReminderTests()
    }

    private func captureLossTests() async {
        await runTest("lateFirstPacketLatchesLossBeforeAdvancingPCMTime") {
            for delay in [5000, 5100] {
                var policy = SilenceAutoStop(startedAt: start, silenceAutoStopSeconds: 0)
                let end = start + UInt64(delay + 100) * ms
                policy.appendPCM(samples(800, count: 1600), at: end)
                policy.appendPCM(quiet, at: end + 20 * ms)
                try expect(policy.detector.lastPCMTime == end + 20 * ms, "recovery did not advance PCM time")
                try expect(policy.hasCaptureLoss(at: end + 20 * ms), "late first packet erased startup gap")
                try expect(policy.check(at: end + 50 * ms) == .captureLost, "disabled mode ignored startup loss")
            }
        }

        await runTest("captureGapExcludesCurrentAudioAndSaturatesAtZero") {
            let packet = samples(0, count: 3200) // 200 ms of real audio, not a missing interval.
            var policy = SilenceAutoStop(startedAt: 0, silenceAutoStopSeconds: 60)
            policy.appendPCM(packet, at: 5100 * ms)
            try expect(!policy.hasCaptureLoss(at: 5100 * ms), "4.9 s startup gap counted packet duration")
            policy.appendPCM(packet, at: 10_200 * ms)
            try expect(!policy.hasCaptureLoss(at: 10_100 * ms), "overlapping time or 4.9 s gap caused loss")
            try expect(policy.check(at: 10_200 * ms) == .recording(noAudioWarning: true, countdownSeconds: nil),
                       "healthy recovery mistaken for interruption")
            var early = SilenceAutoStop(startedAt: 0, silenceAutoStopSeconds: 60)
            early.appendPCM(packet, at: 10 * ms)
            try expect(!early.hasCaptureLoss(at: 0), "early packet underflowed the clock")
        }

        await runTest("recoveredPCMBetweenPollsCannotEraseInterruption") {
            var policy = SilenceAutoStop(startedAt: start, silenceAutoStopSeconds: 60)
            policy.feedSilence(through: start + 10_100 * ms)
            try expect(policy.check(at: start + 15_000 * ms) == .recording(noAudioWarning: true, countdownSeconds: nil),
                       "4.9 s gap triggered early")
            policy.appendPCM(quiet, at: start + 15_200 * ms)
            policy.appendPCM(samples(800, count: 1600), at: start + 15_300 * ms)
            try expect(policy.detector.hasConfirmedSpeech, "recovered speech fixture did not reach detector")
            try expect(policy.check(at: start + 15_500 * ms, isHoldingInitiatingKey: true) == .captureLost,
                       "recovered speech or hold hid loss between polls")
            try expect(policy.hasCaptureLoss(at: start + 15_500 * ms), "stop could not see timer-detected loss")
            try expect(policy.check(at: start + 16_000 * ms) == .finished, "duplicate interruption")
        }

        await runTest("manualStopRechecksAndLatchesLossBetweenPolls") {
            var policy = SilenceAutoStop(startedAt: start, silenceAutoStopSeconds: 60)
            policy.feedSilence(through: start + 10_100 * ms)
            try expect(policy.check(at: start + 15_000 * ms) == .recording(noAudioWarning: true, countdownSeconds: nil),
                       "last poll should still allow recording")
            try expect(!policy.hasCaptureLoss(at: start + 15_100 * ms - 1), "stop check fired before five seconds")
            try expect(policy.hasCaptureLoss(at: start + 15_200 * ms), "manual stop missed loss before next poll")
            // A late batch covers enough time that its own preceding gap is below five seconds.
            policy.appendPCM(samples(0, count: 3200), at: start + 15_210 * ms)
            try expect(policy.hasCaptureLoss(at: start + 15_210 * ms), "stop-time latch was cleared")
            try expect(policy.check(at: start + 15_500 * ms) == .captureLost, "stop check consumed timer decision")
        }
    }

    private func autoStopTests() async {
        typealias Decision = SilenceAutoStop.Decision
        let normal = Decision.recording(noAudioWarning: false, countdownSeconds: nil)
        let warning = Decision.recording(noAudioWarning: true, countdownSeconds: nil)
        let deadline = start + 60_000 * ms

        await runTest("disabledStillWarnsAndDetectsCaptureLoss") {
            var off = SilenceAutoStop(startedAt: start, silenceAutoStopSeconds: 0)
            off.feedSilence(through: start + 4400 * ms)
            try expect(off.check(at: start + 4500 * ms - 1) == normal, "warned early")
            try expect(off.check(at: start + 4500 * ms) == warning, "disabled warning missing")
            off.feedSilence(through: deadline)
            try expect(off.check(at: deadline) == warning, "disabled countdown or stop")
            off.appendPCM(samples(500, count: 1600), at: deadline + 100 * ms)
            try expect(off.check(at: deadline + 100 * ms) == normal, "confirmed speech did not clear warning")
            off.feedSilence(through: start + 400_000 * ms)
            try expect(off.check(at: start + 400_000 * ms, isHoldingInitiatingKey: true) == normal,
                       "hold fallback overrode disabled mode")
            try expect(off.check(at: start + 405_000 * ms - 1) == normal, "PCM loss early")
            try expect(off.check(at: start + 405_000 * ms) == .captureLost, "missed loss in disabled mode")
            try expect(off.check(at: start + 405_000 * ms) == .finished, "repeated capture loss")

            var missing = SilenceAutoStop(startedAt: start, silenceAutoStopSeconds: 60)
            try expect(missing.check(at: start + 4500 * ms) == warning, "missing first packet skipped initial warning")
            try expect(missing.check(at: start + 5000 * ms) == .captureLost, "no first callback")
            var lost = SilenceAutoStop(startedAt: start, silenceAutoStopSeconds: 60)
            lost.feedSilence(through: deadline - 5000 * ms)
            try expect(lost.check(at: deadline) == .captureLost, "ordinary stop beat capture protection")
        }

        await runTest("countdownRoundsUpAndStopsExactlyOnce") {
            var policy = SilenceAutoStop(startedAt: start, silenceAutoStopSeconds: 60)
            policy.feedSilence(through: deadline - 10_001 * ms)
            try expect(policy.check(at: deadline - 10_000 * ms - 1) == warning, "countdown started early")
            for seconds in (1...10).reversed() {
                let time = deadline - UInt64(seconds) * 1000 * ms
                policy.feedSilence(through: time)
                let expected = Decision.recording(noAudioWarning: true, countdownSeconds: seconds)
                try expect(policy.check(at: time) == expected, "countdown missed second boundary")
                policy.feedSilence(through: time + 999 * ms)
                try expect(policy.check(at: time + 999 * ms) == expected,
                           "wrong ceiling at \(seconds)")
            }
            try expect(policy.check(at: deadline) == .stop, "did not stop at 60 s")
            policy.appendPCM(voice, at: deadline + 20 * ms)
            try expect(policy.check(at: deadline + 20 * ms) == .finished &&
                       policy.detector.lastPCMTime == deadline - 100 * ms, "terminal state changed")
        }

        await runTest("deadlineGraceResetsOnConfirmationAndFailsOnFirstInactiveWindow") {
            var policy = SilenceAutoStop(startedAt: start, silenceAutoStopSeconds: 60)
            policy.feedSilence(through: deadline - 100 * ms)
            policy.appendPCM(voice, at: deadline - 50 * ms)
            let lastSecond = Decision.recording(noAudioWarning: true, countdownSeconds: 1)
            try expect(policy.check(at: deadline) == lastSecond, "fresh input got no grace")
            var failed = policy
            failed.appendPCM(quiet, at: deadline + 10 * ms)
            try expect(failed.check(at: deadline + 10 * ms) == .stop, "failed candidate kept grace")
            var replaced = policy
            replaced.appendPCM(quiet + voice, at: deadline + 30 * ms)
            try expect(replaced.check(at: deadline + 30 * ms) == .stop, "second pulse renewed grace")
            var isolated = policy
            try expect(isolated.check(at: deadline + 299 * ms) == lastSecond &&
                       isolated.check(at: deadline + 300 * ms) == .stop, "unbounded or drifting grace")
            var stale = SilenceAutoStop(startedAt: start, silenceAutoStopSeconds: 60)
            stale.feedSilence(through: deadline - 300 * ms)
            stale.appendPCM(voice, at: deadline - 200 * ms)
            try expect(stale.check(at: deadline) == .stop, "stale pulse granted grace")

            let confirmed = deadline + 30 * ms
            policy.appendPCM(samples(500, count: 1280), at: confirmed)
            try expect(policy.check(at: confirmed) == normal, "confirmation did not clear countdown")
            policy.feedSilence(through: confirmed + 59_999 * ms)
            try expect(policy.check(at: confirmed + 59_999 * ms) == .recording(noAudioWarning: false, countdownSeconds: 1),
                       "confirmation did not reset full deadline or rearmed warning")
            try expect(policy.check(at: confirmed + 60_000 * ms) == .stop, "reset never expired")
        }

        await runTest("holdExtendsOnlySilenceAndRemainsBounded") {
            var held = SilenceAutoStop(startedAt: start, silenceAutoStopSeconds: 60)
            held.feedSilence(through: deadline)
            try expect(held.check(at: deadline, isHoldingInitiatingKey: true) == warning, "hold did not exempt")
            var released = held
            try expect(released.check(at: deadline) == .stop, "exemption survived release")
            let safety = start + 300_000 * ms
            held.feedSilence(through: safety - 100 * ms)
            var speaking = held
            try expect(held.check(at: safety - ms, isHoldingInitiatingKey: true) ==
                       .recording(noAudioWarning: true, countdownSeconds: 1), "safety boundary early")
            try expect(held.check(at: safety, isHoldingInitiatingKey: true) == .stop, "stuck hold unbounded")
            speaking.appendPCM(samples(600, count: 1600), at: safety)
            try expect(speaking.check(at: safety, isHoldingInitiatingKey: true) == normal, "cut off long speech")
            var longer = SilenceAutoStop(startedAt: start, silenceAutoStopSeconds: 600)
            longer.feedSilence(through: safety)
            try expect(longer.check(at: safety, isHoldingInitiatingKey: true) == warning, "hold shortened user timeout")
        }
    }

    private func recordingReminderTests() async {
        await runTest("recordingReminderPriorityAndAutoStopMessages") {
            let warning = RecordingReminder(audioWarning: "恢复静音失败", countdownSeconds: 10, noAudioWarning: true)
            try expect(warning == .warning("恢复静音失败") && warning.message == "恢复静音失败", "warning hidden")
            for seconds in 1...10 {
                let countdown = RecordingReminder(audioWarning: nil, countdownSeconds: seconds, noAudioWarning: true)
                try expect(countdown == .countdown(seconds) && countdown.message == "\(seconds) 秒后自动结束",
                           "countdown hidden")
            }
            let silent = RecordingReminder(audioWarning: "", countdownSeconds: 0, noAudioWarning: true)
            let normal = RecordingReminder(audioWarning: nil, countdownSeconds: nil, noAudioWarning: false)
            try expect(silent == .noAudio && silent.message == "未检测到声音", "zero shown or warning lost")
            try expect(normal == .normal && normal.message == nil, "spurious reminder")
            try expect(AutoStopOutcome.copied.message() == "静默自动结束，结果已复制", "copy message")
            try expect(AutoStopOutcome.savedOnly.message() == "静默自动结束，已保存至最近记录，未覆盖剪贴板",
                       "history message")
            try expect(AutoStopOutcome.noSpeech.message() == "静默自动结束，未识别到语音内容", "empty message")
            let message = AutoStopOutcome.copied.message(usedRawFallback: true, asrWarning: "转写可能不完整")
            try expect(message == "静默自动结束，结果已复制。润色失败，已回退 ASR 原文。转写可能不完整", "warnings lost")
        }
    }
}
