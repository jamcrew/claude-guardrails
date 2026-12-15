#!/usr/bin/env python3
"""Global PreToolUse guard for Bash: an agent never writes code or runs Claude.

Mario's rule (~/.claude/CLAUDE.md, "Delegating code work"): DeepSeek Flash on
the opencode Go subscription writes the code; Claude sessions and their agents
brief, review and gate. code-guard.py covers Edit and Write; this covers the
shell routes an agent could use instead: redirects, tee, sed -i, perl -i,
cp/mv/install/rsync/ditto, dd of=, ln, touch/rm of the harness, patch and git
apply, and python -c open(). A whole folder copied to a destination outside
the scratch places counts as a code write, whether the copy is recursive (-r,
-R, -a, --recursive, --archive; rsync and ditto always are) or a source is a
folder.
It looks inside nested shells too: `sh -c ...`, `eval ...`
and `xargs sh -c ...` are judged as whole commands, up to three levels deep.
It also refuses an agent running the `claude` CLI, and running opencode without
the Flash model.

The session itself (no `agent_id`) is never refused. Scratch places are
allowed. An error while judging an agent's call fails closed. Every refusal is
logged to ~/.claude/flash-guard.log.
"""
import json
import os
import re
import shlex
import sys
import time

CODE = {
    "swift", "rs", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "go", "kt",
    "kts", "java", "c", "cc", "cpp", "cxx", "h", "hh", "hpp", "m", "mm", "sh",
    "zsh", "bash", "rb", "php", "cs", "css", "scss", "html", "vue", "svelte",
    "sql", "lua", "uc", "metal", "dart", "scala", "ex", "exs", "pl",
    "astro", "mdx", "yml", "yaml", "toml", "tf", "proto", "graphql",
    "pbxproj", "xcconfig", "entitlements", "xcstrings", "storyboard", "xib",
    "less", "sass", "gradle", "ps1", "fish", "nix",
}
CODE_NAMES = {"Dockerfile", "Makefile", "Justfile", "Containerfile"}
BUILD_NAMES = {
    "package.json", "package-lock.json", "pnpm-lock.yaml", "tsconfig.json",
    "jsconfig.json", "composer.json", "deno.json", "deno.jsonc", "Podfile",
    "Gemfile", "Brewfile", "Package.swift", "Cargo.lock", "go.mod", "go.sum",
}
WORKFLOWS = "/.github/workflows/"
SCRATCH = ("/tmp/", "/private/tmp/", "/private/var/folders/", "/var/folders/")
FOLD_CASE = sys.platform == "darwin"
FLASH_MODEL = "opencode-go/deepseek-v4.1-flash"
SHELLS = {"sh", "bash", "zsh", "dash", "ksh"}
COPY_HEADS = ("cp", "mv", "install", "rsync", "ditto")
MAX_NEST = 3

PROTECTED_REASON = (
    "Refused: agents do not change the harness (settings, hooks, rules). "
    "Hand back to the session."
)
CLOSED_REASON = (
    "Refused: the Flash guard could not judge this write; hand back to the "
    "session."
)
SOURCE_REASON = (
    "Refused: agents write source files only through Flash, never by a shell "
    "redirect, tee, in-place edit, copy or patch; brief Flash, then gate its "
    "diff."
)
CLAUDE_REASON = (
    "Refused: agents do not run the claude CLI; DeepSeek Flash writes the "
    "code and you brief, review and gate it."
)
OPENCODE_REASON = (
    "Refused: agents run opencode only with -m %s so Flash writes the code."
    % FLASH_MODEL
)
PATCH_REASON = (
    "Refused: agents never apply patches (git apply, git am, patch); brief "
    "Flash and gate the diff it produces."
)


class Refuse(Exception):
    def __init__(self, reason, target=""):
        super(Refuse, self).__init__(reason)
        self.reason = reason
        self.target = target


def claude_dir():
    return (os.environ.get("FLASH_GUARD_CLAUDE_DIR")
            or os.path.expanduser("~/.claude"))


