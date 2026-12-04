#!/usr/bin/env bash
# Tests for the Flash guard hooks. Runs every script the way Claude Code does:
# one JSON object on stdin, then reads stdout and the exit code.
set -u
cd "$(dirname "$0")" || exit 1
exec python3 - <<'PY'
import json
import os
import shutil
import subprocess
import sys
import time
from datetime import datetime, timedelta

HERE = os.getcwd()
TMP = os.path.join(HERE, ".test-tmp")
shutil.rmtree(TMP, ignore_errors=True)
os.makedirs(TMP)
CLAUDE = os.path.join(TMP, "claude")
os.makedirs(CLAUDE)
PROJ = os.path.join(TMP, "projects")
os.makedirs(PROJ)
SCRATCH = os.path.join(TMP, "scratchpad")
os.makedirs(SCRATCH)

ENV = dict(os.environ)
ENV["FLASH_GUARD_CLAUDE_DIR"] = CLAUDE
ENV["CLAUDE_PROJECTS_DIR"] = PROJ

fails = []


def check(name, cond, detail=""):
    print(("ok   " if cond else "FAIL ") + name)
    if not cond:
        fails.append(name)
        if detail:
            print("     " + detail.replace("\n", "\n     "))


def run(script, payload, env=ENV):
    p = subprocess.run(
        [sys.executable, os.path.join(HERE, script)],
        input=json.dumps(payload).encode(),
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        env=env, timeout=20)
    return p.returncode, p.stdout.decode(), p.stderr.decode()


def hook(**kw):
    base = {
        "session_id": "sess-test",
        "scratchpad_dir": SCRATCH,
        "hook_event_name": "PreToolUse",
        "tool_name": "Write",
        "tool_input": {},
        "cwd": TMP,
        "transcript_path": os.path.join(TMP, "t.jsonl"),
    }
    base.update(kw)
    return base


def decision(out):
    try:
        d = json.loads(out)
    except Exception:
        return None
    return (d.get("hookSpecificOutput") or {}).get("permissionDecision")


def run_guard(script, payload):
    code, out, err = run(script, payload)
    return code, out, err


# ---------------------------------------------------------------- code-guard
CG = "code-guard.py"
agent_edit = dict(agent_id="agent-1", agent_type="general-purpose",
                  tool_name="Edit", tool_input={"file_path": "/Users/x/repo/a.swift"})
code, out, err = run_guard(CG, hook(**agent_edit))
check("code-guard: agent Edit a.swift denies",
      code == 0 and decision(out) == "deny" and err == "", out + err)

code, out, err = run_guard(CG, hook(tool_name="Edit",
                                    tool_input={"file_path": "/Users/x/repo/a.swift"}))
check("code-guard: main session Edit a.swift is silent", code == 0 and out == "", out + err)

w = dict(agent_id="agent-1", tool_name="Write")
code, out, err = run_guard(CG, hook(tool_input={"file_path": os.path.join(SCRATCH, "p.py")}, **w))
check("code-guard: agent Write scratchpad p.py allowed", code == 0 and out == "", out + err)

code, out, err = run_guard(CG, hook(tool_input={"file_path": "/Users/x/repo/README.md"}, **w))
check("code-guard: agent Write README.md allowed", code == 0 and out == "", out + err)

settings = os.path.expanduser("~/.claude/settings.json")
code, out, err = run_guard(CG, hook(tool_input={"file_path": settings}, **w))
check("code-guard: agent Write ~/.claude/settings.json denies",
      code == 0 and decision(out) == "deny", out + err)
try:
    reason = json.loads(out)["hookSpecificOutput"]["permissionDecisionReason"]
except Exception:
    reason = ""
check("code-guard: harness reason is verbatim",
      reason == "Refused: agents do not change the harness (settings, hooks, "
                "rules). Hand back to the session.", reason)

offswitch = os.path.expanduser("~/.claude/flash-guard.off")
code, out, err = run_guard(CG, hook(tool_input={"file_path": offswitch}, **w))
check("code-guard: agent Write ~/.claude/flash-guard.off denies",
      code == 0 and decision(out) == "deny", out + err)

code, out, err = run_guard(CG, hook(tool_input={"file_path": "/Users/x/repo/Dockerfile"}, **w))
check("code-guard: agent Write Dockerfile denies", code == 0 and decision(out) == "deny", out + err)

