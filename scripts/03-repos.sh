#!/usr/bin/env bash
# Step 4 – clone the repos in REPOS into ~/Workspace and install their
# dependencies. Runs as the box user, after the owner's GitHub sign-in. With
# REPOS empty (a setup with only vaults) it does nothing.
#
#   ./03-repos.sh               # clone what is missing, pull the rest, install
#   ./03-repos.sh --clone-only  # clone and stop before any install
#
# --clone-only is for a repo that needs an env file before its install: an
# install hook can succeed with wrong defaults when the file is missing, so the
# file is copied in between the two runs, not after a failure.
set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
read_inputs
require_box_user

CLONE_ONLY=
case "${1:-}" in
  "") ;;
  --clone-only) CLONE_ONLY=1 ;;
  *) die "usage: ${0##*/} [--clone-only]" ;;
esac

if [ ${#REPO_DIRS[@]} -eq 0 ]; then
  echo "==> REPOS is empty: no repos to clone. Next: optional/obsidian-sync.sh for the vaults in VAULTS (see the README)"
  exit 0
fi

# The run goes in a session of its own, which a dropped SSH connection doesn't
# reach. nohup isn't enough: node resets the ignored hangup, so npm would die.
# Three processes run this script. The first shows the log in the terminal and
# can go at any time. The second leads the new session: it holds the lock until
# the run is over, a stopped one included, and does the stopping. The third does
# the work, without the lock, so nothing an install leaves running keeps it.
run_log="$HOME/cloud-box-03-repos.log"
run_lock="$HOME/.cloud-box-03-repos.lock"

# These run in the session's leader, and its other processes are the run. The
# exec keeps the subshell that starts pgrep from being counted as one, and the
# states leave out a zombie, which has ended and can't be killed.
run_ended() { [ "$(exec pgrep -r D,R,S,T,t -s $$)" = $$ ]; }
signal_run() {
  local pid
  for pid in $(pgrep -s $$); do
    [ "$pid" = $$ ] || kill -"$1" "$pid" 2>/dev/null || true
  done
}
# git and npm catch TERM to undo what they had started, and npm then waits over
# a minute for a download that is stuck, so after 5 seconds what is left is
# killed. A process can start another as it is killed, so that repeats until
# none is left, and only then does the leader end and let go of the lock.
stop_run() {
  trap '' TERM
  signal_run TERM
  for _ in $(seq 10); do
    ! run_ended || break
    sleep 0.5
  done
  until run_ended; do
    signal_run KILL
    sleep 0.1
  done
  exit 130
}

case ${CLOUD_BOX_REPOS_PART:-terminal} in
  terminal)
    exec 9>"$run_lock"
    flock -n 9 || die "a run is still going. Follow it with: tail -f $run_log"
    # Ctrl+C reaches only this terminal's processes, so it is passed on, even if
    # the terminal closes meanwhile. If it closes before this starts, the run
    # carries on, as it does for any dropped connection. Set before the run
    # starts, so there is no moment when Ctrl+C ends only this process.
    trap 'trap "" HUP; kill $(jobs -p) 2>/dev/null || true; wait; exit 130' INT
    echo "==> If the connection drops, this carries on. Reconnect and follow it with: tail -f $run_log"
    : >"$run_log"
    CLOUD_BOX_REPOS_PART=leader setsid bash "$0" "$@" </dev/null >"$run_log" 2>&1 &
    run=$!
    exec 9>&-
    # In the background, since bash puts a trap off while it waits for a command
    # in the foreground, but not in wait.
    tail -n +1 -s 0.01 -f --pid="$run" "$run_log" &
    rc=0
    wait "$run" || rc=$?
    wait
    exit "$rc" ;;
  leader)
    trap stop_run TERM
    CLOUD_BOX_REPOS_PART=work bash "$0" "$@" 9>&- &
    rc=0
    wait $! || rc=$?
    exit "$rc" ;;
esac

