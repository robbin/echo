# Echo

[![CI](https://github.com/robbin/echo/actions/workflows/ci.yml/badge.svg)](https://github.com/robbin/echo/actions/workflows/ci.yml)
[![Latest Release](https://img.shields.io/github/v/release/robbin/echo)](https://github.com/robbin/echo/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000.svg)
![Swift 6 · Zero Dependencies](https://img.shields.io/badge/Swift-6%20%C2%B7%200%20deps-F05138.svg)

English | [简体中文](README.zh-CN.md)

Echo is a minimal, native macOS menu bar voice-to-text app written in pure Swift with zero third-party dependencies. It builds with Apple Command Line Tools alone (no full Xcode required) and runs without any heavy local AI daemon.

Press a global hotkey to dictate. Echo streams audio to your ASR service, saves the transcript locally, then optionally polishes it or translates it into English. For automatic paste, Echo checks the foreground app and tries to restore the original clipboard without overwriting newer copies.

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
- **Automatic paste safeguards**: A non-activating `NSPanel` keeps focus on your app. Echo checks its PID, skips known secure fields and marks temporary clipboard entries as transient. Temporary writes and restoration stay on this Mac. Clipboard managers may ignore these markers.
- **Recoverable recordings**: Incrementally writes local 16 kHz WAV audio to `recordings/pending/`, atomically persists the raw ASR transcript before polishing/translation, supports continuous multi-minute dictation (server-side segmentation and automatic reconnection), and chunks long transcripts (default ≥ 1,800 chars) concurrently.
- **Dual-layer personal vocabulary**: Plain-text `~/.config/echo/vocab.txt` supplies ASR hotwords or context and guides LLM polishing (`term` and `wrong -> right` mappings).
- **Bring your own keys**: Echo connects directly to DashScope ASR and your chosen OpenAI-compatible LLM. No Echo account or telemetry. Local files live under `~/.config/echo/` by default (`0700` directories, `0600` files).

## Requirements

- macOS 14.0 (Sonoma) or later
- Apple Command Line Tools with a Swift 6 toolchain (`xcode-select --install`, no full Xcode needed). Check with `swift --version`. All four SwiftPM targets use Swift 6 language mode.
- Python 3.9+ for offline scripts and tests. Use `/usr/bin/python3` if it meets this requirement, or Homebrew Python 3.9+ (`python3 --version`).
- Alibaba DashScope API key (`DASHSCOPE_API_KEY`) with access to the selected streaming ASR model (default: `qwen-audio-4-asr-streaming`)
- Optional: OpenAI-compatible LLM API key for polishing and English translation (disable via `llm.enabled: false` for raw ASR only)

## Quick Start

### 1. Build and Install Locally

Echo is distributed as source through the [official repository](https://github.com/robbin/echo) and its [Git tags](https://github.com/robbin/echo/tags). There are no prebuilt binaries or Apple-notarized installers.

```bash
git clone https://github.com/robbin/echo.git
cd echo
./scripts/install.sh
```

`./scripts/install.sh` runs offline tests, compiles a Release `build/Echo.app`, verifies its code signature, atomically replaces `/Applications/Echo.app` (use `--dest` to override, `--no-launch` to skip launch), and starts Echo. The build is staged and verified before replacing the previous artifact. Installation refuses symlink targets and existing bundles without an executable Echo binary and matching application metadata.

Builds use a local ad-hoc signature (`-`) by default, without Developer ID signing or Apple notarization. Reusing a self-signed certificate only stabilizes the local signing identity and can reduce repeated Microphone and Accessibility prompts. Create one in Keychain Access (e.g. `Echo Dev`) and run:

```bash
ECHO_SIGN_IDENTITY="Echo Dev" ./scripts/install.sh
```

Verify the build and the default installation (adjust the second path if you used `--dest`):

```bash
codesign --verify --deep --strict --verbose=1 build/Echo.app
codesign --verify --deep --strict --verbose=1 /Applications/Echo.app
```

`codesign --verify` checks the signature integrity of the local artifact. For source provenance, check the official repository and the corresponding version tag. To roll back, check out a known-good tag and rebuild and reinstall from it. Reinstallation leaves configuration and history under `~/.config/echo/` intact.

### 2. Configure API Keys

Open `config.json` from the menu bar after first launch. Echo creates it if missing. To start from [config.example.json](config.example.json) instead, copy it only if you have no existing configuration:

```bash
mkdir -p -m 700 ~/.config/echo
cp -n config.example.json ~/.config/echo/config.json
chmod 600 ~/.config/echo/config.json
```

Set `asr.apiKey` and `llm.apiKey` privately, or leave them empty and provide the environment variables named by `apiKeyEnv` to the Echo process. An app launched from Finder may not inherit your shell environment. For transcription only, explicitly set `llm.enabled` to `false`.

### 3. Dictate and Paste

1. Press `Option+Space` or `Option+E` and allow Microphone access. Tap again to stop, or hold for at least 400 ms and release to stop. Releasing after a long hold during startup cancels it.
2. Enable Echo in System Settings → Privacy & Security → Accessibility for automatic paste. Without it, paste the copied text with `Cmd+V`. Cancel from the capsule, the menu or with `Esc` when the menu shows it.
3. Start with `Option+Shift+Space` or `Option+Shift+E` for English. The starting shortcut sets the language; either group can stop recording. The menu's default-English switch resets on relaunch. Translation requires a working LLM and never pastes Chinese as a fallback.

After 60 seconds of silence by default, Echo stops without pasting. It copies the result only if the clipboard is unchanged and the foreground app still matches the one at stop. Otherwise, look in recent history. The last 10 seconds show a countdown. Holding the initiating key in hybrid mode raises the enabled timeout to at least five minutes.

## Common LLM Provider Configurations

Merge one of these `llm` objects into your configuration, keeping your ASR and hotkey settings. Echo appends `/chat/completions` to the base URL. Run `swift run echo-cli doctor` to inspect effective settings offline. It cannot verify model availability.

### Ollama Cloud (default)

```json
{
  "llm": {
    "enabled": true,
    "baseUrl": "https://ollama.com/v1",
    "model": "deepseek-v4.1-flash",
    "apiKey": "",
    "apiKeyEnv": "OLLAMA_API_KEY",
    "disableThinking": false,
    "reasoningEffort": "low",
    "translateReasoningEffort": "high"
  }
}
```

Echo sends `reasoning_effort` for explicit levels. Set a level to `"none"` to disable thinking for that mode.

### DeepSeek

```json
{
  "llm": {
    "enabled": true,
    "baseUrl": "https://api.deepseek.com",
    "model": "deepseek-flash",
    "apiKey": "",
    "apiKeyEnv": "DEEPSEEK_API_KEY",
    "disableThinking": false,
    "reasoningEffort": "low",
    "translateReasoningEffort": "high"
  }
}
```

For explicit levels on DeepSeek, Echo sends both `thinking.type` and `reasoning_effort`. Actual support depends on the model.

### Alibaba DashScope

```json
{
  "llm": {
    "enabled": true,
    "baseUrl": "https://dashscope.aliyuncs.com/compatible-mode/v1",
    "model": "qwen-flash",
    "apiKey": "",
    "apiKeyEnv": "DASHSCOPE_API_KEY",
    "disableThinking": false,
    "reasoningEffort": "low",
    "translateReasoningEffort": "high"
  }
}
```

This example uses the same environment variable for ASR and the LLM. For `qwen-flash` and `qwen-flash-*`, Echo sends only the `enable_thinking` switch: both `low` and `high` turn it on.

### ASR-only mode

```json
{
  "asr": { "provider": "dashscope-inference", "apiKey": "", "apiKeyEnv": "DASHSCOPE_API_KEY" },
  "llm": { "enabled": false }
}
```

This returns raw transcripts without polishing, numerical rewriting, translation or history retries. Audio still goes to the ASR service. Leaving the LLM enabled without a key can lead to failed polishing attempts and a growing `recordings/pending/` directory.

## Configuration Reference

Edit `~/.config/echo/config.json` or set `ECHO_CONFIG_DIR` to use another directory. The tables show fresh-install defaults. Missing or `null` fields generally use defaults, subject to the ASR, reasoning and translation binding rules below. Wrong types and out-of-range numbers fail to load. Decimal values must be finite. Ranges include both endpoints unless noted.

### Speech recognition (`asr`)

With no config file, Echo uses DashScope Inference and `qwen-audio-4-asr-streaming`. Upgrading does not rewrite an existing file. An empty JSON object (`{}`), a missing, null or empty `asr` section, a key alone, or a proxy path such as `/asr` keeps Realtime. When `provider` is omitted or null, only the exact path `/api-ws/v1/inference` selects Inference (ignoring case and trailing slashes). An explicit provider takes precedence.

To switch, set `asr.provider` to `"dashscope-inference"` or, to switch back, `"dashscope-realtime"`. Keep your credentials. For the standard service, remove both `endpoint` and `model` from that object so Echo picks the matching pair. Explicit values, including blank strings, are not replaced. For a proxy, keep its URL and specify the matching protocol and model. Check the result with `swift run echo-cli doctor`.

- Inference uses the defaults below. For another compatible model, such as `qwen-audio-3.1-asr-flash-streaming`, change `model` only.
- Realtime defaults to `qwen3-asr-flash-realtime` at `wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime`. Changing `model` does not rewrite the URL query.

| Field | Default | Meaning and accepted values |
| --- | --- | --- |
| `asr.provider` | `"dashscope-inference"` | WebSocket protocol: `dashscope-inference` or `dashscope-realtime`. |
| `asr.endpoint` | `wss://dashscope.aliyuncs.com/api-ws/v1/inference` | WebSocket URL (`ws` or `wss`) with a host and no embedded credentials. Use `wss` for remote services. |
| `asr.model` | `"qwen-audio-4-asr-streaming"` | Inference sends this name in `run-task` and rejects a blank value. |
| `asr.apiKey` | `""` | A nonblank key takes priority over the environment. |
| `asr.apiKeyEnv` | `"DASHSCOPE_API_KEY"` | Name of the fallback environment variable. |
| `asr.vadThreshold` | `0.2` | `dashscope-realtime` only: server voice activity threshold, `-1.0` to `1.0`. Lower values increase sensitivity. |
| `asr.vadSilenceMs` | `800` | Both protocols: pause for ending an utterance, 200–6000 ms (integer). Does not stop recording. |

### Polishing and translation (`llm`)

| Field | Default | Meaning and accepted values |
| --- | --- | --- |
| `llm.enabled` | `true` | Set to `false` for ASR only. |
| `llm.baseUrl` | `https://ollama.com/v1` | HTTP(S) API root with a host and no credentials, query or fragment. Use HTTPS for remote services. |
| `llm.model` | `"deepseek-v4.1-flash"` | Provider's model identifier. |
| `llm.apiKey` | `""` | A nonblank key takes priority over the environment. |
| `llm.apiKeyEnv` | `"OLLAMA_API_KEY"` | Name of the fallback environment variable. |
| `llm.disableThinking` | `false` | Legacy fallback when the base level is missing, null or blank: `true` disables thinking; `false` uses the provider default. |
| `llm.reasoningEffort` | `"low"` | Base level for polishing. `"none"` disables thinking; other nonblank strings request provider-specific levels. |
| `llm.translateReasoningEffort` | `"high"` | English override. Missing, null or blank inherits the base level. |
| `llm.temperature` | `0.1` | 0–2. Omitted when explicitly requesting thinking. |
| `llm.timeoutSeconds` | `120` | Request timeout in seconds, greater than 0 and at most 3600. |
| `llm.minCharsToPolish` | `4` | 0–10000 characters. Only affects automatic Chinese polishing, not translation or manual retries. |
| `llm.chunkPolishThresholdChars` | `1800` | 0–1000000 characters after trimming. Set to 0 to disable splitting. |
| `llm.chunkTargetChars` | `850` | 1–100000 characters; the splitter uses a minimum target of 200. |
| `llm.maxConcurrentChunks` | `3` | 1–32 parallel chunks. |

Character counts and concurrency are integers. Existing JSON files use legacy reasoning defaults: if `disableThinking` is missing it defaults to `true`, but an explicit effort wins. Without any reasoning fields, even when `llm` is omitted, both modes keep thinking off. Saving a menu toggle preserves inheritance.

Long transcripts split at paragraph or sentence boundaries where possible and rejoin in source order. A formatting hint at 150 characters is independent of splitting. Each successful JSON or SSE response is limited to 4 MiB, with a 1 MiB limit per SSE line. Echo discards incomplete or oversized results instead of returning a partial draft.

### Recording, shortcuts and storage (top level)

| Field | Default | Meaning and accepted values |
| --- | --- | --- |
| `asr` / `llm` | Objects above | Partial objects are accepted. See the ASR and reasoning compatibility rules above. |
| `hotkeyMode` | `"hybrid"` | Tap or hold; `"toggle"` ignores releases. |
| `hotkey` | `Option+Space`, `Option+E` | Primary binding object or array. Missing or null uses defaults; an empty array is invalid. |
| `translateHotkey` | `Option+Shift+Space`, `Option+Shift+E` | English binding object or array. Omit for defaults; null or an empty array disables this group. |
| `vocabPath` | `""` | Defaults to `vocab.txt` in the config directory. The template spells out `~/.config/echo/vocab.txt`; both follow `ECHO_CONFIG_DIR`. |
| `historyLimit` | `1000` | 1–100000 history entries. The menu shows up to 20. |
| `keepAudioRecordings` | `1000` | 0–100000 completed, warning-free WAVs. Excludes pending files. |
| `pasteRestoreDelayMs` | `150` | 0–60000 ms; actual scheduling delay is at least 80 ms. |
| `fallbackToRawOnPolishError` | `true` | Allow raw Chinese output on polishing failure. Never applies to translation. |
| `interactionSounds` | `false` | Play recording start, stop and cancellation sounds. |
| `muteBackgroundAudio` | `true` | Mute the default output during recording. Restore only channels changed by Echo. |
| `silenceAutoStopSeconds` | `60` | Integer seconds, 20–600, or 0 to disable. Fractional notation such as `20.0` is rejected. |

Retention limits and delays are integers. During recording, changing mute from the menu updates only that setting in the active session. Other changes on disk take effect when Echo returns to idle.

## Hotkey Customization & Personal Vocabulary

### Choose your shortcuts

The default groups in `config.json` are:

```json
{
  "hotkeyMode": "hybrid",
  "hotkey": [
    { "key": "space", "modifiers": ["option"] },
    { "key": "e", "modifiers": ["option"] }
  ],
  "translateHotkey": [
    { "key": "space", "modifiers": ["option", "shift"] },
    { "key": "e", "modifiers": ["option", "shift"] }
  ]
}
```

Each explicit group replaces its defaults. A single object such as `{"hotkey":{"key":"r"}}` binds only `Option+R`. Keys can be `a`–`z`, `space`, `return` or `tab`. Include at least one modifier: `option`/`alt`, `command`/`cmd`, `control`/`ctrl` or `shift`. Missing or null keys default to `e`; missing or null modifiers default to `["option"]` for primary and `["option","shift"]` for English.

Echo keeps the first duplicate in a group. Primary shortcuts win conflicts across groups. Disabling translation shortcuts leaves the menu command available. Open the menu while idle to reload settings and see which shortcuts actually registered.

### Teach Echo your terms

Open `vocab.txt` from the menu. Use one term per line or map a common mishearing to its correction. Echo accepts `->`, `=>` and `→`. See [vocab.example.txt](vocab.example.txt).

```text
SwiftPM
PostgreSQL
K8S -> Kubernetes
Swfit → Swift
```

Echo reloads the file at the start of each recording. ASR gets standalone terms and the correct side of each mapping, not the mishearing. Inference sends them as instant hotwords (weight 4) in `parameters.vocabulary`; no cloud vocabulary setup is required. Echo ignores case when removing duplicates, skips terms longer than 64 characters and sends up to 2,000 terms totaling at most 20,000 characters. Realtime uses up to 4,000 characters of context in `corpus.text`. The LLM receives the full glossary and mappings. Include only terms you can share with these providers.

## Troubleshooting & `latency.log` Diagnostics

### No recording, pasting or hotkey response

- Check Microphone and Accessibility under System Settings → Privacy & Security. A new ad-hoc build may need fresh approval. In Keychain Access → Certificate Assistant → Create a Certificate, choose Self Signed Root and Code Signing. Check the identity with `security find-identity -v -p codesigning` and reuse the same `ECHO_SIGN_IDENTITY` when rebuilding.
- If another app owns `Option+Space`, try `Option+E`. An unavailable binding does not disable the remaining valid keys. Check the menu for conflicts and reopen it after freeing the key. `doctor` validates configuration but cannot detect system-wide ownership.
- After a manual stop, switching apps or lacking Accessibility normally means copy only. A recognized secure text field blocks both paste and temporary clipboard writes. Some apps do not expose a secure role; an unknown result, including a 50 ms timeout, follows the ordinary paste path. If Echo cannot back up the clipboard or loses ownership, recover text from recent history.

### Recover a recording

Open recent history and choose the action to reveal the recording in Finder. If no entry was saved, look in `~/.config/echo/recordings/pending/`. Pending files are outside the normal quota. A recording with a WAV warning stays there even after a successful retry. History is in `history/entries.jsonl`. Before rewriting it, Echo saves unreadable nonblank lines in `history/entries.unreadable.jsonl` (`0600`), keeping the most recent lines up to the history limit. If recovery fails, the original history stays intact. Keep both files private.

ASR receives audio and may receive personal vocabulary hints. The LLM may receive the transcript, vocabulary and the application’s base name. Only initial automatic Chinese polishing of 1–120 characters may include up to two polished drafts from the same verified window (200 characters total, within three minutes). Window titles stay local. Translation, manual retries and CLI replay do not include recent drafts. See [Security & privacy](SECURITY.md).

### Read the latest timing record

The app keeps up to 1,000 lines in `~/.config/echo/latency.log`. It omits transcripts, URLs, credentials and raw error messages. A dash means the value was not observed. Durations are in milliseconds except `dur`.

| Field | What to check |
| --- | --- |
| Timestamp and status | `ok`, `fallback`, `failed`, `cancelled` or `no_speech`. An `ok` result does not guarantee a paste. |
| `dur`, `total`, `asr`, `llm` | Recording length in seconds, total time after stop, recognition finalization and model processing. Compare `asr` and `llm` to locate a delay. |
| `reconnect`, `chunks` | Reconnection count and number of text chunks. |
| `asr_end`, `phase` | Termination reason and last ASR phase. `ready_timeout` means the connection was not ready; `finish_ack_timeout` means the final acknowledgement did not arrive in time. |
| `att`, `open`, `ready` | Connection attempts, current attempt's WebSocket opening time and time to first readiness. `ack` indicates server confirmation; `fb` indicates fallback after waiting (Realtime only). |
| `tx`, `pend`, `drop` | Audio bytes sent, pending and dropped due to buffer overflow, excluding trailing silence. At 16 kHz mono PCM16, 96,000 pending bytes represent three seconds of audio. |
| `fin`, `ack` | Finish-send state / whether a finish event arrived (1 or 0), and time from sending to acknowledgement. |
| `ws`, `net` | Peer close code and sanitized transport or HTTP code. |

While recording, Echo reconnects after a stalled handshake (2.5 seconds, including the wait for `task-started` on Inference) or a stalled audio send (3 seconds). After stop, readiness has a 4-second budget within an 8-second finalization limit. An early server finish or an empty transcript after reconnection keeps the WAV in `recordings/pending/`.

## CLI & Offline Verification

`doctor` and `history` are read-only and work offline. `doctor` shows the ASR protocol, model and endpoint without URL credentials or query parameters. `history` shows timings stored in history, not `latency.log`.

```bash
swift run echo-cli doctor
swift run echo-cli history
```

The `polish` and `replay` commands contact configured providers. Use an isolated `ECHO_CONFIG_DIR` and authorized samples. Replay uses temporary history and recordings unless you explicitly pass `--save-history`. Add `--translate` to either command for English output.

Without `--config`, `scripts/benchmark-samples.py` uses the new-install ASR and reasoning settings from [config.example.json](config.example.json) and an empty vocabulary. Pass `--config` to benchmark an existing setup with its vocabulary and compatibility rules. Benchmarks use environment credentials, not keys stored in the file.

Run all offline tests with `swift run echo-tests`. Use `swift run echo-tests --filter <pattern>` for a case-insensitive substring of a test name. `--list` prints matching names without running them; `-h` shows help. No match exits with status 1; malformed arguments exit with 2.

```bash
swift run echo-tests --filter mute
swift run echo-tests --filter=timeout --list
```

For sample benchmarks, `.pcm` files need no conversion. For other supported formats, set `ECHO_FFMPEG_BIN` to an executable path or command name. An invalid override stops conversion. Without an override, Echo checks `PATH` and then `/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg`.

[CI](.github/workflows/ci.yml) runs on pushes to `main`, pushes of `v*` tags and PRs targeting `main`. Run the full offline checks from the repository root. The syntax loop checks each script without installing the app or syncing configuration:

```bash
for script in scripts/install.sh scripts/build-app.sh scripts/test-coverage.sh scripts/sync-config.sh; do
  bash -n "$script" || exit 1
done
python3 -m unittest Tests/test_architecture.py
python3 -m unittest Tests/test_scripts.py
./scripts/test-coverage.sh
python3 -m unittest Tests/test_benchmark_samples.py
swift build --product echo-cli
python3 -m unittest Tests/test_cli.py
./scripts/build-app.sh
git diff --check
```

`scripts/test-coverage.sh` checks every Swift file under `Sources/EchoCore/`, including subdirectories (global Lines ≥ 90%, Functions ≥ 88%, Regions ≥ 85%, and every file Lines ≥ 80%).

## Documentation

- [CHANGELOG.md](CHANGELOG.md) — Tagged versions and unreleased changes
- [README.zh-CN.md](README.zh-CN.md) — Complete Chinese guide & reference
- [docs/philosophy.md](docs/philosophy.md) — Product philosophy & desktop workflow trade-offs
- [docs/design.md](docs/design.md) — Architecture, audio/ASR/LLM protocols, clipboard safety & test gates
- [docs/echo-vs-typeless.md](docs/echo-vs-typeless.md) & [docs/echo-vs-wechat-doubao.md](docs/echo-vs-wechat-doubao.md) — Product comparisons
- [AGENTS.md](AGENTS.md) & [TODO.md](TODO.md) — Engineering boundaries & roadmap

## License

[MIT License](LICENSE)
