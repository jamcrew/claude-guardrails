#!/bin/sh
# install.sh <kit_dir> - install the guardrails kit for the user in $HOME.
#
# Copies the rules, the hook scripts and the updater into
# ~/.claude/guardrails/, merges the four hook entries into
# ~/.claude/settings.json, points ~/.claude/CLAUDE.md at the rules, rewrites
# the shared half of ~/AGENTS.md, and schedules update.sh once a day with a
# LaunchAgent. The agent runs a launcher named "JamCrew Guardrails", so macOS
# lists the background item by that name instead of "sh".
#
# Set GUARDRAILS_NO_LAUNCHCTL=1 to skip launchctl (tests do this).
set -u

fail() {
    printf 'guardrails: %s\n' "$*" >&2
    exit 1
}

KIT=${1:-}
[ -n "$KIT" ] || fail "usage: install.sh <kit_dir>"
[ -d "$KIT" ] || fail "kit dir not found: $KIT"
KIT=$(cd "$KIT" && pwd -P) || fail "cannot enter $KIT"

HOME_DIR=${HOME:-}
[ -n "$HOME_DIR" ] || fail "HOME is not set"

[ -f "$KIT/rules/RULES.md" ] || fail "missing $KIT/rules/RULES.md"
[ -f "$KIT/update.sh" ] || fail "missing $KIT/update.sh"
[ -f "$KIT/install.sh" ] || fail "missing $KIT/install.sh"

# The interpreter: the first candidate that is an executable file, then Apple's
# python3 inside the folder xcode-select names. /usr/bin/python3 is either a
# stub that opens Apple's installer or an end-of-life 3.9, so it is never run
# directly.
PY_CANDIDATES=${GUARDRAILS_PYTHON_CANDIDATES:-/usr/local/bin/python3 /opt/homebrew/bin/python3}
XCODE_SELECT=${GUARDRAILS_XCODE_SELECT:-/usr/bin/xcode-select}
PY=

