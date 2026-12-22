import EchoCore
import Foundation

/// Like NSPasteboard, preparing advances the count; a successful write does not.
@MainActor
private final class TestClipboard: ClipboardAccess {
    final class Item {
        var flavors: [(String, Data?)]
        init(_ flavors: [(String, Data?)] = []) { self.flavors = flavors }
    }

    let transient = Item([("text", Data([1]))])
    let external = Item([("text", Data([2]))])
    var storage: [Item]? = []
    var events: [String] = []
    var changeCount = 10
    var writeOK = true
    var restoreOK = true
    var copyOK = true
    var rejectType: String?
    var takeoverAt: String?

    func takeOver() {
        storage = [external]
        changeCount += 1
    }

    private func event(_ name: String) {
        events.append(name)
        if takeoverAt == name { takeOver() }
    }

    var items: [Item]? {
        event("snapshot")
        return storage
    }
    func types(of item: Item) -> [String] { item.flavors.map(\.0) }
    func data(for type: String, in item: Item) -> Data? {
        event("read:\(type)")
        return item.flavors.first { $0.0 == type }?.1
    }
    func makeItem() -> Item { Item() }
    func setData(_ data: Data, for type: String, on item: Item) -> Bool {
        event("set:\(type)")
        guard type != rejectType else { return false }
        item.flavors.append((type, data))
        return true
    }
    func prepareLocal() -> Int {
        storage = []
        changeCount += 1
        let prepared = changeCount
        event("prepare")
        return prepared
    }
    func write(_ items: [Item]) -> Bool {
        let isPaste = items.first === transient
        let ok = isPaste ? writeOK : restoreOK
        if ok { storage = items }
        event(isPaste ? "write" : "restore")
        return ok
    }
    func copy(_ text: String) -> Bool {
        changeCount += 1
        storage = copyOK ? [Item([("text", Data(text.utf8))])] : []
        event("copy")
        return copyOK
    }
    func paste(_ pids: [pid_t?] = [42, 42], using guardState: PasteGuard<TestClipboard>? = nil) -> PasteOutcome {
        var sequence = pids.makeIterator()
        return (guardState ?? PasteGuard(self)).commit(
            "result", transient: transient, expectedPID: 42,
            frontmostPID: {
                self.event("pid")
                if self.takeoverAt == "secondPID", self.events.filter({ $0 == "pid" }).count == 2 { self.takeOver() }
                return sequence.next() ?? nil
            }, post: { self.event("post") }
        )
    }
}

