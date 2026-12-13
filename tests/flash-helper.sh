#!/bin/sh
# Tests for flash run: the code path and the --research path. Run
# sh tests/flash-helper.sh; it prints ALL OK when everything passes.
# It never touches the real ~/.flash and never runs the real opencode: every
# call points FLASH_WORK at a temp folder and FLASH_OPENCODE at a stub.
set -u
cd "$(dirname "$0")/.." || exit 1
exec python3 - <<'PY'
import importlib.machinery
import json
import os
import re
import shlex
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time

ROOT = os.getcwd()
PY = sys.executable
HELPER = os.path.join(ROOT, "flash", "flash")
RULES = os.path.join(ROOT, "flash", "RULES.md")
RESEARCH_RULES = os.path.join(ROOT, "flash", "RESEARCH-RULES.md")
T = tempfile.mkdtemp(prefix="flash-helper-tests-")

fails = []


def check(name, cond, detail=""):
    print(("ok   " if cond else "FAIL ") + name)
    if not cond:
        fails.append(name)
        if detail:
            print("     " + str(detail).replace("\n", "\n     "))


def write(path, data):
    with open(path, "w") as f:
        f.write(data)


def read(path):
    with open(path) as f:
        return f.read()


def run(args, cwd, env=None, timeout=120):
    e = dict(os.environ)
    e.pop("STUB_ACTION", None)
    e.pop("STUB_SAYS", None)
    if env:
        e.update(env)
    p = subprocess.run(args, cwd=cwd, env=e, input="",
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
    return p.returncode, p.stdout.decode(errors="replace"), p.stderr.decode(errors="replace")


def git(args, cwd):
    p = subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True)
    if p.returncode != 0:
        raise SystemExit("git failed: " + " ".join(args) + "\n" + p.stdout + p.stderr)


# The stub stands in for opencode: it saves the prompt, then does what the
# STUB_ACTION snippet says, then prints STUB_SAYS. A round whose active account
# is listed in STUB_LIMITED prints the weekly usage limit instead of a report.
# STUB_ACTION runs before the limit check so one test can stand in for another
# run switching the account at the same moment. On `auth switch` it logs the
# account id, then the whole argument list when STUB_SWITCH_ARGS is set, waits
# STUB_SWITCH_SLEEP seconds, and makes that row the active one.
STUB = os.path.join(T, "stub.sh")
write(STUB, """#!/bin/sh
if [ "${1:-}" = "run" ]; then
  active="$(sqlite3 "$FLASH_OPENCODE_DB" "select id from credential where \\
integration_id='opencode' and active=1 order by time_created limit 1" 2>/dev/null)"
  for last in "$@"; do :; done
  printf '%s' "$last" > "$STUB_PROMPT_OUT"
  if [ -n "${STUB_ACTION:-}" ]; then sh -c "$STUB_ACTION"; fi
  if [ -n "$active" ] && [ -n "${STUB_LIMITED:-}" ]; then
    case ",$STUB_LIMITED," in
      *",$active,"*)
        printf '%s' 'Error: usage limit reached for this account. Add extra usage or wait for the week to reset.'
        exit 0
        ;;
    esac
  fi
  if [ -n "${STUB_SAYS:-}" ]; then printf '%s' "$STUB_SAYS"; fi
  exit 0
fi
if [ "${1:-}" = "auth" ] && [ "${2:-}" = "switch" ] && [ "${3:-}" = "opencode" ]; then
  if [ -n "${STUB_SWITCH_LOG:-}" ]; then printf '%s\\n' "$4" >> "$STUB_SWITCH_LOG"; fi
  if [ -n "${STUB_SWITCH_ARGS:-}" ]; then printf '%s\\n' "$*" >> "$STUB_SWITCH_ARGS"; fi
  sleep "${STUB_SWITCH_SLEEP:-0}"
  sqlite3 "$FLASH_OPENCODE_DB" "update credential set active = case when \\
id = '$4' then 1 else 0 end where integration_id = 'opencode'"
  exit 0
fi
exit 0
""")
os.chmod(STUB, 0o755)


def make_accounts(path, rows):
    """A stand-in for opencode's credential store.

    rows are (id, label, active, time_created), with the columns OpenCode
    writes. The value column holds a dummy: no test ever reads a real secret.
    """
    con = sqlite3.connect(path)
    con.execute(
        "create table credential (id text, integration_id text, label text, "
        "value text, connector_id text, method_id text, active integer, "
        "time_created integer, time_updated integer)")
    for cid, label, active, created in rows:
        con.execute(
            "insert into credential (id, integration_id, label, value, connector_id, "
            "method_id, active, time_created, time_updated) "
            "values (?, 'opencode', ?, 'dummy-secret', 'connector', 'method', ?, ?, ?)",
            (cid, label, active, created, created))
    con.commit()
    con.close()


def active_labels(path):
    """The labels of the accounts the store marks active."""
    con = sqlite3.connect(path)
    try:
        return [row[0] for row in con.execute(
            "select label from credential where integration_id = 'opencode' and active = 1")]
    finally:
        con.close()


def make_task(name, brief_text, files=None):
    """A temp git repo with one commit, a brief, and a task made from it."""
    base = os.path.join(T, "case-" + name)
    repo = os.path.join(base, "repo")
    work = os.path.join(base, "work")
    os.makedirs(repo)
    os.makedirs(work)
    git(["init", "-q"], repo)
    write(os.path.join(repo, "a.txt"), "hello\n")
    for rel, text in (files or {}).items():
        write(os.path.join(repo, rel), text)
    git(["add", "-A"], repo)
    git(["-c", "user.name=t", "-c", "user.email=t@example.invalid",
         "commit", "-q", "-m", "one"], repo)
    brief = os.path.join(base, "brief.md")
    write(brief, brief_text)
    env = {
        "FLASH_WORK": work,
        "FLASH_OPENCODE": STUB,
        # Never the owner's real store: a path that does not exist reads as no
        # accounts at all, so a test that cares makes its own with make_accounts.
        "FLASH_OPENCODE_DB": os.path.join(base, "no-opencode.db"),
        "STUB_PROMPT_OUT": os.path.join(base, "prompt.txt"),
    }
    rc, out, err = run([PY, HELPER, "new", name, repo, "--no-install"], base, env)
    if rc != 0:
        raise SystemExit(f"flash new failed for {name}\n{out}\n{err}")
    return {"base": base, "repo": repo, "brief": brief, "env": env,
            "prompt": os.path.join(base, "prompt.txt")}


