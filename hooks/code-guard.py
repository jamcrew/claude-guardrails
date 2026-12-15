#!/usr/bin/env python3
"""Global PreToolUse guard: an agent never writes source code itself.

Mario's rule (~/.claude/CLAUDE.md, "Delegating code work"): DeepSeek Flash on
the opencode Go subscription writes the code; Claude sessions and their agents
brief, review and gate. On 2026-12-03 Opus subagents writing app code by hand
took the week's usage from 78 to 95 percent in two hours, so the rule is now
enforced here and not only read.

What it does, on Write, Edit, MultiEdit and NotebookEdit:
- A call from a subagent or a workflow agent (the hook input carries
  `agent_id`) that writes a source file (by extension or by name) outside the
  scratch places is refused, with the reason the agent reads.
- Build and project files count as code by name (package.json, tsconfig.json,
  Podfile, Gemfile, Cargo.lock, go.mod and the rest of BUILD_NAMES), as does
  anything under `/.github/workflows/`. Other .json files stay allowed.
- A call from an agent that touches the harness itself (settings, hooks,
  rules, the off switch) is refused whatever the extension.
- The session itself (no `agent_id`) is never refused: it reviews Flash's
  diff and may finish by hand after two failed Flash rounds, saying so.
- Scratch places are allowed: the session's scratchpad, /tmp, /private/tmp,
  /var/folders. Docs, notes, config and data files are allowed anywhere.
- Paths are judged by their real path; protected and scratch paths ignore case
  on a Mac; an extensionless file directly under bin/, scripts/ or tools/ in a
  git work tree is code.
- For an agent whose call cannot be judged, the guard fails closed.
Each refusal is logged to ~/.claude/flash-guard.log.
To switch it off: remove the hook in /hooks, or create ~/.claude/flash-guard.off.
"""
import json
import os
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

PROTECTED_REASON = (
    "Refused: agents do not change the harness (settings, hooks, rules). "
    "Hand back to the session."
)
CLOSED_REASON = (
    "Refused: the Flash guard could not judge this write; hand back to the "
    "session."
)
SOURCE_REASON = (
    "Refused by Mario's global rule: Flash writes the code, never an agent "
    "(~/.claude/CLAUDE.md, 'Delegating code work'). Write a Flash brief "
    "and run it (~/.claude/bin/flash/flash, or the project's own helper "
    "such as ~/.claude/bin/jamcrew/router/flash-task.sh), then read the "
    "whole diff and gate it. Security, concurrency and timing-sensitive "
    "code is written by Flash from a tight brief and reviewed line by line "
    "by you. Probes and throwaway tools go in the session's scratchpad. If "
    "Flash failed twice on this task, stop and hand back to the session: "
    "only the session finishes by hand, and says so."
)


def claude_dir():
    """The harness config directory. FLASH_GUARD_CLAUDE_DIR is a test hook."""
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


def log_refusal(d, path):
    try:
        with open(os.path.join(claude_dir(), "flash-guard.log"), "a") as log:
            log.write("%s refused %s by agent %s (%s) in session %s\n" % (
                time.strftime("%Y-%m-%d %H:%M:%S"), path, d.get("agent_id"),
                d.get("agent_type"), d.get("session_id")))
    except Exception:
        pass


def deny(d, path, reason):
    log_refusal(d, path)
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "permissionDecision": "deny",
        "permissionDecisionReason": reason,
    }}))


def judge(d):
    ti = d.get("tool_input") or {}
    if not isinstance(ti, dict):
        ti = {}
    path = ti.get("file_path") or ti.get("notebook_path") or ""
    if not isinstance(path, str):
        path = str(path)
    if not path:
        return
    if is_protected(path):
        deny(d, path, PROTECTED_REASON)
        return
    if not is_code_path(path):
        return
    if in_scratch(path, d.get("scratchpad_dir") or ""):
        return
    deny(d, path, SOURCE_REASON)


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
    except Exception:
        ti = d.get("tool_input") if isinstance(d.get("tool_input"), dict) else {}
        path = ti.get("file_path") or ti.get("notebook_path") or ""
        try:
            deny(d, path, CLOSED_REASON)
        except Exception:
            print(json.dumps({"hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": "deny",
                "permissionDecisionReason": CLOSED_REASON,
            }}))


if __name__ == "__main__":
    try:
        main()
    except Exception:
        # Never crash a hook. A main-session call stays allowed.
        try:
            sys.stdin.read()
        except Exception:
            pass