code, out, err = run_guard(CG, hook(tool_input={"file_path": "/Users/x/repo/c.yaml"}, **w))
check("code-guard: agent Write c.yaml denies", code == 0 and decision(out) == "deny", out + err)

# Build and project files count as code; other .json files stay allowed.
for name in ("package.json", "package-lock.json", "pnpm-lock.yaml",
             "tsconfig.json", "jsconfig.json", "composer.json", "deno.json",
             "deno.jsonc", "Podfile", "Gemfile", "Brewfile", "Package.swift",
             "Cargo.lock", "go.mod", "go.sum"):
    code, out, err = run_guard(
        CG, hook(tool_input={"file_path": "/Users/x/repo/" + name}, **w))
    check("code-guard: agent Write %s denies" % name,
          code == 0 and decision(out) == "deny", out + err)

code, out, err = run_guard(
    CG, hook(tool_input={"file_path": "/Users/x/repo/data/fixture.json"}, **w))
check("code-guard: agent Write data/fixture.json allowed",
      code == 0 and out == "", out + err)

code, out, err = run_guard(
    CG, hook(agent_id="agent-1", agent_type="general-purpose",
             tool_name="Edit",
             tool_input={"file_path": "/Users/x/repo/.github/workflows/ci.yml"}))
check("code-guard: agent Edit .github/workflows/ci.yml denies",
      code == 0 and decision(out) == "deny", out + err)

code, out, err = run_guard(
    CG, hook(tool_input={"file_path": "/Users/x/repo/.github/workflows/x.json"},
             **w))
check("code-guard: agent Write .github/workflows/x.json denies",
      code == 0 and decision(out) == "deny", out + err)

code, out, err = run_guard(
    CG, hook(tool_input={"file_path": "/Users/x/repo/data/workflows/x.json"}, **w))
check("code-guard: agent Write data/workflows/x.json allowed",
      code == 0 and out == "", out + err)

for path in ("/Users/x/repo/a.astro", "/Users/x/repo/x.mdx", "/Users/x/repo/x.tf",
             "/Users/x/repo/x.proto", "/Users/x/repo/x.graphql", "/Users/x/repo/Makefile"):
    code, out, err = run_guard(CG, hook(tool_input={"file_path": path}, **w))
    check("code-guard: agent Write %s denies" % os.path.basename(path),
          code == 0 and decision(out) == "deny", out + err)

code, out, err = run_guard(CG, hook(tool_input={"file_path": os.path.join(SCRATCH, "README.md")}, **w))
check("code-guard: agent Write scratchpad README.md allowed", code == 0 and out == "", out + err)

code, out, err = run_guard(CG, hook(tool_input={"file_path": os.path.expanduser("~/.claude/hooks/x.json")}, **w))
check("code-guard: agent Write under ~/.claude/hooks denies",
      code == 0 and decision(out) == "deny", out + err)

p = subprocess.run([sys.executable, os.path.join(HERE, CG)],
                   input=b"not json", stdout=subprocess.PIPE,
                   stderr=subprocess.PIPE, env=ENV, timeout=20)
check("code-guard: unparseable stdin never crashes",
      p.returncode == 0 and b"Traceback" not in p.stderr, p.stderr.decode())

# An unexpected error while judging an agent fails closed.
code, out, err = run_guard(CG, hook(tool_input={"file_path": "/Users/x/repo/a.swift"},
                                    scratchpad_dir=123, agent_id="agent-1"))
closed = "Refused: the Flash guard could not judge this write; hand back to the session."
try:
    r = json.loads(out)["hookSpecificOutput"]["permissionDecisionReason"]
except Exception:
    r = ""
check("code-guard: agent error fails closed", code == 0 and r == closed, out + err)

code, out, err = run_guard(CG, hook(tool_input={"file_path": "/Users/x/repo/a.swift"},
                                    scratchpad_dir=123))
check("code-guard: main-session error is never refused", code == 0 and out == "",
      out + err)

# ---------------------------------------------------------------- bash-guard
BG = "bash-guard.py"
agent_bash = dict(agent_id="agent-1", agent_type="general-purpose",
                  tool_name="Bash")


