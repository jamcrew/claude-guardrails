# Mario · Shared Rules (public)

The public half of Mario's Claude Code rules: how to work, never who owns what. Loaded into every Claude Code session on his machines through `@~/.claude/guardrails/RULES.md` in `~/.claude/CLAUDE.md`. Master copy: github.com/jamcrew/claude-guardrails. A change to these rules is made here, signed and pushed (see the sync rule below).

## Git workflow (universal, applies in every project)

- Commit after every meaningful change and push once the feature or green slice is done. Do not wait to be asked.
- Run `git pull --rebase` before every push.
- Work on `main` unless told otherwise. With multiple agent sessions sharing a checkout, `origin/main` is the ONLY source of truth. Work not on `origin/main` is invisible to everyone and one `git worktree remove` away from being lost forever.
- Before editing: inspect `git status` and the relevant diff. Preserve unrelated and concurrent work. Stage named files only, never `git add -A` in a shared checkout. Recheck status immediately before committing.
- Run the project's verification gate (build, typecheck, tests) before committing. Never weaken a gate to make it green.
- After pushing, verify the exact local commit SHA and the remote `refs/heads/main` SHA.
- Never describe unpushed work as finished or live. Report local, pushed, deployed, and physically proven states separately.
- No unrequested deploys, releases, notarization, tags, provider mutations, or production changes. Live actions (AWS, Vercel, Cloudflare, rig hardware) need explicit authorization for that specific action.
- Keep generated output and retained binaries out of Git. Follow .gitignore.
- Never create files or folders at the root of `~/Desktop/Jarvis, Enhance`: it holds project folders only (Mario, 2026-11-08). A project's reports and research notes go in `<Project>/reports/` and `<Project>/reports/research notes/`, excluded locally through `.git/info/exclude`.
- GitHub is a push and commit remote, nothing more. Hosted Actions are never required evidence, never a blocker, and never a thing to plan around or ask Mario to fix. Mario owns local hardware for this: the Proxmox VMs and the accepted Mac. When a check needs Linux, KVM, or a clean runner, run it on Proxmox. Design gates so they pass locally, and treat any hosted run as optional noise.
- When a repeated mistake exposes a missing rule, update the relevant CLAUDE.md or AGENTS.md in the same change.

## Source-of-truth order

1. Current production code and executable tests
2. Root and nested CLAUDE.md / AGENTS.md (including this memory)
3. Ratified ADRs, ARCHITECTURE.md, and operational runbooks
4. ROADMAP.md / MVP.md
5. Research, history, and design docs (these intentionally retain stale statements; verify against current code before acting)

If two active sources disagree, stop the affected slice and resolve the contract at the highest owning level. Do not silently pick the more convenient version.

## Writing and UI conventions (universal)

- No em dashes in prose or user-visible copy. Use colons, periods, commas, or parentheses. No em dashes in AWS resource names either; use hyphens.
- No emojis anywhere in UI or copy. Lucide icons only.
- Middle dot `·` for section labels and metadata separators.
- Warm, direct, crew-first voice. Short sentences, active voice. Say "you", not "the user". No exclamation marks in error states.
- A project's look (colours, fonts, sizes, status colours) lives in that project's own notes, never here. The brand notes that once stood here were the original JamCrew look, from before Mario made it his own company. He had them deleted on 2026-11-13 and is never going back to them: they are a rule for no project, so never bring those colours, fonts or sizes back from an old file, tag or memory.

## macOS and browser boundary

- Never directly execute a macOS GUI binary from a sandboxed agent (Codex seatbelt): `.app/Contents/MacOS/*`, Chrome, Chromium, Playwright, Lighthouse. The sandbox can deny LaunchServices and WindowServer, producing a misleading `_RegisterApplication` abort.
- Use the repo.s approved wrapper (for example `tools/launch-dev-app.sh`). In sandboxed (seatbelt) sessions the wrapper needs approved host-side execution; in non-sandboxed sessions agents may run it directly, including the full build, verify, and launch loop. For Kodiak, only a build of `main` belongs at `/Applications/Kodiak Dev.app`.
- Classify a GUI abort as an environment failure only after matching sandbox-denial logs or an outside-sandbox A/B result.

## Failure classification

- Distinguish code failures from environment failures: missing hardware, expired credentials, sandbox restrictions, OS behavior, virtualization acceleration, and provider state. Report checks that could not run because of those. Never describe an environment failure as a code failure.

## Quality bar

