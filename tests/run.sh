#!/bin/sh
# Tests for the claude-guardrails kit. Run ./tests/run.sh; it prints ALL OK
# when everything passes. It never touches the real ~/.claude.
set -u
cd "$(dirname "$0")/.." || exit 1
exec python3 - <<'PY'
import base64
import glob
import hashlib
import json
import os
import platform
import plistlib
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = os.getcwd()
T = tempfile.mkdtemp(prefix="guardrails-tests-")
HOME1 = os.path.join(T, "home1")
PUB = os.path.join(ROOT, "keys", "signing-public.pem")
MANIFEST = os.path.join(ROOT, "manifest.json")
SIG = os.path.join(ROOT, "manifest.sig")

fails = []


def check(name, cond, detail=""):
    print(("ok   " if cond else "FAIL ") + name)
    if not cond:
        fails.append(name)
        if detail:
            print("     " + str(detail).replace("\n", "\n     "))


def run(args, env=None, data=None, cwd=ROOT, timeout=180):
    e = dict(os.environ)
    e.setdefault("GUARDRAILS_NO_LAUNCHCTL", "1")
    e.setdefault("GUARDRAILS_PYTHON_CANDIDATES", sys.executable)
    if env:
        e.update(env)
    p = subprocess.run(args, cwd=cwd, env=e, input=data,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       timeout=timeout)
    return p.returncode, p.stdout.decode(errors="replace"), \
        p.stderr.decode(errors="replace")


def read(path):
    with open(path, "rb") as f:
        return f.read()


def write(path, data):
    d = os.path.dirname(path)
    if d:
        os.makedirs(d, exist_ok=True)
    with open(path, "wb") as f:
        f.write(data if isinstance(data, bytes) else data.encode())


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def mode(path):
    return os.stat(path).st_mode & 0o777


def fake_python(path, tag):
    """A stand-in interpreter: prints its tag and its arguments."""
    write(path, "#!/bin/sh\nprintf '" + tag + ":%s\\n' \"$*\"\n")
    os.chmod(path, 0o755)


def fake_xcode_select(path, folder=None):
    """A stand-in xcode-select: prints a developer folder, or exits 2."""
    if folder is None:
        write(path, "#!/bin/sh\nexit 2\n")
    else:
        write(path, "#!/bin/sh\nprintf '%s\\n' " + shlex.quote(folder) + "\n")
    os.chmod(path, 0o755)


def tree_hashes(root):
    out = {}
    for dirpath, _, names in os.walk(root):
        for name in names:
            p = os.path.join(dirpath, name)
            out[os.path.relpath(p, root)] = sha256(p)
    return out


def install(home, env=None):
    e = {"HOME": home, "GUARDRAILS_NO_LAUNCHCTL": "1"}
    if env:
        e.update(env)
    return run(["sh", os.path.join(ROOT, "install.sh"), ROOT], env=e)


def load_settings(home):
    with open(os.path.join(home, ".claude", "settings.json")) as f:
        return json.load(f)


def installed_version(home):
    try:
        with open(os.path.join(home, ".claude", "guardrails",
                               "manifest.json")) as f:
            return json.load(f).get("version")
    except Exception:
        return None


def hook_pairs(settings):
    """Every (event, matcher, command, timeout) in settings."""
    out = []
    hooks = settings.get("hooks") or {}
    for event, entries in hooks.items():
        for entry in entries:
            matcher = entry.get("matcher")
            for h in entry.get("hooks") or []:
                out.append((event, matcher, h.get("command"),
                            h.get("timeout")))
    return out


def update(home, base, env=None):
    e = {"HOME": home, "GUARDRAILS_BASE": base,
         "GUARDRAILS_NO_LAUNCHCTL": "1"}
    if env:
        e.update(env)
    return run(["sh", os.path.join(ROOT, "update.sh")], env=e)


def update_commit(home, sha_url, raw_prefix):
    """update.sh with no GUARDRAILS_BASE: resolve the SHA, fetch from it."""
    return run(["sh", os.path.join(ROOT, "update.sh")],
               env={"HOME": home, "GUARDRAILS_BASE": "",
                    "GUARDRAILS_SHA_URL": sha_url,
                    "GUARDRAILS_RAW_PREFIX": raw_prefix,
                    "GUARDRAILS_NO_LAUNCHCTL": "1"})


def flash_files():
    """Every regular file under flash/, relative to that folder."""
    root = os.path.join(ROOT, "flash")
    out = []
    if not os.path.isdir(root):
        return out
    for dirpath, dirnames, names in os.walk(root):
        dirnames[:] = [d for d in dirnames if d != "__pycache__"]
        for name in names:
            if name.endswith(".pyc"):
                continue
            p = os.path.join(dirpath, name)
            if os.path.isfile(p):
                out.append(os.path.relpath(p, root))
    return sorted(out)


def kit_files():
    """Every file the kit signs, relative to ROOT."""
    rels = ["install.sh", "update.sh", "rules/RULES.md"]
    rels += sorted(os.path.relpath(p, ROOT)
                   for p in glob.glob(os.path.join(ROOT, "hooks", "*.py")))
    rels += ["flash/" + rel for rel in flash_files()]
    return sorted(rels)


def copy_kit(dest):
    os.makedirs(dest, exist_ok=True)
    for rel in kit_files():
        target = os.path.join(dest, rel)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        shutil.copy2(os.path.join(ROOT, rel), target)
    if os.path.exists(MANIFEST):
        shutil.copy2(MANIFEST, os.path.join(dest, "manifest.json"))
    if os.path.exists(SIG):
        shutil.copy2(SIG, os.path.join(dest, "manifest.sig"))
    return dest


def sign(version):
    return run(["sh", os.path.join(ROOT, "tools", "sign.sh"),
                "--version", str(version)],
               env={"GUARDRAILS_SIGNING_KEY_FILE": KEY})


def pinned(home):
    return os.path.join(home, ".claude", "guardrails", "signing-public.pem")


