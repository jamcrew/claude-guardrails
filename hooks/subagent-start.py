#!/usr/bin/env python3
"""SubagentStart hook: tell every agent Mario's writing rule before it works."""
import json
import sys

RULE = (
    "Mario's rule, for every agent: DeepSeek Flash writes all code. You do not "
    "write or edit source files yourself by any route (Edit, Write, shell "
    "redirects, sed -i, git apply, a nested claude, or opencode with another "
    "model): a guard refuses it. To change code, write a Flash brief and run it "
    "(~/.claude/bin/flash/flash new and run, or the project's own helper such "
    "as ~/.claude/bin/jamcrew/router/flash-task.sh), then read the whole diff "
    "and gate it. Security, concurrency and timing-sensitive code is written by "
    "Flash from a tight brief and reviewed by you line by line. If Flash fails "
    "twice on one task, hand back to the session. The one exception: if your "
    "brief says Flash is out and you are the builder, you write the code "
    "yourself with Edit and Write, only in a scratch copy under the session's "
    "scratchpad with no git remote; you never commit or push, and if a write is "
    "refused you stop and say so. Probes and throwaway tools go "
    "in the session's scratchpad. Keep agents short: usage is a budget."
)


def main():
    try:
        sys.stdin.read()
    except Exception:
        pass
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "SubagentStart",
        "additionalContext": RULE,
    }}))


if __name__ == "__main__":
    try:
        main()
    except Exception:
        pass
