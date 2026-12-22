import AppKit
import EchoCore
import Foundation
import ServiceManagement

extension EchoAppDelegate {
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

    @objc private func startDefaultRecording() {
        guard case .idle = state, configurationReady() else { return }
        startRecording(outputMode: defaultOutputMode)
    }

    @objc private func startTranslationRecording() {
        guard case .idle = state, configurationReady() else { return }
        startRecording(outputMode: .translateToEnglish)
    }

    @objc private func stopFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        stopAndPolish(sessionID: id, reason: .manual)
    }

    @objc private func cancelFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, activeSession?.id == id else { return }
        cancelActiveSession()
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

    private func applyMenuToggle(_ toggle: MenuConfigToggle) -> Bool {
        let idle = state == .idle
        do {
            guard let updated = try toggle.apply(current: config, isIdle: idle, reloadConfig: {
                reloadConfig() ? config : nil
            }) else { return false }
            if idle { appliedConfigDate = configModificationDate }
            config = updated
            if lastErrorText?.hasPrefix(toggle.saveErrorPrefix) == true { lastErrorText = nil }
            return true
        } catch {
            let message: String
            switch error {
            case .read:
                message = "读取配置失败，未覆盖 config.json"
            case .save(let cause):
                message = toggle.saveErrorPrefix + cause.localizedDescription
                lastErrorText = message
            }
            overlay.showToast(message, isError: true, duration: 2.5, source: .menu)
            return false
        }
    }

    @objc private func toggleHotkeyMode() {
        defer { updateStatusBarAppearance() }
        guard applyMenuToggle(.hotkeyMode) else { return }
        gestureMachine.mode = config.hotkeyMode
    }

    @objc private func toggleMuteBackgroundAudio() {
        defer { updateStatusBarAppearance() }
        guard applyMenuToggle(.muteBackgroundAudio) else { return }
        if !config.muteBackgroundAudio {
            if let session = activeSession {
                restoreAudio(for: session)
            } else if !audioMuteController.restoreIfNeeded() {
                lastErrorText = Self.restoreWarning
                overlay.showToast(Self.restoreWarning, isError: true, duration: 4)
            }
        } else if case .recording = state {
            audioMuteController.muteForRecording(delayMs: 0)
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
