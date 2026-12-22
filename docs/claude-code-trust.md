# Claude Code's folder trust question

How `claude remote-control` asks whether to trust a folder, and what the box skill's trust command relies on (`skills/cloud-box/SKILL.md`, "A new project in the Claude apps", step 3). Observed on Claude Code 2.1.355. Its documentation pages on Remote Control, permissions and errors don't mention the `TERM` behaviour.

## How it asks

- **In a colour terminal** it draws a menu that starts on "No, cancel"
- **With no `TERM`**, as the Remote Control servers run, it draws the same menu with cursor moves between the words, and a down arrow redraws only the pointer. Text matching that works in a colour terminal fails here
- **With `TERM=dumb`** it asks "Trust this folder? [y/N]" in plain text, with the same warnings above it
- **In a terminal with no size**, which is what `script` makes when its input is a pipe, it refuses to ask about a project that has warnings to show and exits with "Error: Workspace not trusted. This terminal did not report its size". A project without warnings still gets the question
- **With no terminal** it exits with "Error: Workspace not trusted", which `05-remote-control.sh` matches

It warns about `.mcp.json` and, under `.claude`, settings, skills, agents and commands. It shortens long lists, so the files themselves are the full record of what trusting a project turns on.

## What the skill's command does about it

- `TERM=dumb` gets the plain question
- `stty` gives the terminal a size
- It answers only when the last line is exactly the question, so the same words shown earlier can't make it answer a different one
- If the question's wording changes it sends nothing, "Ready" never appears and the skill stops

## Checking a change to the command

`tests/run.sh` doesn't cover the command, so run it live. Use new git repos in a scratch directory outside `~/Workspace`, one empty and one with a `.claude/settings.json` and a `.mcp.json`, in each of:

- a normal terminal
- `env -i` with only `HOME`, `USER`, `LOGNAME`, `PATH`, `LANG`, `SHELL` and `XDG_RUNTIME_DIR` set
- `systemd-run --user --wait --pipe --collect bash -lc "bash <script>"`, which starts as the servers do

Each prints the question answered `y`, then "Ready", and only "Ready" on a second run. A pass in the normal terminal alone proves nothing about a session with no `TERM`. Each folder leaves a trust entry in `~/.claude.json`.
