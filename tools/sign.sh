#!/bin/sh
# sign.sh [--version N] - write and sign manifest.json for the guardrails kit.
#
# Run by Mario's sessions before a push. The private key comes from
# GUARDRAILS_SIGNING_KEY_FILE (tests) or the macOS Keychain item
# jamcrew-guardrails-signing, which holds the key PEM encoded with base64.
# The key is never printed, logged or left on disk.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd -P) || exit 1
cd "$ROOT" || exit 1

die() {
    printf 'sign.sh: %s\n' "$*" >&2
    exit 1
}

VERSION=""
while [ $# -gt 0 ]; do
    case "$1" in
        --version)
            [ $# -ge 2 ] || die "--version needs a number"
            VERSION=$2
            shift 2
            ;;
        --version=*)
            VERSION=${1#--version=}
            shift
            ;;
        *)
            die "usage: tools/sign.sh [--version N]"
            ;;
    esac
done

if [ -n "$VERSION" ]; then
    case "$VERSION" in
        *[!0-9]*|"") die "version must be a non-negative integer" ;;
    esac
fi

umask 077
WORK=$(mktemp -d "${TMPDIR:-/tmp}/guardrails-sign.XXXXXX") || die "cannot create a temp folder"
cleanup() {
    rm -rf "$WORK"
}
trap cleanup EXIT HUP INT TERM

if [ -z "$VERSION" ]; then
    VERSION=$(python3 - <<'PY'
import json

try:
    with open("manifest.json", "r", encoding="utf-8") as f:
        print(int(json.load(f).get("version", 0)) + 1)
except Exception:
    print(1)
PY
) || die "cannot read manifest.json"
fi

LIST=$WORK/files.list
{
    printf '%s\n' "rules/RULES.md"
    find hooks -maxdepth 1 -type f -name '*.py' -print
    if [ -d flash ]; then
        # A hidden file or folder is never part of the kit: a stray .DS_Store
        # in the manifest would name a file the public repo does not hold.
        find flash -type d -name '.*' -prune -o -type f \
            ! -name '.*' ! -path '*/__pycache__/*' ! -name '*.pyc' -print
    fi
    printf '%s\n' "install.sh" "update.sh"
} | LC_ALL=C sort -u >"$LIST" || die "cannot list the kit files"

[ -s "$LIST" ] || die "no kit files found"

python3 - "$VERSION" "$LIST" <<'PY' || die "cannot write manifest.json"
import hashlib
import json
import sys

version = int(sys.argv[1])
with open(sys.argv[2], "r", encoding="utf-8") as f:
    paths = [line.strip() for line in f if line.strip()]

files = {}
for path in sorted(paths):
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            digest.update(chunk)
    files[path] = digest.hexdigest()

with open("manifest.json", "w", encoding="utf-8") as f:
    json.dump({"version": version, "files": files}, f,
              indent=2, sort_keys=True)
    f.write("\n")
PY

if [ -n "${GUARDRAILS_SIGNING_KEY_FILE:-}" ]; then
    KEY=$GUARDRAILS_SIGNING_KEY_FILE
    [ -f "$KEY" ] || die "signing key file not found: $KEY"
else
    KEY=$WORK/signing-key.pem
    B64=$(security find-generic-password -s jamcrew-guardrails-signing -w 2>/dev/null) ||
        die "no signing key in the Keychain (service jamcrew-guardrails-signing)"
    printf '%s\n' "$B64" | openssl base64 -d -out "$KEY" 2>/dev/null ||
        die "cannot decode the Keychain signing key"
    chmod 600 "$KEY"
fi

openssl dgst -sha256 -sign "$KEY" -out "$WORK/manifest.der" manifest.json ||
    die "signing failed"
openssl base64 -A -in "$WORK/manifest.der" -out manifest.sig ||
    die "cannot write manifest.sig"
printf '\n' >>manifest.sig
chmod 0644 manifest.json manifest.sig

if ! openssl dgst -sha256 -verify keys/signing-public.pem \
        -signature "$WORK/manifest.der" manifest.json >/dev/null 2>&1; then
    die "signature does not verify against keys/signing-public.pem"
fi

printf 'signed manifest version %s\n' "$VERSION"