def fold(path):
    return path.lower() if FOLD_CASE else path


def protected_entries():
    home = os.path.expanduser("~")
    cdir = os.path.join(home, ".claude")
    files = [
        os.path.join(cdir, "settings.json"),
        os.path.join(cdir, "settings.local.json"),
        os.path.join(cdir, "flash-guard.off"),
        os.path.join(cdir, "CLAUDE.md"),
        os.path.join(home, "AGENTS.md"),
    ]
    dirs = [
        os.path.join(cdir, "bin"),
        os.path.join(cdir, "agents"),
        os.path.join(cdir, "hooks"),
        os.path.join(cdir, "guardrails"),
        "/Library/Application Support/ClaudeCode",
    ]
    return files, dirs


def is_protected(path):
    if not path:
        return False
    try:
        real = fold(os.path.realpath(os.path.expanduser(path)))
    except Exception:
        return False
    files, dirs = protected_entries()
    for f in files:
        if real == fold(os.path.realpath(os.path.expanduser(f))):
            return True
    for d in dirs:
        rd = fold(os.path.realpath(os.path.expanduser(d)))
        if real == rd or real.startswith(rd + os.sep):
            return True
    return False


def in_scratch(path, scratchpad):
    if not path:
        return False
    try:
        real = fold(os.path.realpath(os.path.expanduser(path)))
    except Exception:
        return False
    roots = [fold(os.path.realpath(s)) for s in SCRATCH]
    if scratchpad:
        roots.append(fold(os.path.realpath(os.path.expanduser(scratchpad))))
    for root in roots:
        if real == root or real.startswith(root + os.sep):
            return True
    return False


def code_name(p, expanded):
    base = os.path.basename(p)
    if base.lower() in {n.lower() for n in CODE_NAMES | BUILD_NAMES}:
        return True
    if WORKFLOWS in p.lower():
        return True
    if "." in base:
        return base.rsplit(".", 1)[-1].lower() in CODE
    if expanded.endswith("/") or os.path.isdir(p):
        return False
    parent = os.path.dirname(p)
    if os.path.basename(parent).lower() not in ("bin", "scripts", "tools"):
        return False
    d = parent
    while True:
        if os.path.exists(os.path.join(d, ".git")):
            return True
        up = os.path.dirname(d)
        if up == d:
            return False
        d = up


def is_code_path(path):
    expanded = os.path.expanduser(path).replace("\\", "/")
    return (code_name(os.path.abspath(expanded), expanded)
            or code_name(os.path.realpath(expanded), expanded))


def log_refusal(d, target):
    try:
        with open(os.path.join(claude_dir(), "flash-guard.log"), "a") as log:
            log.write("%s refused %s by agent %s (%s) in session %s\n" % (
                time.strftime("%Y-%m-%d %H:%M:%S"), target, d.get("agent_id"),
                d.get("agent_type"), d.get("session_id")))
    except Exception:
        pass


def deny(d, target, reason):
    log_refusal(d, target)
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "permissionDecision": "deny",
        "permissionDecisionReason": reason,
    }}))


def split_segments(text):
    """Split a shell command line on unquoted ; && || | and newlines."""
    segs = []
    cur = []
    quote = None
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if quote:
            cur.append(ch)
            if ch == "\\" and quote == '"' and i + 1 < n:
                cur.append(text[i + 1])
                i += 2
                continue
            if ch == quote:
                quote = None
            i += 1
            continue
        if ch in ('"', "'"):
            quote = ch
            cur.append(ch)
            i += 1
            continue
        if ch == "\\" and i + 1 < n:
            cur.append(ch)
            cur.append(text[i + 1])
            i += 2
            continue
        if ch in ("\n", ";"):
            segs.append("".join(cur))
            cur = []
            i += 1
            continue
        if ch == "|":
            keep = False
            if cur and cur[-1] == ">":
                backslashes = 0
                k = len(cur) - 2
                while k >= 0 and cur[k] == "\\":
                    backslashes += 1
                    k -= 1
                keep = backslashes % 2 == 0
            if keep:
                cur.append(ch)
                i += 1
                continue
            segs.append("".join(cur))
            cur = []
            i += 2 if text[i:i + 2] == "||" else 1
            continue
        if ch == "&" and text[i:i + 2] == "&&":
            segs.append("".join(cur))
            cur = []
            i += 2
            continue
        cur.append(ch)
        i += 1
    segs.append("".join(cur))
    return [s.strip() for s in segs if s.strip()]


