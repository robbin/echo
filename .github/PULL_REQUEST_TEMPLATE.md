## Summary

<!-- What changed and why? -->

## Verification

- [ ] `for script in scripts/install.sh scripts/build-app.sh scripts/test-coverage.sh scripts/sync-config.sh; do bash -n "$script" || exit 1; done`
- [ ] `python3 -m unittest Tests/test_architecture.py`
- [ ] `python3 -m unittest Tests/test_scripts.py`
- [ ] `./scripts/test-coverage.sh`
- [ ] `python3 -m unittest Tests/test_benchmark_samples.py`
- [ ] `swift build --product echo-cli && python3 -m unittest Tests/test_cli.py`
- [ ] `./scripts/build-app.sh`
- [ ] `git diff --check`
- [ ] Verified no live `~/.config/echo/` data or `/Applications/Echo.app` is touched

## Privacy & Compatibility Notes

<!-- Any clipboard, Accessibility, hotkey, or config compatibility impact -->