command -v gh >/dev/null || die "gh is not installed – run 01-base.sh first"
if ! gh auth status >/dev/null 2>&1; then
  die "GitHub is not signed in. Owner's step: run
     gh auth login --hostname github.com --git-protocol https --web
   then enter the code it prints at https://github.com/login/device. Then run this again."
fi
# A folder whose Obsidian Sync is still set up, such as a vault moved from
# VAULTS to REPOS without unlinking it, would have git and the sync both
# writing to it.
load_synced_dirs
# Lets a session's git push over HTTPS use the owner's GitHub sign-in.
gh auth setup-git

WORKSPACE="$HOME/Workspace"
mkdir -p "$WORKSPACE"

# .git/hooks never travels with a clone, so pre-commit's hook has to be installed
# per repo on this machine. The template directory covers anything cloned later.
command -v pre-commit >/dev/null || uv tool install pre-commit
git config --global init.templateDir "$HOME/.git-template"
pre-commit init-templatedir "$HOME/.git-template" >/dev/null

failed=()
review=()
bun_workspaces=()
blocked=()
ran=()

# One repo's frozen install, with the manager its lockfile names. A lockfile
# written by another version of bun or pnpm can fail a frozen install, so the
# version the repo's packageManager field pins is the one run. Each manager keeps
# its own default for dependencies' install scripts, as on the owner's laptop:
# npm, and pnpm before 10, run them, which is reported for information. pnpm 10
# and later and bun skip them, and those are listed for the owner to approve with
# the repo's pinned manager, never approved here.
install_node() {
  local dir=$1 path=$2 pm=$3 pinned list mods inv why stamp log rc=0 skipped='' info='' approve='' ignored_err=''
  local run=("$pm") args=(install --frozen-lockfile) unasked=()
  [ "$pm" != npm ] || args=(ci)
  # pnpm asks before it rebuilds a node_modules another version made, and fails
  # where there is no terminal to answer in, as here.
  [ "$pm" != pnpm ] || unasked=(--config.confirmModulesPurge=false)
  pinned=$(jq -r '.packageManager // empty' "$path/package.json" 2>/dev/null || true)
  pinned=${pinned%%+*}
  case $pinned in "$pm"@[0-9]*) [ "$pm" = npm ] || run=(npx --yes "$pinned") ;; *) pinned= ;; esac
  stamp=$(mktemp)
  log=$(mktemp)
  (cd "$path" && "${run[@]}" "${args[@]}" "${unasked[@]}") 2>&1 | tee "$log" || rc=$?
  # pnpm 12 exits 1 when it skipped build scripts, and on a re-run it does so
  # without rewriting its inventory. That exit isn't a failed install. Only
  # the last error code is the install's own: a pnpm that a lifecycle script
  # runs prints its codes first.
  [ "$pm" != pnpm ] || [ "$rc" -ne 1 ] ||
    [ "$(grep -oE 'ERR_PNPM_[A-Z_]+|ELIFECYCLE' "$log" | tail -1)" != ERR_PNPM_IGNORED_BUILDS ] || { ignored_err=1; rc=0; }
  case $pm in
    npm)
      if [ "$rc" -eq 0 ]; then
        list=$(cd "$path" && npm install-scripts ls --json 2>/dev/null) &&
          info=$(jq -er '[.allowScripts[]?.changes[]? | select(.change == "pending") | .key] | join(", ")' <<<"$list") ||
          info="couldn't be listed, as npm install-scripts ls failed"
      fi ;;
    pnpm)
      if [[ $pinned =~ ^pnpm@[0-9]\. ]]; then
        info="${pinned#pnpm@} runs dependencies' install scripts by default"
      else
        # pnpm records what it skipped in .modules.yaml, in the modules folder
        # its own configuration names: JSON from pnpm 11, YAML before. A
        # successful install that changed nothing leaves the last one in
        # place, but after a failure only one this install wrote says why.
        # A failed lookup isn't read as the default: the inventory it would
        # point to may be one the repo no longer uses.
        approve="${run[*]} approve-builds, then ${run[*]} install --frozen-lockfile"
        inv=
        if mods=$( (cd "$path" && "${run[@]}" config get modules-dir) 2>/dev/null); then
          [ -n "$mods" ] && [ "$mods" != undefined ] || mods=node_modules
          case $mods in /*) inv="$mods/.modules.yaml" ;; *) inv="$path/$mods/.modules.yaml" ;; esac
          why="there is no $mods/.modules.yaml"
        else
          why="${run[*]} config get modules-dir failed"
        fi
        if [ ! -f "$inv" ] || { [ "$rc" -ne 0 ] && [ ! "$inv" -nt "$stamp" ]; }; then
          [ "$rc" -ne 0 ] || skipped="unknown, as $why: run ${run[*]} ignored-builds in the repo"
        elif ! skipped=$(jq -ers 'select(length == 1) | .[0] | select(type == "object") | if has("ignoredBuilds") then .ignoredBuilds else [] end |
            select(type == "array") | join(", ")' "$inv" 2>/dev/null); then
          # Read only what pnpm writes: one JSON object whose ignoredBuilds,
          # where present, is a list, or YAML with a layoutVersion line whose
          # ignoredBuilds is a block list, [] or absent. Anything else, an
          # unreadable file included, is unknown.
          if ! grep -q '^layoutVersion:' "$inv" || grep -Eq '^ignoredBuilds:[[:space:]]*[^[:space:][]' "$inv" ||
            { grep -Eq '^ignoredBuilds:[[:space:]]*\[' "$inv" && ! grep -Eq '^ignoredBuilds:[[:space:]]*\[\][[:space:]]*$' "$inv"; } ||
            ! skipped=$(sed -n '/^ignoredBuilds:/,/^[^[:space:]-]/s/^[[:space:]]*-[[:space:]]*//p' "$inv" | tr -d "'\"" | paste -sd, - | sed 's/,/, /g') ||
            { [ -z "$skipped" ] && grep -Eq '^ignoredBuilds:[[:space:]]*$' "$inv"; }; then
            skipped="unknown, as $mods/.modules.yaml couldn't be read: run ${run[*]} ignored-builds in the repo"
          fi
        fi
      fi ;;
    bun)
      approve="${run[*]} pm trust <pkg>"
      if [ "$rc" -eq 0 ]; then
        # bun lists the root's dependencies whose scripts it skipped, but none
        # of a workspace package's, so those are left to the owner to check.
        if jq -e 'has("workspaces")' "$path/package.json" >/dev/null 2>&1; then
          bun_workspaces+=("$dir (bun): check by hand that each workspace's dependencies with an install script (native modules, engines) built, and approve the ones the owner trusts with: $approve")
        fi
        if list=$(cd "$path" && "${run[@]}" pm untrusted 2>/dev/null); then
          # Colour codes, which bun adds under FORCE_COLOR, are stripped first.
          skipped=$(sed -n 's/\x1b\[[0-9;]*m//g; s#^\./node_modules/\(.*\) @\(.*\)$#\1@\2#p' <<<"$list" | paste -sd, - | sed 's/,/, /g')
        else
          skipped="unknown, as ${run[*]} pm untrusted failed: run it in the repo"
        fi
      fi ;;
  esac
  [ -z "$ignored_err" ] || [ -n "$skipped" ] ||
    skipped="unknown, as pnpm reported skipped build scripts its inventory doesn't list: run ${run[*]} ignored-builds in the repo"
  rm -f "$stamp" "$log"
  [ -z "$info" ] || ran+=("$dir ($pm): $info")
  [ -z "$skipped" ] || blocked+=("$dir ($pm): $skipped. Approve the ones the owner trusts with: $approve")
  if [ "$rc" -ne 0 ] && [ "$pm" != npm ] && [ -n "$pinned" ]; then
    failed+=("$dir: ${run[*]} ${args[*]} failed. If the lockfile was written by another $pm version than the $pinned its package.json pins, correct the pin, or ask a session in $dir to install its dependencies")
  elif [ "$rc" -ne 0 ] && [ "$pm" != npm ]; then
    failed+=("$dir: ${run[*]} ${args[*]} failed. If the lockfile was written by another $pm version, add \"packageManager\": \"$pm@<that version>\" to its package.json, or ask a session in $dir to install its dependencies")
  elif [ "$rc" -ne 0 ]; then
    failed+=("$dir: ${run[*]} ${args[*]} failed")
  fi
}

