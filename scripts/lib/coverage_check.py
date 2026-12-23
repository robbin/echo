"""Discover EchoCore sources and verify llvm-cov export --summary-only output."""

import argparse
import json
import os
from pathlib import Path
import sys

CORE = Path("Sources/EchoCore")
LIMITS = {"lines": 90, "functions": 88, "regions": 85}


def discover_swift_sources(core_dir: Path) -> list[Path]:
    if core_dir.is_symlink():
        raise ValueError(f"symlink directory: {core_dir}")
    root = core_dir.resolve()
    sources = []
    # Inspect directories too: rglob('*.swift') silently skips symlinked subtrees.
    for path in core_dir.rglob("*"):
        if path.is_symlink():
            target = path.resolve()
            if not target.is_relative_to(root) or not target.is_file():
                raise ValueError(f"unsafe symlink: {path.relative_to(core_dir)}")
        if path.suffix == ".swift" and path.is_file():
            sources.append(path)
    if not sources:
        raise ValueError(f"no Swift files in {core_dir}")
    return sorted(sources)


def check_coverage(summary: dict, sources: list[Path], core_dir: Path = CORE) -> str:
    root = core_dir.resolve()
    expected = {path.resolve(): path.relative_to(core_dir) for path in sources}
    if not expected or len(expected) != len(sources):
        raise ValueError("empty or duplicate source list")
    files = {}
    errors = []
    for group in summary["data"]:
        for item in group["files"]:
            path = Path(item["filename"]).resolve()
            if path not in expected:
                continue
            if path in files:
                errors.append(f"{expected[path]}: duplicate coverage entry")
            files[path] = item["summary"]

    totals = {metric: [0, 0] for metric in LIMITS}
    for path, name in expected.items():
        if not path.is_relative_to(root):
            raise ValueError(f"source outside EchoCore: {name}")
        if path not in files:
            errors.append(f"{name}: missing coverage entry")
            continue
        for metric in LIMITS:
            counts = files[path].get(metric, {})
            count, covered = counts.get("count"), counts.get("covered")
            if (type(count) is not int or type(covered) is not int
                    or count <= 0 or not 0 <= covered <= count):
                errors.append(f"{name}: invalid {metric} coverage {covered}/{count}")
                continue
            totals[metric][0] += covered
            totals[metric][1] += count
            if metric == "lines" and covered * 100 < 80 * count:
                errors.append(f"{name}: Lines {covered}/{count} ({covered/count:.2%}) < 80%")

    report = [f"EchoCore: {len(files)}/{len(expected)} files; minimum per-file Lines: 80%"]
    for metric, limit in LIMITS.items():
        covered, count = totals[metric]
        label = metric.capitalize()
        if count == 0:
            errors.append(f"{label}: no measurable coverage")
            continue
        report.append(f"{label}: {covered}/{count} = {covered/count:.2%} (required >= {limit}%)")
        if covered * 100 < limit * count:
            errors.append(f"{label}: {covered}/{count} below {limit}%")
    if errors:
        raise ValueError("\nFAIL: ".join(errors))
    return "\n".join(report + ["Coverage gates passed."])


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--list-nul", action="store_true")
    mode.add_argument("--check", type=Path, metavar="SUMMARY")
    parser.add_argument("sources", nargs="*", type=Path)
    args = parser.parse_args()
    sources = discover_swift_sources(CORE)
    if args.list_nul:
        for path in sources:
            sys.stdout.buffer.write(os.fsencode(path) + b"\0")
    else:
        if args.sources and args.sources != sources:
            raise ValueError("source list does not match current EchoCore files")
        summary = json.loads(args.check.read_text(encoding="utf-8"))
        print(check_coverage(summary, args.sources or sources))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError) as error:
        sys.exit(f"FAIL: {error}")
