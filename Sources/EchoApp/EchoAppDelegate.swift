import AppKit
import EchoCore
import Foundation
import os

@MainActor
final class EchoAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    enum AppState {
        case idle
        case starting
        case recording
        case polishing

        var gestureState: HotkeyGestureMachine.State {
            switch self {
            case .idle: return .idle
            case .starting: return .starting
            case .recording: return .recording
            case .polishing: return .polishing
            }
        }
    }

    enum StopReason {
        case manual, silenceAutoStop, captureInterrupted, systemSleep

        var protectsAudio: Bool { self == .captureInterrupted || self == .systemSleep }
    }

    @MainActor
    final class ActiveSession {
        let id: UUID
        let pipeline: RecordingPipeline
        private static let logQueue = DispatchQueue(label: "echo.latency", qos: .utility)
        var latency: RecordingLatency? // History actions have no recording.
        let levelBridge = AudioLevelBridge()
        var silenceMonitor: SilenceMonitor?
        var initialClipboardChangeCount: Int?
        var elapsed: TimeInterval? {
            guard let start = silenceMonitor?.startedAtUptimeNs else { return nil }
            return Double(AudioLevelBridge.nowUptimeNs() - start) / 1e9
        }
        let outputMode: OutputMode
        let isTemporaryTranslation: Bool
        var escapeRegistered = false
        var captureSession: CaptureSession?
        let drained = DispatchGroup()
        var drainTask: Task<Void, Never>?
        var startTask: Task<Void, Never>?
        var contextTask: Task<ActiveWindowContext, Never>?
        var polishingTask: Task<Void, Never>?
        // A synchronous rawSaved callback can precede a failure before the main queue runs.
        let savedFlag = OSAllocatedUnfairLock(initialState: false)
        var rawSaved: Bool { savedFlag.withLock { $0 } }
        var restoreFailed = false
        var sleptDuringPolishing = false
        var targetPID: pid_t?

        func markStop() {
            latency?.stop(duration: elapsed)
        }

        func log(_ status: LatencyLog.Status) {
            guard let record = latency?.finish(status) else { return }
            Self.logQueue.async { record.append() }
        }

        init(id: UUID, pipeline: RecordingPipeline, outputMode: OutputMode, isTemporaryTranslation: Bool = false) {
            self.id = id
            self.pipeline = pipeline
            self.outputMode = outputMode
            self.isTemporaryTranslation = isTemporaryTranslation
        }
    }

    static let restoreWarning = "未能恢复系统声音，请检查输出设备静音状态"
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    let overlay = WaveformOverlayController()
    let audioMuteController = AudioMuteController()
    lazy var hotkeyManager = HotkeyManager { [weak self] key, kind, time in
        self?.handleHotkey(key, kind: kind, at: time)
    }
    var gestureMachine = HotkeyGestureMachine()
    var hotkeyPresentation = HotkeyPresentation(nil)
    var defaultOutputMode: OutputMode = .polish
    var configError: String?
    var appliedConfigDate: Date?

    var config: EchoConfig = EchoConfig()
    let historyStore = HistoryStore()
    var activeSession: ActiveSession?
    var state: AppState = .idle
    var elapsedTimer: Timer?
    private var sleepObserver: NSObjectProtocol?
    var lastErrorText: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        reloadConfig()
        setupStatusItem()
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.willSleep() }
        }

        if !ClipboardPaster.isAccessibilityTrusted(prompt: false) {
            overlay.showToast("Echo 已启动（请在系统设置授予辅助功能以自动粘贴）", isError: false, duration: 3.5)
        }
    }

    private func willSleep() {
        guard let session = activeSession else { return }
        switch state {
        case .starting: cancelActiveSession()
        case .recording: stopAndPolish(sessionID: session.id, reason: .systemSleep)
        case .polishing: session.sleptDuringPolishing = true
        case .idle: break
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        sleepObserver = nil
        stopElapsedTimer()
        overlay.hide()
        let session = activeSession
        session?.markStop()
        session?.log(.cancelled)
        activeSession = nil
        session?.captureSession?.stop(drainTail: true)
        let _ = session?.drained.wait(timeout: .now() + .seconds(2))
        do {
            try session?.pipeline.flushActiveWAVForTermination()
        } catch {
            NSLog("Echo 退出时录音保存失败：%@", error.localizedDescription)
        }
        session?.startTask?.cancel()
        session?.drainTask?.cancel()
        session?.contextTask?.cancel()
        session?.polishingTask?.cancel()
        if let pipe = session?.pipeline { Task { await pipe.cancel(keepingAudio: true) } }
        hotkeyManager.unregister()
        if !audioMuteController.restoreIfNeeded() { NSLog("%@", Self.restoreWarning) }
    }

    @discardableResult
    func reloadConfig() -> Bool {
        do {
            let modified = configModificationDate
            config = try ConfigLoader.load()
            configError = nil
            if case .idle = state {
                gestureMachine.mode = config.hotkeyMode
                let validated = ValidatedHotkeys(config)
                let target = validated.registrationTarget(keeping: hotkeyManager.active)
                let active = hotkeyManager.apply(target: target)
                hotkeyPresentation = HotkeyPresentation(validated, active: active)
                appliedConfigDate = modified
            }
            historyStore.updateRetention(
                limit: config.historyLimit,
                keepRecordings: config.keepAudioRecordings
            )
            ensureDefaultVocabFile()
            return true
        } catch {
            hotkeyPresentation = HotkeyPresentation(nil, active: hotkeyManager.active)
            configError = "读取配置失败：\(error.localizedDescription)"
            return false
        }
    }

    func ensureDefaultVocabFile() {
        do {
            try Vocab.ensureStarterFile(at: config.resolvedVocabURL)
        } catch {
            lastErrorText = "无法创建初始词表，请检查词表路径和权限"
        }
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        statusItem.menu = menu
        updateStatusBarAppearance()
    }

    var configModificationDate: Date? {
        try? EchoPaths.configFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    func refreshConfigIfNeeded() {
        guard case .idle = state else { return }
        if appliedConfigDate == nil || appliedConfigDate != configModificationDate ||
            hotkeyPresentation.configError || hotkeyPresentation.primary.severity != .none ||
            hotkeyPresentation.translate.severity != .none {
            reloadConfig()
        }
    }

    var currentMode: OutputMode { activeSession?.outputMode ?? defaultOutputMode }

    func updateStatusBarAppearance() {
        guard let button = statusItem.button else { return }
        let english = currentMode == .translateToEnglish
        let modeLabel = english ? " EN" : ""
        switch state {
        case .idle:
            let hasError = hotkeyPresentation.showsWarningIcon || lastErrorText != nil
            let symbol = hasError ? "exclamationmark.triangle" : "waveform"
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Echo")
            button.title = modeLabel
        case .starting:
            button.image = NSImage(systemSymbolName: "mic", accessibilityDescription: "正在启动录音")
            button.title = modeLabel
        case .recording:
            button.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "正在录音")
            button.title = modeLabel + " " + formatElapsed(activeSession?.elapsed ?? 0)
        case .polishing:
            button.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: english ? "正在翻译" : "正在整理")
            button.title = modeLabel
        }
    }

    func formatElapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
