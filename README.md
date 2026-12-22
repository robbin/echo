# Echo

[![CI](https://github.com/robbin/echo/actions/workflows/ci.yml/badge.svg)](https://github.com/robbin/echo/actions/workflows/ci.yml)
[![Latest Release](https://img.shields.io/github/v/release/robbin/echo)](https://github.com/robbin/echo/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000.svg)
![Pure Swift · Zero Dependencies](https://img.shields.io/badge/Swift-6%20%C2%B7%200%20deps-F05138.svg)

English | [简体中文](README.zh-CN.md)

Echo is a minimal, native macOS menu bar voice-to-text app written in pure Swift with zero third-party dependencies. It builds with Apple Command Line Tools alone (no full Xcode required) and runs without any heavy local AI daemon.

Press a global hotkey to start dictating—Echo streams real-time speech recognition, removes filler words and mid-sentence self-corrections, applies your personal vocabulary, verifies the active app and secure-field state, and pastes cleanly without stealing focus or polluting your clipboard history.

For full Chinese documentation, design philosophy, and product comparisons, see [README.zh-CN.md](README.zh-CN.md), [docs/philosophy.md](docs/philosophy.md), [docs/echo-vs-typeless.md](docs/echo-vs-typeless.md), and [docs/echo-vs-wechat-doubao.md](docs/echo-vs-wechat-doubao.md).

## Preview

| Non-activating Recording Capsule | Menu Bar Controls & History |
| :---: | :---: |
| <img src="docs/images/recording-capsule.png" alt="Echo recording capsule" width="275" /> | <img src="docs/images/menu-bar.png" alt="Echo menu bar dropdown while recording" width="320" /> |
| <img src="docs/images/recording-capsule-en.png" alt="Echo English translation recording capsule" width="304" /> | <img src="docs/images/menu-bar-en.png" alt="Echo menu bar English translation entry" width="320" /> |

## Highlights

- **Pure Swift, zero dependencies**: Built directly on AppKit, Foundation, AVAudioEngine, and Carbon—minimal memory and battery footprint, with `Sources/EchoCore/` strictly Foundation-only.
- **Hybrid tap-or-hold hotkeys**: Defaults to `Option+Space` and `Option+E` (no single-key `Fn` hijacking, no Input Monitoring permission). Short-press toggles long dictation; press-and-hold (≥ 400 ms) stops on release.
- **Direct Chinese-to-English dictation**: Press `Option+Shift+Space` or `Option+Shift+E` (or toggle continuous English mode in the menu) to dictate in Chinese and output idiomatic English directly while preserving the raw transcript.
- **Focus-safe & clipboard-safe pasting**: Non-activating `NSPanel` capsule never steals window focus. Before pasting, Echo verifies the foreground PID, skips explicit secure password fields (`kAXSecureTextFieldSubrole`, bounded 50 ms background AX check), scopes transient pasteboard writes to `.currentHostOnly` (no Universal Clipboard leak), marks payloads transient for clipboard managers (Raycast, Paste, Maccy, Alfred), and restores your original clipboard afterward.
- **Never loses long dictations**: Incrementally writes local 16 kHz WAV audio to `recordings/pending/`, atomically persists the raw ASR transcript before polishing/translation, supports continuous multi-minute dictation (`server_vad` + auto-reconnect), and chunks long transcripts (default ≥ 1,800 chars) concurrently.
- **Dual-layer personal vocabulary**: Plain-text `~/.config/echo/vocab.txt` feeds both upstream realtime ASR hints and downstream LLM polishing (`term` and `wrong -> right` mappings).
- **BYO keys, local-only data**: Connects directly to Alibaba DashScope realtime ASR (`qwen3-asr-flash-realtime`) and any OpenAI-compatible LLM (Ollama Cloud, DeepSeek, DashScope, etc.). Zero telemetry, zero accounts; all config, history, and audio stay under `~/.config/echo/` (`0700` dir, `0600` files).

## Requirements

- macOS 14.0 (Sonoma) or later
- Apple Command Line Tools (`xcode-select --install`, no full Xcode needed)
- Alibaba DashScope API key for realtime ASR (`DASHSCOPE_API_KEY`)
- Optional: OpenAI-compatible LLM API key for polishing and English translation (disable via `llm.enabled: false` for raw ASR only)

## Quick Start

### 1. Build and Install Locally

```bash
git clone https://github.com/robbin/echo.git
cd echo
./scripts/install.sh
```

`./scripts/install.sh` runs offline tests, compiles a Release `build/Echo.app`, verifies its code signature, atomically replaces `/Applications/Echo.app` (use `--dest` to override, `--no-launch` to skip launch), and starts Echo.

To preserve macOS Microphone and Accessibility permissions across rebuilds, create a free local code-signing certificate in Keychain Access (e.g. `Echo Dev`) and pass:

```bash
ECHO_SIGN_IDENTITY="Echo Dev" ./scripts/install.sh
```

### 2. Configure API Keys

Copy [config.example.json](config.example.json) into `~/.config/echo/config.json` (or open it from the menu bar):

```bash
mkdir -p -m 700 ~/.config/echo
cp config.example.json ~/.config/echo/config.json
chmod 600 ~/.config/echo/config.json
```

Fill in `asr.apiKey` / `llm.apiKey` or leave them empty to read `DASHSCOPE_API_KEY` and `OLLAMA_API_KEY` / `DEEPSEEK_API_KEY` from your environment. Optional personal vocabulary lives at `~/.config/echo/vocab.txt` (see [vocab.example.txt](vocab.example.txt)).

Echo rejects out-of-range numeric settings. For configuration ranges and defaults, hotkey customization, `silenceAutoStopSeconds`, `latency.log` diagnostics, and `echo-cli` flags, see [README.zh-CN.md](README.zh-CN.md) and [docs/design.md](docs/design.md).

## CLI & Offline Verification

`echo-cli` provides offline diagnostics (`doctor`, `history`) and isolated testing (`polish`, `replay`):

```bash
swift run echo-cli doctor
swift run echo-cli history
```

Run the full offline verification suite (identical to [GitHub Actions CI](.github/workflows/ci.yml)):

```bash
python3 -m unittest Tests/test_architecture.py
./scripts/test-coverage.sh
python3 -m unittest Tests/test_benchmark_samples.py
swift build --product echo-cli
python3 -m unittest Tests/test_cli.py
bash -n scripts/install.sh scripts/build-app.sh scripts/test-coverage.sh
./scripts/build-app.sh
git diff --check
```

`scripts/test-coverage.sh` enforces full-file coverage across all `Sources/EchoCore/*.swift` files (global Lines ≥ 90%, Functions ≥ 88%, Regions ≥ 85%, and every file Lines ≥ 80%).

## Documentation

- [README.zh-CN.md](README.zh-CN.md) — Complete Chinese guide & reference
- [docs/philosophy.md](docs/philosophy.md) — Product philosophy & desktop workflow trade-offs
- [docs/design.md](docs/design.md) — Architecture, audio/ASR/LLM protocols, clipboard safety & test gates
- [docs/echo-vs-typeless.md](docs/echo-vs-typeless.md) & [docs/echo-vs-wechat-doubao.md](docs/echo-vs-wechat-doubao.md) — Product comparisons
- [AGENTS.md](AGENTS.md) & [TODO.md](TODO.md) — Engineering boundaries & roadmap

## License

[MIT License](LICENSE)
