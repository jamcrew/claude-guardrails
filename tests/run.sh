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
import plistlib
import re
import shlex
import shutil
import subprocess
import sys
import tempfile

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


def update(home, base):
    return run(["sh", os.path.join(ROOT, "update.sh")],
               env={"HOME": home, "GUARDRAILS_BASE": base,
                    "GUARDRAILS_NO_LAUNCHCTL": "1"})


def update_commit(home, sha_url, raw_prefix):
    """update.sh with no GUARDRAILS_BASE: resolve the SHA, fetch from it."""
    return run(["sh", os.path.join(ROOT, "update.sh")],
               env={"HOME": home, "GUARDRAILS_BASE": "",
                    "GUARDRAILS_SHA_URL": sha_url,
                    "GUARDRAILS_RAW_PREFIX": raw_prefix,
                    "GUARDRAILS_NO_LAUNCHCTL": "1"})


def copy_kit(dest):
    os.makedirs(dest, exist_ok=True)
    rels = ["install.sh", "update.sh", "rules/RULES.md"]
    rels += sorted(os.path.relpath(p, ROOT)
                   for p in glob.glob(os.path.join(ROOT, "hooks", "*.py")))
    for rel in rels:
        target = os.path.join(dest, rel)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        shutil.copy2(os.path.join(ROOT, rel), target)
    shutil.copy2(MANIFEST, os.path.join(dest, "manifest.json"))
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
                "tools/build-mosyle.sh", "tests/run.sh"):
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

    settings = load_settings(HOME1)
    pairs = hook_pairs(settings)
    want = [
        ("PreToolUse", "Write|Edit|MultiEdit|NotebookEdit",
         'python3 "$HOME/.claude/guardrails/hooks/code-guard.py"', 10),
        ("PreToolUse", "Bash",
         'python3 "$HOME/.claude/guardrails/hooks/bash-guard.py"', 10),
        ("SubagentStart", None,
         'python3 "$HOME/.claude/guardrails/hooks/subagent-start.py"', 5),
        ("SessionStart", "startup|resume|clear|compact",
         'python3 "$HOME/.claude/guardrails/hooks/session-start.py"', 5),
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
    code, out, err = install(HOME1)
    check("install: second run exits 0", code == 0, err)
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

    # ------------------------------------------------------- sign and update
    write(PUB, read(TESTPUB))
    code, out, err = sign(7)
    check("sign.sh: signs version 7", code == 0, out + err)

    manifest = json.load(open(MANIFEST))
    expected_files = sorted(["rules/RULES.md", "install.sh", "update.sh"] +
                            ["hooks/" + name for name in hooks_only])
    check("sign.sh: version is 7", manifest.get("version") == 7, repr(manifest))
    check("sign.sh: lists exactly the kit files",
          sorted(manifest.get("files", {})) == expected_files,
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

    # build fails without the public key
    SKEL = os.path.join(T, "skel")
    os.makedirs(os.path.join(SKEL, "tools"))
    for rel in ("tools/build-mosyle.sh", "install.sh", "update.sh"):
        shutil.copy2(os.path.join(ROOT, rel), os.path.join(SKEL, rel))
    code, out, err = run(["sh", os.path.join(SKEL, "tools",
                                             "build-mosyle.sh")], cwd=SKEL)
    check("build-mosyle: fails when the public key is missing",
          code != 0 and "signing-public.pem" in err, out + err)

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

finally:
    restore_all()
    shutil.rmtree(T, ignore_errors=True)

print()
if fails:
    print("%d FAILED: %s" % (len(fails), ", ".join(fails)))
    sys.exit(1)
print("ALL OK")
PY
