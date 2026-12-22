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
# It leaves alone every session of a server started without --spawn same-dir.
# docs/claude-code-sessions.md has why, and what else this relies on.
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
now=$(date +%s%3N)

# "<last change, epoch ms> <pid> <status> <session>" from Claude Code's own file
# for a running session. Fails on one with no time or no Remote Control session.
session_row() { # file
  jq -er 'select(.statusUpdatedAt and .bridgeSessionId) | "\(.statusUpdatedAt) \(.pid) \(.status) \(.bridgeSessionId)"' "$1" 2>/dev/null
}

# A row for each session, longest idle first. A session counts only if its
# parent is a Remote Control server in same-dir mode.
sessions=$(
  for f in "$HOME"/.claude/sessions/*.json; do
    row=$(session_row "$f") || continue
    read -r _ pid _ <<<"$row"
    parent=$(ps -o ppid= -p "$pid" 2>/dev/null) || continue
    args=$(ps -ww -o args= -p "${parent// /}" 2>/dev/null) || continue
    [[ "$args " == "claude remote-control"*" --spawn same-dir "* ]] || continue
    [ -z "$server" ] || [[ "$args " == *" --name $server "* ]] || continue
    echo "$row"
  done | sort -n
)

# Sets open to how many of those sessions are running now, less the ones this
# run ended. Counted again before each signal, so when one closes by itself
# meanwhile, no other is ended in its place.
ended=' '
count_open() {
  local pid
  open=0
  while read -r _ pid _; do
    if [[ $ended != *" $pid "* ]] && kill -0 "$pid" 2>/dev/null; then open=$((open + 1)); fi
  done <<<"$sessions"
}

end_longest() { # status minutes
  local since pid status id idle
  while read -r since pid status id; do
    count_open
    [ "$open" -gt "$keep" ] || return 0
    [ "$status" = "$1" ] || continue
    idle=$(((now - since) / 60000))
    [ "$idle" -ge "$2" ] || continue
    if [ -n "$dry" ]; then
      echo "would end $id, $status for $idle minutes"
    else
      # It may have been used since the rows were read, and ending a session at
      # work loses its turn.
      [ "$(session_row "$HOME/.claude/sessions/$pid.json")" = "$since $pid $status $id" ] || continue
      kill -TERM "$pid" 2>/dev/null || continue
      echo "ended $id, $status for $idle minutes"
    fi
    ended+="$pid "
  done <<<"$sessions"
}
end_longest idle "$idle_minutes"
end_longest waiting "$waiting_minutes"
count_open
[ "$open" -le "$keep" ] || echo "$open still open, over $keep: the rest are working, or were used too recently to end"