def bash(command, agent=True, **kw):
    payload = dict(agent_bash, tool_input={"command": command})
    if not agent:
        payload.pop("agent_id")
    payload.update(kw)
    return hook(**payload)


cases = [
    ("agent cat redirect denies", "cat > /Users/x/repo/a.ts <<'E'", True, True),
    ("agent /tmp redirect allows", "echo hi > /tmp/a.ts", True, False),
    ("agent sed -i quoted path denies",
     "sed -i '' s/a/b/ \"/Users/x/my repo/b.py\"", True, True),
    ("agent git apply denies", "git apply x.patch", True, True),
    ("agent git -C dir apply denies", "git -C /Users/x/repo apply x.patch", True, True),
    ("agent git -c opt apply denies", "git -c user.name=x apply x.patch", True, True),
    ("agent git am denies", "git am < x.mbox", True, True),
    ("agent patch denies", "patch -p1 < x.diff", True, True),
    ("agent claude CLI denies", "claude -p hi", True, True),
    ("agent ls ~/.claude/bin allows", "ls ~/.claude/bin", True, False),
    ("agent opencode with Flash allows",
     "opencode run -m opencode-go/deepseek-v4.1-flash \"x\"", True, False),
    ("agent opencode without Flash denies", "opencode run \"x\"", True, True),
    ("agent touch off switch denies", "touch ~/.claude/flash-guard.off", True, True),
    ("agent cp source denies", "cp /tmp/a.py /Users/x/repo/a.py", True, True),
    ("agent cp to /tmp allows", "cp /tmp/a.py /tmp/b.py", True, False),
    ("agent tee source denies", "echo x | tee -a /Users/x/repo/a.rs", True, True),
    ("agent perl -pi source denies", "perl -pi -e 's/a/b/' /Users/x/repo/a.pl", True, True),
    ("agent python -c open source denies",
     "python3 -c \"open('/Users/x/repo/a.py','w').write('x')\"", True, True),
    ("agent mv source denies", "mv /tmp/a.rs /Users/x/repo/a.rs", True, True),
    ("agent redirect to package.json denies",
     "cat > /Users/x/repo/package.json <<'E'", True, True),
    ("agent cp -r folder into repo denies", "cp -r /tmp/new/ src/", True, True),
    ("agent rsync -av folder into repo denies",
     "rsync -av /tmp/build/ /Users/x/repo/out/", True, True),
    ("agent cp -r folder to /tmp allows", "cp -r src/ /tmp/backup/", True, False),
    ("agent cp file to /tmp allows", "cp notes.txt /tmp/n.txt", True, False),
    ("agent cp file to repo allows",
     "cp /tmp/a.txt /Users/x/repo/README.txt", True, False),
    ("main session cp -r folder allows", "cp -r /tmp/new/ src/", False, False),
    ("agent dockerfile write denies", "cat > /Users/x/repo/Dockerfile <<'E'", True, True),
    ("agent env wrapper claude denies", "env FOO=1 nohup claude -p hi", True, True),
    ("agent chained claude denies", "ls && claude -p hi", True, True),
    ("agent pipe to tee denies", "echo x | tee /Users/x/repo/a.yml", True, True),
    ("agent protected touch denies", "touch ~/.claude/CLAUDE.md", True, True),
    ("agent rm protected denies", "rm -f ~/.claude/flash-guard.off", True, True),
    ("agent cargo test allows", "cargo test", True, False),
    ("agent grep to /tmp allows", "grep -r foo . > /tmp/out.txt", True, False),
    ("agent flash helper allows", "~/.claude/bin/flash/flash run brief.md", True, False),
    ("main session redirect allows", "cat > /Users/x/repo/a.ts <<'E'", False, False),
    ("main session claude allows", "claude -p hi", False, False),
    ("agent echo mentioning .claude allows", "echo done > /tmp/note.txt", True, False),
]

for name, cmd, is_agent, want_deny in cases:
    code, out, err = run_guard(BG, bash(cmd, agent=is_agent))
    got = decision(out) == "deny"
    check("bash-guard: " + name + (" -> deny" if want_deny else " -> allow"),
          code == 0 and got == want_deny and out.count("\n") <= 1,
          "cmd=%r out=%r err=%r" % (cmd, out, err))

