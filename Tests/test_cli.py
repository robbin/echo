"""Offline integration checks for the locally built echo-cli. Run swift build --product echo-cli first."""

import base64
import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import unittest

ROOT = Path(__file__).resolve().parents[1]


class CLITests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = subprocess.check_output(["swift", "build", "--show-bin-path"], text=True, cwd=ROOT)
        cls.cli = Path(directory.strip()) / "echo-cli"

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="echo-cli-tests-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.config_dir = self.root / "config"
        self.config_dir.mkdir()
        self.env = dict(os.environ, ECHO_CONFIG_DIR=str(self.config_dir), TMPDIR=temp.name,
                        DASHSCOPE_API_KEY="offline-fixture", OLLAMA_API_KEY="")
        self.config = json.loads((ROOT / "config.example.json").read_text())
        # Reject before creating a socket, even if the parent environment has real credentials.
        self.config["asr"]["endpoint"] = "invalid-scheme:offline"

    def invoke(self, *args, timeout=30):
        (self.config_dir / "config.json").write_text(json.dumps(self.config))
        return subprocess.run([self.cli, *args], env=self.env, text=True, capture_output=True, timeout=timeout)

    def test_translate_replay_flag_conflict_precedes_all_io(self):
        absent = self.root / "not-created"
        sample = self.root / "not-read.wav"
        env = dict(self.env, ECHO_CONFIG_DIR=str(absent))
        for flags in [("--translate", "--no-polish"), ("--no-polish", "--translate", "--save-history")]:
            result = subprocess.run([self.cli, "replay", *flags, sample], env=env,
                                    text=True, capture_output=True, timeout=30)
            self.assertEqual(result.returncode, 2)
            self.assertIn("--translate 与 --no-polish", result.stderr)
            self.assertFalse(absent.exists())
            self.assertFalse(sample.exists())
            self.assertFalse(list(self.root.glob("echo-replay-*")))

    def test_translation_checks_readiness_before_audio_or_network(self):
        for enabled, hint in [(False, "llm.enabled"), (True, "llm.apiKey")]:
            self.config["llm"] = {"enabled": enabled, "apiKeyEnv": "OLLAMA_API_KEY",
                                  "baseUrl": "invalid-scheme:offline"}
            for command, source in [("polish", "好"), ("replay", self.root / "unread.pcm")]:
                with self.subTest(enabled=enabled, command=command):
                    result = self.invoke(command, "--translate", source)
                    self.assertEqual(result.returncode, 1)
                    self.assertIn(hint, result.stderr)
                    self.assertNotIn("结果", result.stdout)
                    self.assertEqual(list(self.config_dir.iterdir()), [self.config_dir / "config.json"])
                    self.assertFalse(list(self.root.glob("echo-replay-*")))
        self.assertEqual(self.invoke("polish", "--translate", "--unknown", "好").returncode, 2)
        self.assertEqual(self.invoke("polish", "--translate", "--app").returncode, 2)

    def invoke_local_llm(self, status, payload, *args, inference=None):
        case = self
        errors = []
        requests = []
        response = json.dumps(payload).encode()

        class Fixture(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                try:
                    self.websocket()
                except Exception as error:
                    # Propagate failed frame assertions out of the server thread.
                    errors.append(error)

            def websocket(self):
                self.connection.settimeout(5)
                key = self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
                self.protocol_version = "HTTP/1.1"
                self.send_response(101)
                self.send_header("Connection", "Upgrade")
                self.send_header("Upgrade", "websocket")
                self.send_header("Sec-WebSocket-Accept", base64.b64encode(hashlib.sha1(key.encode()).digest()).decode())
                self.end_headers()

                def send(message):
                    data = json.dumps(message).encode()
                    length = bytes([len(data)]) if len(data) < 126 else b"\x7e" + len(data).to_bytes(2, "big")
                    self.wfile.write(b"\x81" + length + data)

                def receive():
                    opcode, length = self.rfile.read(2)
                    case.assertIn(opcode, (0x81, 0x82))
                    case.assertTrue(length & 128, "client frame must be masked")
                    size = length & 127
                    if size >= 126:
                        size = int.from_bytes(self.rfile.read(2 if size == 126 else 8), "big")
                    case.assertLessEqual(size, 1_000_000)
                    mask = self.rfile.read(4)
                    data = self.rfile.read(size)
                    case.assertEqual(len(data), size)
                    return opcode, bytes(b ^ mask[i % 4] for i, b in enumerate(data))

                if inference is not None:
                    case.assertEqual(self.path, "/api-ws/v1/inference")
                    case.assertNotIn("OpenAI-Beta", self.headers)
                    case.assertEqual(self.headers["Authorization"], "Bearer offline-fixture")
                    inference(receive, send)
                    return

                case.assertEqual(self.path, "/asr")
                case.assertEqual(self.headers["OpenAI-Beta"], "realtime=v1")
                send({"type": "session.created"})
                while True:
                    opcode, data = receive()
                    case.assertEqual(opcode, 0x81)
                    event = json.loads(data)["type"]
                    if event == "session.update":
                        send({"type": "session.updated"})
                    elif event == "session.finish":
                        send({"type": "conversation.item.input_audio_transcription.completed", "transcript": "sample speech"})
                        send({"type": "session.finished"})
                        return

            def do_POST(self):
                requests.append(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(response)))
                self.end_headers()
                self.wfile.write(response)

        with HTTPServer(("127.0.0.1", 0), Fixture) as server:
            self.env.update(NO_PROXY="127.0.0.1", no_proxy="127.0.0.1")
            self.config["llm"].update(apiKey="local-fixture", baseUrl=f"http://127.0.0.1:{server.server_port}/v1")
            address = f"ws://127.0.0.1:{server.server_port}"
            if inference is None:
                self.config["asr"] = {"endpoint": address + "/asr"}
            else:
                self.config["asr"]["endpoint"] = address + "/api-ws/v1/inference"
            thread = threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True)
            thread.start()
            try:
                result = self.invoke(*args)
            finally:
                server.shutdown()
                thread.join()
        if errors:
            raise errors[0]
        return result, requests

    def test_polish_and_translation_send_independent_efforts(self):
        payload = {"choices": [{"message": {"content": "OK."}}]}
        self.config["llm"].update(disableThinking=True, reasoningEffort=" LOW ", translateReasoningEffort=" HIGH ")
        for flags, effort in [((), "low"), (("--translate",), "high"), (("--translate",), "none")]:
            with self.subTest(effort=effort):
                if effort == "none":
                    self.config["llm"]["translateReasoningEffort"] = "none"
                result, requests = self.invoke_local_llm(200, payload, "polish", *flags, "sample speech")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(len(requests), 1)
                body = requests[0]
                self.assertEqual(body["reasoning_effort"], effort)
                self.assertNotIn("enable_thinking", body)
                self.assertNotIn("thinking", body)
                if effort == "none":
                    self.assertEqual(body["temperature"], 0.1)
                else:
                    self.assertNotIn("temperature", body)

    def test_polish_translate_one_character_uses_one_local_request(self):
        payload = {"choices": [{"message": {"content": "OK."}, "finish_reason": "stop"}]}
        result, requests = self.invoke_local_llm(200, payload, "polish", "--translate", "--app", "Echo", "好")
        self.assertEqual(result.returncode, 0)
        self.assertIn("OK.", result.stdout)
        self.assertNotIn("local-fixture", result.stdout + result.stderr)
        self.assertEqual(len(requests), 1)
        system, user = requests[0]["messages"]
        self.assertIn("native-English", system["content"])
        self.assertIn("Active app context: Echo", user["content"])
        self.assertIn("<transcript>\n好\n</transcript>", user["content"])

    def test_polish_app_cannot_inject_titles_or_fences(self):
        payload = {"choices": [{"message": {"content": "OK."}}]}
        for flags in [(), ("--translate",)]:
            for name, expected in [("Echo - Hidden - Other", "Echo"), (" - Hidden", None),
                                   ("Echo\nHidden", None), ("Echo<recent_history>Hidden", None),
                                   ("X" * 65, None)]:
                with self.subTest(flags=flags, name=name):
                    result, requests = self.invoke_local_llm(200, payload, "polish", *flags, "--app", name, "sample speech")
                    self.assertEqual(result.returncode, 0)
                    self.assertEqual(len(requests), 1)
                    body = json.dumps(requests[0], ensure_ascii=False)
                    for forbidden in ["Hidden", "Other", "<recent_history>", "X" * 65]:
                        self.assertNotIn(forbidden, body)
                    prefix = "Active app context: " if flags else "当前输入场景（前台应用）："
                    user = requests[0]["messages"][1]["content"]
                    if expected:
                        self.assertTrue(user.startswith(prefix + expected + "\n"))
                    else:
                        self.assertNotIn(prefix, user)

    def test_inference_replay_duplex_frames_hotwords_and_safe_errors(self):
        sample = self.root / "inference.pcm"
        pcm = bytes(range(256)) * 25 + b"\x01\x02"
        sample.write_bytes(pcm)
        vocab = self.config_dir / "vocab.txt"
        vocab.write_text("Echo\necho\nSwfit -> Swift\n私有热词\n", encoding="utf-8")
        self.config["vocabPath"] = str(vocab)
        self.config["asr"] = {"model": " qwen-audio-4-asr-streaming ", "vadSilenceMs": 1234}

        def exchange(receive, send):
            opcode, data = receive()
            self.assertEqual(opcode, 0x81)
            request = json.loads(data)
            task_id = request["header"]["task_id"]
            self.assertRegex(task_id, r"^[0-9a-f]{32}$")
            self.assertEqual(request, {
                "header": {"action": "run-task", "task_id": task_id, "streaming": "duplex"},
                "payload": {"task_group": "audio", "task": "asr", "function": "recognition",
                            "model": "qwen-audio-4-asr-streaming", "input": {},
                            "parameters": {"format": "pcm", "sample_rate": 16000, "max_sentence_silence": 1234,
                                           "disfluency_removal_enabled": False,
                                           "vocabulary": {"Echo": 4, "Swift": 4, "私有热词": 4}}}
            })
            self.assertIs(request["payload"]["parameters"]["disfluency_removal_enabled"], False)
            send({"header": {"event": "task-started", "task_id": task_id}})
            for offset in range(0, len(pcm), 3200):
                self.assertEqual(receive(), (0x82, pcm[offset:offset + 3200]))
            self.assertEqual(receive(), (0x82, bytes(32000 * 320 // 1000)))
            opcode, data = receive()
            self.assertEqual(opcode, 0x81)
            self.assertEqual(json.loads(data), {
                "header": {"action": "finish-task", "task_id": task_id, "streaming": "duplex"},
                "payload": {"input": {}}
            })
            if fail:
                send({"header": {"event": "task-failed", "task_id": task_id, "error_code": "private-code",
                                 "error_message": "private-body 私有热词 offline-fixture"}})
            else:
                send({"header": {"event": "result-generated", "task_id": task_id},
                      "payload": {"output": {"sentence": {"sentence_end": True, "text": "回环转写完成。"}}}})
                send({"header": {"event": "task-finished", "task_id": task_id}})
            completed.append(task_id)

        completed = []
        for fail in (False, True):
            with self.subTest(fail=fail):
                result, requests = self.invoke_local_llm(200, {}, "replay", "--fast", "--verbose", "--no-polish",
                                                         sample, inference=exchange)
                self.assertEqual(result.returncode, int(fail), result.stderr)
                self.assertEqual(requests, [])
                self.assertEqual(len(completed), 1 + int(fail))
                for secret in ("私有热词", "Swfit", "offline-fixture", "private-code", "private-body", completed[-1]):
                    self.assertNotIn(secret, result.stdout + result.stderr)
                if fail:
                    self.assertIn("上游语音服务返回错误", result.stderr)
                else:
                    self.assertIn("回环转写完成。", result.stdout)
                    self.assertNotIn("识别告警", result.stdout)
                    logs = [line for line in result.stdout.splitlines() if line.startswith("[ws]")]
                    for event in ("-> run-task", "<- task-started", "-> finish-task", "<- task-finished"):
                        self.assertIn("[ws] " + event, logs)
                    self.assertNotIn("回环转写完成", "\n".join(logs))
                self.assertFalse((self.config_dir / "history").exists())

    def test_doctor_inference_model_single_line_and_credential_safety(self):
        self.config["asr"] = {"provider": "dashscope-inference",
                              "endpoint": "wss://example.invalid/asr?token=hidden-query"}
        for model, expected in [
            (" qwen-audio-4-asr-streaming ", "qwen-audio-4-asr-streaming"),
            ("first\nsecond\u2028third\x1btest", "first second third test"),
            ("\t \n", "未配置"), ("x" * 150, "x" * 99 + "…"),
            ("offline-fixture", "***"), ("wss://example.invalid/?token=hidden-query", "***")
        ]:
            with self.subTest(model=model):
                self.config["asr"]["model"] = model
                result = self.invoke("doctor")
                self.assertEqual(result.returncode, 0, result.stderr)
                line = "ASR 节点：wss://example.invalid/asr · 协议 dashscope-inference · 模型 " + expected
                self.assertIn(line, result.stdout.splitlines())
                for secret in ("hidden-query", "offline-fixture", "\x1b"):
                    self.assertNotIn(secret, result.stdout + result.stderr)
        self.config["asr"]["provider"] = "private-provider"
        result = self.invoke("doctor")
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("private-provider", result.stderr + result.stdout)

    def test_replay_keeps_silence_past_app_timeout_and_trailing_audio(self):
        self.config["silenceAutoStopSeconds"] = 20
        sample = self.root / "long-pause.pcm"
        pcm = bytes(21 * 32000) + b"\x34\x12" * 1600
        sample.write_bytes(pcm)
        result, requests = self.invoke_local_llm(200, {}, "replay", "--fast", "--no-polish",
                                                 "--save-history", sample)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(requests, [])
        self.assertIn("sample speech", result.stdout)
        self.assertNotIn("静默自动结束", result.stdout)
        entry = json.loads((self.config_dir / "history/entries.jsonl").read_text())
        self.assertEqual(entry["durationSeconds"], len(pcm) / 32000)
        self.assertEqual(Path(entry["audioPath"]).read_bytes()[44:], pcm)

    def test_saved_replays_never_share_recent_history(self):
        sample = self.root / "sample.pcm"
        sample.write_bytes(bytes(3200))
        history = self.config_dir / "history/entries.jsonl"
        for i, flags in enumerate([("--save-history",), ("--save-history",), ()]):
            payload = {"choices": [{"message": {"content": f"FixtureDraft{i}"}}]}
            result, requests = self.invoke_local_llm(200, payload, "replay", "--fast", *flags, sample)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(len(requests), 1)
            body = json.dumps(requests[0])
            self.assertNotIn("<recent_history>", body)
            self.assertNotIn("FixtureDraft", body)
            self.assertIn(f"FixtureDraft{i}", result.stdout)
            rows = [json.loads(line) for line in history.read_text().splitlines()]
            self.assertEqual(len(rows), min(2, i + 1))
            for row in rows:
                self.assertEqual(row["activeApp"], "echo-cli")
                self.assertTrue(row["activeAppIsBaseName"])
                self.assertTrue(row["disableRecentHistory"])
                self.assertNotIn("asrWarning", row)

    def test_translate_single_h_redacts_http_400_url_before_masking(self):
        payload = {"error": {"message": "invalid https://alice:private@api.invalid/v1?marker=xyz#frag local-fixture"}}
        result, requests = self.invoke_local_llm(400, payload, "polish", "--translate", "h")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(len(requests), 1)
        self.assertIn("<transcript>\nh\n</transcript>", requests[0]["messages"][1]["content"])
        self.assertIn("HTTP 400", result.stderr)
        self.assertIn("api.invalid", result.stderr)
        for secret in ("alice", "private", "marker", "xyz", "frag", "local-fixture", "@", "?", "#"):
            self.assertFalse(secret in result.stdout + result.stderr, "CLI leaked part of an upstream credential or URL")

    def test_replay_requires_explicit_save(self):
        sample = self.root / "sample.pcm"
        sample.write_bytes(bytes(3200))
        for flags, expected in [((), 1), (("--no-history",), 1), (("--no-history", "--save-history"), 2)]:
            result = self.invoke("replay", *flags, sample)
            self.assertEqual(result.returncode, expected)
            self.assertEqual([p.name for p in self.config_dir.iterdir()], ["config.json"])
            self.assertFalse(list(self.root.glob("echo-replay-*")))
        result = self.invoke("replay", "--save-history", sample)
        self.assertEqual(result.returncode, 1)
        self.assertIn("无效的 ASR", result.stderr)
        self.assertTrue((self.config_dir / "history").is_dir())
        self.assertTrue((self.config_dir / "recordings/pending").is_dir())
        self.assertFalse(list(self.config_dir.rglob("*.wav")))

    def test_failed_asr_only_promises_retention_when_saved(self):
        sample = self.root / "sample.pcm"
        sample.write_bytes(bytes(3200))
        # Reserve a non-listening loopback port: ASR starts, but no service can receive audio.
        with socket.socket() as unavailable:
            unavailable.bind(("127.0.0.1", 0))
            self.env.update(NO_PROXY="127.0.0.1", no_proxy="127.0.0.1")
            self.config = {"asr": {"endpoint": f"ws://127.0.0.1:{unavailable.getsockname()[1]}/offline"},
                           "llm": {"enabled": False}}
            for save in (False, True):
                with self.subTest(save=save):
                    flags = ["--save-history"] if save else []
                    result = self.invoke("replay", "--fast", *flags, sample)
                    self.assertEqual(result.returncode, 1)
                    self.assertIn("识别", result.stderr)
                    self.assertNotIn("历史菜单", result.stderr)
                    self.assertNotIn("录音已留底", result.stderr)
                    self.assertEqual("录音已保留" in result.stderr, save)
                    self.assertFalse((self.config_dir / "latency.log").exists())
                    self.assertFalse(list(self.root.glob("echo-replay-*")))
                    if not save:
                        self.assertEqual(list(self.config_dir.iterdir()), [self.config_dir / "config.json"])
                    else:
                        entry = json.loads((self.config_dir / "history/entries.jsonl").read_text())
                        self.assertEqual(entry["status"], "asr_failed")
                        self.assertIn(entry["errorMessage"], result.stderr)
                        self.assertTrue(Path(entry["audioPath"]).is_file())

    def test_doctor_silence_timeout_defaults_off_and_custom(self):
        self.assertEqual(self.config.pop("silenceAutoStopSeconds"), 60)
        for value in (None, 0, 20, 123, 600):
            with self.subTest(seconds=value):
                if value is not None:
                    self.config["silenceAutoStopSeconds"] = value
                result = self.invoke("doctor")
                self.assertEqual(result.returncode, 0, result.stderr)
                expected = "已关闭" if value == 0 else f"{value or 60} 秒（结束前 10 秒提醒）"
                self.assertIn("静默自动结束：" + expected, result.stdout.splitlines())
                self.assertEqual(json.loads((self.config_dir / "config.json").read_text()), self.config)

    def test_doctor_rejects_invalid_silence_timeout_without_echoing_config(self):
        self.config["asr"].update(apiKey="private-fixture", endpoint="wss://example.invalid/?token=hidden-value")
        for value in (10, 20.0, 601, "60", "sensitive-input"):
            with self.subTest(seconds=value):
                self.config["silenceAutoStopSeconds"] = value
                result = self.invoke("doctor")
                self.assertEqual(result.returncode, 1)
                self.assertIn("silenceAutoStopSeconds", result.stderr)
                self.assertIn("20...600", result.stderr)
                for forbidden in ("private-fixture", "hidden-value", "sensitive-input", "token="):
                    self.assertNotIn(forbidden, result.stdout + result.stderr)
                self.assertEqual(json.loads((self.config_dir / "config.json").read_text()), self.config)

    def test_doctor_fresh_asr_defaults_do_not_migrate_existing_files(self):
        fresh = subprocess.run([self.cli, "doctor"], env=self.env, text=True, capture_output=True, timeout=10)
        self.assertEqual(fresh.returncode, 0, fresh.stderr)
        self.assertIn("ASR 节点：wss://dashscope.aliyuncs.com/api-ws/v1/inference · 协议 dashscope-inference "
                      "· 模型 qwen-audio-4-asr-streaming", fresh.stdout.splitlines())
        self.assertEqual(list(self.config_dir.iterdir()), [])
        for config in [{}, {"asr": None}, {"asr": {}}, {"asr": {"endpoint": "wss://example.invalid/asr"}}]:
            with self.subTest(config=config):
                self.config = config
                result = self.invoke("doctor")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("· 协议 dashscope-realtime · 模型 qwen3-asr-flash-realtime", result.stdout)
                self.assertEqual(json.loads((self.config_dir / "config.json").read_text()), config)

    def test_doctor_accepts_partial_asr_and_hotkey(self):
        self.config = {"asr": {"apiKey": "offline-fixture"}, "hotkey": {"key": "r"}}
        result = self.invoke("doctor")
        self.assertEqual(result.returncode, 0)
        self.assertIn("ASR Key：已配置", result.stdout)
        self.assertIn("ASR 节点：wss://dashscope.aliyuncs.com/api-ws/v1/realtime · 协议 dashscope-realtime "
                      "· 模型 qwen3-asr-flash-realtime", result.stdout)
        self.assertIn("Option+R", result.stdout)
        self.assertNotIn("offline-fixture", result.stdout + result.stderr)
        self.assertNotIn("?model=", result.stdout)
        self.assertEqual(list(self.config_dir.iterdir()), [self.config_dir / "config.json"])

    def test_doctor_reasoning_defaults_inheritance_and_provider_mapping(self):
        fresh = subprocess.run([self.cli, "doctor"], env=self.env, text=True, capture_output=True, timeout=10)
        self.assertEqual(fresh.returncode, 0)
        self.assertIn("中文整理：推理档位=low（Ollama Cloud，reasoning_effort=low）", fresh.stdout)
        self.assertIn("英文直译：推理档位=high（Ollama Cloud，reasoning_effort=high） · 独立档位", fresh.stdout)
        self.assertEqual(list(self.config_dir.iterdir()), [])

        for llm, expected in [({}, "none"), ({"disableThinking": False}, "default"),
                              ({"reasoningEffort": " HIGH ", "translateReasoningEffort": " \t"}, "high")]:
            with self.subTest(expected=expected):
                self.config["llm"] = llm
                result = self.invoke("doctor")
                self.assertEqual(result.returncode, 0)
                for label in ["中文整理", "英文直译"]:
                    self.assertIn(f"{label}：推理档位={expected}", result.stdout)
                self.assertIn("继承基础档位", result.stdout)
                if expected == "default":
                    self.assertNotIn("reasoning_effort=", result.stdout)
                self.assertEqual(json.loads((self.config_dir / "config.json").read_text()), self.config)

        self.config["llm"] = {"baseUrl": "https://DashScope-Intl.AliyunCS.com/v1", "model": "QWEN-FLASH-2025",
                              "reasoningEffort": "none", "translateReasoningEffort": "High"}
        result = self.invoke("doctor")
        self.assertEqual(result.returncode, 0)
        self.assertIn("中文整理：推理档位=none（百炼，仅支持思考开关，enable_thinking=false）", result.stdout)
        self.assertIn("英文直译：推理档位=high（百炼，仅支持思考开关，enable_thinking=true）", result.stdout)
        self.assertNotIn("reasoning_effort=", result.stdout)
        self.assertEqual(list(self.config_dir.iterdir()), [self.config_dir / "config.json"])

    def test_doctor_default_hotkey_groups_do_not_create_configuration(self):
        result = subprocess.run([self.cli, "doctor"], env=self.env, text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = result.stdout.splitlines()
        self.assertIn("静默自动结束：60 秒（结束前 10 秒提醒）", lines)
        self.assertIn("主热键：Option+Space / Option+E", lines)
        self.assertIn("英文直译热键：Option+Shift+Space / Option+Shift+E", lines)
        self.assertIn("热键模式：混合模式（短按开关 / 长按松手即停）", lines)
        self.assertEqual(list(self.config_dir.iterdir()), [])

    def test_doctor_hotkey_toggle_deduplication_and_partial_conflict(self):
        self.config = {
            "hotkeyMode": "toggle",
            "hotkey": [{"key": "e"}, {"key": "E", "modifiers": ["ALT"]}, {"key": "tab"}],
            "translateHotkey": [{"key": "r"}, {"key": "TAB", "modifiers": ["option"]}, {"key": "e"}],
        }
        result = self.invoke("doctor")
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = result.stdout.splitlines()
        self.assertIn("主热键：Option+E / Option+Tab", lines)
        self.assertIn("英文直译热键：Option+Shift+R / Option+Shift+E（第 2 项与主热键冲突，已跳过）", lines)
        self.assertIn("热键模式：点按开关", lines)
        self.assertEqual(json.loads((self.config_dir / "config.json").read_text()), self.config)

    def test_doctor_reports_independent_hotkeys_and_translation_readiness(self):
        self.config = {"hotkey": {"key": "E", "modifiers": ["ALT"]},
                       "llm": {"enabled": False, "apiKey": "local-fixture"}}
        default = self.invoke("doctor")
        self.assertEqual(default.returncode, 0)
        self.assertIn("主热键：Option+E", default.stdout.splitlines())
        self.assertIn("英文直译热键：Option+Shift+Space / Option+Shift+E", default.stdout.splitlines())
        self.assertIn("热键模式：混合模式（短按开关 / 长按松手即停）", default.stdout.splitlines())
        self.assertIn("llm.enabled", default.stdout)
        self.assertNotIn("local-fixture", default.stdout + default.stderr)
        self.config["llm"]["enabled"] = True
        for key, expected in [
            (None, "已关闭"), ([], "已关闭"), ({"key": "R"}, "Option+Shift+R"),
            ({"modifiers": ["option", "alt"]}, "未注册（第 1 项与主热键冲突，已跳过）"),
            ({"key": "local-fixture"}, "未注册（第 1 项按键或修饰键无效）"),
            ({"modifiers": []}, "未注册（第 1 项按键或修饰键无效）"),
        ]:
            with self.subTest(expected=expected):
                self.config["translateHotkey"] = key
                result = self.invoke("doctor")
                self.assertEqual(result.returncode, 0)
                self.assertIn("主热键：Option+E", result.stdout.splitlines())
                self.assertIn("英文直译热键：" + expected, result.stdout.splitlines())
                self.assertIn("英文翻译：已就绪", result.stdout)
                self.assertNotIn("local-fixture", result.stdout + result.stderr)
        self.config = {"hotkey": {"key": "bogus"}}
        result = self.invoke("doctor")
        self.assertEqual(result.returncode, 0)
        self.assertIn("主热键：未注册（第 1 项按键或修饰键无效；没有有效的主热键）", result.stdout.splitlines())
        self.assertIn("英文直译热键：Option+Shift+Space / Option+Shift+E", result.stdout.splitlines())
        self.assertIn("llm.apiKey", result.stdout)

    def test_doctor_redacts_path_credentials(self):
        self.config["llm"]["apiKey"] = "llm-offline-value"
        for path in ("sk-secret123456", "llm-offline-value"):
            with self.subTest(path=path):
                self.config["asr"]["endpoint"] = "wss://asr.invalid/proxy/offline-fixture/v1"
                self.config["llm"]["baseUrl"] = f"https://llm.invalid/proxy/{path}/v1"
                result = self.invoke("doctor")
                self.assertEqual(result.returncode, 0)
                self.assertIn("wss://asr.invalid", result.stdout)
                self.assertIn("https://llm.invalid", result.stdout)
                for secret in ("offline-fixture", path):
                    self.assertNotIn(secret, result.stdout + result.stderr)

    def test_doctor_never_prints_url_credentials(self):
        self.config["asr"]["endpoint"] = "wss://user:pass@asr.invalid:444/path?api_key=xxx&token=yyy#frag"
        self.config["llm"]["baseUrl"] = "https://llm.invalid/v1?private=xyz#frag"
        result = self.invoke("doctor")
        self.assertEqual(result.returncode, 0)
        self.assertIn("wss://asr.invalid:444/path", result.stdout)
        self.assertIn("https://llm.invalid/v1", result.stdout)
        for secret in ("user:pass", "xxx", "yyy", "xyz", "#frag", "offline-fixture"):
            self.assertNotIn(secret, result.stdout + result.stderr)

    def test_history_mode_badges_are_read_only(self):
        history = self.config_dir / "history/entries.jsonl"
        history.parent.mkdir()
        rows = [
            ("completed", "translate_to_english", "Hello", "[EN] Hello"),
            ("polish_failed", "translate_to_english", None, "[翻译失败] 原文"),
            ("raw_saved", "translate_to_english", None, "[待翻译] 原文"),
            ("completed", "future", "Draft", "[未知模式] Draft"),
            ("polish_failed", "polish", None, "[未润色] 原文"),
        ]
        history.write_text("".join(json.dumps({
            "id": str(i), "createdAt": f"2026-01-01T00:00:0{i}Z", "durationSeconds": 1,
            "rawText": "原文", "polishedText": text, "status": status, "outputMode": mode,
        }) + "\n" for i, (status, mode, text, _) in enumerate(rows)))
        before = history.read_bytes()
        for flags in [(), ("--all",)]:
            result = self.invoke("history", *flags)
            self.assertEqual(result.returncode, 0)
            for _, _, _, expected in rows:
                self.assertIn(expected, result.stdout)
            self.assertEqual(history.read_bytes(), before)

    def test_history_shows_stored_latencies_including_zero_and_missing(self):
        history = self.config_dir / "history/entries.jsonl"
        history.parent.mkdir()
        timings = [{"asrLatencyMs": 340, "polishLatencyMs": 790}, {"asrLatencyMs": 0}, {}]
        history.write_text("".join(json.dumps({
            "id": str(i), "createdAt": f"2026-01-01T00:00:0{i}Z", "durationSeconds": 1,
            "rawText": "原文", "status": "completed", **timing,
        }) + "\n" for i, timing in enumerate(timings)))
        for flags in [(), ("--all",)]:
            result = self.invoke("history", *flags)
            self.assertEqual(result.returncode, 0)
            self.assertIn("ASR收尾 340ms, LLM 790ms", result.stdout)
            self.assertIn("ASR收尾 0ms, LLM -", result.stdout)
            self.assertIn("ASR收尾 -, LLM -", result.stdout)
            self.assertFalse((self.config_dir / "latency.log").exists())

    def test_history_truncates_by_default_and_supports_all(self):
        history_dir = self.config_dir / "history"
        history_dir.mkdir()
        entries = [
            json.dumps({
                "id": f"e-{i}",
                "createdAt": f"2026-12-19T12:{i:02d}:00Z",
                "durationSeconds": 1.5,
                "rawText": f"原文 {i}",
                "polishedText": f"整理 {i}",
                "status": "completed",
            }, ensure_ascii=False)
            for i in range(25)
        ]
        (history_dir / "entries.jsonl").write_text("\n".join(entries) + "\n")

        default_out = self.invoke("history")
        self.assertEqual(default_out.returncode, 0)
        self.assertIn("仅展示最近 20 条（共 25 条）", default_out.stdout)
        self.assertIn("[20] ", default_out.stdout)
        self.assertNotIn("[21] ", default_out.stdout)

        all_out = self.invoke("history", "--all")
        self.assertEqual(all_out.returncode, 0)
        self.assertIn("[25] ", all_out.stdout)
        self.assertNotIn("仅展示最近 20 条", all_out.stdout)

        bad_arg = self.invoke("history", "--unknown")
        self.assertEqual(bad_arg.returncode, 2)


if __name__ == "__main__":
    unittest.main()
