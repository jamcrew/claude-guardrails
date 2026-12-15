# claude-guardrails

Mario's shared rules and Claude Code guard hooks, installed on each Mac and
kept up to date once a day. Master copy:
github.com/jamcrew/claude-guardrails. This repo holds no personal facts: no
accounts, emails, client details or keys.

## What is in it

- `rules/RULES.md`: the public half of Mario's Claude Code rules (how to work,
  never who owns what).
- `hooks/*.py`: the Flash guard. `code-guard.py` and `bash-guard.py` refuse an
  agent's code writes; `subagent-start.py` tells every agent the rule;
  `session-start.py` reminds the session.
- `flash/`: the Flash helper, its standing rules for code and for research, and
  the brief templates.
- `install.sh`: installs the kit for the user in `$HOME`.
- `update.sh`: fetches, verifies and installs the newest signed kit.
- `tools/sign.sh`: writes and signs `manifest.json`.
- `tools/build-mosyle.sh`: writes the Mosyle bootstrap script.
- `keys/signing-public.pem`: the public key every Mac pins.

## Where it installs

`install.sh <kit_dir>` copies the rules, the hooks and the updater into
`~/.claude/guardrails/` (files 0644, scripts 0755). It merges exactly four
hooks into `~/.claude/settings.json` and leaves every other key and hook
alone, makes `~/.claude/CLAUDE.md` import `@~/.claude/guardrails/RULES.md`
once, and writes the LaunchAgent
`~/Library/LaunchAgents/com.jamcrew.claude-guardrails.plist`.

It also rewrites everything from the line `# Mario · Shared Rules (public)`
down in `~/AGENTS.md` (Codex's rules) with `rules/RULES.md` and keeps
everything above it byte for byte. A missing `~/AGENTS.md`, or one without
that line, is left alone and install says so in one line.

It also writes an executable launcher named exactly `JamCrew Guardrails` in
`~/.claude/guardrails/` (0755), which execs `sh update.sh`. The LaunchAgent
runs that launcher, so macOS names the background item "JamCrew Guardrails"
instead of "sh".

Every hook runs through a second launcher, `~/.claude/guardrails/python3`
(0755), written on each install. It picks the first executable of
`/usr/local/bin/python3` and `/opt/homebrew/bin/python3`, and otherwise the
`python3` inside the folder `xcode-select -p` names. A Mac with none of them is
a clear failure. It never runs a bare `python3` or `/usr/bin/python3`, so a
newly installed Python is picked up without another install.

The pinned key `~/.claude/guardrails/signing-public.pem` is written at first
install (by the Mosyle script) and is never replaced by an update.

The Flash helper is copied to `~/.claude/bin/flash/` (the helper 0755, its
rules and brief templates 0644). Other files already in that folder, such as
your own briefs or tools, are left exactly as they are.

## How a Mac stays up to date

The LaunchAgent runs the `JamCrew Guardrails` launcher in
`~/.claude/guardrails/`, which execs `/bin/sh ~/.claude/guardrails/update.sh`,
at load and every 86400 seconds. `update.sh` fetches `manifest.json` and
`manifest.sig` from the public repo, checks the signature against the pinned key,
refuses anything whose version is not newer or whose files do not match their
sha256, and only then runs the fetched `install.sh`. A downloaded key is never
trusted. Log: `~/.claude/guardrails/update.log`.

`update.sh` takes `GUARDRAILS_BASE` (an http(s) URL or a local folder) for
tests. `install.sh` skips launchctl when `GUARDRAILS_NO_LAUNCHCTL=1`.

Mosyle: paste the output of `tools/build-mosyle.sh` (`mosyle/claude-guardrails.sh`)
once into a Mosyle Custom Command. It runs as root at every start-up, installs
Claude Code and opencode for the console user, adds the zsh PATH lines, writes
the pinned key if missing, then runs the same verified update. Log:
`/var/log/jamcrew-claude-guardrails.log`.

Before that update the bootstrap runs `bootstrap/clt.sh`, which is not part of
the signed kit: it installs Apple's Command Line Tools when a Mac has none, so
there is a real `python3` and `git`, checks Software Update for a newer version
about once a week, and skips the guardrails update while the tools are missing.

## Changing a rule

Ask a session to change `rules/RULES.md` (or a hook, which Flash writes and
the session reviews), then run `tools/sign.sh`, commit and push. Every Mac
picks the change up on its next daily update. A change that is not pushed is
not done.

`tools/sign.sh [--version N]` lists `rules/RULES.md`, `hooks/*.py`,
`flash/**`, `install.sh` and `update.sh`, writes `manifest.json` with the next
version, and signs it to `manifest.sig` with the key in the Keychain
(`security find-generic-password -s jamcrew-guardrails-signing -w`, PEM
encoded with base64) or with `GUARDRAILS_SIGNING_KEY_FILE` for tests. It
verifies its own signature against `keys/signing-public.pem` and fails loudly
if that does not verify.

## Off switch

Create `~/.claude/flash-guard.off`. Both guards read it and allow everything.
The hooks stay installed.

## Privacy

Personal facts never go in this repo. They stay in the local copy of the
rules on each Mac.
