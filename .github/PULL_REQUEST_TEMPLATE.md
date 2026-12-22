## Summary

<!-- What changed and why? -->

## Verification

- [ ] `python3 -m unittest Tests/test_architecture.py`
- [ ] `./scripts/test-coverage.sh`
- [ ] `python3 -m unittest Tests/test_benchmark_samples.py`
- [ ] `swift build --product echo-cli && python3 -m unittest Tests/test_cli.py`
- [ ] `./scripts/build-app.sh`
- [ ] Verified no live `~/.config/echo/` data or `/Applications/Echo.app` is touched

## Privacy & Compatibility Notes

<!-- Any clipboard, Accessibility, hotkey, or config compatibility impact -->