extension TestRunner {
    func clipboardTests() async {
        await runTest("pasteRechecksAppAfterSnapshotAndBeforePosting") {
            try await MainActor.run {
                @MainActor func simulate(_ pids: [pid_t?], writeOK: Bool = true, copyOK: Bool = true) -> (PasteOutcome, [String]) {
                    let board = TestClipboard()
                    board.writeOK = writeOK
                    board.copyOK = copyOK
                    let result = board.paste(pids)
                    return (result, board.events)
                }
                for changed: pid_t? in [nil, 43] {
                    let early = simulate([changed])
                    try expect(early.0 == .copiedDueToAppSwitch && early.1 == ["snapshot", "pid", "copy"],
                               "snapshot-time switch allowed a transient write or paste")
                    let late = simulate([42, changed])
                    try expect(late.0 == .copiedDueToAppSwitch && late.1 == ["snapshot", "pid", "prepare", "write", "pid", "copy"],
                               "write-time switch posted Cmd+V")
                }
                let failed = simulate([42], writeOK: false)
                try expect(failed.0 == .notPasted(.writeFailed) && !failed.1.contains("post"), "posted Cmd+V despite failed write")
                try expect(simulate([nil], copyOK: false).0 == .notPasted(.writeFailed), "copy failure reported as success")
                let ok = simulate([42, 42])
                try expect(ok.0 == .pasted && ok.1 == ["snapshot", "pid", "prepare", "write", "pid", "post"], "wrong paste order")
            }
        }

        await runTest("clipboardUnreadableIsNeverEmptyOrACopyFallback") {
            try await MainActor.run {
                let valid = TestClipboard.Item([("text", Data([3]))])
                let missing = TestClipboard.Item([("lazy", nil), ("virtual", nil)])
                for items: [TestClipboard.Item]? in [nil, [missing], [valid, missing], [TestClipboard.Item()]] {
                    let board = TestClipboard()
                    let state = PasteGuard(board)
                    board.storage = items
                    let result = board.paste([nil], using: state)
                    try expect(result == .notPasted(.unreadable) && state.generation == 0 && board.changeCount == 10,
                               "unreadable backup changed state or fell back to ordinary copy")
                    try expect(board.events.allSatisfy { $0 == "snapshot" || $0.hasPrefix("read:") },
                               "unreadable backup permitted a side effect")
                    try expect(state.restoreIfOwned(generation: 0) == .skipped, "unreadable backup scheduled restore")
                }
            }
        }

        await runTest("clipboardRestoresAllItemsInOrderIncludingEmptyDataAndSkipsMissingFlavor") {
            try await MainActor.run {
                let board = TestClipboard()
                board.storage = [.init([("rtf", Data([7])), ("lazy", nil), ("text", Data([8])), ("marker", Data())]),
                                 .init([("file", Data([9]))])]
                let state = PasteGuard(board)
                try expect(board.paste(using: state) == .pasted && board.storage?.first === board.transient,
                           "missing auxiliary flavor blocked paste")
                try expect(state.restoreIfOwned(generation: state.generation) == .restored, "restore failed")
                let saved = board.storage ?? []
                try expect(saved.count == 2 && saved[0].flavors.map(\.0) == ["rtf", "text", "marker"] &&
                           saved[0].flavors.map(\.1) == [Data([7]), Data([8]), Data()] &&
                           saved[1].flavors.map(\.0) == ["file"] && saved[1].flavors.first?.1 == Data([9]),
                           "lost data or changed item/flavor order")
                try expect(state.restoreIfOwned(generation: state.generation) == .skipped, "restore ran twice")
            }
        }

        await runTest("clipboardEmptyOriginalIsClearedEvenOnRollback") {
            try await MainActor.run {
                for written in [true, false] {
                    let board = TestClipboard()
                    let state = PasteGuard(board)
                    board.writeOK = written
                    try expect(board.paste(using: state) == (written ? .pasted : .notPasted(.writeFailed)), "wrong result")
                    try expect(state.restoreIfOwned(generation: state.generation) == (written ? .restored : .skipped),
                               "rollback left pending work")
                    try expect(board.storage?.isEmpty == true && board.events.last == "prepare" && board.changeCount == 12 &&
                               !board.events.contains("restore") && board.events.contains("post") == written,
                               "empty original left transient data or wrote an empty array")
                }
            }
        }

        await runTest("clipboardBackToBackReusesOriginalAndStaleTimerCannotConsumeNewRestore") {
            try await MainActor.run {
                let board = TestClipboard()
                let state = PasteGuard(board)
                board.storage = [.init([("text", Data([99]))])]
                try expect(board.paste(using: state) == .pasted, "first paste failed")
                let first = state.generation
                board.events = []
                try expect(board.paste(using: state) == .pasted && !board.events.contains("snapshot"), "reread transient")
                try expect(state.generation != first && state.restoreIfOwned(generation: first) == .skipped &&
                           board.storage?.first === board.transient, "old timer consumed new paste")
                try expect(state.restoreIfOwned(generation: state.generation) == .restored &&
                           board.storage?.first?.flavors.first?.1 == Data([99]), "did not restore initial original")
            }
        }

        await runTest("clipboardFailedSecondPasteRollsBackInitialSnapshotAndExpiresOldTimer") {
            try await MainActor.run {
                let board = TestClipboard()
                let state = PasteGuard(board)
                board.storage = [.init([("text", Data([99]))])]
                try expect(board.paste(using: state) == .pasted, "setup failed")
                let first = state.generation
                board.writeOK = false
                board.events = []
                try expect(board.paste(using: state) == .notPasted(.writeFailed) &&
                           board.events == ["pid", "prepare", "write", "set:text", "prepare", "restore"],
                           "failed second paste reread the transient, posted or skipped rollback")
                try expect(board.storage?.first?.flavors.first?.1 == Data([99]) &&
                           state.restoreIfOwned(generation: first) == .skipped &&
                           state.restoreIfOwned(generation: state.generation) == .skipped, "failed rollback isolation")
            }
        }

        await runTest("clipboardChangedOriginalRequiresFreshSnapshotAndUnreadableDoesNotInvalidate") {
            try await MainActor.run {
                let board = TestClipboard()
                let state = PasteGuard(board)
                try expect(board.paste(using: state) == .pasted, "setup failed")
                let first = state.generation
                board.takeOver()
                board.storage = nil
                board.events = []
                try expect(board.paste(using: state) == .notPasted(.unreadable) && state.generation == first &&
                           board.events == ["snapshot"], "unreadable snapshot cancelled previous state")
                board.storage = [board.external]
                try expect(board.paste(using: state) == .pasted && board.events.contains("read:text"), "reused stale snapshot")
                try expect(state.restoreIfOwned(generation: state.generation) == .restored &&
                           board.storage?.first?.flavors.first?.1 == Data([2]), "lost intervening copy")
            }
        }

        await runTest("clipboardOrdinaryCopyInvalidatesPendingEvenOnFailureAndPIDFallback") {
            try await MainActor.run {
                for ok in [true, false] {
                    for pids: [pid_t?] in [[], [nil], [42, 43]] {
                        let board = TestClipboard()
                        let state = PasteGuard(board)
                        try expect(board.paste(using: state) == .pasted, "setup failed")
                        let first = state.generation
                        board.copyOK = ok
                        board.events = []
                        if pids.isEmpty {
                            try expect(state.copy("result") == ok, "ordinary copy success mismatch")
                        } else {
                            try expect(board.paste(pids, using: state) == (ok ? .copiedDueToAppSwitch : .notPasted(.writeFailed)),
                                       "wrong PID fallback")
                        }
                        try expect(state.generation != first && state.restoreIfOwned(generation: first) == .skipped &&
                                   state.restoreIfOwned(generation: state.generation) == .skipped &&
                                   board.events.last == "copy" && !board.events.contains("post"), "stale restore or post after copy")
                        try expect(board.storage?.first?.flavors.first?.1 == (ok ? Data("result".utf8) : nil), "copy overwritten")
                    }
                }
            }
        }

        await runTest("clipboardTakeoverBlocksWriteRollbackPostAndPIDFallback") {
            try await MainActor.run {
                for when in ["read:text", "prepare", "write", "secondPID"] {
                    for written in [true, false] where written || when == "write" {
                        let board = TestClipboard()
                        let state = PasteGuard(board)
                        board.storage = [.init([("text", Data([3]))])]
                        board.takeoverAt = when
                        board.writeOK = written
                        let result = board.paste([42, when == "secondPID" ? nil : 42], using: state)
                        try expect(result == .notPasted(.clipboardChanged) && board.storage?.first === board.external &&
                                   !board.events.contains("post") && !board.events.contains("copy") && !board.events.contains("restore"),
                                   "overwrote another owner or posted after takeover at \(when)")
                        try expect(board.events.filter { $0 == "prepare" }.count == (when == "read:text" ? 0 : 1) &&
                                   state.restoreIfOwned(generation: state.generation) == .skipped,
                                   "prepared after snapshot race or registered a foreign change count")
                        if when == "write" || when == "prepare" {
                            try expect(board.events.last == when, "ownership check not immediate")
                        }
                    }
                }
            }
        }

        await runTest("clipboardRollbackAndDelayedRestoreReportSetDataAndWriteFailuresOnce") {
            try await MainActor.run {
                for delayed in [false, true] {
                    for fault in ["none", "set", "write"] {
                        let board = TestClipboard()
                        let state = PasteGuard(board)
                        board.storage = [.init([("text", Data([3]))]), .init([("image", Data([4]))])]
                        board.writeOK = delayed
                        board.rejectType = fault == "set" ? "image" : nil
                        board.restoreOK = fault != "write"
                        let outcome = board.paste(using: state)
                        let rollback: PasteOutcome = .notPasted(fault == "none" ? .writeFailed : .rollbackFailed)
                        try expect(outcome == (delayed ? .pasted : rollback) && board.events.contains("post") == delayed,
                                   "incorrect result or posted on rollback")
                        let status = state.restoreIfOwned(generation: state.generation)
                        try expect(status == (delayed ? (fault == "none" ? .restored : .failed) : .skipped),
                                   "restore failure not surfaced")
                        try expect(board.events.contains("set:image") && board.events.contains("restore") == (fault != "set"),
                                   "ignored a later setData failure or wrote partial items")
                        if fault == "none" {
                            try expect(board.storage?.count == 2 && board.storage?.last?.flavors.first?.1 == Data([4]),
                                       "rollback/restore lost the second item")
                        }
                        let events = board.events
                        try expect(state.restoreIfOwned(generation: state.generation) == .skipped && board.events == events,
                                   "retried a consumed restore")
                    }
                }
            }
        }

        await runTest("clipboardRestoreNeverOverwritesNewOwner") {
            try await MainActor.run {
                for when in ["before", "set:text", "prepare"] {
                    let board = TestClipboard()
                    let state = PasteGuard(board)
                    board.storage = [.init([("text", Data([3]))])]
                    try expect(board.paste(using: state) == .pasted, "setup failed")
                    board.events = []
                    if when == "before" { board.takeOver() } else { board.takeoverAt = when }
                    let result = state.restoreIfOwned(generation: state.generation)
                    try expect(result == (when == "before" ? .skipped : .failed) && board.storage?.first === board.external &&
                               !board.events.contains("restore"), "replaced new contents during restore")
                    try expect(state.restoreIfOwned(generation: state.generation) == .skipped, "foreign board still pending")
                }
            }
        }

        await runTest("clipboardProbeDiscardsStaleOrCancelledSessionBeforeSleepAndFocusChecks") {
            for input in [SecureInputState.secure, .notSecure, .unknown] {
                for (current, cancelled) in [(false, false), (true, true), (false, true)] {
                    var checks: [String] = []
                    func sleepCheck() -> Bool { checks.append("sleep"); return true }
                    func focusCheck() -> pid_t? { checks.append("focus"); return 43 }
                    let decision = PasteDecision.afterProbe(
                        input, targetPID: 42, isCurrent: current, cancelled: cancelled,
                        slept: sleepCheck(), frontmostPID: focusCheck()
                    )
                    try expect(decision == nil && checks.isEmpty, "obsolete task inspected or acted on a new session")
                }
            }
        }

        await runTest("clipboardProbeSleepAndPIDChangesOverrideSecureState") {
            for input in [SecureInputState.secure, .notSecure, .unknown] {
                for pid: pid_t? in [nil, 43, 42] {
                    var checks: [String] = []
                    func sleepCheck(_ slept: Bool) -> Bool { checks.append("sleep"); return slept }
                    func focusCheck() -> pid_t? { checks.append("focus"); return pid }
                    let slept = PasteDecision.afterProbe(
                        input, targetPID: 42, isCurrent: true, cancelled: false,
                        slept: sleepCheck(true), frontmostPID: focusCheck()
                    )
                    try expect(slept == .slept && checks == ["sleep"], "sleep must suppress both copy and paste")
                    checks.removeAll()
                    let decision = PasteDecision.afterProbe(
                        input, targetPID: 42, isCurrent: true, cancelled: false,
                        slept: sleepCheck(false), frontmostPID: focusCheck()
                    )
                    try expect(checks == ["sleep", "focus"], "missing or out-of-order post-probe checks")
                    if pid != 42 {
                        try expect(decision == .copyAfterSwitch, "stale focus result overrode PID fallback")
                    } else if input == .secure {
                        try expect(decision == .secureInput, "confirmed password field permitted clipboard access")
                    } else {
                        try expect(decision == .paste(42), "unknown or non-secure input blocked normal paste")
                    }
                }
            }
        }

        await runTest("clipboardProtectionMessagesPreserveWarningsAndLatencyStatus") {
            let messages: [(PasteIssue, String)] = [
                (.secureInput, "当前为密码输入框，未粘贴，结果已保存至最近记录"),
                (.unreadable, "无法备份当前剪贴板，未自动粘贴，结果已保存至最近记录"),
                (.clipboardChanged, "剪贴板已变化，未自动粘贴，结果已保存至最近记录"),
                (.writeFailed, "无法写入剪贴板或发送粘贴快捷键，请从最近记录复制"),
                (.rollbackFailed, "写入剪贴板失败，未能恢复原剪贴板，结果已保存至最近记录")
            ]
            for fallback in [true, false] {
                for asr: String? in [nil, "转写可能不完整"] {
                    let warning = PasteOutcome.warning(usedRawFallback: fallback, asrWarning: asr)
                    let prefix = (fallback ? "润色失败，已回退 ASR 原文。" : "") + (asr == nil ? "" : "转写可能不完整。")
                    try expect((warning == nil) == prefix.isEmpty, "spurious or missing warning")
                    for (issue, message) in messages {
                        try expect(issue.message(warning: warning) == prefix + message, "warning lost or reordered")
                        let failed = issue == .writeFailed || issue == .rollbackFailed
                        try expect(issue.isFailure == failed, "wrong persistent failure classification for \(issue)")
                        try expect(issue.isErrorToast(warning: warning) == (failed || fallback || asr != nil),
                                   "protective skip raised a false alarm or hid an existing warning")
                        try expect(PasteOutcome.notPasted(issue).logStatus(usedRawFallback: fallback) ==
                                   (failed ? .failed : (fallback ? .fallback : .ok)), "wrong latency status")
                    }
                }
            }
            let latency = RecordingLatency()
            let record = latency.finish(PasteOutcome.pasted.logStatus(usedRawFallback: false))
            try expect(record != nil && latency.finish(.failed) == nil, "late failure rewrote sealed latency")
            try expect(OverlayMode.hidden.allowsToast(from: .clipboardRestore), "idle failure notice suppressed")
            for mode in [OverlayMode.recording, .polishing, .toast(message: "新提示", isError: false),
                         .toast(message: "已有告警", isError: true)] {
                try expect(!mode.allowsToast(from: .clipboardRestore), "late failure replaced current overlay")
            }
        }
    }
}
