"""Offline benchmark checks. No Swift build, service, real samples or user config required."""

from contextlib import redirect_stderr, redirect_stdout
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "benchmark-samples.py"
spec = importlib.util.spec_from_file_location("benchmark", SCRIPT)
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)


class BenchmarkTests(unittest.TestCase):
    def test_classification(self):
        completed = {"status": "completed", "rawText": "原文", "polishedText": "整理稿"}
        failed = {"status": "polish_failed", "rawText": "原文"}
        for code, entry, output, expected in [
            (0, completed, "", "成功"),
            (0, {}, "未识别出有效语音内容。\n", "空转写"),
            (1, {}, "", "ASR 失败"),
            (0, dict(completed, asrWarning="丢片"), "", "ASR 失败"),
            (1, failed, "", "润色失败"),
            (0, failed, "", "回退原文"),
        ]:
            with self.subTest(outcome=expected):
                self.assertEqual(bench.classify(code, entry, output), expected)

    def test_translation_requires_completed_english_draft(self):
        entry = {"status": "completed", "rawText": "原文", "outputMode": "translate_to_english",
                 "polishedText": "English."}
        self.assertEqual(bench.classify(0, entry, "", translate=True), "成功")
        for changes in [{"outputMode": "polish"}, {"outputMode": None}, {"polishedText": ""},
                        {"polishedText": " \n\t"}, {"polishedText": None}, {"polishedText": True},
                        {"status": "raw_saved"}, {"status": "polish_failed"}, {"asrWarning": "warning"}]:
            with self.subTest(changes=changes):
                self.assertNotEqual(bench.classify(0, dict(entry, **changes), "", translate=True), "成功")
        self.assertNotEqual(bench.classify(1, entry, "", translate=True), "成功")

    def test_snapshot_new_install_and_legacy_reasoning(self):
        config, vocab = bench.snapshot(None)
        self.assertEqual(vocab, b"")
        self.assertEqual(json.loads(config), {
            "asr": {"provider": "dashscope-inference", "endpoint": "wss://dashscope.aliyuncs.com/api-ws/v1/inference",
                    "model": "qwen-audio-4-asr-streaming"},
            "llm": {"disableThinking": False, "reasoningEffort": "low", "translateReasoningEffort": "high"},
        })
        self.assertEqual(bench.requested_effort(config, False), "low")
        self.assertEqual(bench.requested_effort(config, True), "high")
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "config.json"
            for llm, base, translated in [
                ({}, "none", "none"),
                ({"disableThinking": False, "reasoningEffort": " "}, "default", "default"),
                ({"reasoningEffort": "LOW", "translateReasoningEffort": None}, "low", "low"),
                ({"reasoningEffort": "high", "translateReasoningEffort": " \t"}, "high", "high"),
                ({"disableThinking": True, "reasoningEffort": " Low ", "translateReasoningEffort": " NONE "}, "low", "none"),
            ]:
                path.write_text(json.dumps({"llm": dict(llm, apiKey="fixture", ignored="extra")}))
                config, _ = bench.snapshot(path)
                self.assertEqual(json.loads(config)["llm"], dict(llm, apiKey="", apiKeyEnv="OLLAMA_API_KEY"))
                self.assertEqual(bench.requested_effort(config, False), base)
                self.assertEqual(bench.requested_effort(config, True), translated)

    def test_blank_config_never_selects_new_install_defaults(self):
        with tempfile.TemporaryDirectory() as temp:
            (Path(temp) / "a.pcm").write_bytes(bytes(16))
            for flags in ([], ["--translate"]):
                for args in (["--config", ""], ["--config", "   "], ["--config="], ["--config=\t"]):
                    argv = [str(SCRIPT), temp, *flags, *args]
                    errors = io.StringIO()
                    with self.subTest(flags=flags, args=args), patch.object(sys, "argv", argv), \
                         patch.object(bench, "build_cli") as build, patch.object(bench, "replay") as replay, \
                         redirect_stderr(errors), self.assertRaises(SystemExit) as failure:
                        bench.main()
                    self.assertEqual(failure.exception.code, 2)
                    self.assertIn("--config requires a non-empty file path", errors.getvalue())
                    build.assert_not_called()
                    replay.assert_not_called()

    def test_null_sections_use_empty_object_defaults_without_enabling_thinking(self):
        with tempfile.TemporaryDirectory() as temp:
            config = Path(temp) / "config.json"
            for sections in ({"llm": None}, {"asr": None}, {"llm": None, "asr": None}):
                raw = json.dumps(sections).encode()
                config.write_bytes(raw)
                snapshot, _ = bench.snapshot(config)
                config.write_text(json.dumps({key: {} for key in sections}))
                self.assertEqual(snapshot, bench.snapshot(config)[0])
                for translate in (False, True):
                    self.assertEqual(bench.requested_effort(raw, translate), "none")
                    self.assertEqual(bench.requested_effort(snapshot, translate), "none")

    def test_invalid_sections_rejected_before_build(self):
        with tempfile.TemporaryDirectory() as temp:
            config = Path(temp) / "config.json"
            (Path(temp) / "a.pcm").write_bytes(bytes(16))
            argv = [str(SCRIPT), temp, "--config", str(config)]
            for section in ("asr", "llm"):
                for value in (False, 0, "", [], ["invalid"]):
                    raw = json.dumps({section: value}).encode()
                    config.write_bytes(raw)
                    with self.assertRaisesRegex(ValueError, section):
                        bench.requested_effort(raw, True)
                    errors = io.StringIO()
                    with patch.object(sys, "argv", argv), patch.object(bench, "build_cli") as build, \
                         patch.object(bench, "replay") as replay, redirect_stderr(errors), \
                         self.assertRaises(SystemExit) as failure:
                        bench.main()
                    self.assertEqual(failure.exception.code, 2)
                    self.assertIn(f"{section} must be an object or null", errors.getvalue())
                    build.assert_not_called()
                    replay.assert_not_called()

    def test_invalid_effort_is_a_usage_error_before_build(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            (base / "sample.pcm").write_bytes(bytes(16))
            config = base / "config.json"
            argv = [str(SCRIPT), temp, "--translate", "--config", str(config), "--output", str(base / "report.md")]
            for field, value in [("reasoningEffort", 1), ("translateReasoningEffort", False)]:
                config.write_text(json.dumps({"llm": {"translateReasoningEffort": "high", field: value}}))
                errors = io.StringIO()
                with patch.object(sys, "argv", argv), patch.object(bench, "build_cli") as build, redirect_stderr(errors):
                    with self.assertRaises(SystemExit) as failure:
                        bench.main()
                    self.assertEqual(failure.exception.code, 2)
                    self.assertIn(f"llm.{field} must be a string", errors.getvalue())
                    self.assertNotIn("Traceback", errors.getvalue())
                    build.assert_not_called()

    def test_translate_forwards_flags_checks_history_and_preserves_report_layout(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            samples = base / "samples"
            samples.mkdir()
            draft = "First paragraph.\n\nSecond paragraph:\n1. one\n2. two\n   - nested\n\n```"
            results = [("translate_to_english", draft), ("polish", "中文稿"), ("translate_to_english", " ")]
            for i in range(len(results)):
                (samples / f"{i}.pcm").write_bytes(bytes(16))
            report = base / "report.md"
            roots = []

            def fake_run(cmd, **kwargs):
                self.assertEqual(cmd[:-1], ["echo-cli", "replay", "--translate", "--save-history", "--fast"])
                root = Path(kwargs["env"]["ECHO_CONFIG_DIR"])
                self.assertNotIn(root, roots)
                roots.append(root)
                self.assertEqual((root / "config.json").read_bytes(), bench.snapshot(None)[0])
                self.assertEqual((root / "config.json").stat().st_mode & 0o777, 0o600)
                mode, text = results[int(Path(cmd[-1]).stem)]
                entry = {"status": "completed", "rawText": "第一段\n\n第二段", "outputMode": mode, "polishedText": text}
                (root / "history").mkdir()
                (root / "history/entries.jsonl").write_text(json.dumps(entry))
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            argv = [str(SCRIPT), str(samples), "--translate", "--output", str(report)]
            with patch.object(sys, "argv", argv), patch.object(bench, "build_cli", return_value=Path("echo-cli")), \
                 patch.object(subprocess, "run", fake_run), redirect_stdout(io.StringIO()):
                self.assertEqual(bench.main(), 1)
            self.assertEqual(len(roots), 3)
            self.assertFalse(any(root.exists() for root in roots))
            text = report.read_text()
            self.assertIn("输出模式：英文直译（translate_to_english），请求推理档位：high", text)
            self.assertIn("成功 1 / 空转写 0 / ASR 失败 0 / 润色失败 2", text)
            self.assertIn("第一段\n\n第二段", text)
            self.assertIn("Echo 英文译稿：", text)
            self.assertIn(f"````\n{draft}\n````", text)

    def test_rejects_escaping_paths_before_conversion_or_replay(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            samples = base / "samples"
            samples.mkdir()
            outside = base / "outside.ogg"
            outside.write_bytes(b"not audio")
            (samples / "link.ogg").symlink_to(outside)
            (samples / "fallback.pcm").write_bytes(bytes(16))
            manifest = samples / "samples.json"
            manifest.write_text(json.dumps([
                {"filename": str(outside)},
                {"audio_filename": "../outside.ogg", "id": "fallback"},
                {"filename": "link.ogg"},
                {"id": "../outside"},
            ]))
            output = base / "report.md"
            argv = [str(SCRIPT), str(samples), "--manifest", str(manifest), "--output", str(output)]
            for flags in ([], ["--translate"]):
                with patch.object(sys, "argv", argv + flags), patch.object(bench, "build_cli", return_value=Path("unused")), \
                     patch.object(subprocess, "run") as run, redirect_stdout(io.StringIO()):
                    self.assertEqual(bench.main(), 1)
                    run.assert_not_called()
            text = output.read_text()
            self.assertIn("ASR 失败 4", text)
            self.assertEqual(text.count("路径越界拒绝"), 4)
            self.assertNotIn(str(outside), text)
            with self.assertRaises(bench.RejectedSample):
                bench.resolve_sample(samples.resolve(), {"name": "link.ogg"})
            self.assertEqual(bench.resolve_sample(samples.resolve(), {"name": "", "id": "fallback"}),
                             (samples / "fallback.pcm").resolve())

    def test_manifest_rejects_unsupported_formats_and_aliases_without_id_fallback(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            samples = root / "samples"
            samples.mkdir()
            (samples / "fallback.pcm").write_bytes(bytes(16))
            names = ["list.m3u8", "file.TXT", "media.concat", "no-extension"]
            for name in names:
                (samples / name).write_bytes(b"not audio")
            (samples / "alias.mp3").symlink_to("list.m3u8")
            (samples / "alias.txt").symlink_to("fallback.pcm")
            names.extend(["alias.mp3", "alias.txt"])
            manifest = samples / "samples.json"
            manifest.write_text(json.dumps([{"filename": name, "id": "fallback"} for name in names]))
            report = root / "report.md"
            argv = [str(SCRIPT), str(samples), "--manifest", str(manifest), "--output", str(report)]
            with patch.object(sys, "argv", argv), patch.object(bench, "build_cli", return_value=Path("unused")), \
                 patch.object(bench, "replay") as replay, patch.object(subprocess, "run") as run, redirect_stdout(io.StringIO()):
                self.assertEqual(bench.main(), 1)
                replay.assert_not_called()
                run.assert_not_called()
            self.assertEqual(report.read_text().count("不支持的音频格式"), len(names))
            for name in names:
                with self.assertRaisesRegex(bench.RejectedSample, "不支持的音频格式"):
                    bench.resolve_sample(samples.resolve(), {"name": name, "id": "fallback"})

    def test_ffmpeg_override_path_and_fallback_priority(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            override, system, fallback = (root / name for name in ("custom ffmpeg", "ffmpeg", "fallback"))
            for path in (override, system, fallback):
                path.touch(mode=0o700)
            with patch.dict(os.environ, PATH=tmp, ECHO_FFMPEG_BIN=str(override)), \
                 patch.object(bench, "FFMPEG_BIN", str(fallback)):
                self.assertEqual(bench.resolve_ffmpeg(), str(override))
                os.environ["ECHO_FFMPEG_BIN"] = override.name
                self.assertEqual(bench.resolve_ffmpeg(), str(override))
                os.environ["ECHO_FFMPEG_BIN"] = ""
                self.assertEqual(bench.resolve_ffmpeg(), str(system))
                system.unlink()
                self.assertEqual(bench.resolve_ffmpeg(), str(fallback))
                fallback.chmod(0o600)
                with self.assertRaisesRegex(bench.RejectedSample, "未找到.*FFmpeg"):
                    bench.resolve_ffmpeg()

    def test_invalid_ffmpeg_override_never_falls_back(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "ffmpeg").touch(mode=0o700)
            (root / "not-executable").touch(mode=0o600)
            for invalid in ("missing", tmp, str(root / "not-executable")):
                with self.subTest(invalid=invalid), patch.dict(os.environ, PATH=tmp, ECHO_FFMPEG_BIN=invalid), \
                     self.assertRaisesRegex(bench.RejectedSample, "ECHO_FFMPEG_BIN"):
                    bench.resolve_ffmpeg()

    def test_missing_ffmpeg_report_contains_reason_without_running_cli(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "sample.wav").touch()
            report = root / "report.md"
            argv = [str(SCRIPT), tmp, "--output", str(report)]
            output = io.StringIO()
            with patch.dict(os.environ, PATH=tmp, ECHO_FFMPEG_BIN=""), patch.object(sys, "argv", argv), \
                 patch.object(bench, "FFMPEG_BIN", str(root / "missing")), \
                 patch.object(bench, "build_cli", return_value=Path("unused")), \
                 patch.object(subprocess, "run") as run, redirect_stdout(output):
                self.assertEqual(bench.main(), 1)
                run.assert_not_called()
            for message in (output.getvalue(), report.read_text()):
                self.assertIn("未找到可执行的 FFmpeg", message)

    def test_replay_forces_local_audio_demuxers_and_only_pcm_bypasses_ffmpeg(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            for ext, expected in [(".OGG", "ogg"), (".wav", "wav"), (".M4A", "mov"), (".mp3", "mp3"), (".PCM", None)]:
                src = root / ("sample" + ext)
                src.write_bytes(bytes(16))
                self.assertEqual(bench.resolve_sample(root, {"name": src.name}), src)
                with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0, stdout="")) as run, \
                     patch.object(bench, "resolve_ffmpeg", return_value="/fake/ffmpeg") as resolve:
                    bench.replay(Path("echo-cli"), src, True, b"{}", b"")
                cli = run.call_args_list[-1].args[0]
                self.assertEqual(cli[:2], ["echo-cli", "replay"])
                if expected is None:
                    resolve.assert_not_called()
                    self.assertEqual(run.call_count, 1)
                    self.assertEqual(cli[-1], str(src))
                    continue
                self.assertEqual(run.call_count, 2)
                conversion = run.call_args_list[0]
                cmd = conversion.args[0]
                resolve.assert_called_once_with()
                self.assertEqual(cmd[0], "/fake/ffmpeg")
                self.assertTrue(conversion.kwargs["check"])
                self.assertEqual(cmd[cmd.index("-i") + 1], str(src))
                options = cmd[:cmd.index("-i")]
                self.assertEqual(options[options.index("-f") + 1], expected)
                self.assertEqual(options[options.index("-protocol_whitelist") + 1], "file")
                if expected == "mov":
                    self.assertEqual(options[options.index("-enable_drefs") + 1], "0")
                    self.assertEqual(options[options.index("-use_absolute_path") + 1], "0")
                self.assertEqual(cli[-1], cmd[-1])
                self.assertEqual(Path(cli[-1]).parent, Path(run.call_args.kwargs["env"]["ECHO_CONFIG_DIR"]))

    def test_snapshot_matches_exact_llm_provider_without_copying_credentials(self):
        with tempfile.TemporaryDirectory() as temp:
            config = Path(temp) / "config.json"
            for url, expected in [
                ("https://ollama.com/v1", "OLLAMA_API_KEY"),
                ("https://API.DeepSeek.com:443/v1", "DEEPSEEK_API_KEY"),
                ("https://dashscope.aliyuncs.com/compatible-mode/v1", "DASHSCOPE_API_KEY"),
            ]:
                with self.subTest(expected=expected):
                    config.write_text(json.dumps({
                        "asr": {"apiKey": "unused", "apiKeyEnv": "OTHER"},
                        "llm": {"baseUrl": url, "apiKey": "unused", "apiKeyEnv": "OTHER"},
                    }))
                    params = json.loads(bench.snapshot(config)[0])
                    self.assertEqual(params["asr"], {"apiKey": "", "apiKeyEnv": "DASHSCOPE_API_KEY"})
                    self.assertEqual(params["llm"], {"baseUrl": url, "apiKey": "", "apiKeyEnv": expected})

    def test_explicit_asr_snapshot_preserves_protocol_and_legacy_omissions(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "config.json"
            path.write_text("{}")
            self.assertNotIn("asr", json.loads(bench.snapshot(path)[0]))
            for asr in [
                {}, {"endpoint": "wss://dashscope.aliyuncs.com/asr"},
                {"provider": "dashscope-inference", "model": "qwen-audio-3.1-asr-flash-streaming",
                 "endpoint": "wss://dashscope-intl.aliyuncs.com/api-ws/v1/inference", "vadSilenceMs": 1200},
                {"endpoint": "wss://dashscope.aliyuncs.com/api-ws/v1/inference"}
            ]:
                with self.subTest(asr=asr):
                    path.write_text(json.dumps({"asr": dict(asr, apiKey="unused", apiKeyEnv="OTHER")}))
                    snapshot, _ = bench.snapshot(path)
                    self.assertEqual(json.loads(snapshot)["asr"], dict(asr, apiKey="", apiKeyEnv="DASHSCOPE_API_KEY"))

    def test_template_cannot_redirect_default_asr_credentials(self):
        template = json.loads((bench.REPO_ROOT / "config.example.json").read_text())
        with tempfile.TemporaryDirectory() as temp, patch.object(bench, "REPO_ROOT", Path(temp)):
            for url in ["wss://dashscope.aliyuncs.com.invalid/api-ws/v1/inference",
                        "ws://dashscope.aliyuncs.com/api-ws/v1/inference",
                        "wss://dashscope.aliyuncs.com/api-ws/v1/inference?token=private"]:
                with self.subTest(url=url), self.assertRaises(bench.KeyEnvError):
                    template["asr"]["endpoint"] = url
                    (Path(temp) / "config.example.json").write_text(json.dumps(template))
                    bench.snapshot(None)

    def test_asr_snapshot_only_trusts_standard_wss_endpoints(self):
        with tempfile.TemporaryDirectory() as temp:
            config = Path(temp) / "config.json"
            for endpoint in [{}, {"endpoint": None},
                             {"endpoint": "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=test"},
                             {"endpoint": "WSS://DashScope-Intl.AliyunCS.com:443/realtime"}]:
                with self.subTest(endpoint=endpoint):
                    config.write_text(json.dumps({"asr": dict(endpoint, apiKey="unused", apiKeyEnv="OTHER")}))
                    self.assertEqual(json.loads(bench.snapshot(config)[0])["asr"],
                                     dict(endpoint, apiKey="", apiKeyEnv="DASHSCOPE_API_KEY"))
            for url in ["", "ws://dashscope.aliyuncs.com", "https://dashscope-intl.aliyuncs.com",
                        "wss://dashscope.aliyuncs.com:8443/v1", "wss://dashscope.aliyuncs.com.invalid/v1",
                        "wss://other.invalid/dashscope-intl.aliyuncs.com"]:
                with self.subTest(url=url):
                    config.write_text(json.dumps({"asr": {"endpoint": url, "apiKeyEnv": "OTHER"}}))
                    with self.assertRaisesRegex(ValueError, "--asr-api-key-env"):
                        bench.snapshot(config, llm_api_key_env="CUSTOM_LLM")
            for invalid in ["", "1BAD", "not-a-name", "BAD=VALUE"]:
                with self.assertRaisesRegex(ValueError, "--asr-api-key-env"):
                    bench.snapshot(config, asr_api_key_env=invalid)

    def test_custom_asr_cli_requires_own_environment_before_build(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            (base / "a.pcm").write_bytes(bytes(16))
            config = base / "config.json"
            url = "wss://custom.invalid/realtime"
            config.write_text(json.dumps({"asr": {"endpoint": url, "apiKey": "unused", "apiKeyEnv": "OTHER"},
                                          "llm": {"baseUrl": "https://custom.invalid/v1"}}))
            argv = [str(SCRIPT), str(base), "--config", str(config), "--output", str(base / "report.md"),
                    "--llm-api-key-env", "CUSTOM_LLM"]
            errors = io.StringIO()
            with patch.object(sys, "argv", argv), patch.object(bench, "build_cli") as build, \
                 patch.object(bench, "replay", return_value=("成功", {})) as replay, \
                 redirect_stderr(errors), redirect_stdout(io.StringIO()):
                with self.assertRaises(SystemExit) as failure:
                    bench.main()
                self.assertEqual(failure.exception.code, 2)
                self.assertIn("--asr-api-key-env", errors.getvalue())
                self.assertNotIn("custom.invalid", errors.getvalue())
                build.assert_not_called()
                replay.assert_not_called()
                argv.extend(["--asr-api-key-env", "CUSTOM_ASR"])
                self.assertEqual(bench.main(), 0)
                params = json.loads(replay.call_args.args[3])
                self.assertEqual(params["asr"], {"endpoint": url, "apiKey": "", "apiKeyEnv": "CUSTOM_ASR"})
                self.assertEqual(params["llm"]["apiKeyEnv"], "CUSTOM_LLM")

    def test_custom_endpoints_require_explicit_environment_name(self):
        with tempfile.TemporaryDirectory() as temp:
            config = Path(temp) / "config.json"
            for url in ["https://dashscope-us.aliyuncs.com/v1", "https://cn-hongkong.dashscope.aliyuncs.com/v1",
                        "https://ollama.com.example.org/v1", "https://other.invalid/api.deepseek.com",
                        "http://ollama.com/v1", "https://dashscope.aliyuncs.com:8443/v1", "http://localhost:11434/v1"]:
                config.write_text(json.dumps({"llm": {"baseUrl": url, "apiKeyEnv": "OTHER", "apiKey": "unused"}}))
                with self.subTest(url=url):
                    with self.assertRaisesRegex(ValueError, "--llm-api-key-env"):
                        bench.snapshot(config)
                    params = json.loads(bench.snapshot(config, "CUSTOM_KEY")[0])
                    self.assertEqual(params["llm"], {"baseUrl": url, "apiKey": "", "apiKeyEnv": "CUSTOM_KEY"})
            for invalid in ["", "1BAD", "not-a-name", "BAD=VALUE"]:
                with self.assertRaisesRegex(ValueError, "--llm-api-key-env"):
                    bench.snapshot(config, invalid)
            for url in ["https://user:pass@ollama.com/v1", "https://other.invalid/v1?token=private"]:
                config.write_text(json.dumps({"llm": {"baseUrl": url}}))
                with self.assertRaisesRegex(ValueError, "credential-free"):
                    bench.snapshot(config, "CUSTOM_KEY")

    def test_custom_endpoint_cli_rejects_before_build_and_passes_override(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            (base / "a.pcm").write_bytes(bytes(16))
            config = base / "config.json"
            config.write_text(json.dumps({"llm": {"baseUrl": "https://custom.invalid/v1", "apiKey": "unused"}}))
            argv = [str(SCRIPT), str(base), "--config", str(config), "--output", str(base / "report.md")]
            errors = io.StringIO()
            with patch.object(sys, "argv", argv), patch.object(bench, "build_cli") as build, \
                 patch.object(bench, "replay", return_value=("成功", {})) as replay, \
                 redirect_stderr(errors), redirect_stdout(io.StringIO()):
                with self.assertRaises(SystemExit) as failure:
                    bench.main()
                self.assertEqual(failure.exception.code, 2)
                self.assertIn("--llm-api-key-env", errors.getvalue())
                self.assertNotIn("custom.invalid", errors.getvalue())
                build.assert_not_called()
                replay.assert_not_called()
                argv.extend(["--llm-api-key-env", "CUSTOM_KEY"])
                self.assertEqual(bench.main(), 0)
                self.assertEqual(json.loads(replay.call_args.args[3])["llm"]["apiKeyEnv"], "CUSTOM_KEY")

    def test_snapshot_and_isolated_replays(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            samples = base / "samples"
            samples.mkdir()
            for name in ("a.pcm", "b.pcm"):
                (samples / name).write_bytes(bytes(16))
            config = base / "config.json"
            config.write_text(json.dumps({
                "llm": {"apiKey": "not-a-real-key", "apiKeyEnv": "OTHER", "model": "test-model"},
                "vocabPath": "custom.txt",
            }))
            (base / "custom.txt").write_bytes(b"test vocab")
            report = base / "output.md"
            roots = []
            builds = []

            def fake_run(cmd, **kwargs):
                if cmd[0] == "swift":
                    builds.append(cmd)
                    return subprocess.CompletedProcess(cmd, 0)
                self.assertEqual(cmd[:4], ["/test-bin/echo-cli", "replay", "--save-history", "--fast"])
                root = Path(kwargs["env"]["ECHO_CONFIG_DIR"])
                self.assertNotIn(root, roots)
                roots.append(root)
                self.assertEqual({p.name for p in root.iterdir()}, {"config.json", "vocab.txt"})
                self.assertEqual((root / "vocab.txt").read_bytes(), b"test vocab")
                llm = json.loads((root / "config.json").read_text())["llm"]
                self.assertEqual(llm, {"model": "test-model", "apiKey": "", "apiKeyEnv": "OLLAMA_API_KEY"})
                (root / "history").mkdir()
                status = "completed" if cmd[-1].endswith("a.pcm") else "polish_failed"
                (root / "history/entries.jsonl").write_text(json.dumps({"status": status, "rawText": "测试"}))
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="private failure details")

            for extra, code in [([], 1), (["--allow-failures"], 0)]:
                argv = [str(SCRIPT), str(samples), "--config", str(config), "--output", str(report), *extra]
                with patch.object(sys, "argv", argv), patch.object(subprocess, "run", fake_run), \
                     patch.object(subprocess, "check_output", return_value="/test-bin\n"), redirect_stdout(io.StringIO()):
                    self.assertEqual(bench.main(), code)
                self.assertFalse(any(root.exists() for root in roots))
                text = report.read_text()
                self.assertIn("成功 1 / 空转写 0 / ASR 失败 0 / 润色失败 0 / 回退原文 1", text)
                self.assertIn("输出模式：中文整理（polish），请求推理档位：none", text)
                self.assertNotIn("private failure details", text)
                self.assertEqual(report.stat().st_mode & 0o777, 0o600)
            self.assertEqual(builds, [["swift", "build", "--product", "echo-cli"]] * 2)
            self.assertEqual(len(roots), 4)


if __name__ == "__main__":
    unittest.main()
