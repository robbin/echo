import Carbon
import EchoCore
import Foundation

private extension NormalizedHotkey {
    var carbonKeyCode: UInt32 {
        switch key {
        case .a: return UInt32(kVK_ANSI_A)
        case .b: return UInt32(kVK_ANSI_B)
        case .c: return UInt32(kVK_ANSI_C)
        case .d: return UInt32(kVK_ANSI_D)
        case .e: return UInt32(kVK_ANSI_E)
        case .f: return UInt32(kVK_ANSI_F)
        case .g: return UInt32(kVK_ANSI_G)
        case .h: return UInt32(kVK_ANSI_H)
        case .i: return UInt32(kVK_ANSI_I)
        case .j: return UInt32(kVK_ANSI_J)
        case .k: return UInt32(kVK_ANSI_K)
        case .l: return UInt32(kVK_ANSI_L)
        case .m: return UInt32(kVK_ANSI_M)
        case .n: return UInt32(kVK_ANSI_N)
        case .o: return UInt32(kVK_ANSI_O)
        case .p: return UInt32(kVK_ANSI_P)
        case .q: return UInt32(kVK_ANSI_Q)
        case .r: return UInt32(kVK_ANSI_R)
        case .s: return UInt32(kVK_ANSI_S)
        case .t: return UInt32(kVK_ANSI_T)
        case .u: return UInt32(kVK_ANSI_U)
        case .v: return UInt32(kVK_ANSI_V)
        case .w: return UInt32(kVK_ANSI_W)
        case .x: return UInt32(kVK_ANSI_X)
        case .y: return UInt32(kVK_ANSI_Y)
        case .z: return UInt32(kVK_ANSI_Z)
        case .space: return UInt32(kVK_Space)
        case .return: return UInt32(kVK_Return)
        case .tab: return UInt32(kVK_Tab)
        }
    }

    var carbonModifiers: UInt32 {
        modifiers.reduce(into: UInt32(0)) { mask, modifier in
            switch modifier {
            case .control: mask |= UInt32(controlKey)
            case .option: mask |= UInt32(optionKey)
            case .shift: mask |= UInt32(shiftKey)
            case .command: mask |= UInt32(cmdKey)
            }
        }
    }
}

enum HotkeyEventKind {
    case pressed, released
}

/// Carbon delivers application-target events on the main thread.
@MainActor
final class HotkeyManager {
    nonisolated private static let signature = OSType(0x4543484F) // 'ECHO'

    private struct Slot {
        let id: UInt32
        let ref: EventHotKeyRef
        var generation: UInt64 = 1
    }

    // Odd recording IDs and even session IDs never alias, even for queued events.
    // Allocate in UInt64 and fail closed rather than wrapping a Carbon ID.
    private var nextRecordingID: UInt64 = 1
    private var nextEscapeID: UInt64 = 2
    private var slots: [NormalizedHotkey: Slot] = [:]
    private var escapeSlot: Slot?
    private var onCancelEscape: (@MainActor () -> Void)?
    private var eventHandlerRef: EventHandlerRef?
    private let onTrigger: @MainActor (NormalizedHotkey, HotkeyEventKind, UInt64) -> Void

    private(set) var active: HotkeyGroups = ([], [])

    init(onTrigger: @escaping @MainActor (NormalizedHotkey, HotkeyEventKind, UInt64) -> Void) {
        self.onTrigger = onTrigger
    }

    @discardableResult
    func apply(target: HotkeyGroups) -> HotkeyGroups {
        let plan = HotkeyChange.plan(from: active, to: target)
        var registered = Set<NormalizedHotkey>()
        for key in plan.register {
            guard let id = UInt32(exactly: nextRecordingID) else { break }
            nextRecordingID += 2
            guard let slot = register(key.carbonKeyCode, modifiers: key.carbonModifiers, id: id) else { continue }
            slots[key] = slot
            registered.insert(key)
        }

        let commit = plan.commit(registered: registered)
        for key in commit.toPrimary + commit.toTranslate {
            // Invalidate events queued for the old role without releasing the physical key.
            slots[key]?.generation += 1
        }
        var live = commit.active
        for key in commit.unregister {
            guard let slot = slots[key] else { continue }
            if UnregisterEventHotKey(slot.ref) == noErr {
                slots[key] = nil
            } else if active.primary.contains(key) {
                live.primary.append(key)
            } else {
                live.translate.append(key)
            }
        }
        active = live
        return live
    }

    private func register(_ code: UInt32, modifiers: UInt32, id: UInt32) -> Slot? {
        guard ensureEventHandler() else { return nil }
        var ref: EventHotKeyRef?
        let eventID = EventHotKeyID(signature: Self.signature, id: id)
        // A shared registration can succeed without receiving events. Require
        // exclusivity for temporary Esc too, so an occupied key is never advertised.
        let status = RegisterEventHotKey(
            code, modifiers, eventID, GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref
        )
        guard status == noErr, let ref else { return nil }
        return Slot(id: id, ref: ref)
    }

    @discardableResult
    func registerCancelEscape(onCancel: @escaping @MainActor () -> Void) -> Bool {
        unregisterCancelEscape()
        guard escapeSlot == nil, let id = UInt32(exactly: nextEscapeID) else { return false }
        nextEscapeID += 2
        guard let slot = register(UInt32(kVK_Escape), modifiers: 0, id: id) else { return false }
        escapeSlot = slot
        onCancelEscape = onCancel
        return true
    }

    func unregisterCancelEscape() {
        onCancelEscape = nil
        if let slot = escapeSlot, UnregisterEventHotKey(slot.ref) == noErr {
            escapeSlot = nil
        }
    }

    func unregister() {
        apply(target: ([], []))
        unregisterCancelEscape()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    private func dispatch(_ id: UInt32, kind: HotkeyEventKind, at time: UInt64) {
        guard eventHandlerRef != nil else { return }
        if id == escapeSlot?.id {
            guard kind == .pressed, let cancel = onCancelEscape else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.eventHandlerRef != nil, self.escapeSlot?.id == id,
                      self.onCancelEscape != nil else { return }
                cancel()
            }
            return
        }
        guard let (key, slot) = slots.first(where: { $0.value.id == id }) else { return }
        let generation = slot.generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.eventHandlerRef != nil, let current = self.slots[key],
                  current.id == id, current.generation == generation else { return }
            self.onTrigger(key, kind, time)
        }
    }

    private func ensureEventHandler() -> Bool {
        if eventHandlerRef != nil { return true }
        let events = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData in
                guard let userData, let eventRef else { return OSStatus(eventNotHandledErr) }
                // Starting capture can block the main thread past the user's release.
                let time = HotkeyGestureMachine.nanoseconds(fromEventSeconds: GetEventTime(eventRef))
                    ?? DispatchTime.now().uptimeNanoseconds
                let kind: HotkeyEventKind
                switch GetEventKind(eventRef) {
                case UInt32(kEventHotKeyPressed): kind = .pressed
                case UInt32(kEventHotKeyReleased): kind = .released
                default: return OSStatus(eventNotHandledErr)
                }
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    eventRef, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID
                )
                guard err == noErr, hotKeyID.signature == HotkeyManager.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                let id = hotKeyID.id
                MainActor.assumeIsolated { manager.dispatch(id, kind: kind, at: time) }
                return noErr
            },
            numericCast(events.count), events, Unmanaged.passUnretained(self).toOpaque(), &eventHandlerRef
        )
        return status == noErr && eventHandlerRef != nil
    }

    // The app delegate owns and tears down this application-target handler on the main thread.
    deinit { MainActor.assumeIsolated { unregister() } }
}
