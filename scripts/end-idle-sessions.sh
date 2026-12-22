#!/usr/bin/env bash
# Ends the longest-idle Remote Control sessions on the box beyond the <keep>
# used most recently, so the ones left open can't fill a server's limit or the
# box's memory. Runs hourly as the box user, from claude-rc-idle.timer, which
# 05-remote-control.sh installs. It needs none of the inputs, so it doesn't
# source lib.sh.
#
#   end-idle-sessions.sh <keep> [--dry-run] [--server <name>]
#
# --dry-run prints what it would end. --server looks only at the server started
# with --name <name>. IDLE_MINUTES (60) and WAITING_MINUTES (1440) in the
# environment set how long a session is left idle, or waiting for an answer.
#
# SIGTERM leaves the session in the owner's app, and its next message starts it
# again. SIGINT would archive it. docs/claude-code-sessions.md has what this
# relies on.
set -euo pipefail

usage() {
  echo "usage: ${0##*/} <keep> [--dry-run] [--server <name>]" >&2
  exit 2
}
[[ ${1:-} =~ ^[0-9]+$ ]] || usage
keep=$1
shift
dry=''
server=''
while [ $# -gt 0 ]; do
  case $1 in
    --dry-run) dry=1 ;;
    --server)
      [ -n "${2:-}" ] || usage
      server=$2
      shift
      ;;
    *) usage ;;
  esac
  shift
done
# Ending a session that waits on the owner drops its question, so that takes longer.
idle_minutes=${IDLE_MINUTES:-60}
waiting_minutes=${WAITING_MINUTES:-1440}
now=$(date +%s)

# "<last change, epoch s> <pid> <status> <session>" from Claude Code's own file
# for a running session. Fails on one with no status, time or Remote Control
# session.
session_row() { # file
  jq -er 'select(.statusUpdatedAt and .bridgeSessionId) | "\(.statusUpdatedAt / 1000 | floor) \(.pid) \(.status) \(.bridgeSessionId)"' "$1" 2>/dev/null
}

# A row for each session, longest idle first. A session counts only if its
# parent is a Remote Control server.
sessions=$(
  for f in "$HOME"/.claude/sessions/*.json; do
    row=$(session_row "$f") || continue
    read -r _ pid _ <<<"$row"
    parent=$(ps -o ppid= -p "$pid" 2>/dev/null) || continue
    args=$(ps -ww -o args= -p "${parent// /}" 2>/dev/null) || continue
    [[ $args == "claude remote-control "* ]] || continue
    [ -z "$server" ] || [[ "$args " == *" --name $server "* ]] || continue
    echo "$row"
  done | sort -n
)
open=$(grep -c . <<<"$sessions" || true)

end_longest() { # status minutes
  local since pid status id
  while read -r since pid status id; do
    [ "$open" -gt "$keep" ] || return 0
    [ "$status" = "$1" ] || continue
    [ $((now - since)) -ge $(($2 * 60)) ] || continue
    if [ -n "$dry" ]; then
      echo "would end $id, $status for $(((now - since) / 60)) minutes"
    else
      # It may have been used since the rows were read, and ending a session at
      # work loses its turn.
      [ "$(session_row "$HOME/.claude/sessions/$pid.json")" = "$since $pid $status $id" ] || continue
      kill -TERM "$pid" 2>/dev/null || continue
      echo "ended $id, $status for $(((now - since) / 60)) minutes"
    fi
    open=$((open - 1))
  done <<<"$sessions"
}
end_longest idle "$idle_minutes"
end_longest waiting "$waiting_minutes"
[ "$open" -le "$keep" ] || echo "$open still open, over $keep: the rest are working, or were used too recently to end"
