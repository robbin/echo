import AppKit
import ApplicationServices
import EchoCore
import Foundation

/// Keep AX objects on the App side. A failed sample can still name the paste target.
struct ActiveWindowContext {
    struct FrontApp: Equatable, Sendable {
        let name: String?
        let pid: pid_t?
        let bundleIdentifier: String?
    }

    private let window: AXUIElement?
    let snapshot: WindowSnapshot

    @MainActor
    static func currentFrontApp() -> FrontApp {
        let app = NSWorkspace.shared.frontmostApplication
        return FrontApp(name: app?.localizedName, pid: app?.processIdentifier, bundleIdentifier: app?.bundleIdentifier)
    }

    func matchingStart(_ start: ActiveWindowContext?) -> WindowSnapshot? {
        guard let window, let initial = start?.window, CFEqual(window, initial) else { return nil }
        return start?.snapshot
    }

    /// Start IPC immediately, in parallel with mic startup or draining the local WAV.
    static func capture(_ app: FrontApp, readTitle: Bool) -> Task<ActiveWindowContext, Never> {
        let deadline = ContinuousClock.now + .milliseconds(80)
        return Task.detached(priority: .userInitiated) {
            func sample(window: AXUIElement? = nil, title: String? = nil) -> ActiveWindowContext {
                ActiveWindowContext(window: window, snapshot: WindowSnapshot(
                    pid: app.pid, bundleIdentifier: app.bundleIdentifier, appName: app.name, windowTitle: title
                ))
            }
            guard readTitle, let pid = app.pid, pid > 0, app.bundleIdentifier != nil,
                  !Task.isCancelled, AXIsProcessTrusted(), ContinuousClock.now < deadline else { return sample() }
            let element = AXUIElementCreateApplication(pid)
            // Never substitute the main window when focused-window retrieval fails or times out.
            guard AXUIElementSetMessagingTimeout(element, 0.08) == .success,
                  let window = focusedWindow(element), ContinuousClock.now < deadline,
                  AXUIElementSetMessagingTimeout(window, 0.08) == .success else { return sample() }
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &value) == .success,
                  let title = value as? String, ContinuousClock.now < deadline,
                  let focused = focusedWindow(element), CFEqual(focused, window),
                  ContinuousClock.now < deadline else { return sample() }
            // CoreAudio teardown can delay MainActor beyond the AX deadline.
            guard await currentFrontApp() == app, !Task.isCancelled else { return sample() }
            return sample(window: window, title: title)
        }
    }

    private static func focusedWindow(_ app: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value)
        guard status == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }
}
