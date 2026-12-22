import EchoCore
import Foundation

private final class TestOutput: OutputAudioDeviceAccess {
    var current: UInt32? = 1
    var online: Set<UInt32> = [1, 2]
    var channels = 2
    var settable: Set<UInt32> = [0]
    var unreadable: Set<UInt32> = []
    var muted: [UInt32: Set<UInt32>] = [:]
    var failures: [UInt32: Int] = [:]
    var writes: [String] = []

    func defaultOutputDeviceID() -> UInt32? { current }
    func isDeviceAlive(_ deviceID: UInt32) -> Bool { online.contains(deviceID) }
    func outputChannelCount(for deviceID: UInt32) -> Int { channels }
    func isMuteSettable(deviceID: UInt32, element: UInt32) -> Bool { settable.contains(element) }
    func isMuted(deviceID: UInt32, element: UInt32) -> Bool? {
        unreadable.contains(element) ? nil : muted[deviceID, default: []].contains(element)
    }

    func setMute(_ value: Bool, deviceID: UInt32, element: UInt32) -> Bool {
        writes.append("\(deviceID):\(element):\(value)")
        if failures[element, default: 0] > 0 {
            failures[element, default: 0] -= 1
            return false
        }
        if value { muted[deviceID, default: []].insert(element) }
        else { muted[deviceID, default: []].remove(element) }
        return true
    }
}

extension TestRunner {
    func outputMuteTests() async {
        await runTest("muteDropsOfflineDeviceEvenIfItReconnects") {
            let audio = TestOutput()
            var machine = OutputMuteStateMachine(access: audio)
            machine.applyMuteNow()
            audio.online.remove(1)
            try expect(machine.restoreIfNeeded(), "offline output retained a failure")
            audio.online.insert(1)
            try expect(machine.restoreIfNeeded() && audio.writes == ["1:0:true"], "stale state survived reconnect")
            audio.current = 2
            machine.applyMuteNow()
            try expect(audio.muted[2] == [0] && machine.restoreIfNeeded(), "new output was blocked")
        }

        await runTest("muteRetriesOnlyOwnedChannelsStillMutedAndWritable") {
            let audio = TestOutput()
            audio.channels = 8
            audio.settable = [1, 2, 3, 4, 5, 7, 8]
            audio.unreadable = [5]
            audio.muted[1] = [3]
            audio.failures = [7: 1]
            var machine = OutputMuteStateMachine(access: audio)
            machine.applyMuteNow()
            try expect(audio.muted[1] == [1, 2, 3, 4, 8], "wrong multichannel candidates")
            audio.muted[1]?.remove(1)
            audio.settable.remove(4)
            audio.failures = [2: 1, 8: 2]
            audio.writes = []
            try expect(!machine.restoreIfNeeded(), "two failures silently discarded")
            try expect(audio.writes == ["1:2:false", "1:8:false", "1:2:false", "1:8:false"], "wrong retries")
            audio.writes = []
            try expect(machine.restoreIfNeeded() && audio.writes == ["1:8:false"], "did not retain just failures")
            try expect(audio.muted[1] == [3, 4], "modified user mute or unavailable channel")
        }

        await runTest("muteReconcilesExternalChangesAndSwitchesDespiteFailedRestore") {
            let audio = TestOutput()
            audio.settable = [0, 1, 2]
            var machine = OutputMuteStateMachine(access: audio)
            machine.applyMuteNow()
            machine.applyMuteNow()
            try expect(audio.writes == ["1:0:true"], "master should take priority without duplicate writes")
            audio.failures = [0: 2]
            try expect(!machine.restoreIfNeeded(), "failed restore not retained")
            audio.muted[1] = []
            machine.applyMuteNow()
            try expect(audio.muted[1] == [0], "external unmute prevented next recording")
            audio.failures = [0: 3]
            try expect(!machine.restoreIfNeeded(), "expected pending master")
            audio.current = 2
            audio.writes = []
            machine.applyMuteNow()
            try expect(audio.writes == ["1:0:false", "2:0:true"], "must release old output once, then switch")
            try expect(machine.restoreIfNeeded() && audio.muted[2] == [], "new output was not restored")
            try expect(audio.muted[1] == [0], "kept retrying old device after switch")
        }

        await runTest("muteChannelBoundsFallbackAndLostDeviceBeforeMute") {
            for count in [-1, 0, 1, 6, 64, Int.max] {
                let expected: [UInt32] = count < 1 ? [1, 2] : Array(1...UInt32(min(64, count)))
                try expect(OutputMuteStateMachine.channelIndices(channelCount: count) == expected, "count \(count)")
            }
            let audio = TestOutput()
            audio.channels = 0
            audio.settable = [2, 3]
            var machine = OutputMuteStateMachine(access: audio)
            machine.applyMuteNow()
            audio.online.remove(1)
            audio.current = 2
            machine.applyMuteNow()
            try expect(audio.writes == ["1:2:true", "2:2:true"], "offline device or stereo fallback mishandled")
            machine.reset()
            try expect(machine.restoreIfNeeded() && audio.muted[2] == [2], "reset retained ownership")
        }
    }
}
