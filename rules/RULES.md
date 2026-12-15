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

**Flash writes the code, the session oversees** (Mario, 2026-11-27 on the Mac mini; made the rule for every project and both Macs on 2026-12-01, because it is cheap). DeepSeek Flash on Mario's opencode Go subscription writes the code. The session model is the architect, overseer and reviewer. Reviews go to Opus agents (research has its own rule below), and so does the review of anything security, concurrency or timing sensitive: Flash still writes that code from a tight brief, and the Opus agent reads it line by line. Never use the DeepSeek API to write code: use the subscription, and always pin its model:
`~/.opencode/bin/opencode run --standalone --archived --auto -m opencode-go/deepseek-v4.1-flash "<prompt>"`
(the `opencode/` prefix is pay-as-you-go and fails with "Insufficient balance"; call opencode by its full path, it is not always on the PATH of Claude's shell). This replaces the 2026-09-18 note that opencode was retired.

**It binds every agent, not only the session** (Mario, 2026-12-03). A subagent, a workflow's `agent()`, an Ultracode run, an audit's fix stage: none of them writes source code with Edit or Write. An agent handed "fix X" or "build X" writes a Flash brief, runs Flash, reads the whole diff and gates it. Ultracode, workflows and skills change how work is orchestrated, never who writes the code. Only the session itself finishes by hand, after two failed Flash rounds on one task, and says so; probes and throwaway tools may live in the session's scratchpad. Every brief an orchestrator gives an agent that touches code says this in one line. Global hooks (`~/.claude/guardrails/hooks/`, installed from this repo: `code-guard.py` on Write and Edit, `bash-guard.py` on shell commands) refuse an agent's write of a source file outside the scratchpad, by any route, and log it to `~/.claude/flash-guard.log`: never work around them. Why: on 2026-12-03 Opus agents writing app code by hand (Ninja Timer, Kodiak's audit fixes) took the week's usage from 78 to 95 percent in two hours.

**Swarm means a big agent workflow** (Mario, 2026-12-14). When Mario says "swarm" he means a mass of agents fanned out at once, as many as is reasonable for the best outcome: scope the work first, run many narrow agents in parallel (each on Opus, see below), check the serious findings adversarially, and end with one Opus synthesis that makes sense of everything and says what to do next. The word is his go for a multi-agent workflow. Say roughly what it will cost before launching, and run the most valuable agents first so they finish even if usage runs out. A swarm changes how work is orchestrated, never who writes the code.

**Rules and guardrails stay in sync across every machine** (Mario, 2026-12-03). The shared rules (the public half of this file: how to work, not who owns what) and the guard scripts in `~/.claude/guardrails/hooks` have one master copy, in the public `jamcrew/claude-guardrails` repo; every Mac installs it through Mosyle and checks it daily. Any change to a rule or a guard, made in any session on any machine, is committed, signed and pushed to that repo in the same piece of work, so every machine picks it up; a change that is not pushed is not done. Rule wording is edited directly; a guard script is code, so Flash writes it and the session reviews it before it is signed. Personal facts (accounts, emails, client details) never go in that repo: they stay in the local copy of this file. Until the repo exists, change the local files and say plainly that the change still has to be pushed.

**How Flash runs, as seen in the session**: start the Flash helper (`~/.claude/bin/flash/flash`, or the project's own, such as `~/.claude/bin/jamcrew/router/flash-task.sh`) with `run_in_background: true`. It shows in the task list as a shell, costs no Claude usage while it works, and wakes the session when it ends; the session then reads the result and gates it. Research goes to Flash the same way (see the research rule below).

**Research never runs in the session: Flash first, Opus second** (Mario, 2026-12-03, for every project). All research goes out: web searches, reading pages, docs or other people's source, pulling out facts with their sources. Lean towards Flash: it is the default, started in the background like any Flash task, with `flash run --research <task> <brief>` and a brief written from `briefs/RESEARCH-TEMPLATE.md` (a research brief needs no Tests, Gates or Files sections; Flash may write only `RESEARCH.md`, and the helper flags anything else it changed). Use an Opus agent instead only when the job needs judgement Flash cannot give (weighing sources that disagree, a design recommendation, anything security sensitive), or when Flash is unavailable. The session writes the brief, weighs what comes back, spot-checks the sources and answers. Only reading the state in front of it stays with the session: the settings of the machine it is on, `git status`, a file it is about to act on. A small job is not an exception. Why: on 2026-12-03 a Fable session did a small research job itself (a few searches, some guide pages, one project's source) and re-read over a million cached tokens doing it.

How every task runs:

1. Flash works only in a scratch clone of the repo that has NO git remote, with gh signed out for its process and a hard time limit. It never commits to the real repo, never pushes, never touches hardware or production.
2. You write a brief per task: what is wrong, the decision (yours, not Flash's), the behaviour to build, the exact tests by name with their values, and the files it may change. One behaviour per task, a few files. Facts about a real system are read off that system first and put in the brief.
3. A standing rules file goes with every brief: change only the listed files; say BLOCKED instead of working around; never weaken a check (no ignored or loosened tests, no stubs, no silent fallbacks); run the gates before finishing; report files, tests, gate tail and anything unsure.
4. When it returns: read the WHOLE diff yourself, apply it to the real checkout as a patch, run every gate yourself, then commit and push yourself. Its report is a claim, never a result.
5. At most two fix rounds per task (a short follow-up brief each), then the task goes to Opus.
6. A proof must watch behaviour (a packet arriving, a value a client received, the running config), never read back a setting the code just wrote. A check that fails is never loosened to pass.
7. Several tasks may run at once in separate clones. Never push to main while a release is building.
8. Stamp dates and times with the `date` command, never from memory.

The helper for step 1 is `~/.claude/bin/flash/flash`, installed and kept up to date by this kit from its `flash/` folder (with `RULES.md`, `RESEARCH-RULES.md` and `briefs/` beside it; change it in the kit, never in place, and run `flash selfcheck --probe` after any change to it). Before saying a Flash run has started, read its first line of output: the helper refuses a brief that lacks its sections. When Flash or subagents are unavailable (a rate limit, for example), say so and do the work directly rather than stalling.

**Every agent you start runs on Opus, and the call says so** (Mario, 2026-11-15, for every project). This covers all delegated work, not only code: research, reviews, verifiers, judges, searches, the deep-research skill's researchers and writer, and every `agent()` in a workflow script. The Agent tool and a workflow's `agent()` take the session's model unless told, so a session on Fable silently spends Fable on every subagent: pass `model: "opus"` on each one, every time. A fork (`subagent_type: "fork"`) always runs on the session's model and ignores the override, so in a Fable session start a fresh agent instead of a fork. The session itself orchestrates and checks on the model Mario picked. Why: on 2026-11-15 three review workflows named no model, inherited Fable and ate his usage; his words: "Make that a stable universal thing, not just for this project, but any and all projects that we touch on."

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
