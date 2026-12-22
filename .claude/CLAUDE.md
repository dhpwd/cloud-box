# Cloud box

Bash scripts that build a Debian 13 server into a box whose Claude Code sessions the owner reaches through Remote Control, plus the laptop script that copies the owner's config across. `box.env` drives every script.

@~/Workspace/cli-agents/shared/coding.md

## Constraints

<!-- Only what changes engineering decisions in this repo, stated as rules, not narrative. Never replace a constraint with a link: sessions must be self-sufficient in the repo. -->

- The repo is public. Tracked files hold no secret and no owner-specific values (names, IPs, keys, repo lists). Those go in `box.env`, which git ignores. A new input gets a line in `box.env.example` and a row in the README's inputs table
- The README is the published guide and lives in this repo, so a change to a step, an input, a script's behaviour or a message the owner acts on updates the README in the same commit
- Every script is safe to run again: a rerun changes only what differs from what it would write
- A script checks its inputs through `read_inputs` in `scripts/lib.sh` before it changes anything. `read_inputs` changes nothing on the box – the box skill calls it as the box user
- A system path a script reads or writes is overridable from the environment, as the paths at the top of `scripts/lib.sh` are, so `tests/run.sh` runs without root, network or a server. A new command that can change a host gets a stub in `tests/run.sh`
- `laptop/push.sh` also runs on macOS's stock bash 3.2: no associative arrays, `mapfile` or `${v,,}`, and an empty array expands as `${a[@]+"${a[@]}"}`
- `02-tailscale-lockdown.sh close` is the one step that can lock the owner out. It arms its revert before it changes sshd, ufw or Tailscale, and a change to it keeps that order
- `skills/cloud-box/SKILL.md` is installed on every box by `05-remote-control.sh`. It describes the box as the scripts build it, so it changes in the same commit as the behaviour it describes

## Commands

- `tests/run.sh` – the test suite (about a minute). It is safe on a live box: it runs every script in a temporary home with host-changing commands stubbed

## Verification

### Preflight (every change)

- `shellcheck scripts/*.sh optional/*.sh laptop/*.sh tests/*.sh` – also catches syntax errors

### Full verify (at completion)

- Preflight, then `tests/run.sh`

## Pattern index

## Key references

- `README.md` – the build order, inputs and what each script does. Read the section for a script before changing it
- `docs/claude-code-trust.md` – how Claude Code asks to trust a folder, and the live check for the box skill's trust command. Read it before changing that command or the trust step
- `docs/claude-code-sessions.md` – how a Remote Control server's sessions run and end, and the live check for `scripts/end-idle-sessions.sh`. Read it before changing or running that script
