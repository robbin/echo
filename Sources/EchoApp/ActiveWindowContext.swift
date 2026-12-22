import AppKit
import ApplicationServices
import EchoCore
import Foundation

/// Keep AX objects on the App side. A failed sample can still name the paste target.
@MainActor
struct ActiveWindowContext {
    struct FrontApp: Equatable, Sendable {
        let name: String?
        let pid: pid_t?
        let bundleIdentifier: String?
    }

    private let app: FrontApp
    private let window: AXUIElement?
    private let title: String?

    static func currentFrontApp() -> FrontApp {
        let app = NSWorkspace.shared.frontmostApplication
        return FrontApp(name: app?.localizedName, pid: app?.processIdentifier, bundleIdentifier: app?.bundleIdentifier)
    }

    // Resolve the cross-recording identity at stop, not at start: a recording can
    // itself outlast the table's lifetime. Never infer window equality from a hash.
    private static let windowLifetime: TimeInterval = 180
    private static var windows: [(window: AXUIElement, token: UUID, expires: ContinuousClock.Instant)] = []

    private static func token(for window: AXUIElement) -> UUID {
        let now = ContinuousClock.now
        windows.removeAll { $0.expires <= now }
        let index = windows.firstIndex { CFEqual($0.window, window) }
        let token = index.map { windows.remove(at: $0).token } ?? UUID()
        if windows.count == 20 { windows.removeFirst() }
        windows.append((window, token, now + .seconds(windowLifetime)))
        // Release idle AX references too. The closure captures no window or title.
        DispatchQueue.main.asyncAfter(deadline: .now() + windowLifetime) {
            windows.removeAll { $0.expires <= ContinuousClock.now }
        }
        return token
    }

    func snapshots(start: ActiveWindowContext?) -> (start: WindowSnapshot?, stop: WindowSnapshot) {
        guard let window, let start, let initial = start.window, CFEqual(window, initial) else {
            return (nil, snapshot(token: nil))
        }
        let token = Self.token(for: window)
        return (start.snapshot(token: token), snapshot(token: token))
    }

    private func snapshot(token: UUID?) -> WindowSnapshot {
        WindowSnapshot(pid: app.pid, bundleIdentifier: app.bundleIdentifier, appName: app.name,
                       windowTitle: title, windowToken: token)
    }

    /// Start IPC immediately, in parallel with mic startup or draining the local WAV.
    static func capture(_ app: FrontApp, readTitle: Bool) -> Task<ActiveWindowContext, Never> {
        let deadline = ContinuousClock.now + .milliseconds(80)
        let unavailable = ActiveWindowContext(app: app, window: nil, title: nil)
        return Task.detached(priority: .userInitiated) {
            guard readTitle, let pid = app.pid, pid > 0, app.bundleIdentifier != nil,
                  !Task.isCancelled, AXIsProcessTrusted() else { return unavailable }
            let element = AXUIElementCreateApplication(pid)
            // Never substitute the main window when focused-window retrieval fails or times out.
            guard let window = elementAttribute(kAXFocusedWindowAttribute, of: element, deadline: deadline),
                  let title = attribute(kAXTitleAttribute, of: window, deadline: deadline) as? String,
                  let focused = elementAttribute(kAXFocusedWindowAttribute, of: element, deadline: deadline),
                  CFEqual(focused, window),
                  ContinuousClock.now < deadline else { return unavailable }
            return await completeCapture(app: app, window: window, title: title)
        }
    }

    // Transfer the AX reference once. Only the main actor matches windows across recordings.
    private static func completeCapture(app: FrontApp, window: sending AXUIElement, title: String) -> ActiveWindowContext {
        // CoreAudio teardown can delay MainActor beyond the AX deadline.
        guard currentFrontApp() == app, !Task.isCancelled else {
            return ActiveWindowContext(app: app, window: nil, title: nil)
        }
        return ActiveWindowContext(app: app, window: window, title: title)
    }

    /// Sample focus only at output time. Never fetch the field's value or enable an app's AX tree.
    static func secureInputState(pid: pid_t) async -> SecureInputState {
        let deadline = ContinuousClock.now + .milliseconds(50)
        let result = await raceWithTimeout(deadline: deadline, fallback: SecureInputState.unknown) {
            guard pid > 0, !Task.isCancelled, ContinuousClock.now < deadline, AXIsProcessTrusted() else {
                return .unknown
            }
            let app = AXUIElementCreateApplication(pid)
            guard let field = elementAttribute(kAXFocusedUIElementAttribute, of: app, deadline: deadline),
                  let subrole = attribute(kAXSubroleAttribute, of: field, deadline: deadline) as? String,
                  !subrole.isEmpty, subrole != kAXUnknownSubrole,
                  let focused = elementAttribute(kAXFocusedUIElementAttribute, of: app, deadline: deadline),
                  CFEqual(field, focused), !Task.isCancelled, ContinuousClock.now < deadline else { return .unknown }
            return subrole == kAXSecureTextFieldSubrole ? .secure : .notSecure
        }
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return .unknown }
        return result
    }

    nonisolated private static func attribute(
        _ name: String, of element: AXUIElement, deadline: ContinuousClock.Instant
    ) -> CFTypeRef? {
        let remaining = deadline - ContinuousClock.now
        guard !Task.isCancelled, remaining > .zero,
              AXUIElementSetMessagingTimeout(element, Float(remaining / .seconds(1))) == .success else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    nonisolated private static func elementAttribute(
        _ name: String, of app: AXUIElement, deadline: ContinuousClock.Instant
    ) -> AXUIElement? {
        guard let value = attribute(name, of: app, deadline: deadline),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }
}
