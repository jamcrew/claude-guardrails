#!/usr/bin/env python3
"""SessionStart hook: remind the session of Mario's rule, plus usage context.

Prints the reminder line verbatim, then the first four lines of the usage
report when it exists, then today's Flash guard refusal count. If the usage
report is missing or older than six hours, usage-report.py is started fully
detached so this hook stays well under a second.
"""
import json
import os
import subprocess
import sys
import time

TEXT = (
    "Reminder of Mario's global rule (~/.claude/CLAUDE.md, Delegating code "
    "work): Flash writes all code; this session and its agents brief, review "
    "and gate. Every agent you start is told the rule and a guard refuses an "
    "agent's code writes. Only the session finishes by hand, after two failed "
    "Flash rounds, and says so. Workflows and Ultracode never change who writes "
    "code. If a probe shows Flash is out on every account, Sonnet or Opus "
    "builders write the code in scratch copies under the scratchpad, and their "
    "brief says so in its first lines; the day Flash answers again, Flash "
    "writes it."
)
REPORT_STALE_SECONDS = 6 * 3600


def claude_dir():
    return (os.environ.get("FLASH_GUARD_CLAUDE_DIR")
            or os.path.expanduser("~/.claude"))


def report_path():
    return os.path.join(claude_dir(), "usage-report.txt")


def report_is_stale(path):
    try:
        return time.time() - os.path.getmtime(path) > REPORT_STALE_SECONDS
    except Exception:
        return True


def spawn_report():
    script = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                          "usage-report.py")
    try:
        subprocess.Popen(
            [sys.executable, script],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
            close_fds=True,
        )
    except Exception:
        pass


def report_head(path):
    try:
        with open(path) as f:
            lines = f.read().splitlines()[:4]
    except Exception:
        return []
    return lines


def refusals_today():
    today = time.strftime("%Y-%m-%d")
    count = 0
    try:
        with open(os.path.join(claude_dir(), "flash-guard.log")) as f:
            for line in f:
                if line.startswith(today):
                    count += 1
    except Exception:
        return 0
    return count


def main():
    try:
        sys.stdin.read()
    except Exception:
        pass

    text = TEXT
    path = report_path()
    head = report_head(path)
    if head:
        text += "\n" + "\n".join(head)
    text += "\nFlash guard refusals today: %d" % refusals_today()

    if report_is_stale(path):
        spawn_report()

    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "SessionStart",
        "additionalContext": text,
    }}))


if __name__ == "__main__":
    try:
        main()
    except Exception:
        pass
