# Changelog

All notable changes to Echo are documented here, following [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Dates below come from the annotated Git tags (UTC+08:00), not independently verified publication dates.

## [Unreleased]

## [2.1.0] - 2026-12-31

We recommend upgrading to 2.1.0 for Qwen-Audio-4-ASR-Streaming and safer recovery after reconnects. Existing Realtime users can upgrade without changing their configuration.

### Added

- Added DashScope's duplex WebSocket protocol at `/api-ws/v1/inference` for `qwen-audio-4-asr-streaming` and compatible models. Echo waits for the matching task to start before streaming binary PCM.
- Added instant hotwords from `vocab.txt`. Echo sends preferred spellings, not the misheard side of a correction. No cloud vocabulary setup is required.
- `echo-cli doctor` now shows the ASR protocol and model alongside the sanitized endpoint.

### Changed

- New installations and benchmarks without `--config` now use `dashscope-inference` and `qwen-audio-4-asr-streaming`. Existing files keep Realtime, including partial configurations and custom proxy paths, unless they select Inference explicitly or omit the provider and use the exact Inference path.

### Fixed

- Preserve the WAV and warn about incomplete transcription if the server returned text before the first audio send completed and the connection then dropped.

### Security

- Validate task IDs and event field types before accepting results or finish acknowledgements. Reject unsupported providers without echoing user input.
- Map Inference failures to local messages instead of exposing upstream error codes, response text or private hotwords.

## [2.0.1] - 2026-12-23

### Added

- Added offline checks for the exact SwiftPM target graph, Swift 6 settings, Core and CLI imports, documentation links, script helpers and build failure handling. CI now also runs on `v*` tag pushes and reports Python and Bash versions.
- Added `ECHO_FFMPEG_BIN` for sample conversion. Without an override, benchmarks check `PATH` before the Homebrew fallback. Invalid overrides and missing FFmpeg are reported explicitly; raw PCM needs no converter.

### Changed

- Unified local, PR and CI verification steps, including a separate syntax check for each shell script. Documented Python 3.9+, source-only distribution, signature verification and rollback.
- Clarified what ASR and LLM providers receive, the limits on recent context, clipboard manager behavior and private recovery files. Added M4A and MP3 samples to Git ignore rules.

### Fixed

- Scan nested Swift sources consistently and reject unsafe symlinks. Import checks now handle comments, strings, attributes and multiple declarations per line. Coverage checks use one recursive source list and distinguish same-named files in different directories.
- Preserve unreadable history rows, including invalid UTF-8 and unknown statuses, before rewriting history. The private `entries.unreadable.jsonl` archive follows the history limit and stays idempotent across interrupted retries. Archive failure leaves the original history intact and rolls back recording moves.

### Security

- Validate build paths and metadata before compilation. Generate and check the plist in private staging, sign and strictly verify the bundle, then publish it atomically. Installation checks the identity of an existing Echo app before replacing it.
- Reject unsafe sync targets and malformed UTF-8, JSON or configuration sections before replacement. If a sync stops partway through, report which files were replaced and which remain.

## [2.0.0] - 2026-12-22

### Added

- Filter offline tests by name with `echo-tests --filter <pattern>` or `--filter=<pattern>`. Use `--list` to preview matches. Empty selections fail instead of reporting a passing run.
- Added regression tests for output device availability and mute recovery, private config replacement, menu updates, numeric bounds, unaligned PCM, response limits, broken HTTP error streams and non-cooperative timeouts.
- Added architecture and README link checks, bilingual configuration and troubleshooting guides, contribution and security guidance, and separate checklists for hardware and live model verification.

### Changed

- Enabled Swift 6 language mode for the core library, app, CLI and tests. Split app sessions and menus, ASR protocol and diagnostics, and LLM chunking, prompts and stream parsing into separate files.
- Moved shared core state behind a single lock abstraction. Isolated UI and engine lifetimes on the main actor and kept audio meter writes nonblocking.
- Reject out-of-range numeric settings when loading configuration (including DashScope VAD bounds `-1.0...1.0` and `200...6000` ms). CI checks each shell script separately, including `sync-config.sh`.

### Fixed

- Use tri-state device availability (`alive`/`offline`/`unknown`) so mute recovery clears only confirmed-offline devices, always sends `setMute(false)` for tracked channels without trusting potentially stale `isMuted` reads, retains failures for retry, and handles default device changes. Probe up to 64 output channels when master mute is unavailable.
- Read PCM levels safely from odd-offset buffers. Stop orphaned overlay frame drivers.
- Save menu changes before applying them. Toggling mute during a session preserves other settings until idle and does not overwrite malformed configuration.
- Return from secure-field detection on timeout or cancellation without waiting for blocked Accessibility calls.
- Preserve HTTP status codes even when non-200 error body streams break mid-read, while still propagating cancellation.

### Security

- Verify private `0600` permissions before writing and atomically replacing configuration. Stage synced files privately with checksum comparison (`rsync -c`), strictly reject non-standard JSON constants (`NaN`/`Infinity`/`-Infinity`) before replacing local files, and apply `0600` atomically.
- Disable cookies and URL caching for LLM requests. Limit successful responses to 4 MiB and individual SSE lines to 1 MiB; cancel oversized streams.

## [1.7.0] - 2026-12-22

### Security

- Restricted temporary pasteboard writes, rollback and restoration to the local Mac. Protected clipboard snapshots and ownership across consecutive pastes.
- Skipped automatic paste and clipboard writes when Accessibility explicitly identifies a secure text field.

## [1.6.2] - 2026-12-22

### Fixed

- Recovered stalled ASR connections and sends, bounded finalization, and retained the WAV after a reconnect with an empty transcript. Added content-free transport diagnostics to `latency.log`.

## [1.6.1] - 2026-12-21

### Changed

- Updated Chinese polishing and English translation prompts to prefer digits for quantities and digit strings while preserving idioms and leading zeros.

## [1.6.0] - 2026-12-21

### Added

- Added configurable silence auto-stop with a countdown, capture-loss detection and sleep protection. Automatic stops never paste into the active app.

## [1.5.0] - 2026-12-20

### Added

- Added multiple hotkeys per group and hybrid tap-to-toggle / hold-to-talk gestures with a 400 ms threshold. Kept legacy single bindings and toggle-only mode.

## [1.4.0] - 2026-12-20

### Changed

- Refined English rewriting and paragraph formatting. Added separate reasoning settings for Chinese and English, provider-specific request fields and English benchmarking.

## [1.3.0] - 2026-12-20

### Security

- Kept window titles local and restricted short follow-up context to the same window session. Added detection of copied context and a single retry of the affected chunk without dynamic context.

## [1.2.2] - 2026-12-19

### Added

- Added a local, text-free recording latency log and displayed stored ASR and LLM timings in CLI history.

## [1.2.1] - 2026-12-19

### Changed

- Refined the translation prompt for more idiomatic English and added English-mode screenshots to the README.

## [1.2.0] - 2026-12-19

### Added

- Added direct Chinese-to-English dictation, a dedicated translation shortcut, mode-aware history and `--translate` for CLI polishing and replay.

## [1.1.1] - 2026-12-19

### Changed

- Reduced waveform latency with sink metering, tap fallback and frame-driven Canvas rendering. Added a no-speech reminder based on recorded PCM.

## [1.1.0] - 2026-12-19

### Changed

- Set default history and completed-recording retention to 1,000 each. Raised the chunking threshold to 1,800 characters and improved joins across sentences and lists.
- Separated history snapshot reads from disk transactions and hardened local app replacement.

### Fixed

- Rejected truncated model output, preserved recordings with write warnings, and tightened credential and error redaction.

## [1.0.1] - 2026-12-19

### Changed

- Raised default history and recording retention to 2,000 each and displayed the build version in the menu.

## [1.0.0] - 2026-12-19

### Added

- Added isolated offline tests, coverage gates and CI, plus isolated CLI replay and benchmarking.

### Fixed

- Preserved pending audio and raw drafts across failures. Hardened history commits, ASR ordering, session cleanup, hotkey changes and paste safeguards against stale work.

## [0.1.0] - 2026-12-19

### Added

- Initial tagged macOS menu bar app with hotkey recording, realtime ASR, optional streaming polishing, personal vocabulary, local history and automatic paste.
- Included local installation and one-way configuration sync scripts.

[Unreleased]: https://github.com/robbin/echo/compare/v2.1.0...HEAD
[2.1.0]: https://github.com/robbin/echo/compare/v2.0.1...v2.1.0
[2.0.1]: https://github.com/robbin/echo/compare/v2.0.0...v2.0.1
[2.0.0]: https://github.com/robbin/echo/compare/v1.7.0...v2.0.0
[1.7.0]: https://github.com/robbin/echo/compare/v1.6.2...v1.7.0
[1.6.2]: https://github.com/robbin/echo/compare/v1.6.1...v1.6.2
[1.6.1]: https://github.com/robbin/echo/compare/v1.6.0...v1.6.1
[1.6.0]: https://github.com/robbin/echo/compare/v1.5.0...v1.6.0
[1.5.0]: https://github.com/robbin/echo/compare/v1.4.0...v1.5.0
[1.4.0]: https://github.com/robbin/echo/compare/v1.3.0...v1.4.0
[1.3.0]: https://github.com/robbin/echo/compare/v1.2.2...v1.3.0
[1.2.2]: https://github.com/robbin/echo/compare/v1.2.1...v1.2.2
[1.2.1]: https://github.com/robbin/echo/compare/v1.2.0...v1.2.1
[1.2.0]: https://github.com/robbin/echo/compare/v1.1.1...v1.2.0
[1.1.1]: https://github.com/robbin/echo/compare/v1.1.0...v1.1.1
[1.1.0]: https://github.com/robbin/echo/compare/v1.0.1...v1.1.0
[1.0.1]: https://github.com/robbin/echo/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/robbin/echo/compare/v0.1.0...v1.0.0
[0.1.0]: https://github.com/robbin/echo/tree/v0.1.0
