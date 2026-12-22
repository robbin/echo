# Security Policy

## Privacy & Security Boundaries

Echo is a local-only macOS menu bar app with zero third-party dependencies, no built-in accounts, and no telemetry. Audio is sent only to the ASR endpoint you configure, and transcript text (plus optional vocab hints and bounded app name) is sent only to your configured LLM endpoint. Configuration, history, and recordings live under `~/.config/echo/` (`0700` directory, `0600` files).

Echo skips auto-paste when a focused field is explicitly identified as a secure password input (`kAXSecureTextFieldSubrole`), limits temporary pasteboard writes to the local host (`.currentHostOnly`), and marks transient clipboard payloads so clipboard managers do not record them.

## Reporting a Vulnerability

Do **not** open a public GitHub issue for security or privacy vulnerabilities.

Please use GitHub's private vulnerability reporting on this repository:
**Security → Advisories → Report a vulnerability** (`https://github.com/robbin/echo/security/advisories/new`).

Include the Echo version, macOS version, reproduction steps, and redacted diagnostic excerpts. Never attach API keys, `config.json`, or private audio recordings.