# ---------------------------------------------------- nested shells (HK1b)
nested_cases = [
    ("sh -c write denies", 'sh -c "cat > /Users/x/repo/a.py"', True),
    ("bash -lc append denies", "bash -lc 'echo x >> /Users/x/repo/b.ts'", True),
    ("eval sed -i denies",
     "eval \"sed -i '' s/a/b/ /Users/x/repo/c.swift\"", True),
    ("xargs sh -c write denies",
     "ls | xargs -n1 sh -c \"cat > /Users/x/repo/d.js\"", True),
    ("sh -c ls allows", 'sh -c "ls /tmp"', False),
    ("bash -c cargo test allows", 'bash -c "cargo test"', False),
]
for name, cmd, want_deny in nested_cases:
    code, out, err = run_guard(BG, bash(cmd))
    got = decision(out) == "deny"
    ok = code == 0 and got == want_deny and (out != "" or not want_deny)
    if want_deny:
        ok = ok and out.count("\n") <= 1
    check("bash-guard: " + name, ok,
          "cmd=%r out=%r err=%r" % (cmd, out, err))

# Three levels of nesting are still judged; a fourth level fails closed.
cmd3 = "ls /tmp"
for _ in range(3):
    cmd3 = "sh -c " + json.dumps(cmd3)
code, out, err = run_guard(BG, bash(cmd3))
check("bash-guard: three shell -c levels allows", code == 0 and out == "",
      "cmd=%r out=%r err=%r" % (cmd3, out, err))

cmd4 = "ls /tmp"
for _ in range(4):
    cmd4 = "sh -c " + json.dumps(cmd4)
code, out, err = run_guard(BG, bash(cmd4))
try:
    r = json.loads(out)["hookSpecificOutput"]["permissionDecisionReason"]
except Exception:
    r = ""
check("bash-guard: four shell -c levels fail closed",
      code == 0 and r == closed, "cmd=%r out=%r err=%r" % (cmd4, out, err))

code, out, err = run_guard(BG, bash("sed -n 1,2p /Users/x/repo/a.py"))
check("bash-guard: agent sed read (no -i) allows", code == 0 and out == "", out + err)

code, out, err = run_guard(BG, bash("cat > \"%s/a.py\" <<'E'" % SCRATCH))
check("bash-guard: agent quoted /tmp-style redirect allows",
      code == 0 and out == "", out + err)

p = subprocess.run([sys.executable, os.path.join(HERE, BG)],
                   input=b"not json", stdout=subprocess.PIPE,
                   stderr=subprocess.PIPE, env=ENV, timeout=20)
check("bash-guard: unparseable stdin never crashes",
      p.returncode == 0 and b"Traceback" not in p.stderr, p.stderr.decode())

# An unexpected error while judging an agent fails closed.
code, out, err = run_guard(BG, bash("cat > /Users/x/repo/a.ts", scratchpad_dir=123))
try:
    r = json.loads(out)["hookSpecificOutput"]["permissionDecisionReason"]
except Exception:
    r = ""
check("bash-guard: agent error fails closed", code == 0 and r == closed, out + err)

code, out, err = run_guard(BG, bash("cat > /Users/x/repo/a.ts", agent=False,
                                    scratchpad_dir=123))
check("bash-guard: main-session error is never refused", code == 0 and out == "",
      out + err)

log_path = os.path.join(CLAUDE, "flash-guard.log")
try:
    logged = open(log_path).read()
except Exception:
    logged = ""
check("bash-guard: every refusal is logged", "refused" in logged, logged[:400])

# ------------------------------------------------------------ subagent-start
RULE = (
    "Mario's rule, for every agent: DeepSeek Flash writes all code. You do not "
    "write or edit source files yourself by any route (Edit, Write, shell "
    "redirects, sed -i, git apply, a nested claude, or opencode with another "
    "model): a guard refuses it. To change code, write a Flash brief and run it "
    "(~/.claude/bin/flash/flash new and run, or the project's own helper such "
    "as ~/.claude/bin/jamcrew/router/flash-task.sh), then read the whole diff "
    "and gate it. Security, concurrency and timing-sensitive code is written by "
    "Flash from a tight brief and reviewed by you line by line. If Flash fails "
    "twice on one task, hand back to the session. Probes and throwaway tools go "
    "in the session's scratchpad. Keep agents short: usage is a budget."
)
code, out, err = run("subagent-start.py", {"session_id": "s1", "agent_id": "a1"})
try:
    data = json.loads(out)
