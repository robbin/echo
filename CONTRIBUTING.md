# Contributing to Echo

Thank you for your interest in Echo. Please read [AGENTS.md](./AGENTS.md) and [docs/philosophy.md](./docs/philosophy.md) before opening a PR.

## Engineering Boundaries

- Pure Swift via SwiftPM (`swift-tools-version: 6.0`), zero third-party dependencies, no Xcode project—must build and test with Apple Command Line Tools alone.
- `Sources/EchoCore/` imports **only** `Foundation`; platform resources live in `Sources/EchoApp/`.
- Never hijack single-key `Fn` or request Input Monitoring; keep global hotkeys on Carbon `RegisterEventHotKey` and overlay UI on non-activating `NSPanel`.
- Tests and CLI checks must use isolated temporary `ECHO_CONFIG_DIR` paths and never touch live `~/.config/echo/` or replace `/Applications/Echo.app`.

## Local Verification

Run the full verification suite from the repository root before opening a PR:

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
