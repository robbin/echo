#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Echo"
INSTALL_DIR="${ECHO_INSTALL_DIR:-/Applications}"
SKIP_TESTS=false
LAUNCH_APP=true

usage() {
  cat <<'EOF'
Usage: ./scripts/install.sh [options]

Test and build Echo.app, stage a verified copy, request a normal quit of
the target app, then atomically install and relaunch. Never force quit.

Options:
  --skip-tests      Skip `swift run echo-tests` before building
  --no-launch       Install without launching Echo.app afterward
  --dest <dir>      Target applications directory (default: /Applications)
  -h, --help        Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-tests)
      SKIP_TESTS=true
      shift
      ;;
    --no-launch)
      LAUNCH_APP=false
      shift
      ;;
    --dest)
      if [[ $# -lt 2 || -z "${2:-}" ]]; then
        echo "Error: --dest requires a directory path" >&2
        exit 1
      fi
      INSTALL_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

mkdir -p "$INSTALL_DIR"
INSTALL_DIR="$(cd "$INSTALL_DIR" && pwd -P)"
INSTALL_APP="${INSTALL_DIR%/}/${APP_NAME}.app"
cd "$ROOT_DIR"
validate_target() {
  python3 "$ROOT_DIR/scripts/lib/script_helpers.py" validate-install-target -- "$ROOT_DIR" "$INSTALL_DIR" "$INSTALL_APP"
}
validate_target

if [[ "$SKIP_TESTS" == false ]]; then
  echo "==> Running unit tests..."
  ECHO_CONFIG_DIR="" swift run echo-tests
fi

"$ROOT_DIR/scripts/build-app.sh"

echo "==> Staging $INSTALL_APP..."
STAGING_DIR="$(mktemp -d "$INSTALL_DIR/.${APP_NAME}.staging.XXXXXXXX")"
trap 'rm -rf "$STAGING_DIR"' EXIT
trap 'exit 1' HUP INT TERM
STAGED_APP="$STAGING_DIR/${APP_NAME}.app"
ditto "$ROOT_DIR/build/${APP_NAME}.app" "$STAGED_APP"
codesign --verify --deep --strict "$STAGED_APP"
validate_target

# Match the installed path, not just the process name or bundle ID: --dest may
# select a different copy. terminate() requests normal AppKit termination.
swift - "$STAGED_APP" "$INSTALL_APP" <<'SWIFT'
import AppKit
import Darwin

let staged = CommandLine.arguments[1]
let target = CommandLine.arguments[2]
let targetURL = URL(fileURLWithPath: target).resolvingSymlinksInPath()

func runningTargets() -> [NSRunningApplication] {
    NSWorkspace.shared.runningApplications.filter {
        !$0.isTerminated && $0.bundleURL?.resolvingSymlinksInPath().path == targetURL.path
    }
}

let running = runningTargets()
if !running.isEmpty {
    print("==> 请求正在运行的 Echo 正常退出…")
    let deadline = ProcessInfo.processInfo.systemUptime + 8
    for app in running { _ = app.terminate() }
    while running.contains(where: { !$0.isTerminated }) && ProcessInfo.processInfo.systemUptime < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
    }
}
guard running.allSatisfy({ $0.isTerminated }), runningTargets().isEmpty else {
    fputs("安装已中止：请先结束录音并手动退出 Echo 后再重试。\n", stderr)
    exit(1)
}

// One same-volume rename: success leaves the old bundle in staging for cleanup;
// failure (including an unsupported swap) leaves the original in place.
let executable = target + "/Contents/MacOS/Echo"
var info = stat()
let exists = lstat(target, &info) == 0
guard exists ? ((info.st_mode & S_IFMT) == S_IFDIR && lstat(executable, &info) == 0 &&
                (info.st_mode & S_IFMT) == S_IFREG && access(executable, X_OK) == 0) : errno == ENOENT else {
    fputs("安装已中止：目标路径已变更或不是 Echo 应用。\n", stderr)
    exit(1)
}
let flags = UInt32(exists ? RENAME_SWAP : RENAME_EXCL)
guard renamex_np(staged, target, flags) == 0 else {
    perror("安装失败，未替换原应用")
    exit(1)
}
SWIFT

if [[ "$LAUNCH_APP" == true ]]; then
  echo "==> Launching $INSTALL_APP..."
  open "$INSTALL_APP"
fi

echo "==> Installed: $INSTALL_APP"