except Exception:
    data = {}
check("subagent-start: parses as JSON", code == 0 and isinstance(data, dict), out + err)
check("subagent-start: hookEventName SubagentStart",
      (data.get("hookSpecificOutput") or {}).get("hookEventName") == "SubagentStart")
check("subagent-start: rule text is verbatim",
      (data.get("hookSpecificOutput") or {}).get("additionalContext") == RULE)
check("subagent-start: prints exactly one JSON line",
      out.count("\n") <= 1 and out.strip() != "", out)

# ------------------------------------------------------------- session-start
SSTEXT = (
    "Reminder of Mario's global rule (~/.claude/CLAUDE.md, Delegating code "
    "work): Flash writes all code; this session and its agents brief, review "
    "and gate. Every agent you start is told the rule and a guard refuses an "
    "agent's code writes. Only the session finishes by hand, after two failed "
    "Flash rounds, and says so. Workflows and Ultracode never change who writes "
    "code."
)
CLAUDE2 = os.path.join(TMP, "claude2")
os.makedirs(CLAUDE2)
report_lines = ["line one", "line two", "line three", "line four", "line five", "line six"]
with open(os.path.join(CLAUDE2, "usage-report.txt"), "w") as f:
    f.write("\n".join(report_lines) + "\n")
today = time.strftime("%Y-%m-%d")
yesterday = (datetime.now() - timedelta(days=1)).strftime("%Y-%m-%d")
with open(os.path.join(CLAUDE2, "flash-guard.log"), "w") as f:
    f.write("%s 10:00:00 refused a by agent a1 (x) in session s\n" % today)
    f.write("%s 10:01:00 refused b by agent a1 (x) in session s\n" % today)
    f.write("%s 10:02:00 refused c by agent a1 (x) in session s\n" % yesterday)
env2 = dict(ENV, FLASH_GUARD_CLAUDE_DIR=CLAUDE2)

start = time.time()
code, out, err = run("session-start.py", {"session_id": "s1"}, env=env2)
elapsed = time.time() - start
try:
    data = json.loads(out)
except Exception:
    data = {}
ctx = (data.get("hookSpecificOutput") or {}).get("additionalContext", "")
check("session-start: parses as JSON and hookEventName is SessionStart",
      code == 0 and (data.get("hookSpecificOutput") or {}).get("hookEventName") == "SessionStart",
      out + err)
expected = SSTEXT + "\n" + "\n".join(report_lines[:4]) + \
    "\nFlash guard refusals today: 2"
check("session-start: text is verbatim plus report plus refusal count",
      ctx == expected, repr(ctx))
check("session-start: finishes under 1 second", elapsed < 1.0, "%.3fs" % elapsed)
check("session-start: one JSON line only", out.count("\n") <= 1, out)

# Missing report: still fast, still prints, and spawns the report detached.
CLAUDE3 = os.path.join(TMP, "claude3")
os.makedirs(CLAUDE3)
env3 = dict(ENV, FLASH_GUARD_CLAUDE_DIR=CLAUDE3)
start = time.time()
code, out, err = run("session-start.py", {"session_id": "s2"}, env=env3)
elapsed = time.time() - start
try:
    ctx3 = json.loads(out)["hookSpecificOutput"]["additionalContext"]
except Exception:
    ctx3 = ""
check("session-start: missing report still prints the rule",
      code == 0 and ctx3.startswith(SSTEXT), out + err)
check("session-start: missing report says 0 refusals",
      ctx3.endswith("Flash guard refusals today: 0"), repr(ctx3))
check("session-start: missing report still under 1 second", elapsed < 1.0,
      "%.3fs" % elapsed)
spawned = os.path.join(CLAUDE3, "usage-report.txt")
deadline = time.time() + 5
while time.time() < deadline and not os.path.exists(spawned):
    time.sleep(0.05)
check("session-start: detached usage-report.py writes the report",
      os.path.exists(spawned))

