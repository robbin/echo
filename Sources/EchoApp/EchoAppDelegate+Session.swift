import AppKit
import EchoCore
import Foundation

extension EchoAppDelegate {
    // MARK: - Recording Lifecycle

    func beginSession(_ session: ActiveSession, state: AppState) {
        activeSession = session
        self.state = state
        overlay.model.audioWarning = nil
        lastErrorText = nil
        let id = session.id
        let cancel: @MainActor () -> Void = { [weak self] in
            guard let self, self.activeSession?.id == id else { return }
            self.cancelActiveSession()
        }
        overlay.model.onCancel = cancel
        session.escapeRegistered = hotkeyManager.registerCancelEscape(onCancel: cancel)
        updateStatusBarAppearance()
    }

    func endSession(_ session: ActiveSession) {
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

    func restoreAudio(for session: ActiveSession) {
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

    func configurationReady() -> Bool {
        guard reloadConfig() else {
            updateStatusBarAppearance()
            overlay.showToast(configError ?? "配置读取失败", isError: true, duration: 3.5)
            return false
        }
        return true
    }

    func handleHotkey(_ key: NormalizedHotkey, kind: HotkeyEventKind, at time: UInt64) {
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

    func translationReady(_ llm: LLMConfig) -> Bool {
        guard let error = llm.translationReadinessError() else { return true }
        lastErrorText = error.localizedDescription
        updateStatusBarAppearance()
        overlay.showToast(error.localizedDescription, isError: true, duration: 3.5)
        return false
    }

    func startRecording(outputMode: OutputMode) {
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

    func stopAndPolish(sessionID id: UUID, reason requested: StopReason) {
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

    func copyText(_ text: String, message: String, warning: String? = nil, source: ToastSource = .session) {
        guard ClipboardPaster.copyToClipboard(text) else {
            showPasteFailure(warning: warning, source: source)
            return
        }
        showCopyNotice(message, warning: warning, source: source)
    }

    func showPasteFailure(_ issue: PasteIssue = .writeFailed, warning: String? = nil,
                                  source: ToastSource = .session) {
        let message = issue.message(warning: warning)
        if issue.isFailure { lastErrorText = message }
        overlay.showToast(message, isError: issue.isErrorToast(warning: warning), duration: 3.5, source: source)
        updateStatusBarAppearance()
    }

    func cancelActiveSession() {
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

    func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }
}
