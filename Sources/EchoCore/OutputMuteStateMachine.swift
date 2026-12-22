import Foundation

package protocol OutputAudioDeviceAccess {
    func defaultOutputDeviceID() -> UInt32?
    func isDeviceAlive(_ deviceID: UInt32) -> Bool
    func outputChannelCount(for deviceID: UInt32) -> Int
    func isMuteSettable(deviceID: UInt32, element: UInt32) -> Bool
    func isMuted(deviceID: UInt32, element: UInt32) -> Bool?
    func setMute(_ muted: Bool, deviceID: UInt32, element: UInt32) -> Bool
}

/// Owned by the app's main actor. Track only channels Echo actually changed.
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

    /// A failed read is not evidence that an owned channel is unmuted.
    private func needsRestore(_ deviceID: UInt32, _ element: UInt32) -> Bool {
        access.isMuteSettable(deviceID: deviceID, element: element)
            && access.isMuted(deviceID: deviceID, element: element) != false
    }

    @discardableResult
    package mutating func restoreIfNeeded() -> Bool {
        guard var state = savedState else { return true }
        for _ in 0..<2 {
            guard access.isDeviceAlive(state.deviceID) else {
                reset()
                return true
            }
            state.elements.removeAll {
                !needsRestore(state.deviceID, $0) || access.setMute(false, deviceID: state.deviceID, element: $0)
            }
            if state.elements.isEmpty { break }
        }
        if !state.elements.isEmpty && access.isDeviceAlive(state.deviceID) {
            state.elements.removeAll { !needsRestore(state.deviceID, $0) }
            if !state.elements.isEmpty {
                savedState = state
                return false
            }
        }
        reset()
        return true
    }

    private mutating func reconcileBeforeMute(defaultID: UInt32?) {
        guard var state = savedState else { return }
        reset()
        guard access.isDeviceAlive(state.deviceID) else { return }
        state.elements.removeAll { !needsRestore(state.deviceID, $0) }
        if let defaultID, defaultID != state.deviceID {
            for element in state.elements {
                _ = access.setMute(false, deviceID: state.deviceID, element: element)
            }
        } else if !state.elements.isEmpty {
            savedState = state
        }
    }

    package mutating func applyMuteNow() {
        let current = access.defaultOutputDeviceID()
        reconcileBeforeMute(defaultID: current)
        guard let deviceID = current, access.isDeviceAlive(deviceID) else { return }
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
