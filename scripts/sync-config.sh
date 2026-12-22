#!/usr/bin/env bash
set -euo pipefail

LOCAL_CONFIG_DIR="${ECHO_CONFIG_DIR:-$HOME/.config/echo}"
REMOTE_CONFIG_DIR="${ECHO_REMOTE_CONFIG_DIR:-.config/echo}"
SOURCE_HOST="${ECHO_SYNC_HOST:-}"
POSITIONAL_SET=false
VOCAB_ONLY=false
DRY_RUN=false

usage() {
  cat <<'EOF'
Usage: ./scripts/sync-config.sh [options] <source-ssh-host>

One-way pull of Echo personal config from a source Mac (e.g. primary-mac)
to local ~/.config/echo/. Only syncs config.json and vocab.txt; never
touches local history/ or recordings/.

Options:
  --vocab-only      Sync only vocab.txt (keep local config.json untouched)
  --dry-run         Preview changes without modifying local files
  -h, --help        Show this help message

Environment variables:
  ECHO_SYNC_HOST           Default SSH host when positional arg is omitted
  ECHO_CONFIG_DIR          Local config directory (default: ~/.config/echo)
  ECHO_REMOTE_CONFIG_DIR   Remote config directory relative to remote $HOME
                           (default: .config/echo)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --vocab-only)
      VOCAB_ONLY=true
      shift
      ;;
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "Error: unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
    *)
      if [[ "$POSITIONAL_SET" == true ]]; then
        echo "Error: unexpected extra argument: $1" >&2
        usage >&2
        exit 1
      fi
      SOURCE_HOST="$1"
      POSITIONAL_SET=true
      shift
      ;;
  esac
done

if [[ -z "$SOURCE_HOST" ]]; then
  echo "Error: source SSH host is required." >&2
  usage >&2
  exit 1
fi

umask 077
RSYNC_ARGS=(-rlztc --no-perms --itemize-changes)
if [[ "$DRY_RUN" == true ]]; then
  RSYNC_ARGS+=(--dry-run)
fi

if [[ "$VOCAB_ONLY" == true ]]; then
  RSYNC_ARGS+=(--include='vocab.txt' --exclude='*')
  SYNC_DESC="vocab.txt"
else
  RSYNC_ARGS+=(--include='config.json' --include='vocab.txt' --exclude='*')
  SYNC_DESC="config.json, vocab.txt"
fi

echo "==> Pulling ${SYNC_DESC} from ${SOURCE_HOST}:${REMOTE_CONFIG_DIR}/ -> ${LOCAL_CONFIG_DIR}/"
if [[ "$DRY_RUN" == true ]]; then
  rsync "${RSYNC_ARGS[@]}" "${SOURCE_HOST}:${REMOTE_CONFIG_DIR}/" "${LOCAL_CONFIG_DIR}/"
  echo "==> Dry run complete (no files modified)."
  exit 0
fi

mkdir -p "$LOCAL_CONFIG_DIR"
chmod 700 "$LOCAL_CONFIG_DIR"
stage="$(mktemp -d "$LOCAL_CONFIG_DIR/.sync.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
chmod 700 "$stage"
rsync "${RSYNC_ARGS[@]}" "${SOURCE_HOST}:${REMOTE_CONFIG_DIR}/" "$stage/"

# Never follow links from the source or move a file into a directory by mistake.
files=(vocab.txt)
if [[ "$VOCAB_ONLY" == false ]]; then
  files+=(config.json)
fi
for name in "${files[@]}"; do
  if [[ -L "$stage/$name" || ( -e "$stage/$name" && ! -f "$stage/$name" ) || -d "$LOCAL_CONFIG_DIR/$name" ]]; then
    echo "Error: expected a regular file for $name." >&2
    exit 1
  fi
done
if [[ "$VOCAB_ONLY" == false && -f "$stage/config.json" ]]; then
  if ! python3 -c '
import json, sys

def reject_constant(value):
    raise ValueError(value)

with open(sys.argv[1], encoding="utf-8") as source:
    json.load(source, parse_constant=reject_constant)
' "$stage/config.json" >/dev/null 2>&1; then
    echo "Error: invalid config.json; local files unchanged." >&2
    exit 1
  fi
fi
for name in "${files[@]}"; do
  [[ -f "$stage/$name" ]] || continue
  chmod 600 "$stage/$name"
  mv -f "$stage/$name" "$LOCAL_CONFIG_DIR/$name"
done
echo "==> Sync complete."