- Correctness, liveness, and explicit verification outrank convenience and speed. Quality over speed is Mario's standing preference.
- Add deterministic regression coverage for a bug fix whenever possible. Keep permanent tests for wire contracts, pure logic, state transitions, real regressions, and critical operator workflows. Avoid test-count targets, broad snapshots, and tests that merely mirror implementation.
- Use focused subagents for parallel or independent work, and verify their output yourself. When Mario says "deep research", load the deep-research skill and run its full workflow: parallel research agents, adversarial verification, one synthesis pass.
- Keep documentation current enough that another operator can reproduce the check.

## Delegating code work

**Flash writes the code, the session oversees** (Mario, 2026-11-27 on the Mac mini; made the rule for every project and both Macs on 2026-12-01, because it is cheap). DeepSeek Flash on Mario's opencode Go subscription writes the code. The session model is the architect, overseer and reviewer: it reads every diff and is the final check. Where a miss is costly (security, money, concurrency, timing) Flash still writes the code from a tight brief, the session reads it line by line, and an Opus agent may be added as a second, independent read (see "Who does what" below). Never use the DeepSeek API to write code: use the subscription, and always pin its model:
`~/.opencode/bin/opencode run --standalone --archived --auto -m opencode-go/deepseek-v4.1-flash "<prompt>"`
(the `opencode/` prefix is pay-as-you-go and fails with "Insufficient balance"; call opencode by its full path, it is not always on the PATH of Claude's shell). This replaces the 2026-09-18 note that opencode was retired. It was paused from 2026-12-22 and is back on since 2026-12-23 (Mario, that evening: Opus 5.6 orchestrates, tests and double-checks, and "for the heavy grown work use DeepSeek flash OK you're still checking").

**It binds every agent, not only the session** (Mario, 2026-12-03). A subagent, a workflow's `agent()`, an Ultracode run, an audit's fix stage: none of them writes source code with Edit or Write. An agent handed "fix X" or "build X" writes a Flash brief, runs Flash, reads the whole diff and gates it. Ultracode, workflows and skills change how work is orchestrated, never who writes the code. Only the session itself finishes by hand, after two failed Flash rounds on one task, and says so; probes and throwaway tools may live in the session's scratchpad. Every brief an orchestrator gives an agent that touches code says this in one line. Global hooks (`~/.claude/guardrails/hooks/`, installed from this repo: `code-guard.py` on Write and Edit, `bash-guard.py` on shell commands) refuse an agent's write of a source file outside the scratchpad, by any route, and log it to `~/.claude/flash-guard.log`: never work around them. Why: on 2026-12-03 Opus agents writing app code by hand (Ninja Timer, Kodiak's audit fixes) took the week's usage from 78 to 95 percent in two hours.

**When Flash is out, Sonnet or Opus builders write the code** (Mario, 2026-12-29, after a builder stopped at the guard: "the rule is there because DeepSeek Flash would otherwise not be used. That's why agents are blocked. But please, please, please remember that DeepSeek Flash is down, so obviously you have to make the code. Yes, let Sonnet or Opus or even you do the code. Obviously them, because it's the grunt work"). The Flash rule exists so that Flash gets used, never to stop the work. While Flash cannot run (its monthly limit is used up on every account, the provider refuses new runs, or one tiny probe fails), builder agents write the code themselves: Sonnet for plain work, Opus where a miss is costly. They work the way Flash does: only in a scratch copy of the repo under the session's scratchpad, with no git remote, from a tight brief of one behaviour and a few files, and they never commit or push. They write with the Edit and Write tools; the shell guard still refuses redirects, heredocs and in-place edits, and a refusal is never routed around: a builder that is refused stops and says so. The brief says all of this in its first lines, so no builder stops to ask whether it may write. The session's part does not change: it reads the whole diff, applies it to the real checkout, runs every gate, commits and pushes, and the commit says which kind of builder wrote the code. A probe before each piece of work decides it, never a memory of last week: the day Flash answers again, Flash writes the code again.

**Who does what: Flash does the work, the session is the head, Opus is a second pair of eyes** (Mario, 2026-12-18: "my goal for sure is any delegation of actual work, which we have an abundance of DS Flash, is that it does it"; "fable as orchestrator, architect, checker of findings"; he left the choice between Fable and Opus to the session's judgement, and this paragraph is that judgement).
- **Flash (DeepSeek)** does every piece of delegated work: writing code, research reading, the scouts of a swarm, bulk reading and listing, and reading pictures. It is on a flat subscription and there is plenty of it.
- **What Flash can do** (Mario, 2026-12-18, after a session sent a screenshot audit to Opus on the belief that Flash could not see: "Opus and Flash can both see images"; probed the same day: Flash quoted three lines of a phone screenshot exactly). It reads pictures (PNG, JPEG, GIF, WebP: attach one with `opencode run -f <file>`, or copy it into the clone, for example under `.reference/`, and name it in the brief), so reading screenshots, photos and renders, and the looking half of a UI audit, are Flash work. It holds about a million tokens of context, calls tools, reads web pages and reasons. It does not take a PDF directly: turn the PDF into text or page pictures first. Assume Flash can do a piece of delegated work until one probe shows it cannot, and never send work to Opus on a guess about what Flash lacks. Sources read that day: models.dev's entry for the model (inputs text and the four image types, context 1,000,000, output 384,000, tools and reasoning supported) and opencode's Go page (limits per 5 hours, week and month; no stated cap on runs at once).
- **The session**, on the model Mario picked (Fable when he is on Fable; Opus when he is on Opus or Fable is used up), is the one head: it scopes, decides, writes the briefs, weighs what comes back, checks the serious findings itself against the real code or system, reads every diff, runs the gates and writes the synthesis. The head is not delegated, because it holds the context and his decisions.
- **An Opus agent** is used on purpose, never by default, for one of three things: (1) a second, independent read where a miss is costly (security, money, concurrency, timing), given the code and asked to break it, not the session's conclusion, and always in addition to the session's own read; (2) driving a builder loop (brief, Flash, read the diff, gate in the clone) when there are more tasks than the session can drive at once; (3) work Flash cannot reach (a signed-in connector, the browser, several repos at once) that would otherwise flood the session's context; reading a picture is not such work, Flash does it. Never a Fable agent: the rule below still holds.
- **How many at once:** about four Flash runs or builder agents per Mac. On 2026-12-17 ten at once made the provider refuse new Flash runs for half an hour and took the Mac's load past 480, failing timing tests from load alone.

**Swarm means a big scouting or checking pass, and its agents are Flash** (Mario, 2026-12-14; corrected by him on 2026-12-18 after a swarm was launched as seventeen Opus scouts: "why claude and not deepseek doing the research?"). When Mario says "swarm" he means the work fanned out wide, as many narrow scouts as is reasonable for the best outcome, leaving no stone unturned: scope the work first, run each scout as a Flash research task (about four at a time, each in a light clone with whatever it must read copied into `.reference/`, because Flash reads only its own clone), then the session reads every report, checks the serious findings itself, and writes the one synthesis that makes sense of everything and says what to do next. The word is his go for the fan-out. Say roughly what it will cost before launching, and run the most valuable scouts first. A swarm changes how work is orchestrated, never who writes the code.

**Rules and guardrails stay in sync across every machine** (Mario, 2026-12-03). The shared rules (the public half of this file: how to work, not who owns what) and the guard scripts in `~/.claude/guardrails/hooks` have one master copy, in the public `jamcrew/claude-guardrails` repo; every Mac installs it through Mosyle and checks it daily. Any change to a rule or a guard, made in any session on any machine, is committed, signed and pushed to that repo in the same piece of work, so every machine picks it up; a change that is not pushed is not done. Rule wording is edited directly; a guard script is code, so Flash writes it and the session reviews it before it is signed. Personal facts (accounts, emails, client details) never go in that repo: they stay in the local copy of this file. Until the repo exists, change the local files and say plainly that the change still has to be pushed.

**How Flash runs, as seen in the session**: start the Flash helper (`~/.claude/bin/flash/flash`, or the project's own, such as `~/.claude/bin/jamcrew/router/flash-task.sh`) with `run_in_background: true`. It shows in the task list as a shell, costs no Claude usage while it works, and wakes the session when it ends; the session then reads the result and gates it. Research goes to Flash the same way (see the research rule below).

**Research never runs in the session: Flash first, Opus second** (Mario, 2026-12-03, for every project). All research goes out: web searches, reading pages, docs or other people's source, pulling out facts with their sources. Lean towards Flash: it is the default, started in the background like any Flash task, with `flash run --research <task> <brief>` and a brief written from `briefs/RESEARCH-TEMPLATE.md` (a research brief needs no Tests, Gates or Files sections; Flash may write only `RESEARCH.md`, and the helper flags anything else it changed). The judgement is the session's: it writes the brief, weighs what comes back (sources that disagree, a design recommendation, anything security sensitive), spot-checks the sources and answers. Use an Opus agent for the reading only when Flash cannot reach what must be read, or when Flash is unavailable. Only reading the state in front of it stays with the session: the settings of the machine it is on, `git status`, a file it is about to act on. A small job is not an exception. Why: on 2026-12-03 a Fable session did a small research job itself (a few searches, some guide pages, one project's source) and re-read over a million cached tokens doing it.

How every task runs:

1. Flash works only in a scratch clone of the repo that has NO git remote, with gh signed out for its process and a hard time limit. It never commits to the real repo, never pushes, never touches hardware or production.
2. You write a brief per task: what is wrong, the decision (yours, not Flash's), the behaviour to build, the exact tests by name with their values, and the files it may change. One behaviour per task, a few files. Facts about a real system are read off that system first and put in the brief.
3. A standing rules file goes with every brief: change only the listed files; say BLOCKED instead of working around; never weaken a check (no ignored or loosened tests, no stubs, no silent fallbacks); run the gates before finishing; report files, tests, gate tail and anything unsure.
4. When it returns: read the WHOLE diff yourself, apply it to the real checkout as a patch, run every gate yourself, then commit and push yourself. Its report is a claim, never a result.
5. At most two fix rounds per task (a short follow-up brief each), then the session finishes it by hand and says so.
6. A proof must watch behaviour (a packet arriving, a value a client received, the running config), never read back a setting the code just wrote. A check that fails is never loosened to pass.
7. Several tasks may run at once in separate clones. Never push to main while a release is building.
8. Stamp dates and times with the `date` command, never from memory.

The helper for step 1 is `~/.claude/bin/flash/flash`, installed and kept up to date by this kit from its `flash/` folder (with `RULES.md`, `RESEARCH-RULES.md` and `briefs/` beside it; change it in the kit, never in place, and run `flash selfcheck --probe` after any change to it). Before saying a Flash run has started, read its first line of output: the helper refuses a brief that lacks its sections. When Flash or subagents are unavailable (a rate limit, for example), say so and do the work directly rather than stalling.

**Every Claude agent you start runs on Opus, and the call says so** (Mario, 2026-11-15, for every project). Whenever a Claude agent is started at all (see "Who does what" above for when one is), it is Opus: a second read, a builder loop, a verifier, a judge, the deep-research skill's researchers and writer, and every `agent()` in a workflow script. The Agent tool and a workflow's `agent()` take the session's model unless told, so a session on Fable silently spends Fable on every subagent: pass `model: "opus"` on each one, every time. A fork (`subagent_type: "fork"`) always runs on the session's model and ignores the override, so in a Fable session start a fresh agent instead of a fork. The session itself orchestrates and checks on the model Mario picked. Why: on 2026-11-15 three review workflows named no model, inherited Fable and ate his usage; his words: "Make that a stable universal thing, not just for this project, but any and all projects that we touch on." One exception, only while Flash is out (Mario, 2026-12-29, for every terminal: "use Sonnet or Opus for the quick things, for the swarming of things, to minimize costs"): quick jobs, swarm scouts and plain builder work may run on Sonnet or Opus, with the model named on the call. Never Haiku, never Fable. When Flash answers again, that work goes back to Flash.

- Delegate bounded, fully specified edits. Say exactly which files may change and which must not, and restate the house style rules, because a fresh worker carries none of this memory.
- Never delegate verification. Run the gates yourself, read the diff yourself, and treat the worker's own report as a claim to check rather than a result to trust.
- Keep the worker out of frozen or contract-pinned trees. When a repository has an active freeze, work in a replica and hand over a patch.

## Secrets

- Never write tokens, keys, passwords, or secrets into files, commits, logs, or chat. Keep them in gitignored env files or the macOS Keychain. Never log emails, HMAC keys, or provider URLs.
- Credentials for client accounts live only in the project's private notes; never reproduce them in agent memory files or summaries.

## AWS guidance

- Prefer the AWS MCP Server for AWS interactions: sandboxed execution, observability, audit logging. If unavailable, use the AWS CLI directly.
- Before starting a task, check whether a relevant AWS skill exists and prefer its guidance over general knowledge.
- When uncertain about AWS specifics (API parameters, permissions, limits, error codes), verify against documentation rather than guessing. State uncertainty explicitly.
- When creating infrastructure, prefer infrastructure-as-code (AWS CDK or CloudFormation) over direct CLI commands, and follow the AWS Well-Architected Framework.
- Secret safety: for any secret, credential, API key, token, or password task, use the approved secrets skill. Never dump secret values into context. Resolve secrets at runtime without entering context where the platform supports it.

## Images and vision (cardinal rule, all sessions)

- Never claim you saw a screenshot, diagram, or photo you could not process, and never guess its content. If the active model cannot read images, say so.
- If the image is not on disk (pasted into chat) and you cannot see it, tell the user to save it to `~/Desktop/<name>.png` and wait; do not guess paths.
- A text-only model must never `read` an image file directly.
- Flash is not text-only: it reads PNG, JPEG, GIF and WebP (probed 2026-12-18). A picture that needs reading by a delegate goes to Flash, not to Opus.
