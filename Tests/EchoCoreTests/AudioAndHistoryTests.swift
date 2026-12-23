import EchoCore
import Foundation

extension TestRunner {
    func audioAndHistoryTests() async {
        await runTest("rmsHandlesOddOffsetAndTrailingByte") {
            let aligned = Data(repeating: 0x08, count: 128)
            let sliced = (Data([0]) + aligned + Data([0x7f])).dropFirst()
            let level = AudioFormat.rmsLevel(pcm16Data: aligned)
            try expect(sliced.startIndex == 1 && level > 0 && level < 1, "invalid PCM fixture")
            try expect(AudioFormat.rmsLevel(pcm16Data: sliced) == level, "misaligned RMS or partial sample read")
        }

        await runTest("historyOutputModePreservesFutureValuesAndDetectsStaleSnapshots") {
            let dir = root.appendingPathComponent("history-modes")
            let file = dir.appendingPathComponent("entries.jsonl")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let future = #"{"id":"future","createdAt":"2026-01-01T00:00:00Z","durationSeconds":1,"rawText":"原文","status":"raw_saved","outputMode":"future_mode"}"#
            try Data((future + "\n").utf8).write(to: file)
            func open() -> HistoryStore { HistoryStore(fileURL: file, recordingsDir: dir) }
            let store = open()
            guard let unknown = store.recent().first else { throw TestFailure(description: "future row discarded") }
            try expect(unknown.outputMode == nil && unknown.hasUnknownOutputMode, "future mode treated as legacy")
            let legacy = HistoryEntry(id: "legacy", createdAt: unknown.createdAt.addingTimeInterval(1), rawText: "旧稿")
            try store.upsert(legacy)
            for (index, mode) in [OutputMode.polish, .translateToEnglish].enumerated() {
                let date = legacy.createdAt.addingTimeInterval(Double(index + 1))
                try store.upsert(HistoryEntry(id: mode.rawValue, createdAt: date, rawText: "口述", outputMode: mode))
            }
            let reloaded = open().recent()
            try expect(reloaded.map(\.id) == ["translate_to_english", "polish", "legacy", "future"], "lost history rows")
            try expect(reloaded.map(\.outputMode) == [.translateToEnglish, .polish, nil, nil] &&
                       reloaded.map(\.hasUnknownOutputMode) == [false, false, false, true], "mode round-trip failed")
            let jsonl = try String(contentsOf: file, encoding: .utf8)
            try expect(jsonl.contains("future_mode") && !jsonl.contains("rawOutputMode"), "future mode was rewritten")

            var overwrite = unknown
            overwrite.outputMode = .translateToEnglish
            overwrite.status = .completed
            overwrite.polishedText = "Unexpected"
            try expect(try store.commit(overwrite, replacing: unknown) == unknown, "known mode replaced future row")
            for current in [unknown, reloaded[0]] {
                var stale = current
                stale.outputMode = nil
                var proposed = stale
                proposed.status = .polishFailed
                let winner = try store.commit(proposed, replacing: stale)
                try expect(winner == current, "snapshot check ignored a mode-only difference")
            }
        }

        await runTest("historyOnlySameModeSuccessMayReplaceProtectedSnapshots") {
            let file = root.appendingPathComponent("mode-competition/entries.jsonl")
            func open() -> HistoryStore { HistoryStore(fileURL: file, recordingsDir: root) }
            for mode in [OutputMode.polish, .translateToEnglish] {
                let first = open()
                let draft = HistoryEntry(rawText: "原文", outputMode: mode)
                try first.upsert(draft)
                let second = open()
                var failed = draft
                failed.status = .polishFailed
                failed.errorMessage = "timeout"
                try second.upsert(failed)
                let other: OutputMode = mode == .polish ? .translateToEnglish : .polish
                var late = draft
                late.outputMode = other
                late.status = .completed
                late.polishedText = "other mode"
                let before = try Data(contentsOf: file)
                let refused = try first.commit(late, replacing: draft)
                try expect(refused.status == .polishFailed && refused.outputMode == mode, "stale cross-mode success won")
                try expect(try Data(contentsOf: file) == before, "stale cross-mode result rewrote history")

                // Explicit polish and a legacy nil mode are the same language.
                var same = late
                same.outputMode = mode == .polish ? nil : mode
                same.polishedText = "winner"
                let winner = try first.commit(same, replacing: draft)
                try expect(winner.effectiveOutputMode == mode && winner.preferredText == "winner",
                           "same-mode success could not supersede a failure")
                let success = try Data(contentsOf: file)
                let current = try second.commit(late, replacing: winner)
                try expect(current.preferredText == "winner" && current.effectiveOutputMode == mode,
                           "even a fresh cross-mode proposal must not replace successful text")
                try expect(try Data(contentsOf: file) == success, "successful draft changed on disk")
            }
        }

        await runTest("audioWAVRoundTripAndRMS") {
            let wavURL = root.appendingPathComponent("sample.wav")
            var pcm = Data()
            for i in 0..<1600 {
                let sample = Int16(sin(Double(i) * 0.1) * 10000).littleEndian
                withUnsafeBytes(of: sample) { pcm.append(contentsOf: $0) }
            }

            let writer = try WAVWriter(url: wavURL)
            writer.append(pcm.prefix(1600))
            writer.append(pcm.dropFirst(1600))
            try writer.close()
            try writer.close()
            let mode = try FileManager.default.attributesOfItem(atPath: wavURL.path)[.posixPermissions] as? Int
            try expect(mode == 0o600, "WAV must be private")

            let readBack = try AudioFormat.readPCM16(from: wavURL)
            try expect(readBack == pcm, "WAV roundtrip PCM mismatch")
            try expect(AudioFormat.rmsLevel(pcm16Data: readBack) > 0.2, "expected non-trivial RMS level")
            try expect(AudioFormat.rmsLevel(pcm16Data: Data(repeating: 0, count: 320)) == 0, "silence RMS should be 0")
        }

        await runTest("audioWAVRejectsInvalidHeader") {
            let badURL = root.appendingPathComponent("bad.wav")
            try Data("not a wav".utf8).write(to: badURL)

            var threw = false
            do {
                _ = try AudioFormat.readPCM16(from: badURL)
            } catch {
                threw = true
            }
            try expect(threw, "expected invalid WAV to throw")
        }

        await runTest("historyStoreUpsertAndPrune") {
            let tmpDir = root.appendingPathComponent("history-prune")
            let histFile = tmpDir.appendingPathComponent("entries.jsonl")
            let recDir = tmpDir.appendingPathComponent("recordings")
            try FileManager.default.createDirectory(at: recDir, withIntermediateDirectories: true)

            let wav1 = recDir.appendingPathComponent("old.wav")
            let wav2 = recDir.appendingPathComponent("new.wav")
            try Data("a".utf8).write(to: wav1)
            try Data("b".utf8).write(to: wav2)
            let older = Date(timeIntervalSince1970: 1_700_000_000)
            try FileManager.default.setAttributes([.modificationDate: older], ofItemAtPath: wav1.path)
            try FileManager.default.setAttributes([.modificationDate: older.addingTimeInterval(60)], ofItemAtPath: wav2.path)

            let store = HistoryStore(fileURL: histFile, recordingsDir: recDir, limit: 2, keepRecordings: 1)
            let e1 = HistoryEntry(id: "1", rawText: "原文1", status: .rawSaved)
            try store.upsert(e1)
            var e1Updated = e1
            e1Updated.polishedText = "整理1"
            e1Updated.status = .completed
            try store.upsert(e1Updated)

            try store.upsert(HistoryEntry(id: "2", rawText: "原文2", polishedText: "整理2", status: .completed))
            try store.upsert(HistoryEntry(id: "3", rawText: "原文3", polishedText: "整理3", status: .completed))

            let reloaded = HistoryStore(fileURL: histFile, recordingsDir: recDir, limit: 2, keepRecordings: 1)
            try expect(reloaded.recent().count == 2, "expected 2 entries")
            try expect(reloaded.recent(limit: 1).count == 1, "expected 1 sliced entry")
            try expect(reloaded.recent(limit: 1).first?.id == "3", "expected newest entry in slice")
            try expect(reloaded.recent(limit: 0).isEmpty, "zero limit should return empty array")
            try expect(reloaded.recent(limit: 10).count == 2, "limit above store cap should clamp")
            try expect(reloaded.recent().first?.id == "3", "expected newest entry first")
            try expect(FileManager.default.fileExists(atPath: wav2.path), "newest wav should remain")
            try expect(!FileManager.default.fileExists(atPath: wav1.path), "oldest wav should be pruned")
        }

        await runTest("wavCreationAndIOFailures") {
            let url = root.appendingPathComponent("existing.wav")
            let original = Data(repeating: 1, count: 44)
            try original.write(to: url)
            do {
                _ = try WAVWriter(url: url)
                throw TestFailure(description: "overwrote an existing file")
            } catch let error as AudioError {
                try expect(error.localizedDescription.contains("录音文件读写失败：创建 WAV 失败"), "missing exclusive-create error")
            }
            try expect(try Data(contentsOf: url) == original, "existing recording was modified")

            // Read-only descriptors fail deterministically even when the test runs as an admin.
            let writer = WAVWriter(url: url, handle: try FileHandle(forReadingFrom: url))
            writer.append(Data([1, 2]))
            try expect(writer.durationSeconds == 0, "failed write counted toward duration")
            for _ in 0..<2 {
                do {
                    try writer.close()
                    throw TestFailure(description: "previous write failure was lost")
                } catch AudioError.ioFailed(let reason) {
                    try expect(reason.contains("追加"), "expected the first I/O failure")
                }
            }
            let cannotFinalize = WAVWriter(url: url, handle: try FileHandle(forReadingFrom: url))
            do {
                try cannotFinalize.close()
                throw TestFailure(description: "header rewrite failure was ignored")
            } catch AudioError.ioFailed(let reason) {
                try expect(reason.contains("回写"), "missing finalization error")
            }
        }

        await runTest("pcmAndWAVValidation") {
            let pcm = Data([1, 2, 3, 4])
            let raw = root.appendingPathComponent("sample.pcm")
            let wav = root.appendingPathComponent("invalid.wav")
            try pcm.write(to: raw)
            try expect(try AudioFormat.readPCM16(from: raw) == pcm, "PCM bytes changed")
            let otherRate = AudioFormat.makeWAVHeader(dataByteCount: 4, sampleRate: 44_100)
            try (otherRate + pcm).write(to: wav)
            do {
                _ = try AudioFormat.readPCM16(from: wav)
                throw TestFailure(description: "accepted 44.1 kHz")
            } catch let error as AudioError {
                try expect(error.localizedDescription.contains("不支持的音频格式") &&
                           error.localizedDescription.contains("rate=44100"), "missing rejected sample rate")
            }

            var badChunk = AudioFormat.makeWAVHeader(dataByteCount: 4) + pcm
            badChunk[40] = 8
            for (url, data) in [
                (raw, Data([1])),
                (wav, AudioFormat.makeWAVHeader(dataByteCount: 8) + pcm),
                (wav, badChunk),
                (wav, AudioFormat.makeWAVHeader(dataByteCount: 3) + Data([1, 2, 3])),
                (wav, AudioFormat.makeWAVHeader(dataByteCount: 0) + pcm)
            ] {
                try data.write(to: url)
                do {
                    _ = try AudioFormat.readPCM16(from: url)
                    throw TestFailure(description: "accepted corrupt or unfinalized audio")
                } catch AudioError.corruptedWAV {}
            }
            try expect(try AudioFormat.readPCM16AllowingUnfinalizedHeader(from: wav) == pcm, "lost recoverable PCM")
            try (AudioFormat.makeWAVHeader(dataByteCount: 6) + pcm).write(to: wav)
            do {
                _ = try AudioFormat.readPCM16AllowingUnfinalizedHeader(from: wav)
                throw TestFailure(description: "recovery accepted a truncated finalized WAV")
            } catch AudioError.corruptedWAV {}
        }

        await runTest("wavChunkOrderPaddingAndDiagnostics") {
            let url = root.appendingPathComponent("chunks.wav")
            let pcm = Data([1, 2])
            let valid = AudioFormat.makeWAVHeader(dataByteCount: 2) + pcm
            var padded = valid
            // Unknown odd-sized metadata needs a padding byte before the next chunk.
            padded.insert(contentsOf: [0xFF, 0x00, 0x00, 0x00, 1, 0, 0, 0, 42, 0], at: 12)
            padded[4] += 10
            try padded.write(to: url)
            try expect(try AudioFormat.readPCM16(from: url) == pcm, "metadata padding shifted PCM")

            var shortFormat = valid
            shortFormat[16] = 14
            var unordered = valid
            unordered.replaceSubrange(12..<16, with: "JUNK".utf8)
            var missingData = valid
            missingData.replaceSubrange(36..<40, with: "JUNK".utf8)
            for (bytes, message) in [
                (shortFormat, "音频数据损坏：fmt 区块过短"),
                (unordered, "无效 WAV 文件：data 区块出现在 fmt 之前"),
                (missingData, "无效 WAV 文件：未找到 data 区块")
            ] {
                try bytes.write(to: url)
                do {
                    _ = try AudioFormat.readPCM16(from: url)
                    throw TestFailure(description: "accepted malformed chunk structure")
                } catch let error as AudioError {
                    try expect(error.localizedDescription == message, "incorrect WAV diagnosis")
                }
            }
        }

        await runTest("historyDiskRoundTripAndDamagedLines") {
            let file = root.appendingPathComponent("history-test/entries.jsonl")
            let recordings = root.appendingPathComponent("history-test/wav")
            let store = HistoryStore(fileURL: file, recordingsDir: recordings)
            let entry = HistoryEntry(rawText: "原文", polishedText: "第一行\n第二行", status: .completed)
            try expect(entry.preferredText == "第一行\n第二行" && entry.preview == "第一行 第二行", "wrong preview")
            let raw = String(repeating: "字", count: 37)
            let unpolished = HistoryEntry(rawText: raw, polishedText: "  ")
            try expect(unpolished.preferredText == raw && unpolished.preview == String(raw.prefix(36)) + "…", "raw fallback")
            try store.upsert(entry)
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            try expect(mode == 0o600, "history must be private")
            let bytes = try Data(contentsOf: file)
            try (Data([0xff, 0x0A]) + bytes + Data("{broken}\n".utf8)).write(to: file)
            let reopened = HistoryStore(fileURL: file, recordingsDir: recordings)
            try expect(reopened.recent().map(\.id) == [entry.id], "damaged lines hid valid history")
        }

        await runTest("historyArchivesUnreadableBytesOnlyOnRewrite") {
            let dir = root.appendingPathComponent("history-recovery")
            let file = dir.appendingPathComponent("entries.jsonl")
            let archive = dir.appendingPathComponent("entries.unreadable.jsonl")
            func open() -> HistoryStore { HistoryStore(fileURL: file, recordingsDir: dir) }
            try open().upsert(HistoryEntry(id: "old", createdAt: Date(timeIntervalSince1970: 100), rawText: "旧稿"))
            let valid = try Data(contentsOf: file)
            let future = #"{"id":"future","createdAt":"2026-01-01T00:00:00Z","durationSeconds":1,"rawText":"未来","status":"future_status"}"#
            let broken = Data(" {bad JSON} \r\n".utf8) + Data([0xff, 0x80, 0x0A])
            var corruptField = Data(valid.dropLast(2)) // Remove the closing brace and newline.
            corruptField.append(Data(",\"unknown\":\"".utf8))
            corruptField.append(0xff)
            corruptField.append(Data("\"}\n".utf8))
            let input = broken + valid + corruptField + Data((" \t\r\n\n" + future).utf8)
            try input.write(to: file)
            let store = open()
            try expect(store.recent().map(\.id) == ["old"], "valid entry hidden by damaged lines")
            try expect(!FileManager.default.fileExists(atPath: archive.path), "read unexpectedly created archive")
            try expect(try Data(contentsOf: file) == input, "read modified original bytes")
            try store.upsert(HistoryEntry(id: "new", rawText: "新稿"))
            let expected = broken + corruptField + Data((future + "\n").utf8)
            try expect(try Data(contentsOf: archive) == expected, "lost or normalized recovery bytes")
            let mode = try FileManager.default.attributesOfItem(atPath: archive.path)[.posixPermissions] as? Int
            try expect(mode == 0o600, "recovery file must be private")
            try expect(try Data(contentsOf: file).split(separator: 0x0A).count == 2, "invalid rows left in history")
            try expect(open().recent().map(\.id) == ["new", "old"], "valid entries lost on reopen")
        }

        await runTest("historyRecoveryKeepsLatestRowsAcrossLockedReloads") {
            let dir = root.appendingPathComponent("history-recovery-limit")
            let file = dir.appendingPathComponent("entries.jsonl")
            let archive = dir.appendingPathComponent("entries.unreadable.jsonl")
            let store = HistoryStore(fileURL: file, recordingsDir: dir, limit: 2)
            try store.upsert(HistoryEntry(rawText: "原文"))
            for i in 1...3 {
                try (Data(contentsOf: file) + Data("broken-\(i)\n".utf8)).write(to: file)
                try store.upsert(HistoryEntry(rawText: "新增"))
            }
            try expect(try Data(contentsOf: archive) == Data("broken-2\nbroken-3\n".utf8), "wrong recovery order or cap")
        }

        for (limit, batch) in [(2, "B\n"), (3, "B\nC\n")] {
            await runTest("historyRecoveryRetriesPublishedBatchLimit\(limit)") {
                let dir = root.appendingPathComponent("history-retry-\(limit)")
                let file = dir.appendingPathComponent("entries.jsonl")
                let archive = dir.appendingPathComponent("entries.unreadable.jsonl")
                let fm = FileManager.default
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                // Simulate interruption after the archive rename but before the history rename.
                let published = Data(("A\n" + batch).utf8)
                try published.write(to: archive)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
                let inode = try fm.attributesOfItem(atPath: archive.path)[.systemFileNumber] as? NSNumber
                try Data(batch.utf8).write(to: file)
                func open() -> HistoryStore { HistoryStore(fileURL: file, recordingsDir: dir, limit: limit) }
                let entry = HistoryEntry(rawText: "新稿")
                try open().upsert(entry)
                try expect(try Data(contentsOf: archive) == published, "retry evicted earlier recovery data")
                let attrs = try fm.attributesOfItem(atPath: archive.path)
                try expect(attrs[.posixPermissions] as? Int == 0o600, "retry changed recovery permissions")
                try expect(inode != nil && attrs[.systemFileNumber] as? NSNumber == inode, "retry rewrote archive")
                try expect(try Data(contentsOf: file).split(separator: 0x0A).count == 1, "bad rows left after retry")
                let store = open()
                try expect(store.recent().map(\.id) == [entry.id], "retry lost new history entry")

                try (Data(contentsOf: file) + Data("D\n".utf8)).write(to: file)
                try store.commit(entry, replacing: entry)
                try expect(try Data(contentsOf: archive) == Data((batch + "D\n").utf8), "new bad row not appended")
                if limit == 3 {
                    store.updateRetention(limit: 2, keepRecordings: 0)
                    try (Data(contentsOf: file) + Data("D\n".utf8)).write(to: file)
                    try store.upsert(entry)
                    try expect(try Data(contentsOf: archive) == Data("C\nD\n".utf8), "retry ignored reduced limit")
                }
            }
        }

        await runTest("historyUnsafeRecoveryTargetRollsBackPromotion") {
            let fm = FileManager.default
            for kind in ["symlink", "directory"] {
                let dir = root.appendingPathComponent("history-unsafe-" + kind)
                let pending = dir.appendingPathComponent("pending")
                try fm.createDirectory(at: pending, withIntermediateDirectories: true)
                let file = dir.appendingPathComponent("entries.jsonl")
                let archive = dir.appendingPathComponent("entries.unreadable.jsonl")
                let sentinel = dir.appendingPathComponent("untouched")
                try Data([1]).write(to: sentinel)
                if kind == "symlink" {
                    try fm.createSymbolicLink(at: archive, withDestinationURL: sentinel)
                } else {
                    try fm.createDirectory(at: archive, withIntermediateDirectories: false)
                }
                let wav = pending.appendingPathComponent("draft.wav")
                try Data([7, 8]).write(to: wav)
                let store = HistoryStore(fileURL: file, recordingsDir: dir)
                var entry = HistoryEntry(id: "draft", rawText: "原文", audioPath: wav.path)
                try store.upsert(entry)
                let input = try Data(contentsOf: file) + Data([0xff, 0x0A])
                try input.write(to: file)
                entry.status = .completed
                do {
                    try store.commit(entry)
                    throw TestFailure(description: "accepted unsafe recovery target")
                } catch CocoaError.fileWriteInvalidFileName {}
                try expect(try Data(contentsOf: file) == input, "history overwritten after recovery failure")
                try expect(try Data(contentsOf: sentinel) == Data([1]), "wrote through recovery link")
                try expect(try Data(contentsOf: wav) == Data([7, 8]), "failed to roll back WAV")
                try expect(!fm.fileExists(atPath: dir.appendingPathComponent("draft.wav").path), "left promoted WAV")
                try expect(!fm.fileExists(atPath: pending.appendingPathComponent(".promoting").path), "stale marker")
                try expect(store.recent().first?.status == .rawSaved, "published failed commit")
            }
        }

        await runTest("historyPagesClampCountsAndRetainSnapshots") {
            let dir = root.appendingPathComponent("pages")
            let store = HistoryStore(fileURL: dir.appendingPathComponent("entries.jsonl"), recordingsDir: dir)
            try expect(store.recentPage(limit: 20).totalCount == 0, "empty store reported entries")
            for i in 0..<23 {
                let date = Date(timeIntervalSince1970: 1_700_000_000 + Double(i))
                try store.upsert(HistoryEntry(id: String(i), createdAt: date, rawText: "记录"))
            }
            let page = store.recentPage(limit: 20)
            try expect(page.items.count == 20 && page.totalCount == 23, "menu page lost the total")
            try expect(page.items.first?.id == "22" && page.items.last?.id == "3", "wrong page order")
            for size in [-1, 0] {
                let empty = store.recentPage(limit: size)
                try expect(empty.items.isEmpty && empty.totalCount == 23, "bad empty page")
            }
            store.updateRetention(limit: 3, keepRecordings: 0)
            let capped = store.recentPage(limit: .max)
            try expect(capped.totalCount == 3 && capped.items == store.recent(), "retention not reflected in page")
            try expect(page.items.count == 20 && page.totalCount == 23, "previous snapshot mutated")
        }

        await runTest("historyReadsDoNotWaitForBlockedDiskWriter") {
            let dir = root.appendingPathComponent("blocked-writer")
            let file = dir.appendingPathComponent("entries.jsonl")
            let store = HistoryStore(fileURL: file, recordingsDir: dir)
            let old = HistoryEntry(rawText: "已发布")
            try store.upsert(old)
            let fd = open(file.appendingPathExtension("lock").path, O_RDWR | O_CLOEXEC)
            guard fd >= 0 else { throw TestFailure(description: "missing writer lock") }
            defer { close(fd) }
            try expect(flock(fd, LOCK_EX | LOCK_NB) == 0, "cannot hold sibling lock")

            let started = Flag()
            let committed = Flag()
            let read = Flag()
            let new = HistoryEntry(rawText: "写入中")
            DispatchQueue.global().async {
                let result = try? store.commit(new, beforeFileLock: { started.set() })
                if result?.id == new.id { committed.set() }
            }
            try await eventually("writer did not enter the transaction") { started.isSet }
            DispatchQueue.global().async {
                store.updateRetention(limit: 2, keepRecordings: 0)
                let page = store.recentPage(limit: 20)
                if page.totalCount == 1 && page.items.map(\.id) == [old.id] && store.recent().first?.id == old.id {
                    read.set()
                }
            }
            try await eventually("read blocked by writer or saw an uncommitted entry") { read.isSet }
            try expect(!committed.isSet, "writer bypassed flock")
            try expect(flock(fd, LOCK_UN) == 0, "failed to release sibling lock")
            try await eventually("writer failed after release") { committed.isSet }
            let latest = store.recentPage(limit: 1)
            try expect(latest.totalCount == 2 && latest.items.first?.id == new.id, "commit not published atomically")
        }

        await runTest("historyWritersMergeUnderPrivateSiblingLock") {
            let dir = root.appendingPathComponent("writers")
            let file = dir.appendingPathComponent("entries.jsonl")
            func openStore() -> HistoryStore { HistoryStore(fileURL: file, recordingsDir: dir) }
            let first = openStore()
            let other = openStore()
            var draft = HistoryEntry(rawText: "原文")
            try first.upsert(draft)
            let stale = openStore()
            let second = HistoryEntry(rawText: "来自另一个进程")
            try other.upsert(second)
            let old = draft
            draft.status = .completed
            draft.polishedText = "已整理"
            try first.upsert(draft)
            try stale.upsert(old)
            let disk = openStore().recent()
            try expect(Set(disk.map(\.id)) == [second.id, draft.id], "stale writer lost another process's record")
            try expect(disk.first { $0.id == draft.id }?.preferredText == "已整理", "stale draft replaced success")
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path + ".lock")
            try expect(attrs[.posixPermissions] as? Int == 0o600, "insecure history lock")
            let stores = (0..<8).map { _ in openStore() }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (i, store) in stores.enumerated() {
                    group.addTask { try store.upsert(HistoryEntry(id: "concurrent-\(i)", rawText: "并发")) }
                }
                try await group.waitForAll()
            }
            try expect(openStore().recent().count == 10, "concurrent writers lost entries")
        }

        await runTest("historyReversesUncommittedPromotionBeforePruning") {
            let dir = root.appendingPathComponent("interrupted-move")
            let pending = dir.appendingPathComponent("pending")
            let file = dir.appendingPathComponent("entries.jsonl")
            try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
            let id = UUID().uuidString
            let src = pending.appendingPathComponent(id + ".wav")
            let dst = dir.appendingPathComponent(id + ".wav")
            let marker = pending.appendingPathComponent(".promoting")
            let pcm = Data([3, 0])
            let writer = try WAVWriter(url: src)
            writer.append(pcm)
            try writer.close()
            let draft = HistoryEntry(id: id, rawText: "原文", audioPath: src.path)
            let store = HistoryStore(fileURL: file, recordingsDir: dir, keepRecordings: 0)
            try store.upsert(draft)
            var invalid = draft
            invalid.status = .completed
            invalid.durationSeconds = .nan
            do {
                try store.upsert(invalid)
                throw TestFailure(description: "accepted invalid duration")
            } catch is EncodingError {}
            try expect(try AudioFormat.readPCM16(from: src) == pcm, "failed commit did not roll back move")
            // Reproduce a crash after rename but before the atomic history replacement.
            try Data(id.utf8).write(to: marker)
            try FileManager.default.moveItem(at: src, to: dst)
            let reopened = HistoryStore(fileURL: file, recordingsDir: dir, limit: 1, keepRecordings: 0)
            try reopened.upsert(HistoryEntry(rawText: "下一条"))
            try expect(try AudioFormat.readPCM16(from: src) == pcm, "pruned uncommitted promotion")
            try expect(!FileManager.default.fileExists(atPath: marker.path), "promotion journal left active")
        }

        await runTest("historyProtectsLegacyWAVWarningsAndInterruptedPromotion") {
            let dir = root.appendingPathComponent("audio-warning")
            let pending = dir.appendingPathComponent("pending")
            let file = dir.appendingPathComponent("entries.jsonl")
            try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
            let store = HistoryStore(fileURL: file, recordingsDir: dir, keepRecordings: 0)
            let old = HistoryEntry(rawText: "旧原文", errorMessage: "录音文件读写失败：回写失败")
            try store.upsert(old)
            let reopened = HistoryStore(fileURL: file, recordingsDir: dir, keepRecordings: 0)
            try expect(reopened.recent().first?.audioWarning == old.errorMessage, "lost legacy close failure")

            let id = UUID().uuidString
            let wav = dir.appendingPathComponent(id + ".wav")
            let bytes = Data([9, 8])
            try bytes.write(to: wav)
            var warned = HistoryEntry(id: id, rawText: "原文", polishedText: "整理稿",
                                      audioPath: wav.path, status: .completed)
            warned.audioWarning = "写入失败"
            try reopened.upsert(warned)
            let protected = pending.appendingPathComponent(id + ".wav")
            try expect(try Data(contentsOf: protected) == bytes, "did not protect warned top-level WAV")
            // Simulate an interrupted promotion of the warned file.
            try Data(id.utf8).write(to: pending.appendingPathComponent(".promoting"))
            try FileManager.default.moveItem(at: protected, to: wav)
            try reopened.upsert(HistoryEntry(rawText: "触发恢复"))
            try expect(try Data(contentsOf: pending.appendingPathComponent(id + ".wav")) == bytes,
                       "recovery accepted a warned WAV as a committed promotion")
        }

        await runTest("historyPromotionDoesNotOverwriteExistingAudio") {
            let dir = root.appendingPathComponent("collision")
            let pending = dir.appendingPathComponent("pending")
            let id = UUID().uuidString
            let src = pending.appendingPathComponent(id + ".wav")
            let dst = dir.appendingPathComponent(id + ".wav")
            let history = dir.appendingPathComponent("entries.jsonl")
            let store = HistoryStore(fileURL: history, recordingsDir: dir, keepRecordings: 0)
            let writer = try WAVWriter(url: src)
            writer.append(Data([7, 0]))
            try writer.close()
            var entry = HistoryEntry(id: id, rawText: "原文", audioPath: src.path)
            try store.upsert(entry)
            try Data([1, 2]).write(to: dst)
            entry.status = .completed
            entry.polishedText = "完成"
            do {
                try store.upsert(entry)
                throw TestFailure(description: "clobbered an existing WAV")
            } catch let error as POSIXError {
                try expect(error.code == .EEXIST, "wrong promotion collision diagnostic")
            }
            try expect(try Data(contentsOf: dst) == Data([1, 2]), "overwrote existing audio")
            try expect(try AudioFormat.readPCM16(from: src) == Data([7, 0]), "lost pending audio")
            let disk = HistoryStore(fileURL: history, recordingsDir: dir).recent()
            try expect(disk.first?.status == .rawSaved && disk.first?.audioPath == src.path,
                       "published uncommitted path after move failed")
        }

        await runTest("historyFailureRollsBackWithoutPruning") {
            let dir = root.appendingPathComponent("failed-history")
            let file = dir.appendingPathComponent("entries.jsonl")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let wav = dir.appendingPathComponent("only.wav")
            try Data([1, 2]).write(to: wav)
            let store = HistoryStore(fileURL: file, recordingsDir: dir, keepRecordings: 0)
            do {
                try store.upsert(HistoryEntry(durationSeconds: .nan, rawText: "bad"))
                throw TestFailure(description: "encoding error ignored")
            } catch is EncodingError {}
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            do {
                try store.upsert(HistoryEntry(rawText: "cannot save"))
                throw TestFailure(description: "write error ignored")
            } catch is CocoaError {}
            try expect(store.recent().isEmpty, "failed write changed memory")
            try expect(FileManager.default.fileExists(atPath: wav.path), "pruned after failed save")
        }

        await runTest("historyRetentionProtectsActiveAndRecoveryFiles") {
            let dir = root.appendingPathComponent("protected")
            let fm = FileManager.default
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("entries.jsonl")
            let store = HistoryStore(fileURL: file, recordingsDir: dir)
            store.updateRetention(limit: 5, keepRecordings: 0)
            let active = dir.appendingPathComponent("active.wav")
            store.registerActiveAudioPath(active.path)
            try Data([1, 2]).write(to: active)
            for status in [HistoryStatus.rawSaved, .asrFailed, .polishFailed, .completed] {
                let url = dir.appendingPathComponent(status.rawValue + ".wav")
                try Data([1, 2]).write(to: url)
                try store.upsert(HistoryEntry(rawText: "draft", audioPath: url.path, status: status))
            }
            for entry in store.recent() {
                try expect(fm.fileExists(atPath: entry.audioPath ?? "") == (entry.status != .completed), "bad retention")
            }
            try expect(fm.fileExists(atPath: active.path), "removed in-flight recording")
            store.unregisterActiveAudioPath(active.path)
            store.updateRetention(limit: 2, keepRecordings: 0)
            try store.upsert(HistoryEntry(rawText: "next"))
            try expect(!fm.fileExists(atPath: active.path), "unregistered file still protected")
            let reopened = HistoryStore(fileURL: file, recordingsDir: dir)
            try expect(reopened.recent().count == 2, "retention change not persisted")
        }

        await runTest("audioDBFSLevelContrast") {
            func sinePCM(amplitude: Double, count: Int = 1600) -> Data {
                var pcm = Data(capacity: count * 2)
                for i in 0..<count {
                    let s = Int16(sin(Double(i) * 0.15) * amplitude).littleEndian
                    withUnsafeBytes(of: s) { pcm.append(contentsOf: $0) }
                }
                return pcm
            }
            let quiet = AudioFormat.rmsLevel(pcm16Data: sinePCM(amplitude: 500))  // ~-39 dBFS
            let medium = AudioFormat.rmsLevel(pcm16Data: sinePCM(amplitude: 1800)) // ~-28 dBFS
            let loud = AudioFormat.rmsLevel(pcm16Data: sinePCM(amplitude: 6500))   // ~-17 dBFS
            try expect(quiet > 0.20 && quiet < 0.45, "quiet speech should register clearly: \(quiet)")
            try expect(medium > quiet + 0.15, "medium speech should exceed quiet: \(medium) vs \(quiet)")
            try expect(loud > medium + 0.15 && loud <= 1.0, "loud speech should exceed medium: \(loud) vs \(medium)")
        }
    }
}
