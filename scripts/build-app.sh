#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd -P)"
APP_NAME="Echo"
BUNDLE_ID="${ECHO_BUNDLE_ID-com.robbin.echo}"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
SIGN_IDENTITY="${ECHO_SIGN_IDENTITY:--}"
HELPERS="$ROOT_DIR/scripts/lib/script_helpers.py"

cd "$ROOT_DIR"
python3 "$HELPERS" validate-build-paths -- "$ROOT_DIR" "$BUILD_DIR" "$APP_BUNDLE"

GIT_TAG="$(git describe --tags --abbrev=0 2>/dev/null || true)"
DEFAULT_VERSION="${GIT_TAG#v}"
if [[ -z "$DEFAULT_VERSION" ]]; then
  DEFAULT_VERSION="1.0.0"
fi

if [[ -n "${ECHO_VERSION+x}" ]]; then
  APP_VERSION="${ECHO_VERSION#v}"
  BUILD_DISPLAY_VERSION="v${APP_VERSION}"
else
  APP_VERSION="$DEFAULT_VERSION"
  if [[ -n "$GIT_TAG" ]]; then
    BUILD_DISPLAY_VERSION="$(git describe --tags --always --dirty 2>/dev/null || echo "v${APP_VERSION}")"
  else
    SHORT_SHA="$(git rev-parse --short HEAD 2>/dev/null || true)"
    if [[ -n "$SHORT_SHA" ]]; then
      BUILD_DISPLAY_VERSION="v${APP_VERSION} (${SHORT_SHA})"
    else
      BUILD_DISPLAY_VERSION="v${APP_VERSION}"
    fi
  fi
fi
BUNDLE_VERSION="$(git rev-list --count HEAD 2>/dev/null || echo "1")"
metadata=("$BUNDLE_ID" "$APP_VERSION" "$BUNDLE_VERSION" "$BUILD_DISPLAY_VERSION")
python3 "$HELPERS" validate-build-metadata -- "${metadata[@]}"

echo "==> Building release binary (EchoApp)..."
swift build -c release --product EchoApp
BIN_PATH="$(swift build -c release --show-bin-path)/EchoApp"
if [[ ! -f "$BIN_PATH" || -L "$BIN_PATH" || ! -x "$BIN_PATH" ]]; then
  echo "Error: expected a regular executable at $BIN_PATH" >&2
  exit 1
fi

python3 "$HELPERS" validate-build-paths -- "$ROOT_DIR" "$BUILD_DIR" "$APP_BUNDLE"
mkdir -p "$BUILD_DIR"
STAGING_DIR="$(mktemp -d "$BUILD_DIR/.Echo.staging.XXXXXXXX")"
trap 'rm -rf "$STAGING_DIR"' EXIT
trap 'exit 1' HUP INT TERM
STAGED_APP="$STAGING_DIR/${APP_NAME}.app"
mkdir -p "$STAGED_APP/Contents/MacOS" "$STAGED_APP/Contents/Resources"
cp "$BIN_PATH" "$STAGED_APP/Contents/MacOS/$APP_NAME"
chmod +x "$STAGED_APP/Contents/MacOS/$APP_NAME"
if [[ -f "$ROOT_DIR/Resources/AppIcon.icns" ]]; then
  cp "$ROOT_DIR/Resources/AppIcon.icns" "$STAGED_APP/Contents/Resources/AppIcon.icns"
fi

PLIST="$STAGED_APP/Contents/Info.plist"
python3 "$HELPERS" write-info-plist -- "$PLIST" "${metadata[@]}"
plutil -lint "$PLIST"
python3 "$HELPERS" verify-app-bundle -- "$STAGED_APP" "${metadata[@]}"
codesign --force --sign "$SIGN_IDENTITY" "$STAGED_APP"
codesign --verify --deep --strict --verbose=1 "$STAGED_APP"

# Publish in one same-volume rename. Only a successful swap puts the old app in staging.
python3 "$HELPERS" validate-build-paths -- "$ROOT_DIR" "$BUILD_DIR" "$APP_BUNDLE"
swift - "$STAGED_APP" "$APP_BUNDLE" <<'SWIFT'
import Darwin

let staged = CommandLine.arguments[1]
let target = CommandLine.arguments[2]
var info = stat()
let exists = lstat(target, &info) == 0
guard exists ? (info.st_mode & S_IFMT) == S_IFDIR : errno == ENOENT else {
    fputs("Error: unsafe build target; original application retained.\n", stderr)
    exit(1)
}
let flags = UInt32(exists ? RENAME_SWAP : RENAME_EXCL)
guard renamex_np(staged, target, flags) == 0 else {
    perror("Cannot publish Echo.app; original application retained")
    exit(1)
}
SWIFT

echo "==> Built $APP_BUNDLE (Bundle ID: $BUNDLE_ID, version: $APP_VERSION, build: $BUNDLE_VERSION, display: $BUILD_DISPLAY_VERSION)"
