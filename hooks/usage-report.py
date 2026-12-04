#!/usr/bin/env python3
"""Write ~/.claude/usage-report.txt: weighted token usage, today and yesterday.

Scans the Claude Code transcripts under ~/.claude/projects for JSONL files
changed in the last 30 hours and sums weighted tokens per session, split into
main-session and subagent work. Weighted tokens treat cache writes as 1.25x
input, cache reads as 0.1x and output as 5x, so the number reads as
input-equivalent tokens.

Usage: usage-report.py [--root DIR] [--out FILE]
"""
import json
import os
import sys
import tempfile
import time
from datetime import datetime

WINDOW_SECONDS = 30 * 3600


def claude_dir():
    return (os.environ.get("FLASH_GUARD_CLAUDE_DIR")
            or os.path.expanduser("~/.claude"))


def default_root():
    return (os.environ.get("CLAUDE_PROJECTS_DIR")
            or os.path.join(claude_dir(), "projects"))


def default_out():
    return os.path.join(claude_dir(), "usage-report.txt")


def parse_args(argv):
    root = default_root()
    out = default_out()
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--root" and i + 1 < len(argv):
            root = argv[i + 1]
            i += 2
            continue
        if a.startswith("--root="):
            root = a.split("=", 1)[1]
            i += 1
            continue
        if a == "--out" and i + 1 < len(argv):
            out = argv[i + 1]
            i += 2
            continue
        if a.startswith("--out="):
            out = a.split("=", 1)[1]
            i += 1
            continue
        i += 1
    return root, out


def weighted(usage):
    try:
        return (
            float(usage.get("input_tokens") or 0)
            + 1.25 * float(usage.get("cache_creation_input_tokens") or 0)
            + 0.1 * float(usage.get("cache_read_input_tokens") or 0)
            + 5.0 * float(usage.get("output_tokens") or 0)
        )
    except Exception:
        return 0.0


def local_date(ts):
    if not isinstance(ts, str) or not ts:
        return None
    try:
        t = ts.strip()
        if t.endswith("Z"):
            t = t[:-1] + "+00:00"
        dt = datetime.fromisoformat(t)
        if dt.tzinfo is not None:
            dt = dt.astimezone()
        return dt.date().isoformat()
    except Exception:
        return None


def first_user_text(rec):
    if rec.get("type") != "user":
        return ""
    msg = rec.get("message") or {}
    content = msg.get("content")
    if isinstance(content, str):
        return content.strip()
    if isinstance(content, list):
        for block in content:
            if isinstance(block, dict) and block.get("type") == "text":
                text = block.get("text")
                if isinstance(text, str) and text.strip():
                    return text.strip()
    return ""


def new_session():
    return {"today": 0.0, "yesterday": 0.0, "agent_today": 0.0,
            "custom": None, "first_text": None}


def read_name(path):
    """Last customTitle/agentName, else first user text, from a main file."""
    custom = None
    first_text = None
    try:
        fh = open(path, "r", errors="replace")
    except Exception:
        return custom, first_text
    with fh:
        for line in fh:
            if '"customTitle"' not in line and '"agentName"' not in line \
                    and '"user"' not in line:
                continue
            try:
                rec = json.loads(line)
            except Exception:
                continue
            if not isinstance(rec, dict):
                continue
            title = rec.get("customTitle") or rec.get("agentName")
            if isinstance(title, str) and title:
                custom = title
            if first_text is None:
                text = first_user_text(rec)
                if text:
                    first_text = text
    return custom, first_text


def scan(root):
    """Return {session_id: {...}} with today/yesterday weighted totals."""
    now = time.time()
    cutoff = now - WINDOW_SECONDS
    today = datetime.now().astimezone().date().isoformat()
    yday = datetime.fromtimestamp(now - 86400).astimezone().date().isoformat()
    sessions = {}
    main_files = {}
    seen = set()

    for dirpath, _dirnames, filenames in os.walk(root):
        for name in filenames:
            if not name.endswith(".jsonl"):
                continue
            path = os.path.join(dirpath, name)
            try:
                if os.path.getmtime(path) < cutoff:
                    continue
            except Exception:
                continue
            rel = os.path.relpath(path, root)
            parts = rel.split(os.sep)
            if len(parts) < 2:
                continue
            comp = parts[1]
            sid = comp[:-6] if comp.endswith(".jsonl") else comp
            is_agent = len(parts) > 2 or not comp.endswith(".jsonl")
            is_main = len(parts) == 2 and comp.endswith(".jsonl")
            if is_main:
                main_files.setdefault(sid, path)
            try:
                fh = open(path, "r", errors="replace")
            except Exception:
                continue
            with fh:
                for line in fh:
                    if '"usage"' not in line:
                        continue
                    try:
                        rec = json.loads(line)
                    except Exception:
                        continue
                    if not isinstance(rec, dict):
                        continue
                    s = sessions.setdefault(sid, new_session())
                    if rec.get("type") != "assistant":
                        continue
                    msg = rec.get("message") or {}
                    if not isinstance(msg, dict):
                        continue
                    usage = msg.get("usage")
                    if not isinstance(usage, dict):
                        continue
                    key = (msg.get("id"), rec.get("requestId"))
                    if key in seen:
                        continue
                    seen.add(key)
                    day = local_date(rec.get("timestamp"))
                    if day is None:
                        continue
                    val = weighted(usage)
                    if day == today:
                        s["today"] += val
                        if is_agent:
                            s["agent_today"] += val
                    elif day == yday:
                        s["yesterday"] += val

    for sid, path in main_files.items():
        if sid not in sessions:
            continue
        custom, first_text = read_name(path)
        sessions[sid]["custom"] = custom
        sessions[sid]["first_text"] = first_text
    return sessions


def display_name(sid, s):
    if s.get("custom"):
        return s["custom"]
    if s.get("first_text"):
        return s["first_text"][:40]
    return sid[:8]


def build_report(sessions):
    total_today = sum(s["today"] for s in sessions.values())
    total_yday = sum(s["yesterday"] for s in sessions.values())
    lines = [
        "Claude usage (weighted tokens, input-equivalent) today so far: "
        "%.1fM; yesterday: %.1fM" % (total_today / 1e6, total_yday / 1e6)
    ]
    ranked = sorted(sessions.items(), key=lambda kv: kv[1]["today"], reverse=True)
    for sid, s in ranked:
        if len(lines) >= 4:
            break
        if s["today"] <= 0:
            continue
        lines.append("%s: %.1fM (agents %.1fM)" % (
            display_name(sid, s), s["today"] / 1e6, s["agent_today"] / 1e6))
    return "\n".join(lines) + "\n"


def write_atomic(path, text):
    directory = os.path.dirname(os.path.abspath(path)) or "."
    os.makedirs(directory, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".usage-report.", dir=directory)
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except Exception:
            pass
        raise


def main(argv):
    root, out = parse_args(argv)
    sessions = scan(root)
    write_atomic(out, build_report(sessions))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except Exception:
        pass
