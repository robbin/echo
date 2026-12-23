#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
html=false
if [[ ${1:-} == --html ]]; then
    html=true
    shift
fi
if [[ $# -ne 0 ]]; then
    echo "Usage: $0 [--html]" >&2
    exit 2
fi

scratch=.build/coverage
run_dir="$(mktemp -d "${TMPDIR:-/tmp}/echo-coverage.XXXXXXXX")"
trap 'rm -rf "$run_dir"' EXIT
export ECHO_CONFIG_DIR="$run_dir/config"
mkdir -m 700 "$ECHO_CONFIG_DIR"

checker=scripts/lib/coverage_check.py
/usr/bin/python3 "$checker" --list-nul > "$run_dir/sources.nul"
sources=()
while IFS= read -r -d '' file; do
    sources+=("$file")
done < "$run_dir/sources.nul"

swift build --scratch-path "$scratch" --product echo-tests \
    -Xswiftc -profile-generate -Xswiftc -profile-coverage-mapping
bin_dir="$(swift build --scratch-path "$scratch" --product echo-tests --show-bin-path)"
tests="$bin_dir/echo-tests"

# No pipe or negation: set -e preserves the test runner's exit status.
LLVM_PROFILE_FILE="$run_dir/tests-%p.profraw" "$tests"
profile="$run_dir/tests.profdata"
xcrun llvm-profdata merge -sparse "$run_dir"/*.profraw -o "$profile"

xcrun llvm-cov report "$tests" -instr-profile="$profile" "${sources[@]}"
xcrun llvm-cov export "$tests" -instr-profile="$profile" --summary-only "${sources[@]}" > "$run_dir/summary.json"
if [[ $html == true ]]; then
    xcrun llvm-cov show "$tests" -instr-profile="$profile" -format=html \
        -output-dir="$scratch/html" "${sources[@]}"
    echo "HTML: $scratch/html/index.html"
fi

/usr/bin/python3 "$checker" --check "$run_dir/summary.json" "${sources[@]}"
