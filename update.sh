#!/bin/sh
# update.sh - fetch, verify and install the newest signed guardrails kit.
#
# BASE is $GUARDRAILS_BASE, or one exact commit of the public repo. It may be
# an http(s) URL or a local folder (tests use a folder). Every update must
# verify against the public key pinned at
# ~/.claude/guardrails/signing-public.pem.
#
# raw.githubusercontent.com caches each file on its own, so right after a push
# it can serve the old manifest.json beside the new manifest.sig. To avoid
# that, the updater first resolves the newest commit of main and fetches every
# file from that commit's own URL.
#
# The whole body sits in main: the shell parses every line before any of it
# runs, so an install that replaces this file mid-run cannot change the bytes
# the running shell still has to read.
main() {
set -u

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

HOME_DIR=${HOME:-}
[ -n "$HOME_DIR" ] || { log "HOME is not set"; exit 1; }

BASE=${GUARDRAILS_BASE:-}
INSTALLED=$HOME_DIR/.claude/guardrails
PINNED=$INSTALLED/signing-public.pem

if [ ! -f "$PINNED" ]; then
    log "no pinned key; nothing installed"
    exit 1
fi

# The same rule as install.sh: the first candidate that is an executable file,
# then Apple's python3 inside the folder xcode-select names. Never a bare
# python3, and never /usr/bin/python3 itself.
PY_CANDIDATES=${GUARDRAILS_PYTHON_CANDIDATES:-/usr/local/bin/python3 /opt/homebrew/bin/python3}
XCODE_SELECT=${GUARDRAILS_XCODE_SELECT:-/usr/bin/xcode-select}
PY=

pick_python() {
    set -f
    for candidate in $PY_CANDIDATES; do
        case "$candidate" in
            ""|*[[:space:]]*|*\'*|*\"*)
                set +f
                log "bad python candidate: $candidate; nothing installed"
                exit 1
                ;;
        esac
    done
    PY=
    for candidate in $PY_CANDIDATES; do
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then
            PY=$candidate
            break
        fi
    done
    set +f
    if [ -n "$PY" ]; then
        return 0
    fi
    dev=
    if dev=$("$XCODE_SELECT" -p 2>/dev/null) && [ -n "$dev" ] \
            && [ -x "$dev/usr/bin/python3" ]; then
        PY=$dev/usr/bin/python3
        return 0
    fi
    return 1
}

if ! pick_python; then
    log "no python3 on this Mac; nothing installed"
    exit 1
fi
PY_VERSION=$("$PY" -c 'import platform; print(platform.python_version())') || {
    log "cannot run $PY; nothing installed"
    exit 1
}
log "python: $PY $PY_VERSION"

if [ -z "$BASE" ]; then
    SHA_URL=${GUARDRAILS_SHA_URL:-https://api.github.com/repos/jamcrew/claude-guardrails/commits/main}
    RAW_PREFIX=${GUARDRAILS_RAW_PREFIX:-https://raw.githubusercontent.com/jamcrew/claude-guardrails}
    RAW_PREFIX=${RAW_PREFIX%/}

    no_version() {
        log "cannot resolve the newest version; nothing installed"
        exit 1
    }

    case "$SHA_URL" in
        http://*|https://*)
            SHA=$(curl -fsSL --max-time 30 \
                -H 'Accept: application/vnd.github.sha' "$SHA_URL" 2>/dev/null)
            ;;
        *)
            SHA=$(cat "$SHA_URL" 2>/dev/null)
            ;;
    esac

    [ -n "$SHA" ] || no_version
    SHA=$(printf '%s' "$SHA" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    [ ${#SHA} -eq 40 ] || no_version
    case "$SHA" in
        *[!0-9a-f]*) no_version ;;
    esac

    BASE="$RAW_PREFIX/$SHA"
    log "installing from $(printf '%s' "$SHA" | cut -c 1-8)"
fi
BASE=${BASE%/}

TMP=$(mktemp -d "${TMPDIR:-/tmp}/guardrails-update.XXXXXX") || {
    log "cannot create a temp folder; nothing installed"
    exit 1
}
cleanup() {
    rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

fetch() { # fetch <relative path> <destination>
    case "$BASE" in
        http://*|https://*)
            curl -fsSL --max-time 60 "$BASE/$1" -o "$2"
            ;;
        *)
            cp "$BASE/$1" "$2"
            ;;
    esac
}

decode_base64() { # decode_base64 <in> <out>
    if openssl base64 -d -in "$1" -out "$2" 2>/dev/null; then
        return 0
    fi
    if base64 -D -i "$1" -o "$2" 2>/dev/null; then
        return 0
    fi
    return 1
}

if ! fetch manifest.json "$TMP/manifest.json"; then
    log "cannot fetch manifest.json; nothing installed"
    exit 1
fi
if ! fetch manifest.sig "$TMP/manifest.sig"; then
    log "signature does not verify; nothing installed"
    exit 1
fi

if ! decode_base64 "$TMP/manifest.sig" "$TMP/manifest.der"; then
    log "signature does not verify; nothing installed"
    exit 1
fi

if ! openssl dgst -sha256 -verify "$PINNED" \
        -signature "$TMP/manifest.der" "$TMP/manifest.json" >/dev/null 2>&1; then
    log "signature does not verify; nothing installed"
    exit 1
fi

if ! "$PY" - "$TMP/manifest.json" >"$TMP/version" 2>/dev/null <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)
version = data["version"]
if isinstance(version, bool) or not isinstance(version, int) or version < 0:
    raise ValueError("version is not a non-negative integer")
files = data["files"]
if not isinstance(files, dict) or not files:
    raise ValueError("files is missing or empty")
for path, digest in files.items():
    if not isinstance(path, str) or not isinstance(digest, str):
        raise ValueError("files entry is not text")
print(version)
PY
then
    log "manifest is not usable; nothing installed"
    exit 1
fi
NEW_VERSION=$(cat "$TMP/version")

OLD_VERSION=0
if [ -f "$INSTALLED/manifest.json" ]; then
    OLD_VERSION=$("$PY" - "$INSTALLED/manifest.json" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        version = json.load(f).get("version", 0)
    if isinstance(version, bool) or not isinstance(version, int):
        version = 0
except Exception:
    version = 0
print(version)
PY
)
fi

if [ "$NEW_VERSION" -le "$OLD_VERSION" ]; then
    log "up to date ($OLD_VERSION)"
    exit 0
fi

# Refuse unsafe paths before fetching anything.
if ! "$PY" - "$TMP/manifest.json" >"$TMP/files.list" 2>"$TMP/files.err" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    files = json.load(f)["files"]
for path, digest in files.items():
    if not path or path.startswith("/") or "\\" in path:
        raise SystemExit("unsafe path")
    parts = path.split("/")
    if any(part in ("", ".", "..") for part in parts):
        raise SystemExit("unsafe path")
    if any(ch.isspace() for ch in path):
        raise SystemExit("unsafe path")
    print("%s %s" % (path, digest))
PY
then
    log "unsafe path in manifest; nothing installed"
    exit 1
fi

mkdir -p "$TMP/kit" || {
    log "cannot create a kit folder; nothing installed"
    exit 1
}

while read -r rel digest; do
    [ -n "$rel" ] || continue
    mkdir -p "$TMP/kit/$(dirname "$rel")" || {
        log "cannot create $rel; nothing installed"
        exit 1
    }
    if ! fetch "$rel" "$TMP/kit/$rel"; then
        log "missing file $rel; nothing installed"
        exit 1
    fi
    got=$(shasum -a 256 "$TMP/kit/$rel" | cut -d ' ' -f 1)
    if [ "$got" != "$digest" ]; then
        log "sha256 mismatch for $rel; nothing installed"
        exit 1
    fi
done < "$TMP/files.list"

if [ ! -f "$TMP/kit/install.sh" ]; then
    log "manifest does not carry install.sh; nothing installed"
    exit 1
fi

# The manifest is signed and verified; it is also how install.sh learns the
# installed version, so carry it into the kit folder.
cp "$TMP/manifest.json" "$TMP/kit/manifest.json" || {
    log "cannot stage the manifest; nothing installed"
    exit 1
}

if sh "$TMP/kit/install.sh" "$TMP/kit" >"$TMP/install.out" 2>&1; then
    status=0
else
    status=$?
fi

while IFS= read -r line || [ -n "$line" ]; do
    log "$line"
done < "$TMP/install.out"

exit "$status"
}

main "$@"
exit $?