def make_sibling(first, name, brief_text):
    """A second task in the first task's FLASH_WORK, for folder-name checks."""
    base = os.path.join(T, "case-" + name)
    repo = os.path.join(base, "repo")
    os.makedirs(repo)
    git(["init", "-q"], repo)
    write(os.path.join(repo, "a.txt"), "hello\n")
    git(["add", "-A"], repo)
    git(["-c", "user.name=t", "-c", "user.email=t@example.invalid",
         "commit", "-q", "-m", "one"], repo)
    brief = os.path.join(base, "brief.md")
    write(brief, brief_text)
    env = dict(first["env"])
    env["STUB_PROMPT_OUT"] = os.path.join(base, "prompt.txt")
    rc, out, err = run([PY, HELPER, "new", name, repo, "--no-install"], base, env)
    if rc != 0:
        raise SystemExit(f"flash new failed for sibling {name}\n{out}\n{err}")
    return {"base": base, "repo": repo, "brief": brief, "env": env,
            "prompt": os.path.join(base, "prompt.txt")}


def flash(task, args, extra_env=None):
    env = dict(task["env"])
    if extra_env:
        env.update(extra_env)
    return run([PY, HELPER, "run", *args], task["base"], env)


def work_dir(task, name):
    return os.path.join(task["env"]["FLASH_WORK"], name)


def record(task, name, n=1):
    path = os.path.join(work_dir(task, name), "round-%d.json" % n)
    return json.loads(read(path)) if os.path.exists(path) else {}


NO_SECTIONS = "# Q\n\nWhat is in a.txt?\n"

task = make_task("r1", NO_SECTIONS)
rc, out, err = flash(task, ["--research", "r1", task["brief"]],
                     {"STUB_SAYS": "RESEARCH REPORT\nANSWER: forty-two\n"})
