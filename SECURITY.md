# Security Policy

## Privacy & Security Boundaries

Echo stores configuration, history and recordings locally under `~/.config/echo/` by default (`0700` directories, `0600` files). There is no Echo account, Echo-operated relay or telemetry. Inference requests go directly to the services you configure:

- **Speech recognition (ASR)** receives the audio stream and may receive personal vocabulary hints from `~/.config/echo/vocab.txt`.
- **Polishing and translation (LLM)** may receive the transcript, personal vocabulary and the application's base name. Only the first automatic Chinese polishing pass for a 1–120 character transcript can include recent context: up to two polished drafts from the same verified window within the last three minutes, capped at 200 characters in total. Echo uses window titles locally for matching and does not send them to either service.

Before rewriting history, Echo saves unreadable nonblank lines to `~/.config/echo/history/entries.unreadable.jsonl` (`0600`). Treat this recovery file as private transcript data.

Echo skips auto-paste when the focused field is explicitly identified as a password field (`kAXSecureTextFieldSubrole`). Temporary writes and restoration use `.currentHostOnly`; ordinary copies may sync through Universal Clipboard. Echo marks temporary text as transient and auto-generated and preserves existing concealed markers during restoration. These markers are conventions: third-party clipboard managers decide whether to honor them. Echo cannot prevent every manager from saving the text.

## Reporting a Vulnerability

Do **not** open a public GitHub issue for security or privacy vulnerabilities.

Please use GitHub's private vulnerability reporting on this repository:
**Security → Advisories → Report a vulnerability** (`https://github.com/robbin/echo/security/advisories/new`).

Include the Echo version, macOS version, reproduction steps, and redacted diagnostic excerpts. Never attach API keys, `config.json`, `vocab.txt`, private recordings or history files, including `entries.jsonl` and `entries.unreadable.jsonl`.
