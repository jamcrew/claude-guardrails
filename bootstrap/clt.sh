#!/bin/sh
# clt.sh - make sure Apple's Command Line Tools are installed.
#
# A stock Mac has only the python3 and git stubs, which pop Apple's installer
# window and install nothing. This script installs the Command Line Tools when
# they are missing, and about once a week installs a newer one when Software
# Update offers it. It never runs python3, git or xcrun: it only checks that
# both tools exist inside the selected folder.
#
# Exit 0 when the tools are ready, 1 when they are not.
set -u

XCODE_SELECT=${CLT_XCODE_SELECT:-/usr/bin/xcode-select}
SOFTWAREUPDATE=${CLT_SOFTWAREUPDATE:-/usr/sbin/softwareupdate}
CLT_DIR=${CLT_DIR:-/Library/Developer/CommandLineTools}
MARKER=${CLT_MARKER:-/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress}
STATE_DIR=${CLT_STATE_DIR:-/Library/Application Support/JamCrew}
LOCK=${CLT_LOCK:-/var/run/jamcrew-clt.lock}
NOW=${CLT_NOW:-$(date +%s)}
CHECK_EVERY=${CLT_CHECK_EVERY:-604800}
LOCK_STALE=${CLT_LOCK_STALE:-7200}

STAMP=$STATE_DIR/clt-last-check
LOCK_TAKEN=0
MARKER_MADE=0
TMP_OUT=

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

cleanup() {
    if [ -n "$TMP_OUT" ]; then
        rm -f "$TMP_OUT"
    fi
    if [ "$MARKER_MADE" -eq 1 ]; then
        rm -f "$MARKER"
    fi
    if [ "$LOCK_TAKEN" -eq 1 ]; then
        rm -rf "$LOCK"
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# Ready: a folder is selected and it carries a real python3 and git.
ready() {
    if ! dir=$("$XCODE_SELECT" -p 2>/dev/null); then
        return 1
    fi
    [ -n "$dir" ] || return 1
    [ -x "$dir/usr/bin/python3" ] || return 1
    [ -x "$dir/usr/bin/git" ] || return 1
    return 0
}

# pick_label <listing>: the newest Command Line Tools label, or nothing.
pick_label() {
    sed -n 's/^[[:space:]]*\* Label: \(Command Line Tools.*\)$/\1/p' "$1" |
        sort -V | tail -n 1
}

# due: the stamp is missing, is not a number, or is a week old.
due() {
    [ -f "$STAMP" ] || return 0
    stamp=$(cat "$STAMP" 2>/dev/null)
    case "$stamp" in
        ''|*[!0-9]*) return 0 ;;
    esac
    [ $((NOW - stamp)) -ge "$CHECK_EVERY" ] || return 1
    return 0
}

# take_lock: 0 when this run took it, 1 when another run holds it.
take_lock() {
    if mkdir "$LOCK" 2>/dev/null; then
        printf '%s\n' "$$" >"$LOCK/pid"
        LOCK_TAKEN=1
        return 0
    fi
    if [ ! -d "$LOCK" ]; then
        return 1
    fi
    pid=
    if [ -f "$LOCK/pid" ]; then
        pid=$(cat "$LOCK/pid" 2>/dev/null)
    fi
    live=1
    case "$pid" in
        ''|*[!0-9]*) : ;;
        *) kill -0 "$pid" 2>/dev/null && live=0 ;;
    esac
    mtime=$(stat -f %m "$LOCK" 2>/dev/null)
    fresh=1
    case "$mtime" in
        ''|*[!0-9]*) : ;;
        *) [ $((NOW - mtime)) -lt "$LOCK_STALE" ] && fresh=0 ;;
    esac
    if [ "$live" -eq 0 ] && [ "$fresh" -eq 0 ]; then
        return 1
    fi
    rm -rf "$LOCK"
    if mkdir "$LOCK" 2>/dev/null; then
        printf '%s\n' "$$" >"$LOCK/pid"
        LOCK_TAKEN=1
        return 0
    fi
    return 1
}

# make_tmp: one temp file, reused while its content is no longer needed.
make_tmp() {
    if [ -z "$TMP_OUT" ]; then
        TMP_OUT=$(mktemp "${TMPDIR:-/tmp}/guardrails-clt.XXXXXX") || {
            TMP_OUT=
            return 1
        }
    fi
    return 0
}

write_stamp() {
    mkdir -p "$STATE_DIR" && printf '%s\n' "$NOW" >"$STAMP"
}

show_tail() {
    tail -n 5 "$1" | while IFS= read -r line; do
        log "$line"
    done
}

if ready; then
    if ! due; then
        log "Command Line Tools ready"
        exit 0
    fi
    if ! take_lock; then
        log "another Command Line Tools install is running"
        exit 0
    fi
    log "checking for a newer Command Line Tools"
    rm -f "$MARKER"
    if ! make_tmp; then
        log "cannot create a temp file"
        exit 0
    fi
    if ! "$SOFTWAREUPDATE" -l >"$TMP_OUT" 2>&1; then
        log "cannot list Software Update; will check again next run"
        exit 0
    fi
    write_stamp
    label=$(pick_label "$TMP_OUT")
    if [ -z "$label" ]; then
        log "Command Line Tools are up to date"
        exit 0
    fi
    log "updating Command Line Tools: $label"
    "$SOFTWAREUPDATE" -i "$label" >"$TMP_OUT" 2>&1
    status=$?
    if [ "$status" -eq 0 ]; then
        log "Command Line Tools updated"
        exit 0
    fi
    log "Command Line Tools update failed (exit $status)"
    show_tail "$TMP_OUT"
    if ready; then
        exit 0
    fi
    exit 1
fi

if ! take_lock; then
    log "another Command Line Tools install is running"
    exit 1
fi
if ! make_tmp; then
    log "cannot create a temp file"
    exit 1
fi
touch "$MARKER"
MARKER_MADE=1
if ! "$SOFTWAREUPDATE" -l >"$TMP_OUT" 2>&1; then
    log "cannot list Software Update; not installed"
    rm -f "$MARKER"
    exit 1
fi
label=$(pick_label "$TMP_OUT")
if [ -z "$label" ]; then
    log "Software Update offers no Command Line Tools; not installed"
    rm -f "$MARKER"
    exit 1
fi
log "installing Command Line Tools: $label"
"$SOFTWAREUPDATE" -i "$label" >"$TMP_OUT" 2>&1
status=$?
rm -f "$MARKER"
if ! ready; then
    "$XCODE_SELECT" --switch "$CLT_DIR" >/dev/null 2>&1
fi
if ready; then
    write_stamp
    log "Command Line Tools installed"
    exit 0
fi
log "Command Line Tools install failed (exit $status)"
show_tail "$TMP_OUT"
exit 1
