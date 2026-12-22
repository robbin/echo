import Foundation

package enum MenuConfigToggle {
    case hotkeyMode, muteBackgroundAudio

    package var saveErrorPrefix: String {
        switch self {
        case .hotkeyMode: return "保存热键模式失败："
        case .muteBackgroundAudio: return "保存静音设置失败："
        }
    }

    package enum Failure: Error {
        case read
        case save(Error)
    }

    /// Called synchronously on the menu's actor. Do not publish a toggle until save succeeds.
    package func apply(
        current: EchoConfig, isIdle: Bool, reloadConfig: () -> EchoConfig?,
        read: () throws -> EchoConfig? = { try ConfigLoader.readIfPresent() },
        save: (EchoConfig) throws -> Void = { try ConfigLoader.save($0) }
    ) throws(Failure) -> EchoConfig? {
        var updated: EchoConfig
        if isIdle {
            guard let latest = reloadConfig() else { throw .read }
            updated = latest
        } else {
            guard self == .muteBackgroundAudio else { return nil }
            do { updated = try read() ?? current }
            catch { throw .read }
        }

        switch self {
        case .hotkeyMode:
            updated.hotkeyMode = updated.hotkeyMode == .hybrid ? .toggle : .hybrid
        case .muteBackgroundAudio:
            updated.muteBackgroundAudio = !(isIdle ? updated : current).muteBackgroundAudio
        }
        do { try save(updated) }
        catch { throw .save(error) }

        if isIdle { return updated }
        // Other disk changes belong to the next session, even if the disk toggle was stale.
        var session = current
        session.muteBackgroundAudio = updated.muteBackgroundAudio
        return session
    }
}