pick_python() {
    set -f
    for candidate in $PY_CANDIDATES; do
        case "$candidate" in
            ""|*[[:space:]]*|*\'*|*\"*)
                set +f
                fail "bad python candidate: $candidate"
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

# Pick before anything on disk changes: no interpreter means no install.
if ! pick_python; then
    fail "no python3 on this Mac; nothing installed"
fi

SETTINGS=$HOME_DIR/.claude/settings.json
DEST=$HOME_DIR/.claude/guardrails
PLIST=$HOME_DIR/Library/LaunchAgents/com.jamcrew.claude-guardrails.plist
LOG=$DEST/update.log

# Refuse a bad settings.json before anything on disk changes.
"$PY" - "$SETTINGS" <<'PY' || exit 1
import json
import os
import sys

path = sys.argv[1]
if os.path.exists(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception as e:
        sys.stderr.write(
            "guardrails: %s is not valid JSON (%s); nothing installed\n"
            % (path, e))
        sys.exit(1)
    if not isinstance(data, dict):
        sys.stderr.write(
            "guardrails: %s is not a JSON object; nothing installed\n" % path)
        sys.exit(1)
PY

copy_file() { # src dest mode
    src=$1
    dest=$2
    mode=$3
    [ -f "$src" ] || fail "missing $src"
    src_real=$(cd "$(dirname "$src")" && pwd -P)/$(basename "$src")
    dest_real=$(cd "$(dirname "$dest")" && pwd -P)/$(basename "$dest")
    if [ "$src_real" != "$dest_real" ]; then
        # Copy beside the destination, then rename over it. A shell that is
        # still reading the old file (update.sh, while it runs this installer)
        # keeps the old inode instead of reading new bytes at an old offset.
        tmp="$dest.tmp.$$"
        rm -f "$tmp"
        cp "$src" "$tmp" || { rm -f "$tmp"; fail "cannot copy $src to $dest"; }
        chmod "$mode" "$tmp" || {
            rm -f "$tmp"
            fail "cannot set mode $mode on $dest"
        }
        mv -f "$tmp" "$dest" || { rm -f "$tmp"; fail "cannot copy $src to $dest"; }
    else
        chmod "$mode" "$dest" || fail "cannot set mode $mode on $dest"
    fi
}

make_dir() { # dir - create each missing folder on the way, 0755, leave the rest
    make=$1
    rest=$make
    if [ "${make#/}" != "$make" ]; then
        built=/
        rest=${make#/}
    else
        built=
    fi
    while [ -n "$rest" ]; do
        part=${rest%%/*}
        case "$rest" in
            */*) rest=${rest#*/} ;;
            *) rest= ;;
        esac
        case "$part" in
            ""|.) continue ;;
        esac
        if [ -z "$built" ]; then
            built=$part
        elif [ "$built" = "/" ]; then
            built=/$part
        else
            built=$built/$part
        fi
        if [ ! -d "$built" ]; then
            mkdir "$built" || return 1
            chmod 0755 "$built" || return 1
        fi
    done
    return 0
}

mkdir -p "$DEST/hooks" || fail "cannot create $DEST/hooks"
chmod 0755 "$DEST" "$DEST/hooks" || fail "cannot set modes in $DEST"

copy_file "$KIT/rules/RULES.md" "$DEST/RULES.md" 0644

for hook in "$KIT"/hooks/*.py; do
    [ -f "$hook" ] || continue
    copy_file "$hook" "$DEST/hooks/$(basename "$hook")" 0644
done

copy_file "$KIT/update.sh" "$DEST/update.sh" 0755
copy_file "$KIT/install.sh" "$DEST/install.sh" 0755

if [ -f "$KIT/manifest.json" ]; then
    copy_file "$KIT/manifest.json" "$DEST/manifest.json" 0644
fi

# The Flash helper and the rules that travel beside it live at
# ~/.claude/bin/flash/, where the rules say the helper is. A file the kit does
# not carry (a person's own brief, another tool) is left exactly as it is.
# A folder that is already there keeps its own mode; make_dir only gives 0755
# to the folders it creates.
if [ -f "$KIT/flash/flash" ]; then
    FLASH_DEST=$HOME_DIR/.claude/bin/flash
    make_dir "$FLASH_DEST" || fail "cannot create $FLASH_DEST"
    FLASH_FILES=$(find "$KIT/flash" -type d -name '.*' -prune \
        -o -type f ! -name '.*' ! -path '*/__pycache__/*' \
        ! -name '*.pyc' -print) ||
        fail "cannot list $KIT/flash"
    while IFS= read -r src; do
        [ -n "$src" ] || continue
        rel=${src#"$KIT"/}
        dest=$FLASH_DEST/${rel#flash/}
        dir=$(dirname "$dest")
        make_dir "$dir" || fail "cannot create $dir"
        case "$rel" in
            flash/flash) flash_mode=0755 ;;
            *) flash_mode=0644 ;;
        esac
        copy_file "$src" "$dest" "$flash_mode"
    done <<FLASH_LIST
$FLASH_FILES
FLASH_LIST
fi

# The LaunchAgent runs this launcher, not /bin/sh, so macOS names the
# background item "JamCrew Guardrails". Rewritten on every install, so a
# second install leaves it byte-identical.
LAUNCHER="$DEST/JamCrew Guardrails"
cat > "$LAUNCHER" <<'LAUNCHER_EOF'
#!/bin/sh
# JamCrew Guardrails: the daily check for a newer signed version.
exec /bin/sh "$HOME/.claude/guardrails/update.sh" "$@"
LAUNCHER_EOF
chmod 0755 "$LAUNCHER" || fail "cannot set mode 0755 on $LAUNCHER"

# The hooks run through this launcher, so a newly installed python3 is picked
# up without another install. The candidates and the xcode-select path are
# baked in now, each as a single-quoted shell word.
LAUNCHER_CANDIDATES=
set -f
for candidate in $PY_CANDIDATES; do
    if [ -n "$LAUNCHER_CANDIDATES" ]; then
        LAUNCHER_CANDIDATES="$LAUNCHER_CANDIDATES "
    fi
    LAUNCHER_CANDIDATES="$LAUNCHER_CANDIDATES'$candidate'"
done
set +f
XCODE_WORD="'$XCODE_SELECT'"
PY_LAUNCHER=$DEST/python3
cat > "$PY_LAUNCHER" <<PY_LAUNCHER_EOF
#!/bin/sh
# python3 for the guardrails hooks: the newest real python3 on this Mac.
for candidate in $LAUNCHER_CANDIDATES; do
    if [ -f "\$candidate" ] && [ -x "\$candidate" ]; then
        exec "\$candidate" "\$@"
    fi
done
dev=\$($XCODE_WORD -p 2>/dev/null) || dev=
if [ -n "\$dev" ] && [ -x "\$dev/usr/bin/python3" ]; then
    exec "\$dev/usr/bin/python3" "\$@"
fi
printf 'guardrails: no python3 on this Mac\n' >&2
exit 127
PY_LAUNCHER_EOF
chmod 0755 "$PY_LAUNCHER" || fail "cannot set mode 0755 on $PY_LAUNCHER"

# Merge the four hook entries; every other key and hook is left alone.
"$PY" - "$SETTINGS" <<'PY' || exit 1
import json
import os
import sys
import tempfile

path = sys.argv[1]
os.makedirs(os.path.dirname(path), exist_ok=True)

if os.path.exists(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception as e:
        sys.stderr.write(
            "guardrails: %s is not valid JSON (%s); nothing installed\n"
            % (path, e))
        sys.exit(1)
    if not isinstance(data, dict):
        sys.stderr.write(
            "guardrails: %s is not a JSON object; nothing installed\n" % path)
        sys.exit(1)
    mode = os.stat(path).st_mode & 0o777
else:
    data = {}
    mode = 0o644

MARKERS = ("/.claude/guardrails/", "/.claude/bin/flash/")

COMMANDS = {
    "code-guard.py":
        '"$HOME/.claude/guardrails/python3" '
        '"$HOME/.claude/guardrails/hooks/code-guard.py"',
    "bash-guard.py":
        '"$HOME/.claude/guardrails/python3" '
        '"$HOME/.claude/guardrails/hooks/bash-guard.py"',
    "subagent-start.py":
        '"$HOME/.claude/guardrails/python3" '
        '"$HOME/.claude/guardrails/hooks/subagent-start.py"',
    "session-start.py":
        '"$HOME/.claude/guardrails/python3" '
        '"$HOME/.claude/guardrails/hooks/session-start.py"',
}
WANTED = [
    ("PreToolUse", "Write|Edit|MultiEdit|NotebookEdit",
     COMMANDS["code-guard.py"], 10),
    ("PreToolUse", "Bash|Monitor", COMMANDS["bash-guard.py"], 10),
    ("SubagentStart", None, COMMANDS["subagent-start.py"], 5),
    ("SessionStart", "startup|resume|clear|compact",
     COMMANDS["session-start.py"], 5),
]

hooks = data.get("hooks")
if not isinstance(hooks, dict):
    hooks = {}

for event in list(hooks.keys()):
    entries = hooks[event]
    if not isinstance(entries, list):
        continue
    kept = []
    for entry in entries:
        if not isinstance(entry, dict):
            kept.append(entry)
            continue
        inner = entry.get("hooks")
        if isinstance(inner, list):
            survivors = []
            for h in inner:
                command = h.get("command") if isinstance(h, dict) else None
                if isinstance(command, str) and any(
                        marker in command for marker in MARKERS):
                    continue
                survivors.append(h)
            if not survivors:
                continue
            entry = dict(entry)
            entry["hooks"] = survivors
        kept.append(entry)
    hooks[event] = kept

for event, matcher, command, timeout in WANTED:
    entries = hooks.get(event)
    if not isinstance(entries, list):
        entries = []
    entry = {}
    if matcher is not None:
        entry["matcher"] = matcher
    entry["hooks"] = [{
        "type": "command",
        "command": command,
        "timeout": timeout,
    }]
    entries.append(entry)
    hooks[event] = entries

for event in list(hooks.keys()):
    if isinstance(hooks[event], list) and not hooks[event]:
        del hooks[event]

data["hooks"] = hooks

fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".settings.",
                           suffix=".tmp")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.chmod(tmp, mode)
    os.replace(tmp, path)
except Exception:
    try:
        os.unlink(tmp)
    except Exception:
        pass
    raise
PY

# ~/.claude/CLAUDE.md imports the rules exactly once.
"$PY" - "$HOME_DIR/.claude/CLAUDE.md" <<'PY' || exit 1
import os
import sys
import tempfile

path = sys.argv[1]
line = "@~/.claude/guardrails/RULES.md"
comment = ("# Rules come from the guardrails kit "
           "(github.com/jamcrew/claude-guardrails). Edit them there, not here.")
os.makedirs(os.path.dirname(path), exist_ok=True)

old = ""
if os.path.exists(path):
    with open(path, "r", encoding="utf-8") as f:
        old = f.read()

has_line = any(l.strip() == line for l in old.splitlines())

if not has_line:
    if old:
        new = line + "\n" + old
    else:
        new = comment + "\n" + line + "\n"
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path),
                               prefix=".claude-md.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(new)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except Exception:
            pass
        raise
PY

# ~/AGENTS.md keeps its private half and takes the shared rules from RULES.md.
"$PY" - "$HOME_DIR/AGENTS.md" "$KIT/rules/RULES.md" <<'PY' || exit 1
import os
import sys
import tempfile

HEADING = "# Mario · Shared Rules (public)".encode("utf-8")
path = sys.argv[1]
rules_path = sys.argv[2]


def say(message):
    sys.stderr.write("guardrails: %s\n" % message)
    sys.stderr.flush()


if not os.path.exists(path):
    say("~/AGENTS.md not found; left alone")
    sys.exit(0)

target = os.path.realpath(path) if os.path.islink(path) else path

try:
    with open(target, "rb") as f:
        old = f.read()
except OSError as e:
    say("cannot update ~/AGENTS.md (%s); left alone" % e)
    sys.exit(0)

marker = None
start = 0
while True:
    end = old.find(b"\n", start)
    line = old[start:] if end == -1 else old[start:end]
    if line == HEADING:
        marker = start
        break
    if end == -1:
        break
    start = end + 1

if marker is None:
    say("~/AGENTS.md has no shared rules heading; left alone")
    sys.exit(0)

try:
    with open(rules_path, "rb") as f:
        rules = f.read()
except OSError as e:
    say("cannot update ~/AGENTS.md (%s); left alone" % e)
    sys.exit(0)

if rules.split(b"\n", 1)[0] == HEADING:
    shared = rules
else:
    shared = HEADING + b"\n" + rules

new = old[:marker] + shared
if new == old:
    sys.exit(0)

try:
    old_mode = os.stat(target).st_mode & 0o777
    folder = os.path.dirname(target)
    fd, tmp = tempfile.mkstemp(dir=folder, prefix=".agents-md.",
                               suffix=".tmp")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(new)
        os.chmod(tmp, old_mode)
        os.replace(tmp, target)
    except Exception:
        try:
            os.unlink(tmp)
        except Exception:
            pass
        raise
except OSError as e:
    say("cannot update ~/AGENTS.md (%s); left alone" % e)
    sys.exit(0)
PY

# Daily LaunchAgent, absolute paths expanded now. ProgramArguments holds only
# the launcher, so the item appears in System Settings as "JamCrew Guardrails".
mkdir -p "$HOME_DIR/Library/LaunchAgents" || fail "cannot create LaunchAgents"
XML_LAUNCHER=$("$PY" -c 'import sys, xml.sax.saxutils as x; print(x.escape(sys.argv[1]))' "$LAUNCHER") || fail "cannot escape path"
XML_LOG=$("$PY" -c 'import sys, xml.sax.saxutils as x; print(x.escape(sys.argv[1]))' "$LOG") || fail "cannot escape path"

cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.jamcrew.claude-guardrails</string>
    <key>ProgramArguments</key>
    <array>
        <string>$XML_LAUNCHER</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>StartInterval</key>
    <integer>86400</integer>
    <key>StandardOutPath</key>
    <string>$XML_LOG</string>
    <key>StandardErrorPath</key>
    <string>$XML_LOG</string>
</dict>
</plist>
PLIST_EOF
chmod 0644 "$PLIST" || fail "cannot set mode on $PLIST"

if [ "${GUARDRAILS_NO_LAUNCHCTL:-}" != "1" ]; then
    launchctl bootout "gui/$(id -u)" "$PLIST" >/dev/null 2>&1 || true
    if ! launchctl bootstrap "gui/$(id -u)" "$PLIST" >/dev/null 2>&1; then
        fail "launchctl bootstrap failed for $PLIST"
    fi
fi

VERSION=$("$PY" - "$DEST/manifest.json" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        version = int(json.load(f).get("version", 0))
except Exception:
    version = 0
print(version)
PY
)

printf 'guardrails %s installed\n' "$VERSION"
