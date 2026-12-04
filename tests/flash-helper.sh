#!/bin/sh
# Tests for flash run: the code path and the --research path. Run
# sh tests/flash-helper.sh; it prints ALL OK when everything passes.
# It never touches the real ~/.flash and never runs the real opencode: every
# call points FLASH_WORK at a temp folder and FLASH_OPENCODE at a stub.
set -u
cd "$(dirname "$0")/.." || exit 1
exec python3 - <<'PY'
import os
import shutil
import subprocess
import sys
import tempfile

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
# STUB_ACTION snippet says, then prints STUB_SAYS.
STUB = os.path.join(T, "stub.sh")
write(STUB, """#!/bin/sh
if [ "${1:-}" = "run" ]; then
  for last in "$@"; do :; done
  printf '%s' "$last" > "$STUB_PROMPT_OUT"
  if [ -n "${STUB_ACTION:-}" ]; then sh -c "$STUB_ACTION"; fi
  if [ -n "${STUB_SAYS:-}" ]; then printf '%s' "$STUB_SAYS"; fi
  exit 0
fi
exit 0
""")
os.chmod(STUB, 0o755)


def make_task(name, brief_text):
    """A temp git repo with one commit, a brief, and a task made from it."""
    base = os.path.join(T, "case-" + name)
    repo = os.path.join(base, "repo")
    work = os.path.join(base, "work")
    os.makedirs(repo)
    os.makedirs(work)
    git(["init", "-q"], repo)
    write(os.path.join(repo, "a.txt"), "hello\n")
    git(["add", "a.txt"], repo)
    git(["-c", "user.name=t", "-c", "user.email=t@example.invalid",
         "commit", "-q", "-m", "one"], repo)
    brief = os.path.join(base, "brief.md")
    write(brief, brief_text)
    env = {
        "FLASH_WORK": work,
        "FLASH_OPENCODE": STUB,
        "STUB_PROMPT_OUT": os.path.join(base, "prompt.txt"),
    }
    rc, out, err = run([PY, HELPER, "new", name, repo, "--no-install"], base, env)
    if rc != 0:
        raise SystemExit(f"flash new failed for {name}\n{out}\n{err}")
    return {"base": base, "repo": repo, "brief": brief, "env": env,
            "prompt": os.path.join(base, "prompt.txt")}


def flash(task, args, extra_env=None):
    env = dict(task["env"])
    if extra_env:
        env.update(extra_env)
    return run([PY, HELPER, "run", *args], task["base"], env)


NO_SECTIONS = "# Q\n\nWhat is in a.txt?\n"

task = make_task("r1", NO_SECTIONS)
rc, out, err = flash(task, ["--research", "r1", task["brief"]])
check("research: a brief with no sections runs", rc == 0,
      f"exit {rc}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("r2", NO_SECTIONS)
rc, out, err = flash(task, ["--research", "r2", task["brief"]])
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
check("research: RESEARCH.md is printed when the log has no block",
      rc == 0 and "RESEARCH.md follows" in out and "the answer is in the file" in out,
      f"exit {rc}\nstdout:\n{out}\nstderr:\n{err}")

task = make_task("r5", NO_SECTIONS)
rc, out, err = flash(
    task, ["--research", "r5", task["brief"]],
    {"STUB_ACTION": "printf '%s\\n' 'the answer is in the file' > RESEARCH.md; "
                    "printf '%s\\n' 'not allowed here' > other.txt"})
heading = "OUTSIDE THE BRIEF'S LIST"
ok = rc == 0 and heading in out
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
rc, out, err = flash(task, ["c3", task["brief"]])
prompt = read(task["prompt"]) if os.path.exists(task["prompt"]) else ""
first = read(RULES).splitlines()[0]
check("code: a full brief sends the code rules",
      rc == 0 and "FLASH REPORT" in prompt and first in prompt
      and "RESEARCH REPORT" not in prompt,
      f"exit {rc}\nrules first line present: {first in prompt}\n"
      f"FLASH REPORT: {'FLASH REPORT' in prompt}\n"
      f"RESEARCH REPORT: {'RESEARCH REPORT' in prompt}\nstderr:\n{err}")

shutil.rmtree(T, ignore_errors=True)

if fails:
    print()
    print(f"{len(fails)} FAILED")
    sys.exit(1)
print("ALL OK")
sys.exit(0)
PY
