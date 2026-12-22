import CoreAudio
import EchoCore
import Foundation

/// Temporarily mutes the macOS default output device during voice recording
/// so speaker playback does not bleed into the microphone, then restores exact prior state.
@MainActor
final class AudioMuteController {
    private var machine = OutputMuteStateMachine(access: CoreAudioOutput())
    private var pendingMuteWorkItem: DispatchWorkItem?

    /// Mutes the current default output device if not already muted.
    /// When `delayMs > 0`, waits briefly (e.g. to let an interaction start cue finish) before muting.
    func muteForRecording(delayMs: Int = 0) {
        pendingMuteWorkItem?.cancel()
        pendingMuteWorkItem = nil

        if delayMs > 0 {
            let work = DispatchWorkItem { [weak self] in
                self?.pendingMuteWorkItem = nil
                self?.machine.applyMuteNow()
            }
            pendingMuteWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
        } else {
            machine.applyMuteNow()
        }
    }

    /// Cancels any pending mute and restores output channels that Echo muted.
    @discardableResult
    func restoreIfNeeded() -> Bool {
        pendingMuteWorkItem?.cancel()
        pendingMuteWorkItem = nil

        return machine.restoreIfNeeded()
    }
}

private struct CoreAudioOutput: OutputAudioDeviceAccess {
    func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            return nil
        }
        return deviceID
    }

    func deviceAvailability(_ deviceID: AudioDeviceID) -> OutputDeviceAvailability {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        switch AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &alive) {
        case noErr: return alive == 0 ? .offline : .alive
        case kAudioHardwareBadObjectError, kAudioHardwareBadDeviceError: return .offline
        default: return .unknown
        }
    }

    func outputChannelCount(for deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size >= MemoryLayout<AudioBufferList>.size else { return 0 }
        let allocated = size
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: Int(allocated), alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { storage.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, storage) == noErr,
              size <= allocated, size >= MemoryLayout<AudioBufferList>.size else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(storage.bindMemory(to: AudioBufferList.self, capacity: 1))
        let capacity = 1 + (Int(size) - MemoryLayout<AudioBufferList>.size) / MemoryLayout<AudioBuffer>.stride
        guard list.count <= capacity else { return 0 }
        var total = 0
        for buffer in list {
            total += Int(buffer.mNumberChannels)
            if total >= 64 { return 64 }
        }
        return total
    }

    func isMuteSettable(deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool {
        var address = muteAddress(element: element)
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var settable = DarwinBoolean(false)
        let status = AudioObjectIsPropertySettable(deviceID, &address, &settable)
        return status == noErr && settable.boolValue
    }

    func isMuted(deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool? {
        var address = muteAddress(element: element)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value)
        guard status == noErr else { return nil }
        return value != 0
    }

    func setMute(_ muted: Bool, deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool {
        var address = muteAddress(element: element)
        var value: UInt32 = muted ? 1 : 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &value)
        return status == noErr
    }

    private func muteAddress(element: AudioObjectPropertyElement) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )
    }
}
