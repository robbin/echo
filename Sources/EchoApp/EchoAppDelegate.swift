import AppKit
import EchoCore
import Foundation
import os
import ServiceManagement

@MainActor
final class EchoAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum AppState {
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

    private enum StopReason {
        case manual, silenceAutoStop, captureInterrupted, systemSleep

        var protectsAudio: Bool { self == .captureInterrupted || self == .systemSleep }
    }

    @MainActor
    private final class ActiveSession {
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

    private static let restoreWarning = "未能恢复系统声音，请检查输出设备静音状态"
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let overlay = WaveformOverlayController()
    private let audioMuteController = AudioMuteController()
    private lazy var hotkeyManager = HotkeyManager { [weak self] key, kind, time in
        self?.handleHotkey(key, kind: kind, at: time)
    }
    private var gestureMachine = HotkeyGestureMachine()
    private var hotkeyPresentation = HotkeyPresentation(nil)
    private var defaultOutputMode: OutputMode = .polish
    private var configError: String?
    private var appliedConfigDate: Date?

    private var config: EchoConfig = EchoConfig()
    private let historyStore = HistoryStore()
    private var activeSession: ActiveSession?
    private var state: AppState = .idle
    private var elapsedTimer: Timer?
    private var sleepObserver: NSObjectProtocol?
    private var lastErrorText: String?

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
    private func reloadConfig() -> Bool {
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

    private func ensureDefaultVocabFile() {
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

    private var configModificationDate: Date? {
        try? EchoPaths.configFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    private func refreshConfigIfNeeded() {
        guard case .idle = state else { return }
        if appliedConfigDate == nil || appliedConfigDate != configModificationDate ||
            hotkeyPresentation.configError || hotkeyPresentation.primary.severity != .none ||
            hotkeyPresentation.translate.severity != .none {
            reloadConfig()
        }
    }

    private var currentMode: OutputMode { activeSession?.outputMode ?? defaultOutputMode }

    private func updateStatusBarAppearance() {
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

    private func formatElapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    // MARK: - Recording Lifecycle

    private func beginSession(_ session: ActiveSession, state: AppState) {
        activeSession = session
        self.state = state
        overlay.model.audioWarning = nil
        lastErrorText = nil
        let id = session.id
        let cancel = { [weak self] in
            guard let self, self.activeSession?.id == id else { return }
            self.cancelActiveSession()
        }
        overlay.model.onCancel = cancel
        session.escapeRegistered = hotkeyManager.registerCancelEscape(onCancel: cancel)
        updateStatusBarAppearance()
    }

    private func endSession(_ session: ActiveSession) {
        guard activeSession?.id == session.id else { return }
        // Carbon event times use the Dispatch uptime domain, not CLOCK_UPTIME_RAW.
        gestureMachine.reset(at: DispatchTime.now().uptimeNanoseconds)
        session.contextTask?.cancel()
        activeSession = nil
        state = .idle
        stopElapsedTimer()
        hotkeyManager.unregisterCancelEscape()
        overlay.model.onCancel = nil
        refreshConfigIfNeeded()
        if session.restoreFailed {
            var warning = Self.restoreWarning
            if case .toast(let message, _) = overlay.model.mode, !message.contains(warning) {
                warning = message + "。" + warning
            }
            lastErrorText = warning
            overlay.showToast(warning, isError: true, duration: 4)
        }
        updateStatusBarAppearance()
    }

    private func restoreAudio(for session: ActiveSession) {
        guard activeSession?.id == session.id else { return }
        session.restoreFailed = !audioMuteController.restoreIfNeeded()
        if session.restoreFailed {
            lastErrorText = Self.restoreWarning
            overlay.model.audioWarning = Self.restoreWarning
        } else if overlay.model.audioWarning == Self.restoreWarning {
            overlay.model.audioWarning = nil
            if lastErrorText == Self.restoreWarning { lastErrorText = nil }
        }
    }

    private func configurationReady() -> Bool {
        guard reloadConfig() else {
            updateStatusBarAppearance()
            overlay.showToast(configError ?? "配置读取失败", isError: true, duration: 3.5)
            return false
        }
        return true
    }

    private func handleHotkey(_ key: NormalizedHotkey, kind: HotkeyEventKind, at time: UInt64) {
        if kind == .pressed, case .idle = state {
            guard configurationReady() else { return }
        }
        // A reload may have removed the triggering key or transferred its role.
        guard let mode = resolveHotkeyOutputMode(for: key, in: hotkeyManager.active, defaultOutputMode: defaultOutputMode) else {
            updateStatusBarAppearance()
            return
        }

        let action: HotkeyGestureMachine.Action
        switch kind {
        case .pressed:
            action = gestureMachine.press(key, at: time, state: state.gestureState)
        case .released:
            action = gestureMachine.release(key, at: time, state: state.gestureState)
        }
        switch action {
        case .start:
            startRecording(outputMode: mode)
            if case .idle = state { gestureMachine.reset() }
        case .stop:
            if let id = activeSession?.id { stopAndPolish(sessionID: id, reason: .manual) }
        case .cancelStart:
            cancelActiveSession()
        case .none:
            break
        }
    }

    @objc private func startDefaultRecording() {
        guard case .idle = state, configurationReady() else { return }
        startRecording(outputMode: defaultOutputMode)
    }

    @objc private func startTranslationRecording() {
        guard case .idle = state, configurationReady() else { return }
        startRecording(outputMode: .translateToEnglish)
    }

    private func translationReady(_ llm: LLMConfig) -> Bool {
        guard let error = llm.translationReadinessError() else { return true }
        lastErrorText = error.localizedDescription
        updateStatusBarAppearance()
        overlay.showToast(error.localizedDescription, isError: true, duration: 3.5)
        return false
    }

    @objc private func toggleDefaultOutputMode() {
        guard case .idle = state else { return }
        if defaultOutputMode == .polish {
            do {
                let latest = try ConfigLoader.readIfPresent() ?? EchoConfig()
                guard translationReady(latest.llm) else { return }
            } catch {
                overlay.showToast("读取配置失败，未切换输出模式", isError: true, duration: 3)
                return
            }
            defaultOutputMode = .translateToEnglish
        } else {
            defaultOutputMode = .polish
        }
        updateStatusBarAppearance()
    }

    private func startRecording(outputMode: OutputMode) {
        guard case .idle = state else { return }
        guard outputMode == .polish || translationReady(config.llm) else { return }
        guard !config.asr.resolvedAPIKey().isEmpty else {
            let msg = "尚未配置百炼 ASR Key（点击菜单打开 config.json）"
            lastErrorText = msg
            updateStatusBarAppearance()
            overlay.showToast(msg, isError: true, duration: 3.5)
            return
        }

        let id = UUID()
        let latency = RecordingLatency()
        let pipe = RecordingPipeline(config: config, historyStore: historyStore, liveLatency: latency, onLiveText: { [weak self] text in
            Task { @MainActor in
                guard let self, self.activeSession?.id == id, case .recording = self.state else { return }
                self.overlay.model.livePreview = text
            }
        })
        let session = ActiveSession(id: id, pipeline: pipe, outputMode: outputMode)
        let silenceSeconds = config.silenceAutoStopSeconds
        session.initialClipboardChangeCount = ClipboardPaster.changeCount()
        session.latency = latency
        beginSession(session, state: .starting)
        let front = ActiveWindowContext.currentFrontApp()

        session.startTask = Task { @MainActor [weak self] in
            guard let self, self.activeSession?.id == id, !Task.isCancelled else { return }
            defer {
                if self.activeSession?.id == id { session.startTask = nil }
            }
            do {
                let granted = await AudioCapture.ensureMicrophonePermission()
                guard self.activeSession?.id == id, !Task.isCancelled else { return }
                guard granted else { throw AudioCaptureError.permissionDenied }

                let canMatch = outputMode == .polish && self.config.llm.enabled &&
                    front == ActiveWindowContext.currentFrontApp()
                session.contextTask = ActiveWindowContext.capture(front, readTitle: canMatch)
                try await pipe.start(activeApp: front.name, outputMode: session.outputMode)
                guard self.activeSession?.id == id, !Task.isCancelled else {
                    await pipe.cancel()
                    return
                }
                let capture = try AudioCapture.start(
                    levelBridge: session.levelBridge,
                    onInterruption: { [weak self] in
                        self?.stopAndPolish(sessionID: id, reason: .captureInterrupted)
                    }
                )
                guard self.activeSession?.id == id, !Task.isCancelled else {
                    capture.stop(drainTail: false)
                    await pipe.cancel()
                    return
                }
                let monitor = capture.beginSilenceMonitoring(seconds: silenceSeconds)
                session.silenceMonitor = monitor
                session.captureSession = capture
                let drained = session.drained
                drained.enter()
                // No MainActor dependency: termination may synchronously wait for this consumer.
                session.drainTask = Task.detached(priority: .userInitiated) { [chunks = capture.chunks] in
                    defer { drained.leave() }
                    for await chunk in chunks {
                        guard !Task.isCancelled else { break }
                        await pipe.appendAudio(chunk)
                    }
                }

                self.state = .recording
                self.overlay.showRecording(
                    bridge: session.levelBridge,
                    startedAtUptimeNs: monitor.startedAtUptimeNs,
                    outputMode: session.outputMode,
                    escapeRegistered: session.escapeRegistered
                )
                SoundFeedback.play(.start, enabled: self.config.interactionSounds)
                if self.config.muteBackgroundAudio {
                    self.audioMuteController.muteForRecording(delayMs: self.config.interactionSounds ? 140 : 0)
                }
                self.updateStatusBarAppearance()
                self.startElapsedTimer(sessionID: id)
            } catch {
                await pipe.cancel()
                guard self.activeSession?.id == id, !Task.isCancelled else { return }
                session.log(.failed)
                self.lastErrorText = error.localizedDescription
                self.overlay.showToast("启动录音失败：\(error.localizedDescription)", isError: true, duration: 3.5)
                self.endSession(session)
            }
        }
    }

    private func stopAndPolish(sessionID id: UUID, reason requested: StopReason) {
        guard case .recording = state, let session = activeSession, session.id == id,
              let capture = session.captureSession, let latency = session.latency else { return }
        // Claim the stop before any engine teardown, AX lookup or asynchronous work.
        state = .polishing
        // Sample before AX and engine teardown: neither can extend the measured PCM gap.
        let stopTime = AudioLevelBridge.nowUptimeNs()
        let captureLost = session.silenceMonitor?.hasCaptureLoss(at: stopTime) ?? true
        session.markStop()
        stopElapsedTimer()
        let pipe = session.pipeline
        let startContext = session.contextTask
        startContext?.cancel() // A lookup still pending at stop cannot establish the start window.
        session.contextTask = nil
        if !captureLost && requested == .manual {
            let target = ActiveWindowContext.currentFrontApp()
            session.targetPID = target.pid
            session.contextTask = ActiveWindowContext.capture(
                target, readTitle: session.outputMode == .polish && config.llm.enabled
            )
        } else if !captureLost && requested == .silenceAutoStop {
            session.targetPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        // Never short-circuit draining, even when capture loss was already latched.
        let drained = capture.stop(drainTail: true)
        let reason: StopReason = captureLost || !drained ? .captureInterrupted : requested
        session.captureSession = nil
        restoreAudio(for: session)
        if reason.protectsAudio {
            session.contextTask?.cancel()
            session.contextTask = nil
            overlay.model.audioWarning = reason == .systemSleep
                ? "系统即将休眠，正在保留录音" : "麦克风采集中断，正在保留录音"
        }
        if requested != .systemSleep { SoundFeedback.play(.stop, enabled: config.interactionSounds) }
        overlay.showPolishing(initialStage: .finalizingASR(liveChars: overlay.model.livePreview.count),
                              outputMode: session.outputMode, escapeRegistered: session.escapeRegistered)
        updateStatusBarAppearance()

        session.polishingTask = Task { @MainActor [weak self] in
            await session.drainTask?.value
            let stop = await session.contextTask?.value
            let start = reason == .manual ? await startContext?.value : nil
            guard let self, self.activeSession?.id == id, !Task.isCancelled else {
                await pipe.cancel(keepingAudio: true)
                return
            }
            defer { self.endSession(session) }
            do {
                let saved = session.savedFlag
                let windows = stop?.snapshots(start: start)
                let result = try await pipe.finishAndPolish(
                    outputMode: session.outputMode, captureInterrupted: reason.protectsAudio,
                    startWindow: windows?.start, stopWindow: windows?.stop,
                    omitContextAndRecentHistory: reason != .manual, latency: latency
                ) { [weak self] stage in
                    if case .rawSaved = stage { saved.withLock { $0 = true } }
                    Task { @MainActor in
                        guard let self, self.activeSession?.id == id, case .polishing = self.state else { return }
                        self.overlay.updatePolishingStage(stage)
                    }
                }
                guard self.activeSession?.id == id, !Task.isCancelled else { return }
                guard let completion = result else {
                    session.log(.noSpeech)
                    let message = reason == .silenceAutoStop ? AutoStopOutcome.noSpeech.message() : "未检测到语音内容"
                    self.overlay.showToast(message, duration: 1.5)
                    return
                }
                if reason.protectsAudio {
                    session.log(.failed)
                    let warning = reason == .systemSleep ? "系统休眠，已保留录音和识别原文"
                        : (completion.entry.asrWarning ?? "麦克风采集中断，已保留录音")
                    self.lastErrorText = warning
                    self.overlay.showToast(warning, isError: true, duration: 4)
                    return
                }
                await self.output(completion, session: session, reason: reason)
            } catch {
                guard self.activeSession?.id == id, !Task.isCancelled else { return }
                session.log(.failed)
                var message = error.localizedDescription
                if case PipelineFailure.asrFailed = error {
                    message += "，录音已留底，可在历史菜单中打开"
                } else if case PipelineFailure.history = error {
                    message += "，请在录音目录查找留底"
                }
                let prefix = session.outputMode == .translateToEnglish && session.rawSaved
                    ? "翻译失败，中文原文已保存在最近记录：" : "转写失败："
                self.lastErrorText = prefix + message
                self.overlay.showToast(prefix + message, isError: true, duration: 4)
            }
        }
    }

    private func output(_ completion: PipelineCompletion, session: ActiveSession, reason: StopReason) async {
        let decision: PasteDecision
        var copyNotice = "前台应用已变化或无法确认，已复制（Cmd+V 粘贴）"
        if session.sleptDuringPolishing {
            decision = .slept
        } else if reason == .silenceAutoStop {
            decision = .silenceAutoStop
        } else {
            let currentPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if let pid = session.targetPID, pid > 0, currentPID == pid {
                if ClipboardPaster.isAccessibilityTrusted() {
                    let input = await ActiveWindowContext.secureInputState(pid: pid)
                    guard let checked = PasteDecision.afterProbe(
                        input, targetPID: pid, isCurrent: activeSession?.id == session.id,
                        cancelled: Task.isCancelled, slept: session.sleptDuringPolishing,
                        frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
                    ) else { return }
                    decision = checked
                } else {
                    decision = .copyNeedsAccessibility
                }
            } else {
                let reason = session.targetPID == nil || currentPID == nil ? "无法确认前台应用" : "已切换应用"
                copyNotice = "\(reason)，已复制（Cmd+V 粘贴）"
                decision = .copyAfterSwitch
            }
        }

        let warning = PasteOutcome.warning(usedRawFallback: completion.usedRawFallback,
                                           asrWarning: completion.entry.asrWarning)
        if let warning { lastErrorText = warning }

        let outcome: PasteOutcome
        switch decision {
        case .slept:
            session.log(completion.usedRawFallback ? .fallback : .ok)
            let message = "处理期间系统休眠，结果已保存至最近记录，未覆盖剪贴板"
            overlay.showToast(message + (warning.map { "。\($0)" } ?? ""), isError: warning != nil, duration: 4)
            return
        case .silenceAutoStop:
            let outcome: AutoStopOutcome
            if let pid = session.targetPID, pid > 0,
               NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
               let initial = session.initialClipboardChangeCount, ClipboardPaster.changeCount() == initial {
                guard ClipboardPaster.copyToClipboard(completion.textToOutput) else {
                    session.log(.failed)
                    let message = (warning.map { "\($0)。" } ?? "") + "静默自动结束，写入剪贴板失败，请从最近记录复制"
                    lastErrorText = message
                    overlay.showToast(message, isError: true, duration: 4)
                    return
                }
                outcome = .copied
            } else {
                outcome = .savedOnly
            }
            session.log(completion.usedRawFallback ? .fallback : .ok)
            let message = outcome.message(usedRawFallback: completion.usedRawFallback, asrWarning: completion.entry.asrWarning)
            overlay.showToast(message, isError: warning != nil, duration: 3.5)
            return
        case .copyAfterSwitch, .copyNeedsAccessibility:
            let copied: PasteOutcome = decision == .copyAfterSwitch ? .copiedDueToAppSwitch : .copiedOnlyNeedsAccessibility
            outcome = ClipboardPaster.copyToClipboard(completion.textToOutput) ? copied : .notPasted(.writeFailed)
        case .secureInput:
            outcome = .notPasted(.secureInput)
        case .paste(let targetPID):
            outcome = ClipboardPaster.paste(completion.textToOutput, expectedPID: targetPID,
                                            restoreDelayMs: config.pasteRestoreDelayMs) { [weak self] in
                guard let self, self.activeSession == nil, self.state == .idle else { return }
                self.overlay.showToast("未能恢复原剪贴板，请检查剪贴板内容", isError: true,
                                       duration: 4, source: .clipboardRestore)
            }
        }
        session.log(outcome.logStatus(usedRawFallback: completion.usedRawFallback))
        switch outcome {
        case .pasted:
            if let warning {
                overlay.showToast(warning, isError: true, duration: 3.5)
            } else {
                overlay.hide()
            }
        case .notPasted(let issue):
            showPasteFailure(issue, warning: warning)
        case .copiedDueToAppSwitch:
            showCopyNotice(copyNotice, warning: warning)
        case .copiedOnlyNeedsAccessibility:
            showCopyNotice("已复制到剪贴板（请授予辅助功能以自动粘贴）", warning: warning, needsPermission: true)
        }
    }

    private func showCopyNotice(_ message: String, warning: String?, needsPermission: Bool = false,
                                source: ToastSource = .session) {
        overlay.showToast((warning.map { "\($0)。" } ?? "") + message,
                          isError: warning != nil || needsPermission, duration: 3.2, source: source)
    }

    private func copyText(_ text: String, message: String, warning: String? = nil, source: ToastSource = .session) {
        guard ClipboardPaster.copyToClipboard(text) else {
            showPasteFailure(warning: warning, source: source)
            return
        }
        showCopyNotice(message, warning: warning, source: source)
    }

    private func showPasteFailure(_ issue: PasteIssue = .writeFailed, warning: String? = nil,
                                  source: ToastSource = .session) {
        let message = issue.message(warning: warning)
        if issue.isFailure { lastErrorText = message }
        overlay.showToast(message, isError: issue.isErrorToast(warning: warning), duration: 3.5, source: source)
        updateStatusBarAppearance()
    }

    @objc private func stopFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        stopAndPolish(sessionID: id, reason: .manual)
    }

    @objc private func cancelFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, activeSession?.id == id else { return }
        cancelActiveSession()
    }

    private func cancelActiveSession() {
        guard let session = activeSession else { return }
        gestureMachine.reset()
        session.markStop()
        switch state {
        case .idle:
            return
        case .starting, .recording:
            session.startTask?.cancel()
            session.captureSession?.stop(drainTail: false)
            session.captureSession = nil
            session.drainTask?.cancel()
            restoreAudio(for: session)
            overlay.hide()
            Task { [pipe = session.pipeline] in await pipe.cancel() }
        case .polishing:
            // Leave the local consumer running. Its owner will close the WAV after the last chunk.
            session.polishingTask?.cancel()
            let action = session.outputMode == .translateToEnglish ? "翻译" : "整理"
            let message = session.isTemporaryTranslation ? "已取消翻译" :
                (session.rawSaved ? "已取消\(action)（ASR 原文已保存在历史记录）" : "已取消转写")
            overlay.showToast(message, duration: 2)
        }
        session.log(.cancelled)
        SoundFeedback.play(.cancel, enabled: config.interactionSounds)
        endSession(session)
    }

    private func startElapsedTimer(sessionID: UUID) {
        stopElapsedTimer()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, case .recording = self.state, let session = self.activeSession,
                      session.id == sessionID, let monitor = session.silenceMonitor else { return }
                let decision = monitor.check(at: AudioLevelBridge.nowUptimeNs(),
                                             isHoldingInitiatingKey: self.gestureMachine.isHoldingInitiatingKey)
                switch decision {
                case .recording(let noAudioWarning, let countdownSeconds):
                    self.overlay.model.updateReminder(noAudioWarning: noAudioWarning, countdownSeconds: countdownSeconds)
                    let elapsed = self.formatElapsed(session.elapsed ?? 0)
                    if self.overlay.model.elapsedText != elapsed { self.overlay.model.elapsedText = elapsed }
                    self.updateStatusBarAppearance()
                case .stop:
                    self.stopAndPolish(sessionID: sessionID, reason: .silenceAutoStop)
                case .captureLost:
                    self.stopAndPolish(sessionID: sessionID, reason: .captureInterrupted)
                case .finished:
                    break
                }
            }
        }
        elapsedTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    // MARK: - Menu Construction

    func menuWillOpen(_ menu: NSMenu) {
        refreshConfigIfNeeded()
        updateStatusBarAppearance()
        menu.autoenablesItems = false
        menu.removeAllItems()

        let mode = currentMode == .translateToEnglish ? "英文直译" : "中文整理"
        let statusTitle: String
        switch state {
        case .idle: statusTitle = "空闲"
        case .starting: statusTitle = "正在启动录音…"
        case .recording: statusTitle = "录音中 \(formatElapsed(activeSession?.elapsed ?? 0))"
        case .polishing: statusTitle = currentMode == .translateToEnglish ? "正在翻译…" : "正在整理…"
        }
        func note(_ title: String) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        func noteHotkeys(_ title: String, _ group: HotkeyPresentation.Group) {
            note("\(title)：\(group.displayName)")
            for message in group.messages { note("　\(message)") }
        }
        note("\(statusTitle) · \(mode)")
        noteHotkeys("录音热键", hotkeyPresentation.primary)
        noteHotkeys("英文直译", hotkeyPresentation.translate)
        note("麦克风：\(AudioCapture.currentInputDeviceName())")
        let readiness = config.llm.translationReadinessError()
        if let warning = config.llm.missingKeyWarning() {
            note("英文直译不可用：\(warning)")
        } else if let readiness {
            note(readiness.localizedDescription)
        }

        for err in [configError, lastErrorText].compactMap({ $0 }) {
            note("最近提示：\(String(err.prefix(64)))")
        }

        menu.addItem(.separator())
        switch state {
        case .idle:
            let english = defaultOutputMode == .translateToEnglish
            let label = english ? "开始录音（默认英文）" : "开始录音"
            let startItem = NSMenuItem(title: label, action: #selector(startDefaultRecording), keyEquivalent: "")
            startItem.target = self
            startItem.isEnabled = !english || readiness == nil
            menu.addItem(startItem)

            let translate = NSMenuItem(title: "开始英文直译录音", action: #selector(startTranslationRecording), keyEquivalent: "")
            translate.target = self
            translate.isEnabled = readiness == nil
            menu.addItem(translate)
        case .starting:
            addCancelItem("取消启动", to: menu)
        case .recording:
            let action = currentMode == .translateToEnglish ? "结束并翻译" : "结束并整理"
            let stopItem = NSMenuItem(title: action, action: #selector(stopFromMenu(_:)), keyEquivalent: "")
            stopItem.target = self
            stopItem.representedObject = activeSession?.id
            menu.addItem(stopItem)
            addCancelItem("取消本次录音", to: menu)
        case .polishing:
            let action = currentMode == .translateToEnglish ? "翻译" : "整理"
            if activeSession?.isTemporaryTranslation == true {
                addCancelItem("取消翻译", to: menu)
            } else {
                addCancelItem(activeSession?.rawSaved == true ? "取消\(action)，保留原文" : "取消转写", to: menu)
            }
        }

        if !ClipboardPaster.isAccessibilityTrusted(prompt: false) {
            menu.addItem(.separator())
            let axItem = NSMenuItem(title: "开启辅助功能权限（自动粘贴需要）", action: #selector(openAccessibility), keyEquivalent: "")
            axItem.target = self
            menu.addItem(axItem)
        }

        menu.addItem(.separator())
        addHistoryMenu(to: menu)
        menu.addItem(.separator())

        let vocabItem = NSMenuItem(title: "打开词表 (vocab.txt)", action: #selector(openVocabFile), keyEquivalent: "")
        vocabItem.target = self
        menu.addItem(vocabItem)

        let configItem = NSMenuItem(title: "打开配置 (config.json)", action: #selector(openConfigFile), keyEquivalent: "")
        configItem.target = self
        menu.addItem(configItem)

        let historyDirItem = NSMenuItem(title: "打开历史与录音目录", action: #selector(openConfigDirectory), keyEquivalent: "")
        historyDirItem.target = self
        menu.addItem(historyDirItem)

        let modeItem = NSMenuItem(title: "默认输出为英文（重启后恢复中文）",
                                  action: #selector(toggleDefaultOutputMode), keyEquivalent: "")
        modeItem.target = self
        modeItem.state = defaultOutputMode == .translateToEnglish ? .on : .off
        modeItem.isEnabled = activeSession == nil
        menu.addItem(modeItem)

        let hotkeyModeItem = NSMenuItem(title: "长按热键松手即停（短按仍为开关）",
                                        action: #selector(toggleHotkeyMode), keyEquivalent: "")
        hotkeyModeItem.target = self
        hotkeyModeItem.state = config.hotkeyMode == .hybrid ? .on : .off
        hotkeyModeItem.isEnabled = activeSession == nil
        menu.addItem(hotkeyModeItem)

        let muteItem = NSMenuItem(title: "录音时自动静音背景声音", action: #selector(toggleMuteBackgroundAudio), keyEquivalent: "")
        muteItem.target = self
        muteItem.state = config.muteBackgroundAudio ? .on : .off
        menu.addItem(muteItem)

        let launchItem = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchItem.target = self
        launchItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(launchItem)

        menu.addItem(.separator())
        let versionItem = NSMenuItem(title: "版本 \(appVersionDisplay())", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(versionItem)

        let quitItem = NSMenuItem(title: "退出 Echo", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func appVersionDisplay() -> String {
        let info = Bundle.main.infoDictionary
        if let build = info?["EchoBuildVersion"] as? String, !build.isEmpty {
            return build
        }
        if let short = info?["CFBundleShortVersionString"] as? String, !short.isEmpty {
            return short.hasPrefix("v") ? short : "v\(short)"
        }
        return "dev"
    }

    private func addCancelItem(_ title: String, to menu: NSMenu) {
        let hint = activeSession?.escapeRegistered == true ? " (Esc)" : ""
        let item = NSMenuItem(title: title + hint, action: #selector(cancelFromMenu(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = activeSession?.id
        menu.addItem(item)
    }

    private func addHistoryMenu(to root: NSMenu) {
        let (items, totalCount) = historyStore.recentPage(limit: 20)
        let countLabel = totalCount > items.count ? "\(items.count) / \(totalCount)" : "\(items.count)"
        let historyRoot = NSMenuItem(title: "最近记录（\(countLabel)）", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.autoenablesItems = false
        let translationReady = config.llm.translationReadinessError() == nil
        if items.isEmpty {
            let empty = NSMenuItem(title: "暂无转写记录", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            sub.addItem(empty)
        } else {
            let fmt = HistoryMenuTime()
            for entry in items {
                let title = [fmt.string(from: entry.createdAt), entry.historyBadges, entry.preview]
                    .filter { !$0.isEmpty }.joined(separator: " ")
                let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                let rowSub = NSMenu()
                rowSub.autoenablesItems = false
                if entry.status == .asrFailed {
                    let reason = entry.errorMessage?.replacingOccurrences(of: "\n", with: " ") ?? "识别失败"
                    let summary = NSMenuItem(title: String(reason.prefix(80)), action: nil, keyEquivalent: "")
                    summary.isEnabled = false
                    rowSub.addItem(summary)
                } else {
                    row.action = #selector(copyPreferredEntry(_:))
                    row.target = self
                    row.representedObject = entry
                    func add(_ label: String, _ action: Selector, enabled: Bool = true) {
                        let item = NSMenuItem(title: label, action: action, keyEquivalent: "")
                        item.target = self
                        item.representedObject = entry
                        item.isEnabled = enabled
                        rowSub.addItem(item)
                    }
                    if let copy = entry.primaryCopyTitle {
                        add(copy, #selector(copyPreferredEntry(_:)))
                        if copy != "复制 ASR 原文" { add("复制 ASR 原文", #selector(copyRawEntry(_:))) }
                    }
                    if let retry = entry.retryTitle {
                        let ready = entry.effectiveOutputMode == .translateToEnglish ? translationReady : config.llm.enabled
                        add(retry, #selector(retryPolishEntry(_:)), enabled: activeSession == nil && ready)
                    }
                    if canOfferTranslation(entry) {
                        add("翻译为英文并复制", #selector(translateEntry(_:)),
                            enabled: activeSession == nil && translationReady)
                    }
                }

                if let audioPath = entry.audioPath, FileManager.default.fileExists(atPath: audioPath) {
                    let reveal = NSMenuItem(title: "在访达中显示录音文件", action: #selector(revealAudio(_:)), keyEquivalent: "")
                    reveal.target = self
                    reveal.representedObject = audioPath
                    rowSub.addItem(reveal)
                }

                row.submenu = rowSub
                sub.addItem(row)
            }
        }
        historyRoot.submenu = sub
        root.addItem(historyRoot)
    }

    // MARK: - Actions

    @objc private func copyPreferredEntry(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? HistoryEntry, entry.primaryCopyTitle != nil else { return }
        copyText(entry.preferredText, message: "已复制到剪贴板", source: .menu)
    }

    @objc private func copyRawEntry(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? HistoryEntry, entry.status != .asrFailed else { return }
        copyText(entry.rawText, message: "已复制 ASR 原文", source: .menu)
    }

    private func canOfferTranslation(_ entry: HistoryEntry) -> Bool {
        entry.canTranslateTemporarily &&
            !(entry.effectiveOutputMode == .translateToEnglish && entry.status == .completed && entry.hasPolishedText)
    }

    @objc private func retryPolishEntry(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? HistoryEntry, entry.retryTitle != nil,
              let mode = entry.effectiveOutputMode else { return }
        processHistory(entry, mode: mode, temporary: false)
    }

    @objc private func translateEntry(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? HistoryEntry, canOfferTranslation(entry) else { return }
        processHistory(entry, mode: .translateToEnglish, temporary: true)
    }

    private func processHistory(_ entry: HistoryEntry, mode: OutputMode, temporary: Bool) {
        guard case .idle = state, configurationReady() else { return }
        if mode == .translateToEnglish {
            guard translationReady(config.llm) else { return }
        } else if !config.llm.enabled {
            overlay.showToast("未启用润色功能", isError: true, duration: 2.5)
            return
        }
        let id = UUID()
        let pipe = RecordingPipeline(config: config, historyStore: historyStore)
        let session = ActiveSession(id: id, pipeline: pipe, outputMode: mode, isTemporaryTranslation: temporary)
        session.savedFlag.withLock { $0 = true }
        beginSession(session, state: .polishing)
        let stage: @Sendable (PolishProgress) -> PipelineStage = { progress in
            mode == .translateToEnglish ? .translating(progress) : .polishing(progress)
        }
        let initial = PolishProgress(generatedChars: 0, totalSourceChars: entry.rawText.count, previewText: "",
                                     chunkCount: 1, completedChunks: 0)
        overlay.showPolishing(initialStage: stage(initial), outputMode: mode, escapeRegistered: session.escapeRegistered)
        let action = temporary ? "翻译" : (mode == .translateToEnglish ? "重新翻译" : "重新润色")
        session.polishingTask = Task { @MainActor [weak self] in
            guard let self, self.activeSession?.id == id, !Task.isCancelled else { return }
            defer { self.endSession(session) }
            let progress: @Sendable (PolishProgress) -> Void = { [weak self] value in
                Task { @MainActor in
                    guard let self, self.activeSession?.id == id else { return }
                    self.overlay.updatePolishingStage(stage(value))
                }
            }
            do {
                let text: String
                if temporary {
                    text = try await pipe.translateEntry(entry, onProgress: progress)
                } else {
                    text = try await pipe.retryPolish(entry: entry, onProgress: progress).preferredText
                }
                guard self.activeSession?.id == id, !Task.isCancelled else { return }
                if session.sleptDuringPolishing {
                    let message = temporary ? "处理期间系统休眠，临时译文未复制，请重新翻译"
                        : "处理期间系统休眠，结果已保存至最近记录，未覆盖剪贴板"
                    self.overlay.showToast(message, duration: 4)
                } else if ClipboardPaster.copyToClipboard(text) {
                    self.overlay.showToast("\(action)完成并已复制")
                } else if temporary {
                    let message = "无法写入剪贴板，请重试翻译"
                    self.lastErrorText = message
                    self.overlay.showToast(message, isError: true, duration: 3.0)
                } else {
                    self.showPasteFailure()
                }
            } catch {
                guard self.activeSession?.id == id, !Task.isCancelled else { return }
                let message = "\(action)失败：\(error.localizedDescription)"
                self.lastErrorText = message
                self.overlay.showToast(message, isError: true, duration: 3.0)
            }
        }
    }

    @objc private func revealAudio(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @objc private func openAccessibility() {
        _ = ClipboardPaster.isAccessibilityTrusted(prompt: true)
        ClipboardPaster.openAccessibilitySettings()
    }

    @objc private func openVocabFile() {
        ensureDefaultVocabFile()
        NSWorkspace.shared.open(config.resolvedVocabURL)
    }

    @objc private func openConfigFile() {
        NSWorkspace.shared.open(EchoPaths.configFile)
    }

    @objc private func openConfigDirectory() {
        NSWorkspace.shared.open(EchoPaths.configDirectory)
    }

    @objc private func toggleHotkeyMode() {
        guard case .idle = state else { return }
        defer { updateStatusBarAppearance() }
        guard reloadConfig() else {
            overlay.showToast("读取配置失败，未覆盖 config.json", isError: true, duration: 2.5, source: .menu)
            return
        }
        let saveErrorPrefix = "保存热键模式失败："
        var updated = config
        updated.hotkeyMode = config.hotkeyMode == .hybrid ? .toggle : .hybrid
        do {
            try ConfigLoader.save(updated)
            appliedConfigDate = configModificationDate
            config = updated
            gestureMachine.mode = config.hotkeyMode
            if lastErrorText?.hasPrefix(saveErrorPrefix) == true { lastErrorText = nil }
        } catch {
            let message = saveErrorPrefix + error.localizedDescription
            lastErrorText = message
            overlay.showToast(message, isError: true, duration: 2.5, source: .menu)
        }
    }

    @objc private func toggleMuteBackgroundAudio() {
        guard reloadConfig() else {
            overlay.showToast("读取配置失败，未覆盖 config.json", isError: true, duration: 2.5, source: .menu)
            return
        }
        config.muteBackgroundAudio.toggle()
        if !config.muteBackgroundAudio {
            if let session = activeSession {
                restoreAudio(for: session)
            } else if !audioMuteController.restoreIfNeeded() {
                lastErrorText = Self.restoreWarning
                overlay.showToast(Self.restoreWarning, isError: true, duration: 4)
                updateStatusBarAppearance()
            }
        } else if case .recording = state {
            audioMuteController.muteForRecording(delayMs: 0)
        }
        do {
            try ConfigLoader.save(config)
        } catch {
            let message = "保存静音设置失败：\(error.localizedDescription)"
            lastErrorText = message
            overlay.showToast(message, isError: true, duration: 2.5, source: .menu)
        }
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let message = "开机自启设置失败（请将 Echo.app 放入 /Applications）"
            lastErrorText = message
            overlay.showToast(message, isError: true, duration: 3.0, source: .menu)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