# Prints each host ending in .internal or .local that a lockfile fetches packages
# from and this box can't resolve. Both endings are reserved for private
# networks, and Replit has written its package mirror into lockfiles under each.
# npm retries such a host for over a minute, printing nothing, before it fails.
unreachable_hosts() {
  local host
  # A URL's address ends at a /, ? or #. The host is what is left of it without
  # a sign-in or a port.
  grep -aioE 'https?://[^]/?#"[:space:][:cntrl:]]+' "$1" | sed -E 's#^[^/]*//(.*@)?([^:]*).*#\2#' |
    grep -iE '\.(internal|local)$' | sort -u |
    while IFS= read -r host; do getent hosts "$host" >/dev/null || echo "$host"; done
}

# True only for a folder confirmed to hold nothing. A listing that fails counts
# as not empty, so only a missing or empty folder reaches the clone.
is_empty_dir() {
  local first
  [ -d "$1" ] && first=$(find -H "$1" -mindepth 1 -maxdepth 1 -print -quit) && [ -z "$first" ]
}

for i in "${!REPO_DIRS[@]}"; do
  dir=${REPO_DIRS[$i]}
  slug=${REPO_SLUGS[$i]}
  path="$WORKSPACE/$dir"
  if in_list "$dir" ${SYNCED_DIRS[@]+"${SYNCED_DIRS[@]}"}; then
    failed+=("$dir: Obsidian Sync is still set up for ~/Workspace/$dir, so git and Obsidian Sync would both write to it, and $slug isn't pulled or cloned there. Stop its sync and unlink it: systemctl --user disable --now obsidian-sync@$dir.service, then ob sync-unlink --path ~/Workspace/$dir (README, \"Obsidian vaults\"). Then run this again")
    continue
  fi
  # A linked worktree or a --separate-git-dir clone has a .git file. It counts
  # as a clone only where git resolves it to a repository.
  if [ -d "$path/.git" ] || { [ -f "$path/.git" ] && git rev-parse --resolve-git-dir "$path/.git" >/dev/null 2>&1; }; then
    echo "==> $dir exists, pulling"
    if ! git -C "$path" pull --ff-only; then
      failed+=("$dir: git pull --ff-only failed (git's message is above). The clone is left as it is")
      continue
    fi
  elif [ -e "$path" ] && ! is_empty_dir "$path"; then
    failed+=("$dir: ~/Workspace/$dir already holds files and isn't a git clone, so $slug can't be cloned into it. If it is a vault this box syncs, stop and unlink its sync first (README, \"Obsidian vaults\"). Then move the folder aside and run this again")
    continue
  else
    echo "==> cloning $slug into $dir"
    if ! gh repo clone "$slug" "$path"; then
      failed+=("$dir: clone of $slug failed")
      continue
    fi
  fi
  [ -z "$CLONE_ONLY" ] || continue

  if [ -f "$path/.pre-commit-config.yaml" ]; then
    (cd "$path" && pre-commit install >/dev/null) || failed+=("$dir: pre-commit install failed")
  fi

  # Frozen installs, so the lockfile is never rewritten and a package.json that
  # disagrees with it fails here.
  node_pm=
  # bun reads bun.lockb only where there is no bun.lock.
  if [ -f "$path/bun.lock" ]; then node_pm=bun; lock=bun.lock
  elif [ -f "$path/bun.lockb" ]; then node_pm=bun; lock=bun.lockb
  elif [ -f "$path/pnpm-lock.yaml" ]; then node_pm=pnpm; lock=pnpm-lock.yaml
  elif [ -f "$path/package-lock.json" ]; then node_pm=npm; lock=package-lock.json
  fi
  if [ -n "$node_pm" ]; then
    mapfile -t hosts < <(unreachable_hosts "$path/$lock")
    # Where a repo sets replace-registry-host, its lockfile doesn't say which
    # host npm fetches from, so npm is left to try.
    if [ ${#hosts[@]} -gt 0 ] && [ "$node_pm" = npm ]; then
      # npm refuses to look a setting up where the repo sets workspaces.
      swap=$(cd "$path" && npm config get replace-registry-host --workspaces=false) || swap=never
      case $swap in npmjs | never | '') ;; *) hosts=() ;; esac
    fi
    if [ ${#hosts[@]} -eq 0 ]; then
      install_node "$dir" "$path" "$node_pm"
    else
      printf -v from '%s and ' "${hosts[@]}"
      failed+=("$dir: its $lock fetches packages from ${from% and }, ${hosts[1]:+each }a private address this box can't reach, so its install was skipped. Ask a session in $dir to point those URLs at https://registry.npmjs.org (for Replit's mirror, replace the start of each URL, up to and including /npm/, with https://registry.npmjs.org/), then commit and push")
    fi
  fi
  if [ -f "$path/uv.lock" ]; then
    (cd "$path" && uv sync --frozen) || failed+=("$dir: uv sync --frozen failed")
  fi
  [ -n "$node_pm" ] || [ -f "$path/uv.lock" ] || review+=("$dir")
done

if [ ${#review[@]} -gt 0 ]; then
  echo
  echo "==> Review: no lockfile this script recognises (bun, pnpm, npm, uv). Confirm"
  echo "    nothing needs installing, or install it by hand:"
  printf '    %s\n' "${review[@]}"
fi

if [ ${#bun_workspaces[@]} -gt 0 ]; then
  echo
  echo "==> Review: bun can't list the install scripts it skipped in a workspace's packages:"
  printf '    %s\n' "${bun_workspaces[@]}"
fi

if [ ${#ran[@]} -gt 0 ]; then
  echo
  echo "==> For information: dependencies' install scripts no one has reviewed. npm,"
  echo "    and pnpm before 10, run them by default unless a .npmrc or the environment"
  echo "    sets ignore-scripts, as on the owner's laptop:"
  printf '    %s\n' "${ran[@]}"
fi

if [ ${#blocked[@]} -gt 0 ]; then
  echo
  echo "==> Needs the owner: these repos' package managers skipped dependencies'"
  echo "    install scripts, so the repos may not work until the owner approves the"
  echo "    ones they trust, in the repo:"
  printf '    %s\n' "${blocked[@]}"
fi

if [ ${#failed[@]} -gt 0 ]; then
  echo
  echo "!! Not finished. Fix these, then run this script again:" >&2
  printf '!!   %s\n' "${failed[@]}" >&2
  exit 1
fi
if [ ${#blocked[@]} -gt 0 ]; then
  echo
  echo "!! Not finished: the install scripts above wait for the owner's approval." >&2
  exit 1
fi

if [ -n "$CLONE_ONLY" ]; then
  echo "==> Cloned. Copy any env file a repo needs before its install, then run ${0##*/} without --clone-only"
elif [ ${#VAULT_DIRS[@]} -gt 0 ]; then
  echo "==> Done. Next: optional/obsidian-sync.sh for the vaults in VAULTS, then laptop/push.sh from the owner's laptop (see the README)"
else
  echo "==> Done. Next: laptop/push.sh from the owner's laptop (see the README)"
fi
