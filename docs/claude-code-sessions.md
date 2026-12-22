# Claude Code's Remote Control sessions

How a `claude remote-control` server runs its sessions and what happens when one is ended, which `scripts/end-idle-sessions.sh` relies on. Observed on Claude Code 2.1.355. The session file isn't documented.

## How sessions run

- Each open session is a `claude` process whose parent is the server, with `--session-id cse_…` in its arguments. It runs until something ends it: Claude Code has no idle timeout for these (anthropics/claude-code issue 109377)
- A server runs 32 at once unless `--capacity` says otherwise. At the limit a new session, or a message to one that isn't running, waits, and the server's debug log and stderr say nothing about it. It starts about 2 seconds after a slot is freed

## What ending one does

Tested on servers in `same-dir` mode:

- **SIGTERM while idle:** its connector processes go too. The session stays unarchived, and its next message starts it again in 4 to 8 seconds with its conversation, also after its server has restarted. Tested up to 61 minutes after it ended
- **SIGTERM mid-turn:** the turn is lost. The session starts again at its next message
- **SIGTERM while waiting for the user's answer:** the question is lost, and Claude takes the answer as an ordinary message. The earlier conversation is kept
- **SIGINT:** the server archives the session and refuses later messages to it ("not active")

A schedule set inside a session (`CronCreate`) is gone when the session comes back, though Claude Code's docs say a resume restores it.

The script leaves two kinds of server alone:

- **`--spawn worktree`:** each session opened from the app has its own git worktree. Whether the server keeps that worktree, and the files git ignores in it, after its session gets SIGTERM is untested. Claude Code's changelog lists fixes for worktrees removed when a session crashed and for ignored files deleted when a server stopped
- **`--continue`, `--session-id` or `--spawn session`:** the server exits when its one session ends (Claude Code's Remote Control docs), so a message can't start that session again

## The session file

A running session keeps `~/.claude/sessions/<pid>.json`. The script reads:

- `status`: `idle`, `busy`, `waiting` (for the user's answer) or `shell`
- `statusUpdatedAt`: when the status last changed, in milliseconds. A session never used has one too
- `bridgeSessionId`: the session's Remote Control ID

A session started in a terminal also has a `bridgeSessionId` once Remote Control is on in it, so the script counts a session only if its parent process is a `claude remote-control` server started with `--spawn same-dir`. It never ends a session whose file lacks one of these fields, so if a later version drops one it ends nothing.

## Checking a change to the script

`tests/run.sh` covers which sessions it picks, with `sleep` processes standing in for them. To check a real one, start a server with `--spawn same-dir` and a `--name` of its own in a scratch folder, then run the script on it as a systemd user service, as the timer does:

```bash
systemd-run --user --wait --collect --quiet --unit=end-idle-check -E IDLE_MINUTES=0 <checkout>/scripts/end-idle-sessions.sh 0 --server <name>
journalctl --user -t end-idle-sessions.sh -n 5 --no-pager
```

It prints "ended session_…", the session's process is gone and the server is still running. Read the log with `-t`, not `-u`: the script prints and exits at once, and the journal can then record a line without its unit. A message sent to the session from the app starts it again.

On a box in use, never run it without `--server` or `--dry-run`: it would end the owner's own sessions.