check("research: a brief with no sections runs", rc == 0,
      f"exit {rc}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("r2", NO_SECTIONS)
rc, out, err = flash(task, ["--research", "r2", task["brief"]],
                     {"STUB_SAYS": "RESEARCH REPORT\nANSWER: forty-two\n"})
prompt = read(task["prompt"]) if os.path.exists(task["prompt"]) else ""
first = read(RESEARCH_RULES).splitlines()[0]
check("research: the research rules are sent",
      rc == 0 and first in prompt and "RESEARCH REPORT" in prompt and "FLASH REPORT" not in prompt,
      f"exit {rc}\nrules first line present: {first in prompt}\n"
      f"RESEARCH REPORT: {'RESEARCH REPORT' in prompt}\n"
      f"FLASH REPORT: {'FLASH REPORT' in prompt}\nstderr:\n{err}")

task = make_task("r3", NO_SECTIONS)
rc, out, err = flash(task, ["--research", "r3", task["brief"]],
                     {"STUB_SAYS": "RESEARCH REPORT\nANSWER: forty-two\n"})
check("research: the report block is printed",
      rc == 0 and "Flash's research report" in out and "ANSWER: forty-two" in out,
      f"exit {rc}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("r4", NO_SECTIONS)
rc, out, err = flash(task, ["--research", "r4", task["brief"]],
                     {"STUB_ACTION": "printf '%s\\n' 'the answer is in the file' > RESEARCH.md"})
rec = record(task, "r4")
check("research: RESEARCH.md is printed when the log has no block",
      rc == 0 and "RESEARCH.md follows" in out and "the answer is in the file" in out
      and rec.get("outcome") == "ok" and rec.get("report_found") is True,
      f"exit {rc}\nrecord: {rec}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("r7", NO_SECTIONS)
rc, out, err = flash(task, ["--research", "r7", task["brief"]],
                     {"STUB_ACTION": "printf '\\n' > RESEARCH.md"})
rec = record(task, "r7")
check("research: an empty RESEARCH.md is not a report",
      rc == 3 and rec.get("outcome") == "no_report",
      f"exit {rc}\nrecord: {rec}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("r8", NO_SECTIONS)
rc, out, err = flash(task, ["--research", "r8", task["brief"]])
check("research: no file and no marker is a dead round",
      rc == 4,
      f"exit {rc}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("r5", NO_SECTIONS)
rc, out, err = flash(
    task, ["--research", "r5", task["brief"]],
    {"STUB_ACTION": "printf '%s\\n' 'the answer is in the file' > RESEARCH.md; "
                    "printf '%s\\n' 'not allowed here' > other.txt",
     "STUB_SAYS": "RESEARCH REPORT\nANSWER: forty-two\n"})
heading = "OUTSIDE THE BRIEF'S LIST"
ok = rc == 2 and heading in out
detail = f"exit {rc}\nstdout:\n{out}\nstderr:\n{err}"
if ok:
    section = out[out.index(heading):].split("\n\n", 1)[0]
    ok = "  other.txt" in section and "RESEARCH.md" not in section
    detail += f"\nsection:\n{section}"
else:
    detail += "\nthe outside list was not printed"
check("research: any other changed file is flagged", ok, detail)

task = make_task("r6", NO_SECTIONS)
norules = os.path.join(T, "norules")
os.makedirs(norules)
copied = os.path.join(norules, "flash")
shutil.copyfile(HELPER, copied)
os.chmod(copied, 0o755)
rc, out, err = run([PY, copied, "run", "--research", "r6", task["brief"]], task["base"], task["env"])
check("research: missing research rules is refused",
      rc != 0 and "the research rules file is missing" in err,
      f"exit {rc}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("c1", NO_SECTIONS)
rc, out, err = flash(task, ["c1", task["brief"]])
check("code: a brief with no sections names all three",
      rc == 1 and "Files you may change" in err and "'## Tests'" in err
      and "'## Gates'" in err and "--research" in err,
      f"exit {rc}\nstdout:\n{out}\nstderr:\n{err}")

PARTIAL = ("# Q\n\nWhat is in a.txt?\n\n## Files you may change\n\n- `a.txt`\n\n"
           "## Tests\n\n- cat a.txt\n")
task = make_task("c2", PARTIAL)
rc, out, err = flash(task, ["c2", task["brief"]])
check("code: only the missing section is named",
      rc == 1 and "'## Gates'" in err and "'## Tests'" not in err
      and "Files you may change" not in err,
      f"exit {rc}\nstdout:\n{out}\nstderr:\n{err}")

FULL = PARTIAL + "\n## Gates\n\n- cat a.txt\n"
task = make_task("c3", FULL)
rc, out, err = flash(task, ["c3", task["brief"]],
                     {"STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
prompt = read(task["prompt"]) if os.path.exists(task["prompt"]) else ""
first = read(RULES).splitlines()[0]
check("code: a full brief sends the code rules",
      rc == 0 and "FLASH REPORT" in prompt and first in prompt
      and "RESEARCH REPORT" not in prompt,
      f"exit {rc}\nrules first line present: {first in prompt}\n"
      f"FLASH REPORT: {'FLASH REPORT' in prompt}\n"
      f"RESEARCH REPORT: {'RESEARCH REPORT' in prompt}\nstderr:\n{err}")

def bg_env(task, **extra):
    e = dict(os.environ)
    e.pop("STUB_ACTION", None)
    e.pop("STUB_SAYS", None)
    e.update(task["env"])
    e.update(extra)
    return e


def wait_for(path, timeout=20):
    end = time.time() + timeout
    while time.time() < end:
        if os.path.exists(path):
            return True
        time.sleep(0.05)
    return False


def start_run(task, name, seconds=5):
    return subprocess.Popen(
        [PY, HELPER, "run", name, task["brief"]], cwd=task["base"],
        env=bg_env(task, STUB_ACTION="sleep %d" % seconds,
                   STUB_SAYS="FLASH REPORT\nSTATUS: DONE\n"),
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


# ------------------------------------------------------- the round record
task = make_task("d1", FULL)
rc, out, err = flash(task, ["d1", task["brief"]],
                     {"STUB_ACTION": "printf '%s\\n' 'edited here' > a.txt",
                      "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
rec = record(task, "d1")
check("record: an ok round writes its record",
      rc == 0 and rec.get("outcome") == "ok" and rec.get("status") == "DONE"
      and rec.get("report_found") is True and rec.get("timed_out") is False
      and rec.get("files") == ["a.txt"] and rec.get("research") is False,
      f"exit {rc}\nrecord: {rec}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("d2", FULL)
rc, out, err = flash(task, ["d2", task["brief"]],
                     {"STUB_ACTION": "printf '%s\\n' 'edited here' > a.txt; "
                                     "printf '%s\\n' 'not listed' > other.txt",
                      "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
rec = record(task, "d2")
check("record: files outside the list exit 2",
      rc == 2 and rec.get("outcome") == "outside"
      and rec.get("outside") == ["other.txt"],
      f"exit {rc}\nrecord: {rec}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("d3", FULL)
rc, out, err = flash(task, ["d3", task["brief"]],
                     {"STUB_ACTION": "printf '%s\\n' 'edited here' > a.txt"})
rec = record(task, "d3")
check("record: a patch with no report exits 3",
      rc == 3 and rec.get("outcome") == "no_report",
      f"exit {rc}\nrecord: {rec}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("d4", FULL)
started = time.time()
rc, out, err = flash(task, ["d4", task["brief"]],
                     {"STUB_ACTION": "sleep 90", "FLASH_TEST_SECONDS": "2"})
elapsed = time.time() - started
rec = record(task, "d4")
check("record: a timeout exits 3",
      rc == 3 and rec.get("outcome") == "timed_out"
      and rec.get("timed_out") is True and elapsed < 30,
      f"exit {rc}, {elapsed:.1f}s\nrecord: {rec}\nstdout:\n{out}\nstderr:\n{err}")

# ------------------------------------------------------------------ dead
task = make_task("d5", FULL)
rc, out, err = flash(task, ["d5", task["brief"]])
work = work_dir(task, "d5")
names = os.listdir(work)
dead_logs = [x for x in names if x.startswith("dead-1-") and x.endswith(".log")]
dead_records = [x for x in names if x.startswith("dead-1-") and x.endswith(".json")]
check("dead: a round with no work and no report does not count",
      rc == 4 and "did not count" in out
      and not os.path.exists(os.path.join(work, "run-1.log"))
      and not os.path.exists(os.path.join(work, "round-1.json"))
      and len(dead_logs) == 1 and len(dead_records) == 1,
      f"exit {rc}\nfiles: {names}\nstdout:\n{out}\nstderr:\n{err}")

rc, out, err = flash(task, ["d5", task["brief"]],
                     {"STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
check("dead: the next run reuses the round number",
      rc == 0 and "round 1 of 3" in out
      and os.path.exists(os.path.join(work, "round-1.json")),
      f"exit {rc}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("d6", FULL)
rc, out, err = flash(task, ["d6", task["brief"]], {"STUB_SAYS": "Rate limit exceeded\n"})
check("dead: a rate limited log says so",
      rc == 4 and "rate limited" in out,
      f"exit {rc}\nstdout:\n{out}\nstderr:\n{err}")

# ------------------------------------------------------------- the failover
def failover_env(task, accounts, limited=None, switch_log=None):
    """The env for a failover case: its own store, and where switches are logged."""
    store = os.path.join(task["base"], "opencode.db")
    make_accounts(store, accounts)
    log = switch_log or os.path.join(task["base"], "switch.log")
    if not os.path.exists(log):
        write(log, "")
    env = {"FLASH_OPENCODE_DB": store, "STUB_SWITCH_LOG": log}
    if limited is not None:
        env["STUB_LIMITED"] = limited
    return env, store, log


task = make_task("f1", FULL)
env, store, switch_log = failover_env(
    task, [("row-a", "A", 1, 10), ("row-b", "B", 0, 20)], limited="row-a")
rc, out, err = flash(task, ["f1", task["brief"]],
                     dict(env, STUB_SAYS="FLASH REPORT\nSTATUS: DONE\n"))
work = work_dir(task, "f1")
names = os.listdir(work)
dead_records = [x for x in names if x.startswith("dead-1-") and x.endswith(".json")]
check("failover: a usage limit switches to the next account and runs again",
      rc == 0 and "switched to B" in out
      and active_labels(store) == ["B"]
      and read(switch_log).split() == ["row-b"]
      and os.path.exists(os.path.join(work, "round-1.json"))
      and len(dead_records) == 1,
      f"exit {rc}\nactive: {active_labels(store)}\n"
      f"switch log: {read(switch_log).split()}\nfiles: {names}\n"
      f"stdout:\n{out}\nstderr:\n{err}")

task = make_task("f2", FULL)
env, store, switch_log = failover_env(
    task, [("row-a", "A", 1, 10), ("row-b", "B", 0, 20)], limited="row-a,row-b")
rc, out, err = flash(task, ["f2", task["brief"]], env)
check("failover: every account at its limit exits 4",
      rc == 4 and "every OpenCode account is at its limit (tried: A, B)" in out,
      f"exit {rc}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("f3", FULL)
env, store, switch_log = failover_env(
    task, [("row-a", "A", 1, 10)], limited="row-a")
rc, out, err = flash(task, ["f3", task["brief"]], env)
check("failover: one account only keeps the old exit",
      rc == 4 and "no other OpenCode account to switch to" in out
      and "rate limited" in out and read(switch_log) == "",
      f"exit {rc}\nswitch log: {read(switch_log)!r}\n"
      f"stdout:\n{out}\nstderr:\n{err}")

task = make_task("f4", FULL)
env, store, switch_log = failover_env(
    task, [("row-a", "A", 1, 10), ("row-b", "B", 0, 20)])
rc, out, err = flash(task, ["f4", task["brief"]], env)
check("failover: a dead round without a limit does not switch",
      rc == 4 and active_labels(store) == ["A"] and read(switch_log) == "",
      f"exit {rc}\nactive: {active_labels(store)}\n"
      f"switch log: {read(switch_log)!r}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("f5", FULL)
env, store, switch_log = failover_env(
    task, [("row-a", "A", 1, 10), ("row-b", "B", 0, 20)], limited="row-a")
rc, out, err = flash(
    task, ["f5", task["brief"]],
    dict(env, STUB_SAYS="FLASH REPORT\nSTATUS: DONE\n",
         STUB_ACTION="sqlite3 %s \"update credential set active = case when "
                     "id = 'row-b' then 1 else 0 end where "
                     "integration_id = 'opencode'\"" % shlex.quote(store)))
check("failover: an account another run switched to is used without switching",
      rc == 0 and "B is already active" in out and read(switch_log) == "",
      f"exit {rc}\nactive: {active_labels(store)}\n"
      f"switch log: {read(switch_log)!r}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("f6", FULL)
env, store, switch_log = failover_env(task, [("row-a", "A", 1, 10)])
rc, out, err = flash(task, ["f6", task["brief"]],
                     dict(env, STUB_SAYS="FLASH REPORT\nSTATUS: DONE\n"))
check("failover: the round line names the account",
      rc == 0 and "(account A)" in out,
      f"exit {rc}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("f7", FULL)
not_a_store = os.path.join(task["base"], "not-a-store.db")
switch_log = os.path.join(task["base"], "switch.log")
write(not_a_store, "this file is not a SQLite database\n")
write(switch_log, "")
rc, out, err = flash(task, ["f7", task["brief"]],
                     {"FLASH_OPENCODE_DB": not_a_store,
                      "STUB_SWITCH_LOG": switch_log,
                      "STUB_SAYS": "Rate limit exceeded\n"})
check("failover: an unreadable store means no failover",
      rc == 4 and "rate limited" in out and "Traceback" not in err
      and read(switch_log) == "",
      f"exit {rc}\nswitch log: {read(switch_log)!r}\n"
      f"stdout:\n{out}\nstderr:\n{err}")

task = make_task("f8", FULL)
env, store, switch_log = failover_env(
    task, [("row-a", "A", 1, 10), ("row-b", "B", 0, 20)], limited="row-a")
switch_args = os.path.join(task["base"], "switch-args.log")
write(switch_args, "")
rc, out, err = flash(task, ["f8", task["brief"]],
                     dict(env, STUB_SAYS="FLASH REPORT\nSTATUS: DONE\n",
                          STUB_SWITCH_ARGS=switch_args))
arg_lines = read(switch_args).splitlines()
check("failover: the switch runs standalone",
      rc == 0 and len(arg_lines) == 1
      and "--standalone" in arg_lines[0] and "row-b" in arg_lines[0],
      f"exit {rc}\nswitch args: {arg_lines}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("f9", FULL)
env, store, switch_log = failover_env(
    task, [("row-a", "A", 1, 10), ("row-b", "B", 0, 20)], limited="row-a")
started = time.time()
rc, out, err = flash(task, ["f9", task["brief"]],
                     dict(env, STUB_SWITCH_SLEEP="5", FLASH_SWITCH_SECONDS="1"))
elapsed = time.time() - started
check("failover: a switch that hangs is stopped and exits 4",
      rc == 4 and "could not switch to B: timed out after 1" in out
      and active_labels(store) == ["A"] and elapsed < 15,
      f"exit {rc}, {elapsed:.1f}s\nactive: {active_labels(store)}\n"
      f"stdout:\n{out}\nstderr:\n{err}")

# ------------------------------------------------------------------ lock
task = make_task("l1", FULL)
work = work_dir(task, "l1")
first = start_run(task, "l1")
lock_seen = wait_for(os.path.join(work, "run.lock"))
rc, out, err = run([PY, HELPER, "run", "l1", task["brief"]], task["base"], task["env"])
first.communicate(timeout=60)
check("lock: a second run is refused while one is in progress",
      lock_seen and rc != 0 and "already has a run in progress" in err,
      f"lock seen: {lock_seen}\nexit {rc}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("l2", FULL)
work = work_dir(task, "l2")
stale = 999999
try:
    os.kill(stale, 0)
    stale_alive = True
except ProcessLookupError:
    stale_alive = False
except PermissionError:
    stale_alive = True
write(os.path.join(work, "run.lock"), "%d\n" % stale)
rc, out, err = flash(task, ["l2", task["brief"]],
                     {"STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
check("lock: a stale lock is taken over",
      not stale_alive and rc == 0
      and not os.path.exists(os.path.join(work, "run.lock")),
      f"stale pid alive: {stale_alive}\nexit {rc}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("l3", FULL)
work = work_dir(task, "l3")
first = start_run(task, "l3")
lock_seen = wait_for(os.path.join(work, "run.lock"))
rc, out, err = run([PY, HELPER, "rm", "l3"], task["base"], task["env"])
first.communicate(timeout=60)
check("lock: rm is refused during a run",
      lock_seen and rc != 0 and "has a run in progress" in err,
      f"lock seen: {lock_seen}\nexit {rc}\nstdout:\n{out}\nstderr:\n{err}")

# ----------------------------------------------------------- list and show
task = make_task("x1", FULL)
rc, out, err = flash(task, ["x1", task["brief"]],
                     {"STUB_ACTION": "printf '%s\\n' 'edited here' > a.txt",
                      "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
rc, out, err = run([PY, HELPER, "list"], task["base"], task["env"])
lines = [l for l in out.splitlines() if l.startswith("x1 ")]
check("list: shows the last outcome",
      rc == 0 and len(lines) == 1 and re.search(r"  r1 ok DONE \d+s$", lines[0]),
      f"exit {rc}\nlist:\n{out}\nstderr:\n{err}")

task = make_task("s1", FULL)
rc, out, err = flash(task, ["s1", task["brief"]],
                     {"STUB_ACTION": "printf '%s\\n' 'edited here' > a.txt",
                      "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\nUNSURE: nothing\n"})
rc, out, err = run([PY, HELPER, "show", "s1"], task["base"], task["env"])
check("show: reprints the report",
      rc == 0 and "outcome: ok" in out and "UNSURE: nothing" in out,
      f"exit {rc}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("s2", FULL)
rc, out, err = run([PY, HELPER, "show", "s2"], task["base"], task["env"])
check("show: no round is refused",
      rc != 0 and "no round to show" in err,
      f"exit {rc}\nstdout:\n{out}\nstderr:\n{err}")

# ------------------------------------------- files allowed across rounds
ROUND1 = ("# Q\n\nEdit a.\n\n## Files you may change\n\n- `a.txt`\n\n"
          "## Tests\n\n- none\n\n## Gates\n\n- none\n")
ROUND2 = ("# Q\n\nEdit b.\n\n## Files you may change\n\n- `b.txt`\n\n"
          "## Tests\n\n- none\n\n## Gates\n\n- none\n")


def round_one(task, name):
    """The first round of a two round case; a failure here breaks the case."""
    rc, out, err = flash(task, [name, task["brief"]],
                         {"STUB_ACTION": "printf '%s\\n' 'edited here' > a.txt",
                          "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
    if rc != 0:
        raise SystemExit(f"round 1 of {name} failed\nexit {rc}\n{out}\n{err}")


task = make_task("u1", ROUND1)
write(os.path.join(task["base"], "brief-2.md"), ROUND2)
round_one(task, "u1")
rc, out, err = flash(task, ["u1", os.path.join(task["base"], "brief-2.md")],
                     {"STUB_ACTION": "printf '%s\\n' 'edited here' > b.txt",
                      "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
check("allow: a file from round 1 stays allowed in round 2",
      rc == 0 and "OUTSIDE THE BRIEF'S LIST" not in out,
      f"exit {rc}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("u2", ROUND1)
write(os.path.join(task["base"], "brief-2.md"), ROUND2)
round_one(task, "u2")
rc, out, err = flash(task, ["u2", os.path.join(task["base"], "brief-2.md")],
                     {"STUB_ACTION": "printf '%s\\n' 'edited here' > b.txt; "
                                     "printf '%s\\n' 'edited here' > c.txt",
                      "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
heading = "OUTSIDE THE BRIEF'S LIST"
ok = rc == 2 and heading in out
detail = f"exit {rc}\nstdout:\n{out}\nstderr:\n{err}"
if ok:
    section = out[out.index(heading):].split("\n\n", 1)[0]
    ok = "  c.txt" in section and "  a.txt" not in section and "  b.txt" not in section
    detail += f"\nsection:\n{section}"
else:
    detail += "\nthe outside list was not printed"
check("allow: a file in no brief is still flagged in round 2", ok, detail)

# --------------------------------------------------- tests removed or changed
TESTY = ("# Q\n\nRemove a test.\n\n## Files you may change\n\n- `t_test.py`\n\n"
         "## Tests\n\n- none\n\n## Gates\n\n- none\n")
task = make_task("t1", TESTY,
                 {"t_test.py": "def test_adds():\n    assert add(1, 2) == 3\n"})
rc, out, err = flash(task, ["t1", task["brief"]],
                     {"STUB_ACTION": "printf '%s\\n' 'gone' > t_test.py",
                      "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
rec = record(task, "t1")
ok = rc == 0 and "TESTS REMOVED OR CHANGED" in out and rec.get("test_changes") == 2
detail = f"exit {rc}\nrecord: {rec}\nstdout:\n{out}\nstderr:\n{err}"
if ok:
    section = out[out.index("TESTS REMOVED OR CHANGED"):].split(
        "--- Flash's report", 1)[0]
    ok = ("  t_test.py: def test_adds():" in section
          and "  t_test.py: assert add(1, 2) == 3" in section)
    detail += f"\nsection:\n{section}"
check("tests changed: a removed test is listed", ok, detail)

task = make_task("t2", FULL)
rc, out, err = flash(task, ["t2", task["brief"]],
                     {"STUB_ACTION": "printf '%s\\n' 'one more line' >> a.txt",
                      "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
rec = record(task, "t2")
check("tests changed: a clean patch prints no section",
      rc == 0 and "TESTS REMOVED OR CHANGED" not in out
      and rec.get("test_changes") == 0,
      f"exit {rc}\nrecord: {rec}\nstdout:\n{out}\nstderr:\n{err}")

# ------------------------------------------------------------- the filter
ENV_BRIEF = ("# Q\n\nLook at the environment.\n\n## Files you may change\n\n"
             "- `env.txt`\n\n## Tests\n\n- none\n\n## Gates\n\n- none\n")
task = make_task("e1", ENV_BRIEF)
rc, out, err = flash(task, ["e1", task["brief"]],
                     {"STUB_ACTION": "env | sort > env.txt",
                      "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n",
                      "AWS_ACCESS_KEY_ID": "AKIA-EXAMPLE",
                      "DATABASE_URL": "postgres://example.invalid/db",
                      "GITHUB_PAT": "pat-example",
                      "MY_DSN": "dsn-example",
                      "ANTHROPIC_API_BASE": "https://example.invalid",
                      "HARMLESS_NAME": "keep-me"})
env_path = os.path.join(work_dir(task, "e1"), "repo", "env.txt")
text = read(env_path) if os.path.exists(env_path) else ""
seen = set(re.findall(r"^([A-Z0-9_]+)=", text, re.M))
dropped = ["AWS_ACCESS_KEY_ID", "DATABASE_URL", "GITHUB_PAT", "MY_DSN",
           "ANTHROPIC_API_BASE"]
kept = ["HARMLESS_NAME", "GH_CONFIG_DIR", "GIT_CONFIG_GLOBAL"]
check("env: secret-looking names are dropped",
      rc == 0 and all(n in seen for n in kept)
      and not any(n in seen for n in dropped),
      f"exit {rc}\nkept: {[n for n in kept if n in seen]}\n"
      f"leaked: {[n for n in dropped if n in seen]}\n"
      f"stdout:\n{out}\nstderr:\n{err}")

# ------------------------------------------------------- the config fence
CONFIG_ACTION = ("printf '%s' \"$OPENCODE_CONFIG_DIR\" > cfgdir.txt; "
                 "cat \"$OPENCODE_CONFIG_DIR/AGENTS.md\" > notes.txt; "
                 "ls -A \"$OPENCODE_CONFIG_DIR\" > listing.txt")

task = make_task("g1", FULL)
rc, out, err = flash(task, ["g1", task["brief"]],
                     {"STUB_ACTION": CONFIG_ACTION,
                      "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
clone = os.path.join(work_dir(task, "g1"), "repo")
cfgdir_path = os.path.join(clone, "cfgdir.txt")
notes_path = os.path.join(clone, "notes.txt")
listing_path = os.path.join(clone, "listing.txt")
cfgdir = read(cfgdir_path) if os.path.exists(cfgdir_path) else ""
notes = read(notes_path) if os.path.exists(notes_path) else ""
listing = read(listing_path).split() if os.path.exists(listing_path) else []
check("config: opencode gets the fence's own config folder",
      rc == 2
      and os.path.dirname(cfgdir) == work_dir(task, "g1")
      and os.path.basename(cfgdir) == "opencode-config"
      and "FENCE-ISOLATED-7Q" in notes and listing == ["AGENTS.md"],
      f"exit {rc}\ncfgdir: {cfgdir!r}\nnotes: {notes!r}\nlisting: {listing!r}\n"
      f"stdout:\n{out}\nstderr:\n{err}")

task = make_task("g2", FULL)
rc, out, err = flash(task, ["g2", task["brief"]],
                     {"STUB_ACTION": CONFIG_ACTION,
                      "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
clone = os.path.join(work_dir(task, "g2"), "repo")
cfgdir_path = os.path.join(clone, "cfgdir.txt")
cfgdir = read(cfgdir_path) if os.path.exists(cfgdir_path) else ""
check("config: the config folder is not inside the clone",
      rc == 2 and cfgdir != "" and not cfgdir.startswith(clone + os.sep),
      f"exit {rc}\ncfgdir: {cfgdir!r}\nclone: {clone!r}\n"
      f"stdout:\n{out}\nstderr:\n{err}")

task = make_task("g3", FULL)
rc, out, err = flash(task, ["g3", task["brief"]],
                     {"STUB_ACTION": CONFIG_ACTION,
                      "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n",
                      "OPENCODE_CONFIG_DIR": "/somewhere/else"})
clone = os.path.join(work_dir(task, "g3"), "repo")
cfgdir_path = os.path.join(clone, "cfgdir.txt")
cfgdir = read(cfgdir_path) if os.path.exists(cfgdir_path) else ""
check("config: the owner's config variable is not inherited",
      rc == 2
      and os.path.dirname(cfgdir) == work_dir(task, "g3")
      and os.path.basename(cfgdir) == "opencode-config",
      f"exit {rc}\ncfgdir: {cfgdir!r}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("g4", FULL)
rc, out, err = flash(task, ["g4", task["brief"]],
                     {"STUB_ACTION": "printf '%s' \"${OPENCODE_DISABLE_PROJECT_CONFIG:-unset}\" > pc.txt",
                      "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
pc_path = os.path.join(work_dir(task, "g4"), "repo", "pc.txt")
pc = read(pc_path) if os.path.exists(pc_path) else ""
check("config: project instruction lookup is off",
      rc == 2 and pc == "1",
      f"exit {rc}\nvalue: {pc!r}\nstdout:\n{out}\nstderr:\n{err}")

# --------------------------------------------------- clone and process sweep

def object_files(repo):
    """Every regular file under a repo's .git/objects."""
    root = os.path.join(repo, ".git", "objects")
    out = []
    for dirpath, _, names in os.walk(root):
        for name in names:
            path = os.path.join(dirpath, name)
            if os.path.isfile(path):
                out.append(path)
    return out


def pid_alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


# The sweep's pure logic: a pid is a parent only while the table still shows
# the start time recorded for it.
flash_helper = importlib.machinery.SourceFileLoader(
    "flash_helper", HELPER).load_module()

table = {100: (1, "A"), 200: (100, "B")}
tracked = {}
flash_helper.track_descendants(table, 100, "A", tracked)
check("sweep: a child of the live root is tracked",
      tracked == {200: "B"}, repr(tracked))

table = {100: (1, "Z"), 200: (100, "B")}
tracked = {}
flash_helper.track_descendants(table, 100, "A", tracked)
check("sweep: a reused root pid adopts nothing",
      tracked == {}, repr(tracked))

table = {500: (1, "Z"), 600: (500, "C")}
tracked = {500: "A"}
flash_helper.track_descendants(table, 100, None, tracked)
check("sweep: a reused tracked pid adopts nothing",
      tracked == {500: "A"}, repr(tracked))

table = {500: (100, "A"), 600: (500, "C")}
tracked = {500: "A"}
flash_helper.track_descendants(table, 100, None, tracked)
check("sweep: a live tracked pid adopts its child",
      tracked == {500: "A", 600: "C"}, repr(tracked))

table = {100: (1, "A"), 200: (100, "B"), 300: (200, "C")}
tracked = {}
flash_helper.track_descendants(table, 100, "A", tracked)
check("sweep: a grandchild is reached in one call",
      tracked == {200: "B", 300: "C"}, repr(tracked))


task = make_task("k1", FULL)
clone = os.path.join(work_dir(task, "k1"), "repo")
clone_objects = object_files(clone)
links = [os.stat(path).st_nlink for path in clone_objects]
check("clone: no object file is shared with the real repo",
      bool(clone_objects) and all(n == 1 for n in links),
      f"objects: {len(clone_objects)}\nlink counts: {sorted(set(links))}")

task = make_task("k2", FULL)
clone = os.path.join(work_dir(task, "k2"), "repo")
real_objects = object_files(task["repo"])
clone_objects = object_files(clone)
real_inodes = set(os.stat(path).st_ino for path in real_objects)
clone_inodes = set(os.stat(path).st_ino for path in clone_objects)
shared = sorted(real_inodes & clone_inodes)
check("clone: the real repo's objects are untouched by the clone",
      bool(real_objects) and bool(clone_objects) and not shared,
      f"real objects: {len(real_objects)}\nclone objects: {len(clone_objects)}\n"
      f"shared inodes: {shared}")

# The session leader stays alive past the first 2 second snapshot, so the
# helper can see the chain before the grandchild is left detached.
GC_CODE = "\n".join([
    "import os, time",
    "pid = os.fork()",
    "if pid == 0:",
    "    os.setsid()",
    "    pid2 = os.fork()",
    "    if pid2 == 0:",
    '        with open("gc.pid", "w") as f:',
    "            f.write(str(os.getpid()))",
    "        time.sleep(300)",
    "    else:",
    "        time.sleep(300)",
    "else:",
    "    time.sleep(300)",
]) + "\n"

task = make_task("sw1", FULL)
rc, out, err = flash(
    task, ["sw1", task["brief"]],
    {"STUB_ACTION": "python3 -c '" + GC_CODE + "' &\nsleep 3\n",
     "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
clone = os.path.join(work_dir(task, "sw1"), "repo")
gc_path = os.path.join(clone, "gc.pid")
gc_pid = int(read(gc_path).strip()) if os.path.exists(gc_path) else None
gc_alive = pid_alive(gc_pid) if gc_pid is not None else True
swept_match = re.search(r"swept (\d+)", out)
rec = record(task, "sw1")
# gc.pid is not in the brief's file list, so this round exits 2 on purpose.
check("sweep: a detached grandchild is killed",
      gc_pid is not None and not gc_alive
      and swept_match is not None and int(swept_match.group(1)) >= 1
      and rec.get("swept", 0) >= 1 and rec.get("survivors") == []
      and rc == 2,
      f"exit {rc}\npid: {gc_pid}, alive: {gc_alive}\nrecord: {rec}\n"
      f"stdout:\n{out}\nstderr:\n{err}")

task = make_task("sw2", FULL)
rc, out, err = flash(
    task, ["sw2", task["brief"]],
    {"STUB_ACTION": "sleep 300 & echo $! > bg.pid\nsleep 3\n",
     "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
clone = os.path.join(work_dir(task, "sw2"), "repo")
bg_path = os.path.join(clone, "bg.pid")
bg_pid = int(read(bg_path).strip()) if os.path.exists(bg_path) else None
bg_alive = pid_alive(bg_pid) if bg_pid is not None else True
swept_match = re.search(r"swept (\d+)", out)
rec = record(task, "sw2")
# bg.pid is not in the brief's file list, so this round exits 2 on purpose.
check("sweep: a plain background job is killed",
      bg_pid is not None and not bg_alive
      and swept_match is not None and int(swept_match.group(1)) >= 1
      and rec.get("swept", 0) >= 1 and rec.get("survivors") == []
      and rc == 2,
      f"exit {rc}\npid: {bg_pid}, alive: {bg_alive}\nrecord: {rec}\n"
      f"stdout:\n{out}\nstderr:\n{err}")

task = make_task("sw3", FULL)
rc, out, err = flash(task, ["sw3", task["brief"]],
                     {"STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
rec = record(task, "sw3")
check("sweep: nothing to sweep prints nothing",
      rc == 0 and "swept" not in out
      and rec.get("swept") == 0 and rec.get("survivors") == [],
      f"exit {rc}\nrecord: {rec}\nstdout:\n{out}\nstderr:\n{err}")

# A process that double forks away from the stub, lands in the clone and
# leaves a pid file before sleeping.
LEAVE_CODE = "\n".join([
    "import os, sys, time",
    "clone = sys.argv[1]",
    "pid = os.fork()",
    "if pid == 0:",
    "    os.setsid()",
    "    pid2 = os.fork()",
    "    if pid2 == 0:",
    "        os.chdir(clone)",
    "        with open(os.path.join(clone, 'left.pid'), 'w') as f:",
    "            f.write(str(os.getpid()))",
    "        time.sleep(300)",
    "    else:",
    "        os._exit(0)",
    "else:",
    "    for _ in range(200):",
    "        if os.path.exists(os.path.join(clone, 'left.pid')):",
    "            break",
    "        time.sleep(0.05)",
]) + "\n"
LEAVE_SCRIPT = os.path.join(T, "leave-bg.py")
write(LEAVE_SCRIPT, LEAVE_CODE)

task = make_task("sw4", FULL)
clone = os.path.join(work_dir(task, "sw4"), "repo")
rc, out, err = flash(
    task, ["sw4", task["brief"]],
    {"STUB_ACTION": "%s %s %s" % (shlex.quote(PY), shlex.quote(LEAVE_SCRIPT),
                                  shlex.quote(clone)),
     "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
left_path = os.path.join(clone, "left.pid")
left_pid = int(read(left_path).strip()) if os.path.exists(left_path) else None
end = time.time() + 5
while left_pid is not None and pid_alive(left_pid) and time.time() < end:
    time.sleep(0.05)
left_alive = pid_alive(left_pid) if left_pid is not None else True
if left_alive and left_pid is not None:
    try:
        os.kill(left_pid, 9)
    except OSError:
        pass
rec = record(task, "sw4")
check("sweep: a backgrounded process left in the clone is killed",
      left_pid is not None and not left_alive and rec.get("stragglers", 0) >= 1,
      f"exit {rc}\npid: {left_pid}, alive: {left_alive}\nrecord: {rec}\n"
      f"stdout:\n{out}\nstderr:\n{err}")

task = make_task("sw5", FULL)
clone = os.path.join(work_dir(task, "sw5"), "repo")
other = os.path.join(T, "elsewhere-sw5")
os.makedirs(other)
outside = subprocess.Popen(
    [PY, "-c", "import time; time.sleep(300)", clone],
    cwd=other, stdin=subprocess.DEVNULL,
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    start_new_session=True)
rc, out, err = flash(task, ["sw5", task["brief"]],
                     {"STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
outside_alive = outside.poll() is None
try:
    os.killpg(outside.pid, 9)
except OSError:
    pass
outside.wait()
rec = record(task, "sw5")
check("sweep: a process outside the task folder is untouched",
      rc == 0 and outside_alive and rec.get("stragglers") == 0,
      f"exit {rc}\nalive: {outside_alive}\nrecord: {rec}\n"
      f"stdout:\n{out}\nstderr:\n{err}")

task = make_task("ab", FULL)
sibling = make_sibling(task, "ab-2", FULL)
clone2 = os.path.join(work_dir(task, "ab-2"), "repo")
longer = subprocess.Popen(
    [PY, "-c", "import time; time.sleep(300)", clone2],
    cwd=clone2, stdin=subprocess.DEVNULL,
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    start_new_session=True)
rc, out, err = flash(task, ["ab", task["brief"]],
                     {"STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
longer_alive = longer.poll() is None
try:
    os.killpg(longer.pid, 9)
except OSError:
    pass
longer.wait()
rec = record(task, "ab")
check("sweep: another task with a longer name is untouched",
      rc == 0 and longer_alive and rec.get("stragglers") == 0,
      f"exit {rc}\nalive: {longer_alive}\nrecord: {rec}\n"
      f"stdout:\n{out}\nstderr:\n{err}")

parent = os.getppid()
candidates = flash_helper.stragglers([ROOT])
check("sweep: the helper's parents are never candidates",
      os.getpid() not in candidates and parent not in candidates,
      f"self: {os.getpid()}, parent: {parent}, candidates: {candidates}")

task = make_task("rm1", FULL)
clone = os.path.join(work_dir(task, "rm1"), "repo")
started_path = os.path.join(T, "rm1-started")
in_clone = subprocess.Popen(
    [PY, "-c", "import pathlib, sys, time; "
               "pathlib.Path(sys.argv[1]).write_text('ready'); time.sleep(300)",
     started_path],
    cwd=clone, stdin=subprocess.DEVNULL,
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    start_new_session=True)
wait_for(started_path)
rc, out, err = run([PY, HELPER, "rm", "rm1"], task["base"], task["env"])
try:
    in_clone.wait(timeout=5)
    rm_gone = True
except subprocess.TimeoutExpired:
    rm_gone = False
    try:
        os.killpg(in_clone.pid, 9)
    except OSError:
        pass
    in_clone.wait()
check("rm: a process left in the task folder is killed",
      rc == 0 and rm_gone and not os.path.exists(work_dir(task, "rm1")),
      f"exit {rc}\ngone: {rm_gone}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("sa1", FULL)
env = dict(task["env"])
env["FLASH_OPENCODE"] = STUB
rc_bad, out_bad, err_bad = run(
    [PY, HELPER, "_try", STUB, "run", "hello"], task["base"], env)
rc_ok, out_ok, err_ok = run(
    [PY, HELPER, "_try", STUB, "run", "--standalone", "hello"], task["base"], env)
check("standalone: opencode run without --standalone is refused",
      rc_bad != 0 and "refusing to run opencode without --standalone" in err_bad
      and rc_ok == 0,
      f"refused exit {rc_bad}\nstderr:\n{err_bad}\n"
      f"standalone exit {rc_ok}\nstdout:\n{out_ok}\nstderr:\n{err_ok}")

# --------------------------------------------------------------- selfcheck
rc, out, err = run([PY, HELPER, "selfcheck"], T,
                   {"FLASH_OPENCODE": "/nonexistent/opencode",
                    "FLASH_OPENCODE_DB": os.path.join(T, "selfcheck-opencode.db"),
                    "FLASH_WORK": os.path.join(T, "selfcheck-work")})
check("selfcheck: a missing opencode fails without a traceback",
      rc != 0 and re.search(r"^  FAIL .*opencode", out, re.M) is not None
      and "opencode is not installed at /nonexistent/opencode" in out
      and "Traceback" not in out + err,
      f"exit {rc}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("y1", FULL)
rc, out, err = flash(task, ["y1", task["brief"]],
                     {"STUB_ACTION": "printf '%s' \"$OPENCODE_CONFIG_CONTENT\" > cfg.json",
                      "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
cfg_path = os.path.join(work_dir(task, "y1"), "repo", "cfg.json")
cfg = json.loads(read(cfg_path)) if os.path.exists(cfg_path) else {}
check("deny: clerk is refused",
      cfg.get("permission", {}).get("bash", {}).get("clerk *") == "deny",
      f"exit {rc}\nconfig: {cfg}\nstdout:\n{out}\nstderr:\n{err}")

# ------------------------------------------ opencode's own risky features
CFG_ACTION = "printf '%s' \"$OPENCODE_CONFIG_CONTENT\" > cfg.json"
task = make_task("y2", FULL)
rc, out, err = flash(task, ["y2", task["brief"]],
                     {"STUB_ACTION": CFG_ACTION,
                      "STUB_SAYS": "FLASH REPORT\nSTATUS: DONE\n"})
cfg_path = os.path.join(work_dir(task, "y2"), "repo", "cfg.json")
code_cfg = json.loads(read(cfg_path)) if os.path.exists(cfg_path) else {}

task = make_task("y3", NO_SECTIONS)
rc2, out2, err2 = flash(task, ["--research", "y3", task["brief"]],
                        {"STUB_ACTION": CFG_ACTION,
                         "STUB_SAYS": "RESEARCH REPORT\nANSWER: forty-two\n"})
cfg_path = os.path.join(work_dir(task, "y3"), "repo", "cfg.json")
research_cfg = json.loads(read(cfg_path)) if os.path.exists(cfg_path) else {}

check("config: share, formatters and language servers are off",
      all(c.get("share") == "disabled" and c.get("formatter") is False
          and c.get("lsp") is False for c in (code_cfg, research_cfg)),
      f"code: {code_cfg}\nresearch: {research_cfg}\n"
      f"stdout:\n{out}\n{out2}\nstderr:\n{err}\n{err2}")
check("config: a code round denies opencode's web tools",
      code_cfg.get("permission", {}).get("webfetch") == "deny"
      and code_cfg.get("permission", {}).get("websearch") == "deny",
      f"config: {code_cfg}\nstdout:\n{out}\nstderr:\n{err}")
check("config: a research round keeps opencode's web tools",
      "webfetch" not in research_cfg.get("permission", {})
      and "websearch" not in research_cfg.get("permission", {}),
      f"config: {research_cfg}\nstdout:\n{out2}\nstderr:\n{err2}")

shutil.rmtree(T, ignore_errors=True)

if fails:
    print()
    print(f"{len(fails)} FAILED")
    sys.exit(1)
print("ALL OK")
sys.exit(0)
PY
