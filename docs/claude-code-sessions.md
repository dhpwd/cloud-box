# Claude Code's Remote Control sessions

How a `claude remote-control` server runs its sessions and what happens when one is ended, which `scripts/end-idle-sessions.sh` relies on. Observed on Claude Code 2.1.355. The session file isn't documented.

## How sessions run

- Each open session is a `claude` process whose parent is the server, with `--session-id cse_…` in its arguments. It runs until something ends it: Claude Code has no idle timeout for these (anthropics/claude-code issue 109377)
- A server runs 32 at once unless `--capacity` says otherwise. At the limit a new session, or a message to one that isn't running, waits, and the server's debug log and stderr say nothing about it. It starts about 2 seconds after a slot is freed

## What ending one does

- **SIGTERM while idle:** its connector processes go too. The session stays unarchived, and its next message starts it again in 4 to 8 seconds with its conversation, also after its server has restarted. Tested up to 61 minutes after it ended
- **SIGTERM mid-turn:** the turn is lost. The session starts again at its next message
- **SIGTERM while waiting for the user's answer:** the question is lost, and Claude takes the answer as an ordinary message. The earlier conversation is kept
- **SIGINT:** the server archives the session and refuses later messages to it ("not active")

A schedule set inside a session (`CronCreate`) is gone when the session comes back, though Claude Code's docs say a resume restores it.

## The session file

A running session keeps `~/.claude/sessions/<pid>.json`. The script reads:

- `status`: `idle`, `busy`, `waiting` (for the user's answer) or `shell`
- `statusUpdatedAt`: when the status last changed, in milliseconds. A session never used has one too
- `bridgeSessionId`: the session's Remote Control ID

A session started in a terminal also has a `bridgeSessionId` once Remote Control is on in it, so the script counts a session only if its parent process is a `claude remote-control` server. It skips a file without these fields, so if a later version drops them it ends nothing.

The script reads the file again just before it signals, because a session can be used after the list was made.

## Checking a change to the script

`tests/run.sh` covers which sessions it picks, with `sleep` processes standing in for them. To check a real one, start a server with a `--name` of its own in a scratch folder, then run the script on it as a systemd user service, as the timer does:

```bash
systemd-run --user --wait --collect --quiet --unit=end-idle-check -E IDLE_MINUTES=0 <checkout>/scripts/end-idle-sessions.sh 0 --server <name>
journalctl --user -u end-idle-check.service -n 5 --no-pager -o cat
```

It prints "ended session_…", the session's process is gone and the server is still running. A message sent to the session from the app starts it again.

On a box in use, never run it without `--server` or `--dry-run`: it would end the owner's own sessions.
