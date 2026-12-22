import EchoCore
import Foundation

private final class TestOutput: OutputAudioDeviceAccess {
    var current: UInt32? = 1
    var availability: [UInt32: OutputDeviceAvailability] = [1: .alive, 2: .alive]
    var delayedReadback = false
    var channelQueries = 0
    var channels = 2
    var settable: Set<UInt32> = [0]
    var unreadable: Set<UInt32> = []
    var muted: [UInt32: Set<UInt32>] = [:]
    var failures: [UInt32: Int] = [:]
    var writes: [String] = []

    func defaultOutputDeviceID() -> UInt32? { current }
    func deviceAvailability(_ deviceID: UInt32) -> OutputDeviceAvailability {
        availability[deviceID] ?? .unknown
    }
    func outputChannelCount(for deviceID: UInt32) -> Int { channels }
    func isMuteSettable(deviceID: UInt32, element: UInt32) -> Bool {
        channelQueries += 1
        return settable.contains(element)
    }
    func isMuted(deviceID: UInt32, element: UInt32) -> Bool? {
        channelQueries += 1
        if unreadable.contains(element) { return nil }
        return !delayedReadback && muted[deviceID, default: []].contains(element)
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
            audio.availability[1] = .offline
            try expect(machine.restoreIfNeeded(), "offline output retained a failure")
            audio.availability[1] = .alive
            try expect(machine.restoreIfNeeded() && audio.writes == ["1:0:true"], "stale state survived reconnect")
            audio.current = 2
            machine.applyMuteNow()
            try expect(audio.muted[2] == [0] && machine.restoreIfNeeded(), "new output was blocked")
        }

        await runTest("muteImmediateRestoreCountersAnAcceptedButNotYetVisibleWrite") {
            let audio = TestOutput()
            audio.delayedReadback = true
            var machine = OutputMuteStateMachine(access: audio)
            machine.applyMuteNow()
            try expect(audio.muted[1] == [0] && audio.isMuted(deviceID: 1, element: 0) == false, "stale read fixture")
            audio.channelQueries = 0
            try expect(machine.restoreIfNeeded(), "immediate restore failed")
            audio.delayedReadback = false
            try expect(audio.channelQueries == 0 && audio.writes == ["1:0:true", "1:0:false"],
                       "stale read suppressed the matching unmute")
            try expect(audio.muted[1] == [], "pending mute was not countermanded")
        }

        await runTest("muteRestoreRetainsOwnershipAcrossTransientQueryAndWriteFailures") {
            for availability in [OutputDeviceAvailability.alive, .unknown] {
                let audio = TestOutput()
                var machine = OutputMuteStateMachine(access: audio)
                machine.applyMuteNow()
                audio.availability[1] = availability
                audio.settable = []
                audio.unreadable = [0]
                audio.failures = [0: 2]
                audio.channelQueries = 0
                try expect(!machine.restoreIfNeeded(), "transient errors discarded ownership")
                try expect(audio.channelQueries == 0 && audio.writes == ["1:0:true", "1:0:false", "1:0:false"],
                           "restore depended on channel queries or skipped retries")
                try expect(machine.restoreIfNeeded() && audio.writes.count == 4 && audio.muted[1] == [],
                           "failed unmute did not survive for the next attempt")
                try expect(machine.restoreIfNeeded() && audio.writes.count == 4, "successful retry retained ownership")
            }
        }

        await runTest("muteReconciliationRequiresConfirmedExternalUnmute") {
            let audio = TestOutput()
            var machine = OutputMuteStateMachine(access: audio)
            machine.applyMuteNow()
            audio.failures = [0: 2]
            try expect(!machine.restoreIfNeeded(), "missing pending restore")
            audio.writes = []
            audio.current = nil
            machine.applyMuteNow()
            audio.current = 1
            audio.availability[1] = .unknown
            audio.delayedReadback = true
            machine.applyMuteNow()
            audio.availability[1] = .alive
            audio.unreadable = [0]
            audio.settable = []
            machine.applyMuteNow()
            try expect(audio.writes.isEmpty, "uncertain status caused duplicate mute")
            audio.current = 2
            audio.settable = [0]
            audio.unreadable = []
            audio.availability[1] = .unknown
            machine.applyMuteNow()
            try expect(audio.writes == ["1:0:false", "2:0:true"], "switch skipped the old device release")
            try expect(machine.restoreIfNeeded() && audio.muted[2] == [], "failed to restore new device")
        }

        await runTest("muteRetriesOnlyFailedWritesOnOwnedChannels") {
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
            try expect(audio.writes == ["1:1:false", "1:2:false", "1:4:false", "1:8:false", "1:2:false", "1:8:false"],
                       "missed owned channels or repeated a successful write")
            audio.writes = []
            try expect(machine.restoreIfNeeded() && audio.writes == ["1:8:false"], "did not retain just failures")
            try expect(audio.muted[1] == [3], "modified a pre-existing user mute or abandoned an owned channel")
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
            audio.availability[1] = .offline
            audio.current = 2
            machine.applyMuteNow()
            try expect(audio.writes == ["1:2:true", "2:2:true"], "offline device or stereo fallback mishandled")
            machine.reset()
            try expect(machine.restoreIfNeeded() && audio.muted[2] == [2], "reset retained ownership")
        }
    }
}