def tokenize(seg):
    try:
        return shlex.split(seg, posix=True)
    except Exception:
        out = []
        for m in re.finditer(r'"([^"]*)"|\'([^\']*)\'|(\S+)', seg):
            out.append(next(g for g in m.groups() if g is not None))
        return out


def head_index(tokens):
    """Skip leading `env VAR=x`, nohup, exec and time wrappers."""
    i = 0
    while i < len(tokens):
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", tokens[i]):
            i += 1
            continue
        base = os.path.basename(tokens[i])
        if base in ("nohup", "exec", "time"):
            i += 1
            continue
        if base == "env":
            i += 1
            while i < len(tokens) and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", tokens[i]):
                i += 1
            continue
        break
    return i


def has_flash_model(args):
    for i, t in enumerate(args):
        if t in ("-m", "--model"):
            if i + 1 < len(args) and args[i + 1] == FLASH_MODEL:
                return True
        if t.startswith("--model=") and t.split("=", 1)[1] == FLASH_MODEL:
            return True
        if t.startswith("-m") and t[2:].lstrip("=") == FLASH_MODEL:
            return True
    return False


def check_target(path, scratchpad):
    """Refuse a protected path, or a source file outside the scratch places."""
    if not path:
        return
    if is_protected(path):
        raise Refuse(PROTECTED_REASON, path)
    if is_code_path(path) and not in_scratch(path, scratchpad):
        raise Refuse(SOURCE_REASON, path)


def copy_operands(args):
    """Positional arguments of a copy command, honoring a `--` terminator."""
    out = []
    end = False
    for t in args:
        if not end:
            if t == "--":
                end = True
                continue
            if t.startswith("-") and t != "-":
                continue
        out.append(t)
    return out


def recursive_flag(args):
    """True for -r, -R, -a, a short cluster holding one, --recursive, --archive."""
    for t in args:
        if t == "--":
            break
        if not t.startswith("-") or t == "-":
            continue
        if t in ("--recursive", "--archive"):
            return True
        if t.startswith("--"):
            continue
        if any(c in t[1:] for c in "rRa"):
            return True
    return False


def whole_source(arg, cwd):
    """A source argument that names a folder: an existing dir or a trailing /."""
    if not arg:
        return False
    if arg.endswith("/") or arg.endswith(os.sep):
        return True
    expanded = os.path.expanduser(arg)
    if not os.path.isabs(expanded) and cwd:
        expanded = os.path.join(os.path.expanduser(cwd), expanded)
    try:
        return os.path.isdir(expanded)
    except Exception:
        return False


def folder_targets(dest, sources, cwd):
    if not dest or not sources:
        return []
    if not whole_source(dest, cwd) and len(sources) == 1:
        return []
    out = []
    for source in sources:
        name = os.path.basename(source.rstrip("/"))
        if name in ("", ".", ".."):
            continue
        out.append(os.path.join(dest, name))
    return out


def copy_dest_in_scratch(dest, scratchpad):
    """Only a destination that names a scratch place outright is one.

    A relative destination belongs to the project the agent works in, so it is
    never read as scratch: resolving it against this hook's own directory would
    let a repo path pass whenever the guard happens to run under /tmp.
    """
    expanded = os.path.expanduser(dest)
    if not os.path.isabs(expanded):
        return False
    return in_scratch(expanded, scratchpad)