def make_crafted_base(base, files_obj, version):
    """A base whose manifest is signed properly, with whatever files it lists."""
    os.makedirs(base, exist_ok=True)
    body = json.dumps({"version": version, "files": files_obj},
                      indent=2, sort_keys=True) + "\n"
    mp = os.path.join(base, "manifest.json")
    write(mp, body)
    der = os.path.join(base, "manifest.der")
    p = subprocess.run(["openssl", "dgst", "-sha256", "-sign", KEY,
                        "-out", der, mp],
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode != 0:
        raise RuntimeError(p.stderr.decode())
    write(os.path.join(base, "manifest.sig"),
          base64.b64encode(read(der)) + b"\n")
    os.unlink(der)
    return base


CLT = os.path.join(ROOT, "bootstrap", "clt.sh")
CLT_NOW = 1800000000
CLT_LIST_REAL = (
    "Software Update Tool\n"
    "\n"
    "Finding available software\n"
    "Software Update found the following new or updated software:\n"
    "* Label: Command Line Tools for Xcode 26.5-26.5\n"
    "\tTitle: Command Line Tools for Xcode 26.5, Version: 26.5, "
    "Size: 920416KiB, Recommended: YES, \n"
    "* Label: Command Line Tools for Xcode 26.6-26.6\n"
    "\tTitle: Command Line Tools for Xcode 26.6, Version: 26.6, "
    "Size: 920431KiB, Recommended: YES, \n"
)
CLT_LIST_VSORT = (
    "Software Update Tool\n"
    "\n"
    "Finding available software\n"
    "Software Update found the following new or updated software:\n"
    "* Label: Command Line Tools for Xcode 9.4-9.4\n"
    "\tTitle: Command Line Tools for Xcode 9.4, Version: 9.4, "
    "Size: 900000KiB, Recommended: YES, \n"
    "* Label: Command Line Tools for Xcode 16.0-16.0\n"
    "\tTitle: Command Line Tools for Xcode 16.0, Version: 16.0, "
    "Size: 910000KiB, Recommended: YES, \n"
    "* Label: macOS Tahoe 26.7-25H100\n"
    "\tTitle: macOS Tahoe 26.7, Version: 26.7, "
    "Size: 9000000KiB, Recommended: YES, \n"
)
CLT_LIST_NONE = (
    "Software Update Tool\n"
    "\n"
    "Finding available software\n"
    "Software Update found the following new or updated software:\n"
    "* Label: macOS Tahoe 26.7-25H100\n"
    "\tTitle: macOS Tahoe 26.7, Version: 26.7, "
    "Size: 9000000KiB, Recommended: YES, \n"
)


def clt_env(f, now=CLT_NOW):
    """Every CLT_* setting points inside f; nothing touches the real Mac."""
    return {
        "CLT_XCODE_SELECT": os.path.join(f, "xcode-select"),
        "CLT_SOFTWAREUPDATE": os.path.join(f, "softwareupdate"),
        "CLT_DIR": os.path.join(f, "CLT"),
        "CLT_MARKER": os.path.join(f, "marker"),
        "CLT_STATE_DIR": os.path.join(f, "state"),
        "CLT_LOCK": os.path.join(f, "lock"),
        "CLT_NOW": str(now),
        "CLT_CHECK_EVERY": "604800",
        "CLT_LOCK_STALE": "7200",
        "CLT_LIST_TIMEOUT": "30",
        "CLT_INSTALL_TIMEOUT": "30",
        "TMPDIR": f,
        "PATH": os.path.join(f, "stubs") + ":" + os.environ.get("PATH", ""),
    }


def clt_fakes(f):
    """The fake xcode-select, softwareupdate and python3/git stubs in f."""
    os.makedirs(os.path.join(f, "stubs"), exist_ok=True)
    xs = os.path.join(f, "xcode-select")
    su = os.path.join(f, "softwareupdate")
    xspath = shlex.quote(os.path.join(f, "xs-path"))
    calls = shlex.quote(os.path.join(f, "calls"))
    # clt_env points CLT_MARKER at this same file.
    marker = shlex.quote(os.path.join(f, "marker"))
    clt_dir = shlex.quote(os.path.join(f, "CLT"))
    listing = shlex.quote(os.path.join(f, "list"))
    hangl = shlex.quote(os.path.join(f, "hang-l"))
    hangi = shlex.quote(os.path.join(f, "hang-i"))
    hung = shlex.quote(os.path.join(f, "hung.pid"))

    write(xs, "#!/bin/sh\n"
              'if [ "${1:-}" = "-p" ]; then\n'
              "    if [ -f " + xspath + " ]; then\n"
              "        cat " + xspath + "\n"
              "        exit 0\n"
              "    fi\n"
              "    printf 'no developer folder\\n' >&2\n"
              "    exit 2\n"
              "fi\n"
              'if [ "${1:-}" = "--switch" ]; then\n'
              "    printf '%s\\n' \"$2\" >" + xspath + "\n"
              "    printf 'switch %s\\n' \"$2\" >>" + calls + "\n"
              "    exit 0\n"
              "fi\n"
              "exit 2\n")
    os.chmod(xs, 0o755)

    write(su, "#!/bin/sh\n"
              "printf '%s\\n' \"$*\" >>" + calls + "\n"
              'case "$1" in\n'
              "    -l|-i)\n"
              "        if [ -e " + marker + " ]; then\n"
              "            printf 'marker:yes\\n' >>" + calls + "\n"
              "        else\n"
              "            printf 'marker:no\\n' >>" + calls + "\n"
              "        fi\n"
              "        ;;\n"
              "esac\n"
              'case "$1" in\n'
              "    -l)\n"
              "        if [ -f " + hangl + " ]; then\n"
              "            printf '%s\\n' \"$$\" >" + hung + "\n"
              "            sleep 60\n"
              "        fi\n"
              "        if [ -f " + listing + " ]; then\n"
              "            cat " + listing + "\n"
              "        fi\n"
              "        rc=0\n"
              "        if [ -f " + shlex.quote(os.path.join(f, "list-rc")) +
              " ]; then\n"
              "            rc=$(cat " +
              shlex.quote(os.path.join(f, "list-rc")) + ")\n"
              "        fi\n"
              '        exit "$rc"\n'
              "        ;;\n"
              "    -i)\n"
              "        if [ -f " + hangi + " ]; then\n"
              "            printf '%s\\n' \"$$\" >" + hung + "\n"
              "            sleep 60\n"
              "        fi\n"
              "        printf 'Downloading\\n'\n"
              "        printf 'Done\\n'\n"
              "        rc=0\n"
              "        if [ -f " + shlex.quote(os.path.join(f, "install-rc")) +
              " ]; then\n"
              "            rc=$(cat " +
              shlex.quote(os.path.join(f, "install-rc")) + ")\n"
              "        fi\n"
              '        if [ "$rc" -eq 0 ]; then\n'
              "            mkdir -p " + clt_dir + "/usr/bin\n"
              "            for n in python3 git; do\n"
              "                printf '#!/bin/sh\\nexit 0\\n' >" + clt_dir +
              "/usr/bin/$n\n"
              "                chmod 755 " + clt_dir + "/usr/bin/$n\n"
              "            done\n"
              "            if [ -f " + shlex.quote(os.path.join(
                  f, "install-selects")) + " ]; then\n"
              "                printf '%s\\n' " + clt_dir + " >" + xspath +
              "\n"
              "            fi\n"
              "        fi\n"
              '        exit "$rc"\n'
              "        ;;\n"
              "esac\n"
              "exit 0\n")
    os.chmod(su, 0o755)

    for name in ("python3", "git"):
        stub = os.path.join(f, "stubs", name)
        write(stub, "#!/bin/sh\n"
                    "printf '%s\\n' " + name + " >>" +
                    shlex.quote(os.path.join(f, "stub-calls")) + "\n")
        os.chmod(stub, 0o755)


def clt_ready(f):
    """Make f describe a Mac whose Command Line Tools are ready."""
    bin_dir = os.path.join(f, "CLT", "usr", "bin")
    os.makedirs(bin_dir, exist_ok=True)
    for name in ("python3", "git"):
        p = os.path.join(bin_dir, name)
        write(p, "#!/bin/sh\nexit 0\n")
        os.chmod(p, 0o755)
    write(os.path.join(f, "xs-path"), os.path.join(f, "CLT") + "\n")


def clt_calls(f):
    p = os.path.join(f, "calls")
    if not os.path.exists(p):
        return []
    return read(p).decode().splitlines()


def clt_stamp(f):
    return os.path.join(f, "state", "clt-last-check")


def clt_stamp_text(f):
    p = clt_stamp(f)
    if not os.path.exists(p):
        return ""
    return read(p).decode().strip()


def clt_hung_alive(f):
    """True while the fake softwareupdate that hung is still running."""
    pid = int(read(os.path.join(f, "hung.pid")).decode().strip())
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    return True


def clt_run(f, now=CLT_NOW):
    return run(["sh", CLT], env=clt_env(f, now))


# Save (and later restore) the real pinned key and manifest.
orig_pub = read(PUB) if os.path.exists(PUB) else None
orig_manifest = read(MANIFEST) if os.path.exists(MANIFEST) else None
orig_sig = read(SIG) if os.path.exists(SIG) else None


def restore_public():
    if orig_pub is None:
        if os.path.exists(PUB):
            os.unlink(PUB)
    else:
        write(PUB, orig_pub)


def restore_all():
    restore_public()
    for path, data in ((MANIFEST, orig_manifest), (SIG, orig_sig)):
        if data is None:
            if os.path.exists(path):
                os.unlink(path)
        else:
            write(path, data)


KEY = os.path.join(T, "test-key.pem")
TESTPUB = os.path.join(T, "test-public.pem")
subprocess.run(["openssl", "ecparam", "-name", "prime256v1", "-genkey",
                "-noout", "-out", KEY], check=True)
subprocess.run(["openssl", "ec", "-in", KEY, "-pubout", "-out", TESTPUB],
               check=True, stderr=subprocess.DEVNULL)

try:
    # Any manifest left in the repo would leak into the install tests.
    for path in (MANIFEST, SIG):
        if os.path.exists(path):
            os.unlink(path)

    write(PUB, read(TESTPUB))
    code, out, err = run(["sh", os.path.join(ROOT, "tools", "sign.sh")],
                         env={"GUARDRAILS_SIGNING_KEY_FILE": KEY})
    check("sign.sh: defaults to version 1 with no manifest",
          os.path.exists(MANIFEST)
          and json.load(open(MANIFEST)).get("version") == 1, out + err)
    for path in (MANIFEST, SIG):
        if os.path.exists(path):
            os.unlink(path)


    # ---------------------------------------------------------- shell syntax
    for rel in ("install.sh", "update.sh", "tools/sign.sh",
                "tools/build-mosyle.sh", "tests/run.sh",
                "bootstrap/clt.sh"):
        code, out, err = run(["sh", "-n", os.path.join(ROOT, rel)])
        check("sh -n %s" % rel, code == 0, out + err)

    hooks_only = sorted(os.path.basename(p)
                        for p in glob.glob(os.path.join(ROOT, "hooks", "*.py")))

    # ------------------------------------------------- install into empty HOME
    os.makedirs(HOME1)
    code, out, err = install(HOME1)
    check("install: empty HOME exits 0", code == 0, err)
    check("install: prints the version line",
          out.strip() == "guardrails 0 installed", repr(out))

    dest = os.path.join(HOME1, ".claude", "guardrails")
    expected = ["RULES.md", "install.sh", "update.sh"] + \
        ["hooks/" + name for name in hooks_only]
    missing = [rel for rel in expected
               if not os.path.isfile(os.path.join(dest, rel))]
    check("install: every file is installed", missing == [], repr(missing))
    check("install: RULES.md is 0644",
          os.path.isfile(os.path.join(dest, "RULES.md"))
          and mode(os.path.join(dest, "RULES.md")) == 0o644,
          oct(mode(os.path.join(dest, "RULES.md"))) if os.path.exists(
              os.path.join(dest, "RULES.md")) else "missing")
    check("install: hook scripts are 0644",
          all(mode(os.path.join(dest, "hooks", name)) == 0o644
              for name in hooks_only))
    check("install: scripts are 0755",
          mode(os.path.join(dest, "install.sh")) == 0o755
          and mode(os.path.join(dest, "update.sh")) == 0o755)
    check("install: folders are 0755",
          mode(dest) == 0o755 and mode(os.path.join(dest, "hooks")) == 0o755)

    flash_bin = os.path.join(HOME1, ".claude", "bin")
    flash_dest = os.path.join(flash_bin, "flash")
    flash_missing = [
        rel for rel in flash_files()
        if not os.path.isfile(os.path.join(flash_dest, rel))
        or read(os.path.join(flash_dest, rel))
        != read(os.path.join(ROOT, "flash", rel))]
    check("install: the Flash helper is installed", flash_missing == [],
          repr(flash_missing))
    flash_modes = {
        rel: (mode(os.path.join(flash_dest, rel))
              if os.path.exists(os.path.join(flash_dest, rel)) else None)
        for rel in flash_files()}
    check("install: flash is 0755, its other files 0644",
          flash_modes.get("flash") == 0o755
          and all(m == 0o644 for rel, m in flash_modes.items()
                  if rel != "flash"), repr(flash_modes))
    flash_dirs = [flash_bin, flash_dest]
    for dirpath, dirnames, _ in os.walk(flash_dest):
        for name in dirnames:
            flash_dirs.append(os.path.join(dirpath, name))
    check("install: flash folders are 0755",
          all(os.path.isdir(d) and mode(d) == 0o755 for d in flash_dirs),
          repr([(d, oct(mode(d))) for d in flash_dirs
                if not os.path.isdir(d) or mode(d) != 0o755]))

    kit_no_flash = copy_kit(os.path.join(T, "kit-no-flash"))
    shutil.rmtree(os.path.join(kit_no_flash, "flash"))
    home_no_flash = os.path.join(T, "home-no-flash")
    code, out, err = run(
        ["sh", os.path.join(kit_no_flash, "install.sh"), kit_no_flash],
        env={"HOME": home_no_flash, "GUARDRAILS_NO_LAUNCHCTL": "1"})
    check("install: a kit without flash installs and makes no bin folder",
          code == 0
          and not os.path.exists(os.path.join(home_no_flash, ".claude",
                                              "bin")),
          repr(out + err))

    kit_hidden = copy_kit(os.path.join(T, "kit-hidden"))
    write(os.path.join(kit_hidden, "flash", ".DS_Store"),
          b"a finder leftover\n")
    home_hidden = os.path.join(T, "home-hidden")
    code, out, err = run(
        ["sh", os.path.join(kit_hidden, "install.sh"), kit_hidden],
        env={"HOME": home_hidden, "GUARDRAILS_NO_LAUNCHCTL": "1"})
    hidden_dest = os.path.join(home_hidden, ".claude", "bin", "flash")
    check("install: hidden files in the kit are not installed",
          code == 0
          and not os.path.exists(os.path.join(hidden_dest, ".DS_Store"))
          and os.path.isfile(os.path.join(hidden_dest, "flash")),
          repr(out + err))

    home_modes = os.path.join(T, "home-existing-modes")
    existing_bin = os.path.join(home_modes, ".claude", "bin")
    existing_briefs = os.path.join(existing_bin, "flash", "briefs")
    os.makedirs(existing_briefs)
    os.chmod(existing_bin, 0o700)
    os.chmod(existing_briefs, 0o700)
    code, out, err = install(home_modes)
    installed_flash = os.path.join(existing_bin, "flash", "flash")
    check("install: an existing ~/.claude/bin keeps its mode",
          code == 0
          and mode(existing_bin) == 0o700
          and mode(existing_briefs) == 0o700
          and os.path.isfile(installed_flash)
          and mode(installed_flash) == 0o755,
          repr(out + err) + repr((oct(mode(existing_bin)),
                                  oct(mode(existing_briefs)),
                                  oct(mode(installed_flash))
                                  if os.path.exists(installed_flash)
                                  else "missing")))

    settings = load_settings(HOME1)
    pairs = hook_pairs(settings)
    want = [
        ("PreToolUse", "Write|Edit|MultiEdit|NotebookEdit",
         '"$HOME/.claude/guardrails/python3" '
         '"$HOME/.claude/guardrails/hooks/code-guard.py"', 10),
        ("PreToolUse", "Bash|Monitor",
         '"$HOME/.claude/guardrails/python3" '
         '"$HOME/.claude/guardrails/hooks/bash-guard.py"', 10),
        ("SubagentStart", None,
         '"$HOME/.claude/guardrails/python3" '
         '"$HOME/.claude/guardrails/hooks/subagent-start.py"', 5),
        ("SessionStart", "startup|resume|clear|compact",
         '"$HOME/.claude/guardrails/python3" '
         '"$HOME/.claude/guardrails/hooks/session-start.py"', 5),
    ]
    check("install: settings.json holds exactly the four hooks",
          sorted(pairs) == sorted(want), repr(pairs))
    check("install: no other hook events", set(settings["hooks"]) ==
          {"PreToolUse", "SubagentStart", "SessionStart"},
          repr(sorted(settings["hooks"])))

    claude_md = os.path.join(HOME1, ".claude", "CLAUDE.md")
    md = read(claude_md).decode()
    check("install: CLAUDE.md imports the rules once",
          md.splitlines().count("@~/.claude/guardrails/RULES.md") == 1, md)
    check("install: new CLAUDE.md starts with the comment line",
          md.splitlines()[0].startswith("#") and
          "guardrails" in md.splitlines()[0], md)

    plist = os.path.join(HOME1, "Library", "LaunchAgents",
                         "com.jamcrew.claude-guardrails.plist")
    plist_text = read(plist).decode() if os.path.exists(plist) else ""
    check("install: LaunchAgent exists", os.path.isfile(plist), plist)

    launcher = os.path.join(dest, "JamCrew Guardrails")
    launcher_body = (b"#!/bin/sh\n"
                     b"# JamCrew Guardrails: the daily check for a newer signed"
                     b" version.\n"
                     b'exec /bin/sh "$HOME/.claude/guardrails/update.sh"'
                     b' "$@"\n')
    check("install: launcher exists", os.path.isfile(launcher), launcher)
    check("install: launcher is executable",
          os.path.isfile(launcher) and mode(launcher) == 0o755,
          oct(mode(launcher)) if os.path.exists(launcher) else "missing")
    check("install: launcher holds the three expected lines",
          os.path.isfile(launcher)
          and read(launcher) == launcher_body,
          repr(read(launcher)) if os.path.exists(launcher) else "missing")

    check("install: writes the python launcher",
          os.path.isfile(os.path.join(dest, "python3"))
          and mode(os.path.join(dest, "python3")) == 0o755,
          oct(mode(os.path.join(dest, "python3")))
          if os.path.exists(os.path.join(dest, "python3")) else "missing")

    try:
        with open(plist, "rb") as f:
            plist_data = plistlib.load(f)
    except Exception as e:
        plist_data = None
        check("install: LaunchAgent is a readable plist", False, str(e))
    else:
        check("install: LaunchAgent is a readable plist", True)
    check("install: LaunchAgent runs the launcher alone",
          isinstance(plist_data, dict)
          and plist_data.get("ProgramArguments") == [launcher],
          repr(plist_data.get("ProgramArguments") if isinstance(
              plist_data, dict) else None))
    check("install: LaunchAgent no longer calls /bin/sh directly",
          "/bin/sh" not in plist_text, plist_text)
    check("install: LaunchAgent is daily at load",
          isinstance(plist_data, dict)
          and plist_data.get("Label") == "com.jamcrew.claude-guardrails"
          and plist_data.get("RunAtLoad") is True
          and plist_data.get("StartInterval") == 86400,
          repr(plist_data))
    check("install: LaunchAgent logs to update.log",
          isinstance(plist_data, dict)
          and plist_data.get("StandardOutPath") == os.path.join(
              dest, "update.log")
          and plist_data.get("StandardErrorPath") == os.path.join(
              dest, "update.log"), repr(plist_data))

    before_settings = read(os.path.join(HOME1, ".claude", "settings.json"))
    before_md = read(claude_md)
    before_launcher = read(launcher) if os.path.exists(launcher) else None
    before_plist = read(plist) if os.path.exists(plist) else None
    my_brief = os.path.join(flash_dest, "briefs", "mine.md")
    own_tool = os.path.join(flash_dest, "own-tool.sh")
    write(my_brief, b"my own brief")
    os.chmod(my_brief, 0o600)
    write(own_tool, b"#!/bin/sh\nexit 0\n")
    os.chmod(own_tool, 0o700)
    code, out, err = install(HOME1)
    check("install: second run exits 0", code == 0, err)
    check("install: other files in ~/.claude/bin/flash are kept",
          read(my_brief) == b"my own brief" and mode(my_brief) == 0o600
          and read(own_tool) == b"#!/bin/sh\nexit 0\n"
          and mode(own_tool) == 0o700,
          repr((read(my_brief), oct(mode(my_brief)),
                read(own_tool), oct(mode(own_tool)))))
    check("install: second run leaves settings.json byte-identical",
          read(os.path.join(HOME1, ".claude", "settings.json"))
          == before_settings)
    check("install: second run leaves CLAUDE.md byte-identical",
          read(claude_md) == before_md)
    check("install: second run leaves the launcher byte-identical",
          before_launcher is not None and os.path.exists(launcher)
          and read(launcher) == before_launcher)
    check("install: second run leaves the LaunchAgent byte-identical",
          before_plist is not None and os.path.exists(plist)
          and read(plist) == before_plist)

    # -------------------------------------- existing settings are preserved
    HOME2 = os.path.join(T, "home2")
    write(os.path.join(HOME2, ".claude", "settings.json"), json.dumps({
        "theme": "dark",
        "hooks": {
            "PreToolUse": [
                {"matcher": "Bash", "hooks": [
                    {"type": "command", "command": "echo custom"}]},
                {"matcher": "Write", "hooks": [
                    {"type": "command",
                     "command": "python3 /Users/x/.claude/bin/flash/old.py"}]},
            ],
            "Stop": [{"hooks": [
                {"type": "command", "command": "python3 /x/stop.py"}]}],
        },
    }, indent=2) + "\n")
    code, out, err = install(HOME2)
    settings2 = load_settings(HOME2)
    commands2 = [p[2] for p in hook_pairs(settings2)]
    check("install: an existing key is kept", settings2.get("theme") == "dark",
          repr(settings2))
    check("install: another hook is kept", "echo custom" in commands2)
    check("install: the Stop hook is kept", "python3 /x/stop.py" in commands2)
    check("install: an old bin/flash hook is removed",
          not any("/.claude/bin/flash/" in c for c in commands2), repr(commands2))
    check("install: the four guard hooks are present",
          all(p in hook_pairs(settings2) for p in want),
          repr(hook_pairs(settings2)))

    # -------------------------------- a Bash-only guard entry becomes Bash|Monitor
    home_monitor = os.path.join(T, "home-bash-monitor")
    write(os.path.join(home_monitor, ".claude", "settings.json"), json.dumps({
        "hooks": {
            "PreToolUse": [
                {"matcher": "Write|Edit|MultiEdit|NotebookEdit", "hooks": [
                    {"type": "command", "command": want[0][2],
                     "timeout": 10}]},
                {"matcher": "Bash", "hooks": [
                    {"type": "command", "command": want[1][2],
                     "timeout": 10}]},
            ],
        },
    }, indent=2) + "\n")
    code, out, err = install(home_monitor)
    pairs_monitor = hook_pairs(load_settings(home_monitor))
    check("install: a Bash-only guard entry becomes Bash|Monitor",
          code == 0
          and pairs_monitor.count(
              ("PreToolUse", "Bash|Monitor", want[1][2], 10)) == 1
          and not any(p[1] == "Bash" and p[2] == want[1][2]
                      for p in pairs_monitor)
          and sorted(pairs_monitor) == sorted(want),
          repr(pairs_monitor) + out + err)

    # ------------------------------------------- invalid settings is refused
    HOME3 = os.path.join(T, "home3")
    bad = os.path.join(HOME3, ".claude", "settings.json")
    write(bad, '{ this is not json\n')
    code, out, err = install(HOME3)
    check("install: invalid settings.json fails", code != 0, repr(out + err))
    check("install: invalid settings.json is untouched",
          read(bad) == b"{ this is not json\n")
    check("install: invalid settings.json changes nothing else",
          not os.path.exists(os.path.join(HOME3, ".claude", "guardrails")),
          repr(os.listdir(os.path.join(HOME3, ".claude"))))
    check("install: invalid settings.json explains itself",
          "not valid JSON" in err, err)

    # --------------------------------------------- the pinned key is untouchable
    HOME4 = os.path.join(T, "home4")
    pinned4 = os.path.join(HOME4, ".claude", "guardrails",
                           "signing-public.pem")
    write(pinned4, b"PINNED KEY\n")
    code, out, err = install(HOME4)
    check("install: never replaces the pinned key",
          read(pinned4) == b"PINNED KEY\n", err)

    # ----------------------------------- an existing CLAUDE.md gets the import
    HOME7 = os.path.join(T, "home7")
    md7 = os.path.join(HOME7, ".claude", "CLAUDE.md")
    write(md7, b"# my own notes\nkeep me\n")
    code, out, err = install(HOME7)
    lines7 = read(md7).decode().splitlines()
    check("install: an existing CLAUDE.md gets the import first",
          code == 0 and lines7[0] == "@~/.claude/guardrails/RULES.md"
          and lines7[1:] == ["# my own notes", "keep me"], repr(lines7))
    before7 = read(md7)
    code, out, err = install(HOME7)
    check("install: an existing CLAUDE.md is left alone once it imports",
          read(md7) == before7 and
          read(md7).decode().splitlines().count(
              "@~/.claude/guardrails/RULES.md") == 1)

    # -------------------------------------- AGENTS.md shared half from RULES.md
    HEAD = b"# Mario \xc2\xb7 Shared Rules (public)"
    PRIV = b"# Codex notes\r\nfirst line with spaces   \nsee " + HEAD + \
        b" below\n  " + HEAD + b"\nnon-ascii \xc3\xa9\xc2\xb7\n---\n\n"
    RULES = read(os.path.join(ROOT, "rules", "RULES.md"))

    home_agents = os.path.join(T, "home-agents")
    agents = os.path.join(home_agents, "AGENTS.md")
    write(agents, PRIV + HEAD + b"\n\nold shared text\n" + HEAD +
          b"\nsecond copy\n")
    os.chmod(agents, 0o600)
    code, out, err = install(home_agents)
    check("install: AGENTS.md shared half is RULES.md, private half kept",
          code == 0 and read(agents) == PRIV + RULES
          and out.strip() == "guardrails 0 installed", repr(out + err))
    check("install: AGENTS.md rewrite keeps its mode",
          mode(agents) == 0o600, oct(mode(agents)))
    before_agents = read(agents)
    os.utime(agents, (1700000000, 1700000000))
    code, out, err = install(home_agents)
    check("install: a second install leaves AGENTS.md unwritten",
          code == 0 and read(agents) == before_agents
          and os.stat(agents).st_mtime_ns == 1700000000 * 10**9,
          repr(out + err))

    home_agents_missing = os.path.join(T, "home-agents-missing")
    agents_missing = os.path.join(home_agents_missing, "AGENTS.md")
    code, out, err = install(home_agents_missing)
    check("install: a missing AGENTS.md is left alone and named",
          code == 0 and not os.path.lexists(agents_missing)
          and "guardrails: ~/AGENTS.md not found; left alone" in err
          and out.strip() == "guardrails 0 installed", repr(out + err))

    home_agents_nohead = os.path.join(T, "home-agents-nohead")
    agents_nohead = os.path.join(home_agents_nohead, "AGENTS.md")
    write(agents_nohead, PRIV + b"no shared part\n")
    before_nohead = read(agents_nohead)
    code, out, err = install(home_agents_nohead)
    check("install: AGENTS.md without the heading is untouched",
          code == 0 and read(agents_nohead) == before_nohead
          and "guardrails: ~/AGENTS.md has no shared rules heading; "
              "left alone" in err, repr(out + err))

    home_agents_link = os.path.join(T, "home-agents-link")
    agents_link = os.path.join(home_agents_link, "AGENTS.md")
    agents_real = os.path.join(home_agents_link, "notes", "AGENTS.md")
    write(agents_real, PRIV + HEAD + b"\nold\n")
    os.symlink("notes/AGENTS.md", agents_link)
    code, out, err = install(home_agents_link)
    check("install: a symlinked AGENTS.md stays a link",
          code == 0 and os.path.islink(agents_link)
          and read(agents_real) == PRIV + RULES, repr(out + err))

    kit_plain = copy_kit(os.path.join(T, "kit-plain-rules"))
    write(os.path.join(kit_plain, "rules", "RULES.md"), b"plain rules\n")
    home_agents_plain = os.path.join(T, "home-agents-plain-rules")
    agents_plain = os.path.join(home_agents_plain, "AGENTS.md")
    write(agents_plain, PRIV + HEAD + b"\nold\n")
    code, out, err = run(
        ["sh", os.path.join(kit_plain, "install.sh"), kit_plain],
        env={"HOME": home_agents_plain, "GUARDRAILS_NO_LAUNCHCTL": "1"})
    check("install: a RULES.md without the heading gets the heading line",
          code == 0
          and read(agents_plain) == PRIV + HEAD + b"\n" + b"plain rules\n",
          repr(out + err))

    leftover = []
    for h in (home_agents, home_agents_missing, home_agents_nohead,
              home_agents_link, home_agents_plain):
        for dirpath, _, names in os.walk(h):
            for name in names:
                if name.startswith(".agents-md."):
                    leftover.append(os.path.join(dirpath, name))
    check("install: no AGENTS.md temp file is left behind",
          leftover == [], repr(leftover))

    # --------------------------------------------- picking the python3 launcher
    pfirst = os.path.join(T, "py-first")
    os.makedirs(pfirst)
    fake_python(os.path.join(pfirst, "b"), "b")
    fake_python(os.path.join(pfirst, "c"), "c")
    fake_xcode_select(os.path.join(pfirst, "xcode-select"))
    repfirst = os.path.join(T, "home-py-first")
    code, out, err = install(repfirst, env={
        "GUARDRAILS_PYTHON_CANDIDATES": " ".join([
            os.path.join(pfirst, "missing"),
            os.path.join(pfirst, "b"),
            os.path.join(pfirst, "c")]),
        "GUARDRAILS_XCODE_SELECT": os.path.join(pfirst, "xcode-select"),
    })
    code, out, err = run([os.path.join(repfirst, ".claude", "guardrails",
                                       "python3"), "-c", "x"])
    check("python launcher: runs the first candidate that exists",
          code == 0 and out == "b:-c x\n", repr(out) + err)

    pdev = os.path.join(T, "py-dev")
    os.makedirs(os.path.join(pdev, "dev", "usr", "bin"))
    fake_python(os.path.join(pdev, "dev", "usr", "bin", "python3"), "dev")
    fake_xcode_select(os.path.join(pdev, "xcode-select"),
                      os.path.join(pdev, "dev"))
    home_pdev = os.path.join(T, "home-py-dev")
    code, out, err = install(home_pdev, env={
        "GUARDRAILS_PYTHON_CANDIDATES": " ".join([
            os.path.join(pdev, "missing1"),
            os.path.join(pdev, "missing2")]),
        "GUARDRAILS_XCODE_SELECT": os.path.join(pdev, "xcode-select"),
    })
    code, out, err = run([os.path.join(home_pdev, ".claude", "guardrails",
                                       "python3"), "-V"])
    check("python launcher: falls back to the selected developer tools",
          code == 0 and out == "dev:-V\n", repr(out) + err)

    pnone = os.path.join(T, "py-none")
    os.makedirs(pnone)
    fake_python(os.path.join(pnone, "b"), "b")
    fake_xcode_select(os.path.join(pnone, "xcode-select"))
    home_pnone = os.path.join(T, "home-py-none")
    install(home_pnone, env={
        "GUARDRAILS_PYTHON_CANDIDATES": os.path.join(pnone, "b"),
        "GUARDRAILS_XCODE_SELECT": os.path.join(pnone, "xcode-select"),
    })
    os.unlink(os.path.join(pnone, "b"))
    code, out, err = run([os.path.join(home_pnone, ".claude", "guardrails",
                                       "python3"), "-c", "x"])
    check("python launcher: no python is a clear failure",
          code == 127 and "no python3 on this Mac" in err, out + err)

    # ------------------------------------------ the old hook commands are replaced
    home_old = os.path.join(T, "home-old-py")
    old_cmds = [
        'python3 "$HOME/.claude/guardrails/hooks/code-guard.py"',
        'python3 "$HOME/.claude/guardrails/hooks/bash-guard.py"',
        'python3 "$HOME/.claude/guardrails/hooks/subagent-start.py"',
        'python3 "$HOME/.claude/guardrails/hooks/session-start.py"',
    ]
    write(os.path.join(home_old, ".claude", "settings.json"), json.dumps({
        "hooks": {
            "PreToolUse": [
                {"matcher": "Write|Edit|MultiEdit|NotebookEdit",
                 "hooks": [{"type": "command", "command": old_cmds[0],
                            "timeout": 10}]},
                {"matcher": "Bash",
                 "hooks": [{"type": "command", "command": old_cmds[1],
                            "timeout": 10}]},
            ],
            "SubagentStart": [
                {"hooks": [{"type": "command", "command": old_cmds[2],
                            "timeout": 5}]},
            ],
            "SessionStart": [
                {"matcher": "startup|resume|clear|compact",
                 "hooks": [{"type": "command", "command": old_cmds[3],
                            "timeout": 5}]},
            ],
            "Stop": [
                {"hooks": [{"type": "command", "command": "echo keep"}]},
            ],
        },
    }, indent=2) + "\n")
    code, out, err = install(home_old)
    cmds_old = [p[2] for p in hook_pairs(load_settings(home_old))]
    check("install: replaces the old python3 hook commands",
          code == 0
          and not any(c in cmds_old for c in old_cmds)
          and all(cmds_old.count(p[2]) == 1 for p in want)
          and "echo keep" in cmds_old, repr(cmds_old) + err)

    # ------------------------------------------ install refuses to run without python
    pnopy = os.path.join(T, "py-none-install")
    pnopy_bin = os.path.join(pnopy, "bin")
    os.makedirs(pnopy_bin)
    recorded = os.path.join(pnopy, "called")
    write(os.path.join(pnopy_bin, "python3"),
          "#!/bin/sh\n: >" + shlex.quote(recorded) + "\nexit 0\n")
    os.chmod(os.path.join(pnopy_bin, "python3"), 0o755)
    fake_xcode_select(os.path.join(pnopy, "xcode-select"))
    home_pnopy = os.path.join(T, "home-py-none-install")
    seeded = b'{"theme": "dark"}\n'
    settings_pnopy = os.path.join(home_pnopy, ".claude", "settings.json")
    write(settings_pnopy, seeded)
    code, out, err = install(home_pnopy, env={
        "GUARDRAILS_PYTHON_CANDIDATES": " ".join([
            os.path.join(pnopy, "missing1"),
            os.path.join(pnopy, "missing2")]),
        "GUARDRAILS_XCODE_SELECT": os.path.join(pnopy, "xcode-select"),
        "PATH": pnopy_bin + ":" + os.environ.get("PATH", ""),
    })
    check("install: no python is a clear failure",
          code != 0
          and "no python3 on this Mac; nothing installed" in err
          and not os.path.exists(recorded)
          and read(settings_pnopy) == seeded, repr(out + err))

    # ------------------------------------------------------- sign and update
    write(PUB, read(TESTPUB))
    pycache = os.path.join(ROOT, "flash", "__pycache__")
    write(os.path.join(pycache, "x.pyc"), b"stale bytecode\n")
    hidden_top = os.path.join(ROOT, "flash", ".DS_Store")
    hidden_brief = os.path.join(ROOT, "flash", "briefs", ".DS_Store")
    write(hidden_top, b"a finder leftover\n")
    write(hidden_brief, b"a finder leftover\n")
    code, out, err = sign(7)
    shutil.rmtree(pycache, ignore_errors=True)
    for path in (hidden_top, hidden_brief):
        if os.path.exists(path):
            os.unlink(path)
    check("sign.sh: signs version 7", code == 0, out + err)

    manifest = json.load(open(MANIFEST))
    expected_files = kit_files()
    check("sign.sh: version is 7", manifest.get("version") == 7, repr(manifest))
    check("sign.sh: lists exactly the kit files",
          sorted(manifest.get("files", {})) == expected_files,
          repr(sorted(manifest.get("files", {}))))
    check("sign.sh: lists the flash files",
          all("flash/" + rel in manifest.get("files", {})
              for rel in ["flash", "RULES.md", "RESEARCH-RULES.md",
                          "briefs/TEMPLATE.md",
                          "briefs/RESEARCH-TEMPLATE.md"]),
          repr(sorted(manifest.get("files", {}))))
    check("sign.sh: never lists pycache",
          not any("__pycache__" in p or p.endswith(".pyc")
                  for p in manifest.get("files", {})),
          repr(sorted(manifest.get("files", {}))))
    check("sign.sh: never lists hidden files",
          not any(part.startswith(".")
                  for p in manifest.get("files", {})
                  for part in p.split("/")),
          repr(sorted(manifest.get("files", {}))))
    check("sign.sh: skips tests, tools, mosyle and the manifest",
          not any(p.startswith(("tests/", "tools/", "mosyle/"))
                  or p == "manifest.json" for p in manifest.get("files", {})))
    check("sign.sh: manifest keys are sorted",
          list(manifest.keys()) == ["files", "version"]
          and list(manifest["files"]) == sorted(manifest["files"]),
          repr(list(manifest)))
    check("sign.sh: hashes are real sha256",
          manifest["files"]["rules/RULES.md"]
          == sha256(os.path.join(ROOT, "rules/RULES.md")))
    sig_lines = read(SIG).decode().splitlines()
    check("sign.sh: manifest.sig is one base64 line",
          len(sig_lines) == 1 and len(sig_lines[0]) > 20)
    der = os.path.join(T, "check.der")
    write(der, base64.b64decode(sig_lines[0]))
    p = subprocess.run(["openssl", "dgst", "-sha256", "-verify", PUB,
                        "-signature", der, MANIFEST],
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    check("sign.sh: signature verifies against the pinned key",
          p.returncode == 0, p.stdout.decode() + p.stderr.decode())
    check("sign.sh: the existing description file is untouched",
          os.path.exists(os.path.join(ROOT, "README.md")))

    BASE1 = copy_kit(os.path.join(T, "base1"))
    HOME5 = os.path.join(T, "home5")
    os.makedirs(os.path.join(HOME5, ".claude", "guardrails"))
    write(pinned(HOME5), read(TESTPUB))

    code, out, err = update(HOME5, BASE1)
    check("update: installs a signed version 7", code == 0, out + err)
    check("update: logs which python it used",
          ("python: %s %s" % (sys.executable,
                              platform.python_version())) in out,
          repr(out))
    check("update: installed version is 7", installed_version(HOME5) == 7,
          repr(installed_version(HOME5)))
    check("update: installed the rules, hooks and scripts",
          os.path.isfile(os.path.join(HOME5, ".claude", "guardrails", "RULES.md"))
          and all(os.path.isfile(os.path.join(
              HOME5, ".claude", "guardrails", "hooks", name))
              for name in hooks_only))
    check("update: installs scripts 0755",
          mode(os.path.join(HOME5, ".claude", "guardrails", "update.sh"))
          == 0o755)
    check("update: the pinned key is left alone",
          read(pinned(HOME5)) == read(TESTPUB))
    stamp = re.compile(r"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} ")
    lines = [l for l in out.splitlines() if l.strip()]
    check("update: every printed line starts with date and time",
          bool(lines) and all(stamp.match(l) for l in lines), repr(lines))
    check("update: reports the installed version",
          any(l.endswith("guardrails 7 installed") for l in lines), repr(lines))
    flash_up = os.path.join(HOME5, ".claude", "bin", "flash", "flash")
    check("update: installs the Flash helper from a signed kit",
          os.path.isfile(flash_up)
          and sha256(flash_up)
          == sha256(os.path.join(BASE1, "flash", "flash"))
          and mode(flash_up) == 0o755,
          repr((os.path.exists(flash_up),
                sha256(flash_up) if os.path.isfile(flash_up) else None,
                sha256(os.path.join(BASE1, "flash", "flash")),
                oct(mode(flash_up)) if os.path.isfile(flash_up) else None)))

    code, out, err = update(HOME5, BASE1)
    check("update: same version says up to date", code == 0, out + err)
    check("update: up to date names the version",
          "up to date (7)" in out, repr(out))
    check("update: up to date keeps version 7",
          installed_version(HOME5) == 7)

    code, out, err = sign(8)
    check("sign.sh: signs version 8", code == 0, out + err)
    BASE2 = copy_kit(os.path.join(T, "base2"))
    code, out, err = update(HOME5, BASE2)
    check("update: installs version 8", code == 0
          and installed_version(HOME5) == 8, out + err)

    pnopu = os.path.join(T, "py-none-update")
    pnopu_bin = os.path.join(pnopu, "bin")
    os.makedirs(pnopu_bin)
    urecorded = os.path.join(pnopu, "called")
    write(os.path.join(pnopu_bin, "python3"),
          "#!/bin/sh\n: >" + shlex.quote(urecorded) + "\nexit 0\n")
    os.chmod(os.path.join(pnopu_bin, "python3"), 0o755)
    fake_xcode_select(os.path.join(pnopu, "xcode-select"))
    before_pnopu = tree_hashes(os.path.join(HOME5, ".claude", "guardrails"))
    code, out, err = update(HOME5, BASE2, env={
        "GUARDRAILS_PYTHON_CANDIDATES": " ".join([
            os.path.join(pnopu, "missing1"),
            os.path.join(pnopu, "missing2")]),
        "GUARDRAILS_XCODE_SELECT": os.path.join(pnopu, "xcode-select"),
        "PATH": pnopu_bin + ":" + os.environ.get("PATH", ""),
    })
    check("update: no python is a clear failure",
          code == 1
          and "no python3 on this Mac; nothing installed" in out
          and not os.path.exists(urecorded)
          and tree_hashes(os.path.join(HOME5, ".claude", "guardrails"))
          == before_pnopu, repr(out + err))

    pbad = os.path.join(T, "py-bad")
    home_pbad = os.path.join(T, "home-py-bad")
    os.makedirs(os.path.join(home_pbad, ".claude", "guardrails"))
    write(pinned(home_pbad), read(TESTPUB))
    code, out, err = update(home_pbad, BASE2, env={
        "GUARDRAILS_PYTHON_CANDIDATES": os.path.join(pbad, "it's", "python3"),
    })
    check("update: a bad candidate is refused",
          code == 1 and "bad python candidate" in out, repr(out + err))

    # manifest edited after signing
    BASE3 = copy_kit(os.path.join(T, "base3"))
    tweaked = json.load(open(os.path.join(BASE3, "manifest.json")))
    tweaked["version"] = 9
    write(os.path.join(BASE3, "manifest.json"),
          json.dumps(tweaked, indent=2, sort_keys=True) + "\n")
    code, out, err = update(HOME5, BASE3)
    check("update: a manifest edited after signing is refused",
          code != 0 and "signature does not verify" in out, out + err)
    check("update: edited manifest keeps the previous version",
          installed_version(HOME5) == 8, repr(installed_version(HOME5)))

    # file content differs from its hash
    code, out, err = sign(9)
    check("sign.sh: signs version 9", code == 0, out + err)
    BASE4 = copy_kit(os.path.join(T, "base4"))
    with open(os.path.join(BASE4, "rules", "RULES.md"), "a") as f:
        f.write("\ntampered\n")
    code, out, err = update(HOME5, BASE4)
    check("update: a file that does not match its hash is refused",
          code != 0 and "sha256 mismatch" in out, out + err)
    check("update: tampered file keeps the previous version",
          installed_version(HOME5) == 8, repr(installed_version(HOME5)))
    check("update: tampered file is not installed",
          b"tampered" not in read(os.path.join(
              HOME5, ".claude", "guardrails", "RULES.md")))

    code, out, err = run(["sh", os.path.join(ROOT, "tools", "sign.sh")],
                         env={"GUARDRAILS_SIGNING_KEY_FILE": KEY})
    check("sign.sh: defaults to one more than the signed version",
          code == 0 and os.path.exists(MANIFEST)
          and json.load(open(MANIFEST)).get("version") == 10, out + err)

    # a path with ..
    evil_hash = hashlib.sha256(b"evil\n").hexdigest()
    BASE5 = make_crafted_base(os.path.join(T, "base5"), {
        "../evil.txt": evil_hash,
        "rules/RULES.md": sha256(os.path.join(ROOT, "rules", "RULES.md")),
    }, 10)
    code, out, err = update(HOME5, BASE5)
    check("update: a path with .. is refused",
          code != 0 and "unsafe path" in out, out + err)
    check("update: a path with .. writes nothing outside",
          not os.path.exists(os.path.join(HOME5, ".claude", "evil.txt"))
          and not os.path.exists(os.path.join(HOME5, "evil.txt")))
    check("update: a path with .. keeps the previous version",
          installed_version(HOME5) == 8)

    # an absolute path
    BASE6 = make_crafted_base(os.path.join(T, "base6"), {
        "/etc/evil.txt": evil_hash,
        "rules/RULES.md": sha256(os.path.join(ROOT, "rules", "RULES.md")),
    }, 10)
    code, out, err = update(HOME5, BASE6)
    check("update: an absolute path is refused",
          code != 0 and "unsafe path" in out, out + err)
    check("update: an absolute path keeps the previous version",
          installed_version(HOME5) == 8)

    # a listed file that the base does not carry
    BASE7 = copy_kit(os.path.join(T, "base7"))
    os.unlink(os.path.join(BASE7, "hooks", "session-start.py"))
    code, out, err = update(HOME5, BASE7)
    check("update: a missing listed file is refused",
          code != 0 and "missing file" in out, out + err)
    check("update: a missing listed file keeps the previous version",
          installed_version(HOME5) == 8)

    # no pinned key
    HOME6 = os.path.join(T, "home6")
    os.makedirs(HOME6)
    code, out, err = update(HOME6, BASE2)
    check("update: no pinned key is refused",
          code != 0 and "no pinned key; nothing installed" in out, out + err)
    check("update: no pinned key installs nothing",
          not os.path.exists(os.path.join(HOME6, ".claude", "guardrails")))

    # ----------------------- update fetches one exact commit of main
    # A stale kit sits at the prefix root and the newest one in the commit's
    # folder; only the commit's folder may be installed.
    SHA = "0123456789abcdef0123456789abcdef01234567"
    RAW = os.path.join(T, "raw")
    copy_kit(RAW)

    code, out, err = sign(11)
    check("sign.sh: signs version 11", code == 0, out + err)
    copy_kit(os.path.join(RAW, SHA))

    SHA_FILE = os.path.join(T, "sha.txt")
    write(SHA_FILE, SHA + "\n")
    HOME8 = os.path.join(T, "home8")
    os.makedirs(os.path.join(HOME8, ".claude", "guardrails"))
    write(pinned(HOME8), read(TESTPUB))

    code, out, err = update_commit(HOME8, SHA_FILE, RAW)
    check("update: a resolved SHA installs", code == 0, out + err)
    check("update: installs the commit's kit, not the prefix root",
          installed_version(HOME8) == 11, repr(installed_version(HOME8)))
    check("update: logs the short SHA",
          "installing from " + SHA[:8] in out, repr(out))

    JUNK = os.path.join(T, "sha-junk.txt")
    write(JUNK, "z" * 40 + "\n")
    code, out, err = update_commit(HOME8, JUNK, RAW)
    check("update: a SHA that is not hex is refused",
          code != 0 and "cannot resolve the newest version; nothing installed"
          in out, out + err)
    check("update: a junk SHA keeps the previous version",
          installed_version(HOME8) == 11)

    SHORT = os.path.join(T, "sha-short.txt")
    write(SHORT, SHA[:-1] + "\n")
    code, out, err = update_commit(HOME8, SHORT, RAW)
    check("update: a short SHA is refused",
          code != 0 and "cannot resolve the newest version; nothing installed"
          in out, out + err)
    check("update: a short SHA keeps the previous version",
          installed_version(HOME8) == 11)

    code, out, err = update_commit(HOME8, os.path.join(T, "sha-missing.txt"),
                                   RAW)
    check("update: a missing SHA file is refused",
          code != 0 and "cannot resolve the newest version; nothing installed"
          in out, out + err)
    check("update: a missing SHA file keeps the previous version",
          installed_version(HOME8) == 11)

    code, out, err = run(["sh", os.path.join(ROOT, "update.sh")],
                         env={"HOME": HOME8,
                              "GUARDRAILS_BASE": os.path.join(RAW, SHA),
                              "GUARDRAILS_SHA_URL": JUNK,
                              "GUARDRAILS_NO_LAUNCHCTL": "1"})
    check("update: GUARDRAILS_BASE skips the SHA lookup",
          code == 0 and "up to date (11)" in out, out + err)

    # -------------------- a running updater survives being replaced
    # A Mac on guardrails 4 runs that release's updater, which installs the
    # newest kit whole. The kit's install.sh replaces update.sh; the shell
    # still reading the old file must not pick up the new bytes.
    code, out, err = sign(12)
    check("sign.sh: signs version 12", code == 0, out + err)
    BASE12 = copy_kit(os.path.join(T, "base12"))

    home_old_up = os.path.join(T, "home-old-updater")
    old_up = os.path.join(home_old_up, ".claude", "guardrails", "update.sh")
    write(old_up, read(os.path.join(ROOT, "tests", "fixtures",
                                    "update-guardrails-4.sh")))
    os.chmod(old_up, 0o755)
    write(pinned(home_old_up), read(TESTPUB))

    code, out, err = run(["sh", old_up],
                         env={"HOME": home_old_up,
                              "GUARDRAILS_BASE": BASE12,
                              "GUARDRAILS_NO_LAUNCHCTL": "1"})
    installed_old_up = os.path.join(home_old_up, ".claude", "guardrails",
                                    "update.sh")
    check("update: the guardrails 4 updater installs the current kit with no "
          "shell error",
          code == 0 and "syntax error" not in (out + err)
          and os.path.isfile(installed_old_up)
          and read(installed_old_up) == read(os.path.join(BASE12,
                                                          "update.sh")),
          repr(out) + repr(err))

    # The same, for a kit whose update.sh is longer near the top, so an old
    # offset in the running file would land in the middle of a line.
    LONG_BASE = os.path.join(T, "base-long-update")
    copy_kit(LONG_BASE)
    long_src = read(os.path.join(ROOT, "update.sh")).decode().splitlines(True)
    pad = ["# one more padding line for the longer updater %d\n" % n
           for n in range(1, 201)]
    write(os.path.join(LONG_BASE, "update.sh"),
          "".join(long_src[:13] + pad + long_src[13:]))
    long_files = {}
    for rel in kit_files():
        long_files[rel] = sha256(os.path.join(LONG_BASE, rel))
    make_crafted_base(LONG_BASE, long_files, 13)

    home_long = os.path.join(T, "home-long-updater")
    long_up = os.path.join(home_long, ".claude", "guardrails", "update.sh")
    write(long_up, read(os.path.join(ROOT, "update.sh")))
    os.chmod(long_up, 0o755)
    write(pinned(home_long), read(TESTPUB))

    code, out, err = run(["sh", long_up],
                         env={"HOME": home_long,
                              "GUARDRAILS_BASE": LONG_BASE,
                              "GUARDRAILS_NO_LAUNCHCTL": "1"})
    installed_long_up = os.path.join(home_long, ".claude", "guardrails",
                                     "update.sh")
    check("update: a kit with a longer update.sh installs cleanly over the "
          "running updater",
          code == 0 and "syntax error" not in (out + err)
          and read(installed_long_up) == read(os.path.join(LONG_BASE,
                                                           "update.sh")),
          repr(out) + repr(err))

    # copy_file renames a finished copy over the destination, so the old
    # inode stays behind for whoever still has it open.
    kit_a = copy_kit(os.path.join(T, "kit-inode-a"))
    kit_b = copy_kit(os.path.join(T, "kit-inode-b"))
    write(os.path.join(kit_b, "update.sh"),
          read(os.path.join(kit_a, "update.sh")) + b"\n# second kit\n")
    write(os.path.join(kit_b, "rules", "RULES.md"),
          read(os.path.join(kit_a, "rules", "RULES.md")) + b"\nsecond kit\n")

    home_inode = os.path.join(T, "home-inode")
    dest_inode = os.path.join(home_inode, ".claude", "guardrails")
    code1, out1, err1 = run(["sh", os.path.join(kit_a, "install.sh"), kit_a],
                            env={"HOME": home_inode,
                                 "GUARDRAILS_NO_LAUNCHCTL": "1"})
    up_before = os.stat(os.path.join(dest_inode, "update.sh")).st_ino
    rules_before = os.stat(os.path.join(dest_inode, "RULES.md")).st_ino
    code2, out2, err2 = run(["sh", os.path.join(kit_b, "install.sh"), kit_b],
                            env={"HOME": home_inode,
                                 "GUARDRAILS_NO_LAUNCHCTL": "1"})
    up_after = os.stat(os.path.join(dest_inode, "update.sh")).st_ino
    rules_after = os.stat(os.path.join(dest_inode, "RULES.md")).st_ino
    check("install: copy_file replaces a file by rename, not in place",
          code1 == 0 and code2 == 0
          and up_before != up_after and rules_before != rules_after
          and read(os.path.join(dest_inode, "update.sh"))
          == read(os.path.join(kit_b, "update.sh"))
          and read(os.path.join(dest_inode, "RULES.md"))
          == read(os.path.join(kit_b, "rules", "RULES.md")),
          repr((up_before, up_after, rules_before, rules_after))
          + err1 + err2)

    # Nothing temporary stays behind in the folder or in hooks.
    home_names = os.path.join(T, "home-no-temp")
    dest_names = os.path.join(home_names, ".claude", "guardrails")
    code1, out1, err1 = run(["sh", os.path.join(kit_a, "install.sh"), kit_a],
                            env={"HOME": home_names,
                                 "GUARDRAILS_NO_LAUNCHCTL": "1"})
    top_first = set(os.listdir(dest_names))
    hooks_first = set(os.listdir(os.path.join(dest_names, "hooks")))
    code2, out2, err2 = run(["sh", os.path.join(kit_a, "install.sh"), kit_a],
                            env={"HOME": home_names,
                                 "GUARDRAILS_NO_LAUNCHCTL": "1"})
    top_second = set(os.listdir(dest_names))
    hooks_second = set(os.listdir(os.path.join(dest_names, "hooks")))
    kit_top = {"RULES.md", "install.sh", "update.sh", "manifest.json",
               "hooks", "JamCrew Guardrails", "python3"}
    kit_hooks = set(hooks_only)
    leftover = (top_second - (kit_top | top_first)) | \
        (hooks_second - (kit_hooks | hooks_first)) | \
        set(name for name in top_second | hooks_second if ".tmp." in name)
    check("install: no temporary file is left in the guardrails folder",
          code1 == 0 and code2 == 0
          and not (top_first - kit_top) and not (hooks_first - kit_hooks)
          and not leftover,
          repr((sorted(top_first), sorted(hooks_first),
                sorted(top_second), sorted(hooks_second))) + err1 + err2)

    # ------------------------------------------------ build-mosyle.sh output
    os.makedirs(os.path.join(ROOT, "mosyle"), exist_ok=True)
    restore_public()
    code, out, err = run(["sh", os.path.join(ROOT, "tools",
                                             "build-mosyle.sh")])
    check("build-mosyle: exits 0", code == 0, out + err)
    gen = os.path.join(ROOT, "mosyle", "claude-guardrails.sh")
    check("build-mosyle: writes mosyle/claude-guardrails.sh",
          os.path.isfile(gen))
    if os.path.exists(gen):
        body = read(gen).decode()
        code, out, err = run(["sh", "-n", gen])
        check("build-mosyle: generated script passes sh -n", code == 0,
              out + err)
        check("build-mosyle: generated script carries the public key",
              read(PUB).decode().strip() in body)
        check("build-mosyle: generated script has the Claude Code installer",
              "https://claude.ai/install.sh" in body)
        check("build-mosyle: generated script has the opencode installer",
              "https://opencode.ai/install" in body)
        check("build-mosyle: generated script finds the console user",
              "stat -f%Su /dev/console" in body)
        check("build-mosyle: generated script runs steps as that user",
              'sudo -u "$U" -H sh -c' in body)
        check("build-mosyle: generated script embeds update.sh",
              "GUARDRAILS_UPDATE_SCRIPT" in body and
              "no pinned key; nothing installed" in body)
        check("build-mosyle: generated script logs each step",
              "/var/log/jamcrew-claude-guardrails.log" in body)
        check("build-mosyle: generated script embeds clt.sh",
              "GUARDRAILS_CLT_SCRIPT" in body and
              "Software Update offers no Command Line Tools; not installed"
              in body)
        check("build-mosyle: the tools step runs before the update",
              body.index("GUARDRAILS_CLT_SCRIPT") <
              body.index("running the guardrails update"))
        check("build-mosyle: skips the update when the tools are not ready",
              "guardrails update skipped for $U" in body)

    # build fails without the public key
    SKEL = os.path.join(T, "skel")
    os.makedirs(os.path.join(SKEL, "tools"))
    for rel in ("tools/build-mosyle.sh", "install.sh", "update.sh"):
        shutil.copy2(os.path.join(ROOT, rel), os.path.join(SKEL, rel))
    code, out, err = run(["sh", os.path.join(SKEL, "tools",
                                             "build-mosyle.sh")], cwd=SKEL)
    check("build-mosyle: fails when the public key is missing",
          code != 0 and "signing-public.pem" in err, out + err)

    # build fails without bootstrap/clt.sh, with the key in place
    SKEL2 = os.path.join(T, "skel-clt")
    os.makedirs(os.path.join(SKEL2, "tools"))
    os.makedirs(os.path.join(SKEL2, "keys"))
    for rel in ("tools/build-mosyle.sh", "install.sh", "update.sh",
                "keys/signing-public.pem"):
        shutil.copy2(os.path.join(ROOT, rel), os.path.join(SKEL2, rel))
    code, out, err = run(["sh", os.path.join(SKEL2, "tools",
                                             "build-mosyle.sh")], cwd=SKEL2)
    check("build-mosyle: fails when bootstrap/clt.sh is missing",
          code != 0 and "bootstrap/clt.sh" in err, out + err)

    # ---------------------------------------------- bootstrap/clt.sh behaviour
    f = os.path.join(T, "clt-recent")
    clt_fakes(f)
    clt_ready(f)
    write(clt_stamp(f), str(CLT_NOW - 100))
    code, out, err = clt_run(f)
    check("clt: ready and checked recently does nothing",
          code == 0 and not os.path.exists(os.path.join(f, "calls"))
          and "Command Line Tools ready" in out, out + err)

    fi = os.path.join(T, "clt-install")
    clt_fakes(fi)
    write(os.path.join(fi, "list"), CLT_LIST_REAL)
    code, out, err = clt_run(fi)
    icalls = clt_calls(fi)
    check("clt: missing tools are installed",
          code == 0
          and icalls.count("-i Command Line Tools for Xcode 26.6-26.6") == 1
          and [l for l in icalls if l.startswith("marker:")]
          == ["marker:yes", "marker:yes"]
          and not os.path.exists(os.path.join(fi, "marker"))
          and not os.path.exists(os.path.join(fi, "lock"))
          and clt_stamp_text(fi) == str(CLT_NOW)
          and "Command Line Tools installed" in out,
          out + err + repr(icalls))
    check("clt: selects the tools when nothing is selected",
          ("switch " + os.path.join(fi, "CLT")) in icalls, repr(icalls))

    fv = os.path.join(T, "clt-vsort")
    clt_fakes(fv)
    write(os.path.join(fv, "list"), CLT_LIST_VSORT)
    code, out, err = clt_run(fv)
    vcalls = clt_calls(fv)
    check("clt: picks the newest version, not the last in text order",
          code == 0
          and "-i Command Line Tools for Xcode 16.0-16.0" in vcalls
          and "-i Command Line Tools for Xcode 9.4-9.4" not in vcalls,
          out + err + repr(vcalls))

    fs = os.path.join(T, "clt-selects")
    clt_fakes(fs)
    write(os.path.join(fs, "list"), CLT_LIST_REAL)
    write(os.path.join(fs, "install-selects"), "")
    code, out, err = clt_run(fs)
    scalls = clt_calls(fs)
    check("clt: leaves an existing selection alone",
          code == 0
          and not any(l.startswith("switch ") for l in scalls),
          out + err + repr(scalls))

    fn = os.path.join(T, "clt-none")
    clt_fakes(fn)
    write(os.path.join(fn, "list"), CLT_LIST_NONE)
    code, out, err = clt_run(fn)
    ncalls = clt_calls(fn)
    check("clt: nothing offered is a clear failure",
          code == 1
          and not any(l.startswith("-i ") for l in ncalls)
          and "Software Update offers no Command Line Tools; not installed"
          in out
          and not os.path.exists(os.path.join(fn, "marker"))
          and not os.path.exists(clt_stamp(fn)), out + err + repr(ncalls))

    fl = os.path.join(T, "clt-listfail")
    clt_fakes(fl)
    write(os.path.join(fl, "list"), CLT_LIST_REAL)
    write(os.path.join(fl, "list-rc"), "1")
    code, out, err = clt_run(fl)
    check("clt: a failed listing is a clear failure",
          code == 1
          and "cannot list Software Update; not installed" in out
          and not os.path.exists(os.path.join(fl, "marker")), out + err)

    fz = os.path.join(T, "clt-installfail")
    clt_fakes(fz)
    write(os.path.join(fz, "list"), CLT_LIST_REAL)
    write(os.path.join(fz, "install-rc"), "1")
    code, out, err = clt_run(fz)
    check("clt: a failed install is a clear failure",
          code == 1
          and "Command Line Tools install failed (exit 1)" in out
          and "Done" in out
          and not os.path.exists(os.path.join(fz, "marker"))
          and not os.path.exists(os.path.join(fz, "lock"))
          and not os.path.exists(clt_stamp(fz)), out + err)

    check("clt: never runs the python3 or git stubs",
          not any(os.path.exists(os.path.join(x, "stub-calls"))
                  for x in (fn, fl, fz)), repr([fn, fl, fz]))

    fw = os.path.join(T, "clt-weekly")
    clt_fakes(fw)
    clt_ready(fw)
    write(clt_stamp(fw), str(CLT_NOW - 691200))
    write(os.path.join(fw, "list"), CLT_LIST_REAL)
    code, out, err = clt_run(fw)
    wcalls = clt_calls(fw)
    followed = False
    for i, line in enumerate(wcalls):
        if (line == "-l" and i + 1 < len(wcalls)
                and wcalls[i + 1] == "marker:no"):
            followed = True
    check("clt: weekly check installs a newer version",
          code == 0
          and followed
          and wcalls.count("-i Command Line Tools for Xcode 26.6-26.6") == 1
          and clt_stamp_text(fw) == str(CLT_NOW)
          and "updating Command Line Tools: Command Line Tools for Xcode "
              "26.6-26.6" in out
          and "Command Line Tools updated" in out,
          out + err + repr(wcalls))

    fu = os.path.join(T, "clt-uptodate")
    clt_fakes(fu)
    clt_ready(fu)
    write(clt_stamp(fu), str(CLT_NOW - 691200))
    write(os.path.join(fu, "list"), CLT_LIST_NONE)
    code, out, err = clt_run(fu)
    ucalls = clt_calls(fu)
    check("clt: weekly check with nothing new",
          code == 0
          and not any(l.startswith("-i ") for l in ucalls)
          and clt_stamp_text(fu) == str(CLT_NOW)
          and "Command Line Tools are up to date" in out,
          out + err + repr(ucalls))

    fr = os.path.join(T, "clt-retry")
    clt_fakes(fr)
    clt_ready(fr)
    write(clt_stamp(fr), str(CLT_NOW - 691200))
    write(os.path.join(fr, "list-rc"), "1")
    code, out, err = clt_run(fr)
    check("clt: weekly check retries after a failed listing",
          code == 0
          and clt_stamp_text(fr) == str(CLT_NOW - 691200)
          and "cannot list Software Update; will check again next run" in out,
          out + err)

    fk = os.path.join(T, "clt-updatefail")
    clt_fakes(fk)
    clt_ready(fk)
    write(clt_stamp(fk), str(CLT_NOW - 691200))
    write(os.path.join(fk, "list"), CLT_LIST_REAL)
    write(os.path.join(fk, "install-rc"), "1")
    code, out, err = clt_run(fk)
    check("clt: a failed update keeps a ready Mac ready",
          code == 0
          and "Command Line Tools update failed (exit 1)" in out, out + err)

    fb = os.path.join(T, "clt-badstamp")
    clt_fakes(fb)
    clt_ready(fb)
    write(clt_stamp(fb), "soon")
    write(os.path.join(fb, "list"), CLT_LIST_NONE)
    code, out, err = clt_run(fb)
    bcalls = clt_calls(fb)
    check("clt: a bad stamp counts as due",
          code == 0 and "-l" in bcalls, out + err + repr(bcalls))

    fll = os.path.join(T, "clt-livelock")
    clt_fakes(fll)
    write(os.path.join(fll, "list"), CLT_LIST_REAL)
    lock = os.path.join(fll, "lock")
    os.makedirs(lock)
    write(os.path.join(lock, "pid"), "%d\n" % os.getpid())
    lock_now = int(os.stat(lock).st_mtime) + 10
    code, out, err = clt_run(fll, now=lock_now)
    check("clt: a live lock makes a missing install wait",
          code == 1
          and not os.path.exists(os.path.join(fll, "calls"))
          and "another Command Line Tools install is running" in out
          and os.path.isdir(lock)
          and read(os.path.join(lock, "pid")).decode().strip()
          == str(os.getpid()), out + err)

    flm = os.path.join(T, "clt-livelock-marker")
    clt_fakes(flm)
    write(os.path.join(flm, "list"), CLT_LIST_REAL)
    write(os.path.join(flm, "marker"), "")
    lockm = os.path.join(flm, "lock")
    os.makedirs(lockm)
    write(os.path.join(lockm, "pid"), "%d\n" % os.getpid())
    lockm_now = int(os.stat(lockm).st_mtime) + 10
    code, out, err = clt_run(flm, now=lockm_now)
    check("clt: a waiting run leaves another run's marker alone",
          code == 1
          and not os.path.exists(os.path.join(flm, "calls"))
          and os.path.exists(os.path.join(flm, "marker")), out + err)

    fnt = os.path.join(T, "clt-no-tmp")
    clt_fakes(fnt)
    clt_ready(fnt)
    write(clt_stamp(fnt), str(CLT_NOW - 691200))
    write(os.path.join(fnt, "list"), CLT_LIST_REAL)
    code, out, err = run(["sh", CLT],
                         env=dict(clt_env(fnt),
                                  TMPDIR=os.path.join(fnt, "missing")))
    ntcalls = clt_calls(fnt)
    check("clt: a ready Mac stays ready without a temp file",
          code == 0
          and "cannot create a temp file" in out
          and not any(l.startswith("-i ") for l in ntcalls),
          out + err + repr(ntcalls))

    flr = os.path.join(T, "clt-livelock-ready")
    clt_fakes(flr)
    clt_ready(flr)
    write(clt_stamp(flr), str(CLT_NOW - 691200))
    lockr = os.path.join(flr, "lock")
    os.makedirs(lockr)
    write(os.path.join(lockr, "pid"), "%d\n" % os.getpid())
    lockr_now = int(os.stat(lockr).st_mtime) + 10
    code, out, err = clt_run(flr, now=lockr_now)
    check("clt: a live lock leaves a ready Mac ready",
          code == 0 and not os.path.exists(os.path.join(flr, "calls")),
          out + err)

    fd = os.path.join(T, "clt-deadlock")
    clt_fakes(fd)
    write(os.path.join(fd, "list"), CLT_LIST_REAL)
    gone = subprocess.Popen(["sh", "-c", "exit 0"])
    gone.wait()
    lockd = os.path.join(fd, "lock")
    os.makedirs(lockd)
    write(os.path.join(lockd, "pid"), "%d\n" % gone.pid)
    code, out, err = clt_run(fd)
    dcalls = clt_calls(fd)
    check("clt: takes over a dead lock",
          code == 0
          and any(l.startswith("-i ") for l in dcalls)
          and not os.path.exists(lockd), out + err + repr(dcalls))

    fo = os.path.join(T, "clt-oldlock")
    clt_fakes(fo)
    write(os.path.join(fo, "list"), CLT_LIST_REAL)
    locko = os.path.join(fo, "lock")
    os.makedirs(locko)
    write(os.path.join(locko, "pid"), "%d\n" % os.getpid())
    old_now = int(os.stat(locko).st_mtime) + 7201
    code, out, err = clt_run(fo, now=old_now)
    ocalls = clt_calls(fo)
    check("clt: takes over an old lock",
          code == 0 and any(l.startswith("-i ") for l in ocalls),
          out + err + repr(ocalls))

    fhi = os.path.join(T, "clt-hang-install")
    clt_fakes(fhi)
    write(os.path.join(fhi, "list"), CLT_LIST_REAL)
    write(os.path.join(fhi, "hang-i"), "")
    started = time.time()
    code, out, err = run(["sh", CLT],
                         env=dict(clt_env(fhi), CLT_INSTALL_TIMEOUT="2"))
    elapsed = time.time() - started
    check("clt: a hung install times out",
          code == 1 and elapsed < 20
          and "Command Line Tools install failed (timed out after 2s)" in out
          and not clt_hung_alive(fhi)
          and not os.path.exists(os.path.join(fhi, "marker"))
          and not os.path.exists(os.path.join(fhi, "lock"))
          and not os.path.exists(clt_stamp(fhi)),
          out + err + repr((code, elapsed)))

    fhl = os.path.join(T, "clt-hang-list")
    clt_fakes(fhl)
    write(os.path.join(fhl, "hang-l"), "")
    started = time.time()
    code, out, err = run(["sh", CLT],
                         env=dict(clt_env(fhl), CLT_LIST_TIMEOUT="2"))
    elapsed = time.time() - started
    check("clt: a hung listing times out",
          code == 1 and elapsed < 20
          and "cannot list Software Update (timed out after 2s); not installed"
          in out
          and not clt_hung_alive(fhl),
          out + err + repr((code, elapsed)))

    fhw = os.path.join(T, "clt-hang-weekly")
    clt_fakes(fhw)
    clt_ready(fhw)
    write(clt_stamp(fhw), str(CLT_NOW - 691200))
    write(os.path.join(fhw, "hang-l"), "")
    code, out, err = run(["sh", CLT],
                         env=dict(clt_env(fhw), CLT_LIST_TIMEOUT="2"))
    check("clt: a hung weekly check keeps a ready Mac ready",
          code == 0
          and "cannot list Software Update (timed out after 2s); "
              "will check again next run" in out
          and clt_stamp_text(fhw) == str(CLT_NOW - 691200), out + err)

    fhu = os.path.join(T, "clt-hang-update")
    clt_fakes(fhu)
    clt_ready(fhu)
    write(clt_stamp(fhu), str(CLT_NOW - 691200))
    write(os.path.join(fhu, "list"), CLT_LIST_REAL)
    write(os.path.join(fhu, "hang-i"), "")
    code, out, err = run(["sh", CLT],
                         env=dict(clt_env(fhu), CLT_INSTALL_TIMEOUT="2"))
    check("clt: a hung update keeps a ready Mac ready",
          code == 0
          and "Command Line Tools update failed (timed out after 2s)" in out,
          out + err)

    # ----------------------------------------------------- the hooks' own tests
    code, out, err = run(["sh", os.path.join(ROOT, "hooks", "tests.sh")],
                         timeout=300)
    check("hooks/tests.sh prints ALL OK",
          code == 0 and out.strip().endswith("ALL OK"), out[-800:] + err)

    # ------------------------------- the hooks refuse writes to the kit itself
    guard_home = os.path.join(T, "guard-home")
    os.makedirs(guard_home)
    target = os.path.join(guard_home, ".claude", "guardrails", "hooks",
                          "sneaky.py")
    payload = {
        "session_id": "s",
        "agent_id": "a1",
        "agent_type": "general-purpose",
        "hook_event_name": "PreToolUse",
        "tool_name": "Write",
        "tool_input": {"file_path": target},
        "cwd": T,
    }
    code, out, err = run([sys.executable,
                          os.path.join(ROOT, "hooks", "code-guard.py")],
                         env={"HOME": guard_home},
                         data=json.dumps(payload).encode())
    try:
        decision = json.loads(out)["hookSpecificOutput"]["permissionDecision"]
    except Exception:
        decision = None
    check("hooks: code-guard refuses an agent write under guardrails",
          code == 0 and decision == "deny", out + err)

    payload["tool_name"] = "Bash"
    payload["tool_input"] = {
        "command": "cat > %s <<'E'" % shlex.quote(target)}
    code, out, err = run([sys.executable,
                          os.path.join(ROOT, "hooks", "bash-guard.py")],
                         env={"HOME": guard_home},
                         data=json.dumps(payload).encode())
    try:
        decision = json.loads(out)["hookSpecificOutput"]["permissionDecision"]
    except Exception:
        decision = None
    check("hooks: bash-guard refuses an agent write under guardrails",
          code == 0 and decision == "deny", out + err)

    payload["tool_name"] = "Monitor"
    payload["tool_input"] = {
        "command": "cat > %s <<'E'" % shlex.quote(target),
        "description": "probe", "timeout_ms": 1000}
    code, out, err = run([sys.executable,
                          os.path.join(ROOT, "hooks", "bash-guard.py")],
                         env={"HOME": guard_home},
                         data=json.dumps(payload).encode())
    try:
        decision = json.loads(out)["hookSpecificOutput"]["permissionDecision"]
    except Exception:
        decision = None
    check("hooks: bash-guard refuses an agent Monitor write under guardrails",
          code == 0 and decision == "deny", out + err)

    payload["tool_name"] = "Monitor"
    payload["tool_input"] = {
        "command": "tail -f /tmp/x.log | grep --line-buffered ERROR",
        "description": "probe", "timeout_ms": 1000}
    code, out, err = run([sys.executable,
                          os.path.join(ROOT, "hooks", "bash-guard.py")],
                         env={"HOME": guard_home},
                         data=json.dumps(payload).encode())
    check("hooks: bash-guard allows an agent Monitor tail",
          code == 0 and out == "", out + err)

finally:
    restore_all()
    shutil.rmtree(T, ignore_errors=True)

print()
if fails:
    print("%d FAILED: %s" % (len(fails), ", ".join(fails)))
    sys.exit(1)
print("ALL OK")
PY