# -------------------------------------------------------------- usage-report
ROOT = os.path.join(TMP, "fake-projects")
pa = os.path.join(ROOT, "-Users-x-app")
pb = os.path.join(ROOT, "-Users-x-other")
os.makedirs(os.path.join(pa, "sesA", "subagents"))
os.makedirs(pb)
now = datetime.now().astimezone()
t_today = now.isoformat()
t_yday = (now - timedelta(days=1)).isoformat()


def assistant(mid, rid, usage, ts, agent=False):
    return {"type": "assistant", "requestId": rid, "timestamp": ts,
            "message": {"id": mid, "role": "assistant", "usage": usage}}


def user(text):
    return {"type": "user", "timestamp": t_today,
            "message": {"role": "user", "content": text}}


sesA_main = [
    user("Fix the login bug in the app"),
    assistant("msg-a1", "req-a1",
              {"input_tokens": 1000000, "cache_creation_input_tokens": 800000,
               "cache_read_input_tokens": 5000000, "output_tokens": 100000},
              t_today),
    assistant("msg-a1", "req-a1",
              {"input_tokens": 1000000, "cache_creation_input_tokens": 800000,
               "cache_read_input_tokens": 5000000, "output_tokens": 100000},
              t_today),
]
sesA_agent = [
    assistant("msg-a2", "req-a2",
              {"input_tokens": 200000, "output_tokens": 40000}, t_today),
]
sesB_main = [
    user("Nightly cleanup run"),
    assistant("msg-b1", "req-b1",
              {"cache_read_input_tokens": 10000000, "output_tokens": 200000},
              t_today),
    assistant("msg-b2", "req-b2",
              {"input_tokens": 2000000, "output_tokens": 100000}, t_yday),
    {"type": "summary", "summary": "x", "customTitle": "Nightly refactor"},
]


def write_lines(path, records):
    with open(path, "w") as f:
        for r in records:
            f.write(json.dumps(r) + "\n")


write_lines(os.path.join(pa, "sesA.jsonl"), sesA_main)
write_lines(os.path.join(pa, "sesA", "subagents", "agent-1.jsonl"), sesA_agent)
write_lines(os.path.join(pb, "sesB.jsonl"), sesB_main)

OUTFILE = os.path.join(TMP, "out", "usage-report.txt")
p = subprocess.run(
    [sys.executable, os.path.join(HERE, "usage-report.py"),
     "--root", ROOT, "--out", OUTFILE],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, timeout=60)
check("usage-report: exits cleanly", p.returncode == 0 and p.stderr == b"",
      p.stderr.decode())
try:
    got = open(OUTFILE).read().splitlines()
except Exception as e:
    got = []
    print("     could not read report: %r" % e)
want = [
    "Claude usage (weighted tokens, input-equivalent) today so far: 5.4M; yesterday: 2.5M",
    "Fix the login bug in the app: 3.4M (agents 0.4M)",
    "Nightly refactor: 2.0M (agents 0.0M)",
]
check("usage-report: line 1 totals", got[:1] == want[:1], repr(got))
check("usage-report: top sessions today", got[1:3] == want[1:3], repr(got))
check("usage-report: dedupes repeated (id, requestId)", 
      got[:1] == want[:1], repr(got))

# Atomic write leaves no temp file behind.
leftovers = [n for n in os.listdir(os.path.dirname(OUTFILE))
             if not n.endswith("usage-report.txt")]
check("usage-report: atomic write leaves no temp file", leftovers == [],
      repr(leftovers))

# An empty root still writes a sane file.
EMPTYROOT = os.path.join(TMP, "empty-root")
os.makedirs(EMPTYROOT)
EMPTYOUT = os.path.join(TMP, "out", "empty.txt")
p = subprocess.run(
    [sys.executable, os.path.join(HERE, "usage-report.py"),
     "--root", EMPTYROOT, "--out", EMPTYOUT],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, timeout=60)
try:
    empty_lines = open(EMPTYOUT).read().splitlines()
except Exception:
    empty_lines = []
check("usage-report: empty root writes a zero line",
      empty_lines[:1] == ["Claude usage (weighted tokens, input-equivalent) "
                          "today so far: 0.0M; yesterday: 0.0M"], repr(empty_lines))

print()
if fails:
    print("%d FAILED: %s" % (len(fails), ", ".join(fails)))
    sys.exit(1)
shutil.rmtree(TMP, ignore_errors=True)
print("ALL OK")
PY
