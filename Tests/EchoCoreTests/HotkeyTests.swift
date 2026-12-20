import EchoCore
import Foundation

private func decodeConfig(_ json: String) throws -> EchoConfig {
    try JSONDecoder().decode(EchoConfig.self, from: Data(json.utf8))
}

private func shortcut(_ key: String) throws -> NormalizedHotkey {
    try NormalizedHotkey(HotkeyConfig(key: key))
}

extension TestRunner {
    func hotkeyTests() async {
        await runTest("hotkeyGroupDefaultsAndLegacyObjects") {
            for config in [EchoConfig(), try decodeConfig("{}"), try decodeConfig(#"{"hotkey":null}"#)] {
                try expect(config.hotkeyMode == .hybrid, "missing mode did not select hybrid")
                let keys = ValidatedHotkeys(config).groups
                try expect(keys.primary.map(\.displayName) == ["Option+Space", "Option+E"], "primary order")
                try expect(keys.translate.map(\.displayName) == ["Option+Shift+Space", "Option+Shift+E"], "translation order")
            }
            let legacy = try decodeConfig(#"{"hotkey":{},"translateHotkey":{"modifiers":["command","shift"]}}"#)
            try expect(legacy.hotkey == [HotkeyConfig()] &&
                       legacy.translateHotkey == [HotkeyConfig(key: "e", modifiers: ["command", "shift"])],
                       "missing key in explicit object must still mean E")
            let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any]
            try expect((encoded?["hotkey"] as? [[String: Any]])?.count == 1 &&
                       (encoded?["translateHotkey"] as? [[String: Any]])?.count == 1 &&
                       encoded?["hotkeyMode"] as? String == "hybrid", "old objects not saved as arrays")
            let groups = try decodeConfig("""
            {"hotkeyMode":"toggle", "hotkey":[{"key":"r"},{"key":null,"modifiers":["ctrl"]}],
             "translateHotkey":[{"key":"tab","modifiers":null},{}]}
            """)
            try expect(groups.hotkeyMode == .toggle && groups.hotkey == [.init(key: "r"), .init(modifiers: ["ctrl"])],
                       "primary defaults leaked across entries")
            try expect(groups.translateHotkey == [.init(key: "tab", modifiers: ["option","shift"]), .translationDefault],
                       "array lost translation defaults")
            try expect(try JSONDecoder().decode(EchoConfig.self, from: JSONEncoder().encode(groups)) == groups,
                       "array or mode did not survive re-encoding")
        }

        await runTest("hotkeyModeAndGroupTypeErrorsAreNotDefaults") {
            func reject(_ json: String) throws {
                do {
                    _ = try decodeConfig(json)
                    throw TestFailure(description: "accepted malformed hotkey configuration: \(json)")
                } catch is DecodingError {}
            }
            try expect(try decodeConfig(#"{"hotkeyMode":null}"#).hotkeyMode == .hybrid, "null mode did not select hybrid")
            for value in [#""other""#, #""Hybrid""#, #""""#, "1", "true", "[]", "{}"] {
                try reject(#"{"hotkeyMode":\#(value)}"#)
            }
            for field in ["hotkey", "translateHotkey"] {
                for value in [#" "e" "#, "false", "3", "[null]", "[[]]", #"[{},{"key":5}]"#,
                              #"{"modifiers":false}"#, #"[{"modifiers":[1]}]"#] {
                    try reject(#"{"\#(field)":\#(value)}"#)
                }
            }
        }

        await runTest("groupValidationKeepsOrderAndOriginalIssueIndices") {
            let config = try decodeConfig("""
            {"hotkey":[{"key":"r"},{"key":"fn"},{"key":"R","modifiers":["ALT","option"]},
                       {"key":"tab"},{"modifiers":[]},{"modifiers":["bogus"]}],
             "translateHotkey":[{},{"key":"R","modifiers":["alt"]},{"key":"r","modifiers":["option"]},
                                {"key":"1"},{"key":"E","modifiers":["SHIFT","alt"]},{"key":"space"}]}
            """)
            let validated = ValidatedHotkeys(config)
            let keys = validated.groups
            try expect(keys.primary.map(\.displayName) == ["Option+R", "Option+Tab"], "unstable primary deduplication")
            try expect(keys.translate.map(\.displayName) == ["Option+Shift+E", "Option+Shift+Space"], "lost valid translations")
            try expect(validated.primaryIssues.map(\.index) == [1, 4, 5] &&
                       validated.primaryIssues.map(\.error) == [.invalidKey("fn"), .missingModifiers, .unknownModifier("bogus")],
                       "primary diagnostics lost positions")
            try expect(validated.translateIssues.map(\.index) == [1, 3] &&
                       validated.translateIssues.map(\.error) == [.translationConflict, .invalidKey("1")],
                       "duplicate conflicts or missing invalid key")
            let status = HotkeyPresentation(validated)
            try expect(status.primary.severity == .hard && status.translate.severity == .hard &&
                       status.primary.messages.first?.contains("第 2 项") == true &&
                       !status.primary.messages.joined().contains("bogus"), "invalid config was hidden or echoed")
        }

        await runTest("emptyAndInvalidPrimaryRequireFallback") {
            var changed = EchoConfig()
            changed.translateHotkey = []
            try expect(changed.translateHotkey == nil &&
                       (try JSONDecoder().decode(EchoConfig.self, from: JSONEncoder().encode(changed))) == changed,
                       "disabling translation in memory did not survive a save")

            let empty = try decodeConfig(#"{"hotkey":[],"translateHotkey":[]}"#)
            try expect(empty.hotkey.isEmpty && empty.translateHotkey == nil, "revived default shortcuts")
            try expect(try JSONDecoder().decode(EchoConfig.self, from: JSONEncoder().encode(empty)) == empty,
                       "empty group changed on save")
            for config in [empty, EchoConfig(hotkey: [.init(key: "fn"), .init(modifiers: [])])] {
                let result = ValidatedHotkeys(config)
                try expect(result.groups.primary.isEmpty && result.primaryIssues.last?.error == .noValidPrimary &&
                           result.primaryIssues.last?.error.localizedDescription.contains("没有有效的主热键") == true,
                           "no primary fallback signal")
                try expect(HotkeyPresentation(result).showsWarningIcon, "empty primary considered disabled")
            }
        }

        await runTest("reloadFallbackRechecksConflictsWithoutRevivingDisabledGroups") {
            let a = try shortcut("a"), b = try shortcut("b"), c = try shortcut("c")
            let active: HotkeyGroups = ([a], [b])
            let invalid = ValidatedHotkeys(EchoConfig(hotkey: [], translateHotkey: [.init(key: "fn")]))
            try expect(invalid.registrationTarget(keeping: active) == active, "invalid config released live slots")
            let partial = ValidatedHotkeys(EchoConfig(hotkey: [], translateHotkey: [.init(key: "a"), .init(key: "c")]))
            let target = partial.registrationTarget(keeping: active)
            try expect(target == ([a], [c]), "fallback conflict disabled a valid sibling or stole primary")
            let status = HotkeyPresentation(partial, active: target)
            try expect(status.translate.messages.first?.contains("冲突") == true,
                       "fallback conflict blamed another application")
            for translation: [HotkeyConfig]? in [nil, [.init(key: "a")]] {
                let validated = ValidatedHotkeys(EchoConfig(hotkey: [.init(key: "a")], translateHotkey: translation))
                try expect(validated.registrationTarget(keeping: active) == ([a], []), "revived old translation")
            }
        }

        await runTest("groupResolutionUsesOnlyLivePhysicalSlots") {
            let a = try shortcut("a"), b = try shortcut("b"), c = try shortcut("c"), d = try shortcut("d")
            let live: HotkeyGroups = ([a, b], [c, d])
            for key in live.primary {
                for mode: OutputMode in [.polish, .translateToEnglish] {
                    try expect(resolveHotkeyOutputMode(for: key, in: live, defaultOutputMode: mode) == mode,
                               "group ignored in-memory mode")
                }
            }
            for key in live.translate {
                try expect(resolveHotkeyOutputMode(for: key, in: live, defaultOutputMode: .polish) == .translateToEnglish,
                           "missed live translation key")
            }
            try expect(resolveHotkeyOutputMode(for: a, in: ([b], [c]), defaultOutputMode: .polish) == nil,
                       "removed combination started a session")
        }

        await runTest("multiSlotPlanReusesTransfersAndRemovesOnlyObsoleteKeys") {
            let a = try shortcut("a"), b = try shortcut("b"), c = try shortcut("c"), d = try shortcut("d")
            let e = try shortcut("e"), f = try shortcut("f")
            let old: HotkeyGroups = ([a, b], [c, d])
            let reorder = HotkeyChange.plan(from: old, to: ([b, a, b], [d, c, a]))
            let kept = reorder.commit(registered: [])
            try expect(reorder.register.isEmpty && kept.unregister.isEmpty && kept.active == ([b, a], [d, c]) &&
                       kept.toPrimary.isEmpty && kept.toTranslate.isEmpty, "reorder or collision churned slots")
            let swap = HotkeyChange.plan(from: old, to: ([c, d], [a, b]))
            let switched = swap.commit(registered: [])
            try expect(swap.register.isEmpty && switched.unregister.isEmpty &&
                       switched.toPrimary == [c, d] && switched.toTranslate == [a, b], "swap re-registered keys")
            let mixed = HotkeyChange.plan(from: old, to: ([b, d, e], [a, f]))
            let applied = mixed.commit(registered: [f, e])
            try expect(mixed.register == [e, f] && applied.unregister == [c] &&
                       applied.toPrimary == [d] && applied.toTranslate == [a] &&
                       applied.active == ([b, d, e], [a, f]), "incorrect incremental plan")
            let disable = HotkeyChange.plan(from: old, to: ([a], []))
            try expect(disable.register.isEmpty && disable.commit(registered: []).unregister == [b, c, d],
                       "explicit removals retained old keys")
        }

        await runTest("registrationFailureRetainsOldSlotsWithoutBreakingSuccessfulPeers") {
            let a = try shortcut("a"), b = try shortcut("b"), c = try shortcut("c"), d = try shortcut("d")
            let e = try shortcut("e")
            let old: HotkeyGroups = ([a, b], [c])
            let plan = HotkeyChange.plan(from: old, to: ([a, d], [e]))
            let partial = plan.commit(registered: [e])
            try expect(partial.active == ([a, b], [e]) && partial.unregister == [c], "failed replacement lost B")
            let cold = HotkeyChange.plan(from: ([], []), to: old).commit(registered: [b, c])
            try expect(cold.active == ([b], [c]) && cold.unregister.isEmpty, "occupied first key blocked startup")
            let donate = HotkeyChange.plan(from: old, to: ([d], [a]))
            let failed = donate.commit(registered: [])
            try expect(failed.active == old && failed.unregister.isEmpty && failed.toTranslate.isEmpty,
                       "transfer stole the only primary fallback")
            let reversed = HotkeyChange.plan(from: old, to: ([c], [e])).commit(registered: [])
            try expect(reversed.active == old && reversed.unregister.isEmpty, "translation lost its fallback")
            let retry = donate.commit(registered: [d])
            try expect(retry.active == ([d], [a]) && retry.toTranslate == [a] && retry.unregister == [b, c],
                       "successful retry did not release old slots")
        }

        await runTest("hotkeyPresentationSeparatesRegistrationWarningsFromConfigurationFailures") {
            let validation = ValidatedHotkeys(EchoConfig())
            let keys = validation.groups
            let clean = HotkeyPresentation(validation)
            try expect(clean.primary.displayName == "Option+Space / Option+E" && !clean.showsWarningIcon &&
                       clean.primary.severity == .none && clean.translate.messages.isEmpty, "doctor invented an outage")
            let partial = HotkeyPresentation(validation, active: ([keys.primary[1]], [keys.translate[0]]))
            try expect(!partial.showsWarningIcon && partial.primary.severity == .soft && partial.translate.severity == .soft &&
                       partial.primary.messages.first?.contains("Option+Space") == true &&
                       partial.primary.displayName == "Option+E", "partial occupancy triggered icon or hid working key")
            for active: HotkeyGroups in [([], keys.translate), (keys.primary, [])] {
                try expect(HotkeyPresentation(validation, active: active).showsWarningIcon, "lost group did not alert")
            }
            let disabled = ValidatedHotkeys(EchoConfig(translateHotkey: []))
            let off = HotkeyPresentation(disabled)
            try expect(off.translate.displayName == "已关闭" && !off.showsWarningIcon, "disabled group raised warning")
            let stale = HotkeyPresentation(disabled, active: keys)
            try expect(stale.translate.severity == .hard && stale.translate.messages[0].contains("仍使用旧热键"),
                       "failed unregister hidden")
            let malformed = HotkeyPresentation(nil, active: keys)
            try expect(malformed.showsWarningIcon && malformed.configError && malformed.primary.displayName == clean.primary.displayName,
                       "parse error failed to preserve and flag previous state")
            let conflict = ValidatedHotkeys(EchoConfig(translateHotkey: [.init(), .translationDefault]))
            let available = HotkeyPresentation(conflict)
            try expect(!available.showsWarningIcon && available.translate.severity == .soft &&
                       available.translate.messages[0].contains("冲突"), "partial collision disabled the group")
            let blocked = HotkeyPresentation(ValidatedHotkeys(EchoConfig(translateHotkey: [.init()])))
            try expect(blocked.showsWarningIcon && blocked.translate.displayName == "未注册", "collision mistaken for disabled")
        }

        await gestureTests()
    }

    private func gestureTests() async {
        await runTest("eventSecondsConvertToNanosecondsWithoutOverflow") {
            let convert = HotkeyGestureMachine.nanoseconds(fromEventSeconds:)
            try expect(convert(0) == 0 && convert(1.25) == 1_250_000_000, "wrong event time units")
            try expect(convert(0.000_000_000_9) == 1, "fractional nanosecond was truncated")
            // Double(UInt64.max) rounds up to 2^64, outside the UInt64 range.
            let limit = Double(UInt64.max) / 1_000_000_000
            try expect(convert(limit.nextDown) != nil, "rejected representable event time")
            for seconds in [-1, -Double.leastNonzeroMagnitude, .nan, .infinity, -.infinity, limit, .greatestFiniteMagnitude] {
                try expect(convert(seconds) == nil, "invalid timestamp did not request fallback")
            }
        }

        await runTest("delayedHotkeyDeliveryUsesEventTimeForHoldThreshold") {
            let key = try shortcut("a")
            // The main thread handles every release 500 ms after the press,
            // regardless of when the key was physically released.
            let deliveredAt: UInt64 = 1_500_000_000
            let cases: [(Double, HotkeyGestureMachine.Action)] = [
                (1.1, .none), (1.399_999_999, .none), (1.4, .stop), (1.45, .stop)
            ]
            for (releasedAt, expected) in cases {
                var machine = HotkeyGestureMachine()
                let press = HotkeyGestureMachine.nanoseconds(fromEventSeconds: 1.0) ?? 1_000_000_000
                let release = HotkeyGestureMachine.nanoseconds(fromEventSeconds: releasedAt) ?? deliveredAt
                try expect(machine.press(key, at: press, state: .idle) == .start(key), "missing start")
                try expect(machine.release(key, at: release, state: .recording) == expected,
                           "delivery delay changed gesture at \(releasedAt) s")
            }
        }

        await runTest("switchingHotkeyModeClearsHoldButPreservesEventTime") {
            let key = try shortcut("a")
            var machine = HotkeyGestureMachine(thresholdNanoseconds: 10)
            try expect(machine.press(key, at: 100, state: .idle) == .start(key), "missing hybrid start")
            machine.mode = .toggle
            try expect(machine.press(key, at: 99, state: .recording) == .none, "toggle reset the event clock")
            try expect(machine.release(key, at: 110, state: .recording) == .none, "old hold stopped toggle recording")
            try expect(machine.press(key, at: 120, state: .recording) == .stop, "toggle press did not stop")
            machine.mode = .hybrid
            try expect(machine.press(key, at: 119, state: .idle) == .none, "hybrid reset the event clock")
            try expect(machine.press(key, at: 130, state: .idle) == .start(key) &&
                       machine.release(key, at: 140, state: .recording) == .stop, "hybrid hold did not resume")
        }

        await runTest("toggleReleasesNeverStopAndBusyPressesAreIgnored") {
            let a = try shortcut("a"), b = try shortcut("b")
            var machine = HotkeyGestureMachine(mode: .toggle)
            try expect(machine.press(a, at: 1, state: .idle) == .start(a), "toggle failed to start")
            try expect(machine.press(b, at: 2, state: .starting) == .none, "double start")
            try expect(machine.release(a, at: 999_999_999, state: .recording) == .none, "toggle held to stop")
            try expect(machine.press(b, at: 1_000_000_000, state: .recording) == .stop, "peer did not stop")
            try expect(machine.press(a, at: 1_000_000_001, state: .polishing) == .none, "interrupted polish")
            for state: HotkeyGestureMachine.State in [.idle, .starting, .recording, .polishing] {
                try expect(machine.release(b, at: .max, state: state) == .none, "toggle handled release")
            }
        }

        await runTest("hybridTapAndSecondPressConsumeBothReleases") {
            let a = try shortcut("a"), b = try shortcut("b")
            for stopKey in [a, b] {
                var machine = HotkeyGestureMachine()
                try expect(machine.press(a, at: 1, state: .idle) == .start(a), "missing start")
                try expect(machine.release(a, at: 400_000_000, state: .recording) == .none, "short press stopped")
                try expect(machine.release(a, at: 500_000_000, state: .recording) == .none, "tap retained hold")
                try expect(machine.press(stopKey, at: 600_000_000, state: .recording) == .stop, "tap did not toggle")
                try expect(machine.release(stopKey, at: 1_200_000_000, state: .recording) == .none, "second stop on release")
            }
            var overlap = HotkeyGestureMachine()
            try expect(overlap.press(a, at: 0, state: .idle) == .start(a), "missing hold")
            try expect(overlap.press(b, at: 1, state: .recording) == .stop, "peer did not interrupt hold")
            try expect(overlap.release(a, at: 500_000_000, state: .recording) == .none &&
                       overlap.release(b, at: 600_000_000, state: .recording) == .none, "overlapping releases stopped twice")
        }

        await runTest("hybridThresholdUsesLiveStateAndOnlyInitiator") {
            let a = try shortcut("a"), b = try shortcut("b")
            let cases: [(HotkeyGestureMachine.State, HotkeyGestureMachine.Action)] = [
                (.starting, .cancelStart), (.recording, .stop), (.idle, .none), (.polishing, .none)
            ]
            for (state, expected) in cases {
                var machine = HotkeyGestureMachine()
                try expect(machine.press(a, at: 80, state: .idle) == .start(a), "start")
                try expect(machine.press(b, at: 81, state: .starting) == .none, "busy press stole hold")
                try expect(machine.release(b, at: 400_000_079, state: .recording) == .none, "peer released hold")
                try expect(machine.release(a, at: 400_000_080, state: state) == expected, "wrong threshold action")
                try expect(machine.release(a, at: .max, state: .recording) == .none, "hold not consumed")
            }
        }

        await runTest("holdStateAndSessionEndRejectDelayedPresses") {
            let a = try shortcut("a"), b = try shortcut("b")
            var machine = HotkeyGestureMachine()
            try expect(!machine.isHoldingInitiatingKey && machine.press(a, at: 0, state: .idle) == .start(a),
                       "initial press at uptime zero")
            try expect(machine.isHoldingInitiatingKey, "hybrid press not tracked")
            try expect(machine.release(b, at: 1, state: .recording) == .none && machine.isHoldingInitiatingKey,
                       "peer released initiator")
            try expect(machine.release(a, at: 2, state: .recording) == .none && !machine.isHoldingInitiatingKey,
                       "short tap retained hold")
            try expect(machine.press(b, at: 3, state: .recording) == .stop && !machine.isHoldingInitiatingKey,
                       "stop press mistaken for hold")
            machine.reset(at: 100)
            machine.reset(at: 90)
            try expect(machine.press(b, at: 99, state: .idle) == .none &&
                       machine.press(a, at: 100, state: .idle) == .none, "queued press restarted closed session")
            try expect(machine.press(a, at: 101, state: .idle) == .start(a), "fresh press blocked")
            machine.reset()
            try expect(!machine.isHoldingInitiatingKey && machine.press(b, at: 101, state: .idle) == .none,
                       "default reset lost boundary")
            machine.mode = .toggle
            try expect(machine.press(a, at: 102, state: .idle) == .start(a) && !machine.isHoldingInitiatingKey,
                       "toggle granted hold exemption")
        }

        await runTest("hybridResetAndClockRegressionDoNotLeakGestures") {
            let a = try shortcut("a")
            var machine = HotkeyGestureMachine(thresholdNanoseconds: 10)
            try expect(machine.release(a, at: 0, state: .recording) == .none, "release before press")
            try expect(machine.press(a, at: 100, state: .idle) == .start(a), "start")
            try expect(machine.press(a, at: 99, state: .recording) == .none &&
                       machine.release(a, at: 0, state: .starting) == .none, "clock rollback fired an action")
            try expect(machine.release(a, at: 111, state: .recording) == .stop, "valid release lost to stale event")
            try expect(machine.press(a, at: 120, state: .idle) == .start(a), "restart")
            machine.reset()
            try expect(machine.release(a, at: 140, state: .recording) == .none, "cancel left stale hold")
            try expect(machine.press(a, at: 150, state: .idle) == .start(a), "new session")
            try expect(machine.release(a, at: 151, state: .starting) == .none &&
                       machine.release(a, at: 170, state: .recording) == .none, "short tap during handshake cancelled")
        }
    }
}