def redirect_targets(seg):
    """Quote-aware scan for > and >> redirect targets."""
    out = []
    i = 0
    n = len(seg)
    quote = None
    while i < n:
        ch = seg[i]
        if quote:
            if ch == "\\" and quote == '"' and i + 1 < n:
                i += 2
                continue
            if ch == quote:
                quote = None
            i += 1
            continue
        if ch in ('"', "'"):
            quote = ch
            i += 1
            continue
        if ch == ">":
            j = i + 1
            if j < n and seg[j] == ">":
                j += 1
            if j < n and seg[j] == "|":
                j += 1
            if j < n and seg[j] == "&":
                j += 1
            while j < n and seg[j] in " \t":
                j += 1
            if j >= n:
                break
            if seg[j] in ('"', "'"):
                q = seg[j]
                k = j + 1
                buf = []
                while k < n:
                    if seg[k] == "\\" and q == '"' and k + 1 < n:
                        buf.append(seg[k + 1])
                        k += 2
                        continue
                    if seg[k] == q:
                        break
                    buf.append(seg[k])
                    k += 1
                word = "".join(buf)
                i = k + 1
                if not re.match(r"^[0-9]+-?$", word) and word != "-":
                    out.append(word)
                continue
            k = j
            while k < n and seg[k] not in " \t;&|<>":
                k += 1
            word = seg[j:k]
            i = k
            if not re.match(r"^[0-9]+-?$", word) and word != "-":
                out.append(word)
            continue
        i += 1
    return out


def quoted_strings(code):
    out = []
    for m in re.finditer(r'"([^"]*)"|\'([^\']*)\'', code):
        val = m.group(1) if m.group(1) is not None else m.group(2)
        if val:
            out.append(val)
    return out


def shell_c_string(args):
    """Return the command string a shell's -c flag carries, or None.

    Handles `-c` on its own and short-option clusters such as `-lc`, `-xc`
    and `-ccmd` (the rest of the cluster after `c` is the command).
    """
    for idx, t in enumerate(args):
        if t == "--":
            return None
        if not t.startswith("-") or t == "-" or t.startswith("--"):
            continue
        body = t[1:]
        pos = body.find("c")
        if pos < 0:
            continue
        rest = body[pos + 1:]
        if rest:
            return rest
        if idx + 1 < len(args):
            return args[idx + 1]
        return None
    return None


def judge_nested(d, text, depth):
    """Judge a nested command string, refusing past MAX_NEST levels."""
    if depth > MAX_NEST:
        raise Refuse(CLOSED_REASON, text.strip()[:120])
    for seg in split_segments(text):
        judge_segment(d, seg, depth)


