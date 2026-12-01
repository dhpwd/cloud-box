#!/usr/bin/env bash
# Step 4 – clone the repos in REPOS into ~/Workspace and install their
# dependencies. Runs as the box user, after the owner's GitHub sign-in.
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

command -v gh >/dev/null || die "gh is not installed – run 01-base.sh first"
if ! gh auth status >/dev/null 2>&1; then
  die "GitHub is not signed in. Owner's step: run
     gh auth login --hostname github.com --git-protocol https --web
   then enter the code it prints at https://github.com/login/device. Then run this again."
fi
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
blocked=()

# One repo's frozen install, with the manager its lockfile names. A lockfile
# written by another version of bun or pnpm can fail a frozen install, so the
# version the repo's packageManager field pins is the one run. The install
# scripts the manager skipped are listed for the owner to approve, never
# approved here: approving them all would undo the managers' protection.
install_node() {
  local dir=$1 path=$2 pm=$3 pinned log list rc=0 skipped=
  local run=("$pm") args=(install --frozen-lockfile)
  [ "$pm" != npm ] || args=(ci)
  pinned=$(jq -r '.packageManager // empty' "$path/package.json" 2>/dev/null || true)
  pinned=${pinned%%+*}
  case $pinned in "$pm"@[0-9]*) [ "$pm" = npm ] || run=(npx --yes "$pinned") ;; *) pinned= ;; esac
  log=$(mktemp)
  (cd "$path" && "${run[@]}" "${args[@]}") 2>&1 | tee "$log" || rc=$?
  case $pm in
    npm)
      if [ "$rc" -eq 0 ]; then
        list=$(cd "$path" && npm install-scripts ls --json 2>/dev/null) &&
          skipped=$(jq -er '[.allowScripts[]?.changes[]? | select(.change == "pending") | .key] | join(", ")' <<<"$list") ||
          skipped="unknown, as npm install-scripts ls failed: run it in the repo"
      fi ;;
    pnpm)
      skipped=$(sed -n 's/.*Ignored build scripts: *//p' "$log" | head -1)
      skipped=${skipped%.} ;;
    bun)
      if [ "$rc" -eq 0 ]; then
        if list=$(cd "$path" && bun pm untrusted 2>/dev/null); then
          skipped=$(sed -n 's#^\./node_modules/\(.*\) @\(.*\)$#\1@\2#p' <<<"$list" | paste -sd, - | sed 's/,/, /g')
        else
          skipped="unknown, as bun pm untrusted failed: run it in the repo"
        fi
      fi ;;
  esac
  rm -f "$log"
  if [ -n "$skipped" ]; then
    blocked+=("$dir ($pm): $skipped")
  elif [ "$rc" -ne 0 ] && [ "$pm" != npm ] && [ -z "$pinned" ]; then
    failed+=("$dir: ${run[*]} ${args[*]} failed. If the lockfile was written by another $pm version, add \"packageManager\": \"$pm@<that version>\" to its package.json, or ask a session in $dir to install its dependencies")
  elif [ "$rc" -ne 0 ]; then
    failed+=("$dir: ${run[*]} ${args[*]} failed")
  fi
}

for i in "${!REPO_DIRS[@]}"; do
  dir=${REPO_DIRS[$i]}
  slug=${REPO_SLUGS[$i]}
  path="$WORKSPACE/$dir"
  if [ -d "$path/.git" ]; then
    echo "==> $dir exists, pulling"
    if ! git -C "$path" pull --ff-only; then
      failed+=("$dir: git pull --ff-only failed (git's message is above). The clone is left as it is")
      continue
    fi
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
  if [ -f "$path/bun.lock" ] || [ -f "$path/bun.lockb" ]; then node_pm=bun
  elif [ -f "$path/pnpm-lock.yaml" ]; then node_pm=pnpm
  elif [ -f "$path/package-lock.json" ]; then node_pm=npm
  fi
  [ -z "$node_pm" ] || install_node "$dir" "$path" "$node_pm"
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

if [ ${#blocked[@]} -gt 0 ]; then
  echo
  echo "==> Needs the owner: these repos' package managers skipped the install scripts"
  echo "    below, so the repos may not work until the owner approves the ones they"
  echo "    trust, in the repo, and installs again:"
  echo "      npm:  npm install-scripts approve <pkg>, then npm ci"
  echo "      pnpm: pnpm approve-builds, then pnpm install --frozen-lockfile"
  echo "      bun:  bun pm trust <pkg>"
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
else
  echo "==> Done. Next: laptop/push.sh from the owner's laptop (see the README)"
fi
