import Foundation

package enum OutputDeviceAvailability: Sendable {
    case alive, offline, unknown
}

package protocol OutputAudioDeviceAccess {
    func defaultOutputDeviceID() -> UInt32?
    func deviceAvailability(_ deviceID: UInt32) -> OutputDeviceAvailability
    func outputChannelCount(for deviceID: UInt32) -> Int
    func isMuteSettable(deviceID: UInt32, element: UInt32) -> Bool
    func isMuted(deviceID: UInt32, element: UInt32) -> Bool?
    func setMute(_ muted: Bool, deviceID: UInt32, element: UInt32) -> Bool
}

/// Owned by the app's main actor. Track only channels whose mute writes CoreAudio accepted.
package struct OutputMuteStateMachine {
    private struct SavedMuteState {
        let deviceID: UInt32
        var elements: [UInt32]
    }

    private let access: any OutputAudioDeviceAccess
    private var savedState: SavedMuteState?

    package init(access: any OutputAudioDeviceAccess) {
        self.access = access
    }

    package static func channelIndices(channelCount: Int) -> [UInt32] {
        guard channelCount > 0 else { return [1, 2] }
        return Array(1...UInt32(min(channelCount, 64)))
    }

    package mutating func reset() {
        savedState = nil
    }

    @discardableResult
    package mutating func restoreIfNeeded() -> Bool {
        guard var state = savedState else { return true }
        for _ in 0..<2 {
            guard access.deviceAvailability(state.deviceID) != .offline else {
                reset()
                return true
            }
            // CoreAudio may still report the pre-mute value. Always send the matching unmute.
            state.elements.removeAll { access.setMute(false, deviceID: state.deviceID, element: $0) }
            if state.elements.isEmpty {
                reset()
                return true
            }
        }
        if access.deviceAvailability(state.deviceID) == .offline {
            reset()
            return true
        }
        savedState = state
        return false
    }

    private mutating func reconcileBeforeMute(defaultID: UInt32?) {
        guard var state = savedState else { return }
        let availability = access.deviceAvailability(state.deviceID)
        guard availability != .offline else {
            reset()
            return
        }
        // A failed default-device lookup does not establish a switch.
        guard let defaultID else { return }
        if defaultID != state.deviceID {
            for element in state.elements {
                _ = access.setMute(false, deviceID: state.deviceID, element: element)
            }
            reset()
        } else if availability == .alive {
            // Only a new recording can interpret an external unmute as relinquishing ownership.
            state.elements.removeAll { access.isMuted(deviceID: state.deviceID, element: $0) == false }
            savedState = state.elements.isEmpty ? nil : state
        }
    }

    package mutating func applyMuteNow() {
        let current = access.defaultOutputDeviceID()
        reconcileBeforeMute(defaultID: current)
        guard let deviceID = current, access.deviceAvailability(deviceID) == .alive else { return }
        let candidates: [UInt32]
        if access.isMuteSettable(deviceID: deviceID, element: 0) {
            candidates = [0]
        } else {
            candidates = Self.channelIndices(channelCount: access.outputChannelCount(for: deviceID))
                .filter { access.isMuteSettable(deviceID: deviceID, element: $0) }
        }
        var changed = savedState?.elements ?? []
        for element in candidates where !changed.contains(element) {
            if access.isMuted(deviceID: deviceID, element: element) == false,
               access.setMute(true, deviceID: deviceID, element: element) {
                changed.append(element)
            }
        }
        if !changed.isEmpty {
            savedState = SavedMuteState(deviceID: deviceID, elements: changed)
        }
    }
}