def judge_segment(d, seg, depth=0):
    scratchpad = d.get("scratchpad_dir") or ""
    tokens = tokenize(seg)
    if not tokens:
        return
    i = head_index(tokens)
    if i >= len(tokens):
        return
    head = os.path.basename(tokens[i])
    args = tokens[i + 1:]

    if head == "claude":
        raise Refuse(CLAUDE_REASON, tokens[i])
    if head == "opencode" and not has_flash_model(args):
        raise Refuse(OPENCODE_REASON, tokens[i])
    if head == "patch":
        raise Refuse(PATCH_REASON, tokens[i])
    if head == "git":
        sub = ""
        j = 0
        while j < len(args):
            t = args[j]
            if t in ("-C", "-c", "--git-dir", "--work-tree", "--namespace",
                     "--exec-path", "--config-env"):
                j += 2
                continue
            if t.startswith("-"):
                j += 1
                continue
            sub = t
            break
        if sub in ("apply", "am"):
            raise Refuse(PATCH_REASON, seg.strip())

    # Any redirect target, in every command.
    for target in redirect_targets(seg):
        if target.startswith("&") or target.isdigit():
            continue
        check_target(target, scratchpad)

    if head == "tee":
        for t in args:
            if not t.startswith("-"):
                check_target(t, scratchpad)

    if head in ("sed", "perl"):
        inplace = False
        for t in args:
            if t == "--in-place":
                inplace = True
            elif t.startswith("--in-place="):
                inplace = True
            elif t.startswith("-") and not t.startswith("--") and "i" in t[1:]:
                inplace = True
        if inplace:
            for t in args:
                if t and not t.startswith("-"):
                    check_target(t, scratchpad)

    if head in COPY_HEADS:
        if args:
            ops = copy_operands(args)
            dest = ops[-1] if ops else args[-1]
            sources = ops[:-1] if ops else args[:-1]
            check_target(dest, scratchpad)
            if head in ("cp", "mv", "install", "rsync"):
                for path in folder_targets(dest, sources, d.get("cwd") or ""):
                    check_target(path, scratchpad)
            # A whole folder copied out of the scratch places is a code write.
            if dest and sources and not copy_dest_in_scratch(dest, scratchpad):
                if (head in ("rsync", "ditto") or recursive_flag(args)
                        or any(whole_source(s, d.get("cwd") or "")
                               for s in sources)):
                    raise Refuse(SOURCE_REASON, dest)

    if head == "dd":
        for t in args:
            if t.startswith("of="):
                check_target(t[3:], scratchpad)

    if head == "ln":
        ops = copy_operands(args)
        if len(ops) == 1:
            name = os.path.basename(ops[0].rstrip("/"))
            if name not in ("", ".", ".."):
                check_target(name, scratchpad)
        elif len(ops) >= 2:
            check_target(ops[-1], scratchpad)
            for path in folder_targets(ops[-1], ops[:-1], d.get("cwd") or ""):
                check_target(path, scratchpad)

    if head in ("touch", "rm"):
        for t in args:
            if t.startswith("-"):
                continue
            if is_protected(t):
                raise Refuse(PROTECTED_REASON, t)

    if head in ("python", "python3") or head.startswith("python3."):
        code = ""
        for idx, t in enumerate(args):
            if t == "-c" and idx + 1 < len(args):
                code = args[idx + 1]
                break
        if code and "open(" in code:
            for val in quoted_strings(code):
                if is_code_path(val) or is_protected(val):
                    check_target(val, scratchpad)

    # Look inside nested shells: sh/bash/zsh/dash/ksh -c, eval, xargs sh -c.
    if head in SHELLS:
        code = shell_c_string(args)
        if code is not None and code.strip():
            judge_nested(d, code, depth + 1)

    if head == "eval":
        code = " ".join(args)
        if code.strip():
            judge_nested(d, code, depth + 1)

    if head == "xargs":
        for idx, t in enumerate(args):
            if os.path.basename(t) in SHELLS:
                code = shell_c_string(args[idx + 1:])
                if code is not None and code.strip():
                    judge_nested(d, code, depth + 1)
                break


def judge(d):
    ti = d.get("tool_input") or {}
    if not isinstance(ti, dict):
        ti = {}
    cmd = ti.get("command")
    if cmd is None:
        return
    if not isinstance(cmd, str):
        cmd = str(cmd)
    for seg in split_segments(cmd):
        judge_segment(d, seg)


def main():
    try:
        d = json.load(sys.stdin)
    except Exception:
        return
    if not isinstance(d, dict):
        return
    if not d.get("agent_id"):
        # The session itself is never refused, even on an error.
        return
    try:
        if os.path.exists(os.path.join(claude_dir(), "flash-guard.off")):
            return
    except Exception:
        pass
    try:
        judge(d)
    except Refuse as r:
        deny(d, r.target, r.reason)
    except Exception:
        ti = d.get("tool_input") if isinstance(d.get("tool_input"), dict) else {}
        cmd = ti.get("command") or ""
        deny(d, str(cmd)[:120], CLOSED_REASON)


if __name__ == "__main__":
    try:
        main()
    except Exception:
        try:
            sys.stdin.read()
        except Exception:
            pass
