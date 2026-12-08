#!/usr/bin/env bash
# Step 4, on the Obsidian route – keeps each vault in VAULTS in two-way sync with
# the owner's Obsidian Sync remote vault, through Obsidian's headless client
# (`ob`), as a systemd user unit, obsidian-sync@<dir>.service, on ~/Workspace/<dir>.
# Runs as the box user, in the owner's box-user session on their own laptop:
# `ob sync-setup` asks there for an end-to-end encrypted vault's password, which
# only the owner types. Safe to run again: it restarts only what changed.
#
# A sync starts only in a folder holding .obsidian-sync-linked, which this
# script writes when it links the folder and Obsidian Sync never carries. It
# first adds that file to the box user's global git ignore, so a vault put on
# GitHub doesn't carry it into a clone, then stops on a folder in REPOS whose
# sync is still set up, since git and the sync would both write to it. It
# installs the client, then stops on a linked vault whose folder is missing or,
# once the unit checks for the file, has no such file, naming the recovery for
# each: a sync on an empty or part-filled folder there deletes the missing
# notes on every device. Then it checks the owner's Obsidian sign-in, stopping
# for `ob login` without one. It never passes a password, email or 2FA code to
# `ob`, and never reads `ob`'s stored sign-in or a vault's stored key. A sync
# that doesn't stay up gets the recovery for its cause, a folder gone missing
# during the wait included.
set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../scripts/lib.sh"
read_inputs
require_box_user

# The client is an open beta, so it is pinned. To bump it, change this and run
# the script again: it reinstalls the client and restarts every unit.
OBSIDIAN_HEADLESS_VERSION=0.0.14
# The tests set this, so they don't wait.
SETTLE_SECONDS=${OBSIDIAN_SYNC_SETTLE_SECONDS:-20}
# ob takes a sign-in from this ahead of the stored one, and the units never
# have it, so every check here uses the stored sign-in the units use.
session_token=${OBSIDIAN_AUTH_TOKEN:+set}
unset OBSIDIAN_AUTH_TOKEN

WORKSPACE="$HOME/Workspace"
UNITS="$HOME/.config/systemd/user"
# Holds <dir>.started, naming the client version, for each sync that has
# started since the client and the unit file last changed and, for a vault in
# VAULTS, since its link last changed: a link this script didn't make isn't
# tracked. Each of those changes removes the file first (the whole folder for
# the client or the unit file, which also covers a dir whose name starts with
# a dot), so a run that stops before the restart leaves it to the next run.
# The folder holds nothing else.
STARTED="$HOME/.config/obsidian-sync/started"
# Marks a folder as the one linked to its vault. The unit text below names it
# too: change both together.
LINKED_MARK=.obsidian-sync-linked
UNIT_FILE="$UNITS/obsidian-sync@.service"

# Names each unit for a folder not in VAULTS, and lists those folders in
# STRAY_DIRS.
note_stray_units() {
  local u d
  STRAY_DIRS=()
  while IFS= read -r d; do
    in_list "$d" ${VAULT_DIRS[@]+"${VAULT_DIRS[@]}"} && continue
    u="obsidian-sync@$d.service"
    echo "    note: $u is set up but not in VAULTS, and an enabled one starts again at boot. To remove it: systemctl --user disable --now $u"
    STRAY_DIRS+=("$d")
  done < <(obsidian_sync_unit_dirs)
}

# Every run, ahead of the stops below, so a vault git-inited after it was
# linked is covered too: a clone that carries LINKED_MARK lets a sync start on
# a folder that lacks notes. git reads the file core.excludesFile names, else
# this default. Read from /, so no repo's own config counts: --global would
# miss a value set through include.path, in $XDG_CONFIG_HOME/git/config beside
# ~/.gitconfig or in the system config, all of which git reads.
rc=0
git_ignore=$(git -C / config --type=path --get core.excludesFile) || rc=$?
case $rc in
  0) [[ $git_ignore == /* ]] || die "core.excludesFile is $git_ignore, not a full path, so this can't tell which file git reads in a vault. Set it to a full path or one starting ~/, then run this again" ;;
  1) git_ignore="${XDG_CONFIG_HOME:-$HOME/.config}/git/ignore" ;;
  *) die "git config failed, so this can't git-ignore $LINKED_MARK" ;;
esac
if ! grep -qxF "$LINKED_MARK" "$git_ignore" 2>/dev/null; then
  # A file tracked in a git repo, such as a dotfiles repo's shared ignore, is
  # changed there: an edit here would sit uncommitted in that repo. A link is
  # checked at its target, the file an append writes.
  real=$(realpath -e -- "$git_ignore" 2>/dev/null) || real=$git_ignore
  if git -C "$(dirname "$real")" ls-files --error-unmatch -- "$real" >/dev/null 2>&1; then
    die "$real is tracked in a git repo, so this doesn't change it. Add the line $LINKED_MARK to it there and commit it, then run this again"
  fi
  sep=
  if [ -s "$git_ignore" ] && [ -n "$(tail -c1 "$git_ignore")" ]; then sep=$'\n'; fi
  if ! mkdir -p "$(dirname "$git_ignore")" || ! printf '%s%s\n' "$sep" "$LINKED_MARK" >>"$git_ignore"; then
    die "Can't write $git_ignore, so git doesn't ignore $LINKED_MARK. Add that line to it by hand, then run this again"
  fi
  echo "==> git ignores $LINKED_MARK for the box user ($git_ignore), so a vault put on GitHub doesn't carry it"
fi

# A folder in REPOS whose sync is still set up, such as a vault moved from
# VAULTS without unlinking it, has git and Obsidian Sync both writing to it.
# Ahead of the empty-VAULTS exit and of anything that links, marks or restarts.
load_synced_dirs
in_repos=
for dir in ${SYNCED_DIRS[@]+"${SYNCED_DIRS[@]}"}; do
  in_list "$dir" ${REPO_DIRS[@]+"${REPO_DIRS[@]}"} || continue
  folder=$(printf '%q' "$WORKSPACE/$dir")
  echo "!! $dir: Obsidian Sync is still set up for $folder, which is in REPOS, so git and Obsidian Sync both write to it." >&2
  echo "   Stop its sync: systemctl --user disable --now obsidian-sync@$dir.service" >&2
  echo "   Then unlink it: ob sync-unlink --path $folder" >&2
  in_repos=1
done
[ -z "$in_repos" ] || die "Do this for every folder named above, then run this again."

if [ ${#VAULT_DIRS[@]} -eq 0 ]; then
  echo "==> VAULTS is empty: no vaults to sync"
  note_stray_units
  exit 0
fi

# The installed unit records whether this box's linked folders were marked:
# the run that installs its check for LINKED_MARK marks them first, and no
# later run does. So only a unit that provably doesn't exist, or a readable one
# with no check, lets this run mark them, and one it can't read stops it.
guarded=
case $(key_file_state "$UNIT_FILE") in
  absent) ;;
  present) if grep -q '^ExecCondition=' "$UNIT_FILE"; then guarded=1; fi ;;
  *) die "Can't read $UNIT_FILE, so this can't tell whether it checks for $LINKED_MARK" ;;
esac

[ "$(loginctl show-user "$BOX_USER" --property=Linger --value 2>/dev/null)" = yes ] ||
  die "lingering is off for $BOX_USER, so the syncs would stop at logout. Run 01-base.sh as root, which turns it on."

ob_is_pinned() { [ "$(ob --version 2>/dev/null || true)" = "$OBSIDIAN_HEADLESS_VERSION" ]; }
if ! ob_is_pinned; then
  require_on_path npm "$HOME/.nvm/nvm.sh" "nvm is installed in ~/.nvm"
  # A running sync keeps the client it started with.
  rm -rf "$STARTED"
  echo "==> Installing obsidian-headless $OBSIDIAN_HEADLESS_VERSION"
  npm install -g "obsidian-headless@$OBSIDIAN_HEADLESS_VERSION"
  hash -r
  ob_is_pinned || die "ob --version doesn't print $OBSIDIAN_HEADLESS_VERSION after the install. Check npm's output above"
fi

# The first line of the recovery for a linked folder that can't be synced.
first_stop() { # dir
  echo "   First stop its sync: systemctl --user disable --now obsidian-sync@$1.service"
}
# The recovery for a linked folder gone missing, which the stop below and the
# down report share.
missing_recovery() { # dir, then any lines in place of the put-back line
  first_stop "$1"
  if [ $# -gt 1 ]; then
    printf '%s\n' "${@:2}"
  else
    echo "   Then put the whole folder back, every note and attachment, or unlink it, and the next run links a new folder and downloads the notes: ob sync-unlink --path $(printf '%q' "$WORKSPACE/$1")"
  fi
  echo "   A download brings back only what the remote vault still has. Notes a sync already deleted come back from Obsidian Sync's version history or the owner's own copy (README, \"Obsidian vaults\")."
}

# ob keeps a link and its sync state outside the folder, so any folder at a
# linked vault's path syncs as that vault, and the notes missing from it are
# deleted from the remote vault. A folder recreated there lacks LINKED_MARK, so
# the unit starts no sync in it and, once the unit checks for it, this stops on
# it as on a missing one. This reads local config only, so it needs no sign-in.
# Every such vault is named in one run, because the next run starts every
# vault's sync.
local_links=$(ob sync-list-local --json) || die "ob sync-list-local failed (its message is above)"
unsafe=
# The dirs linked before this run whose folder is there and passes this check.
linked_dirs=()
for dir in "${VAULT_DIRS[@]}"; do
  folder="$WORKSPACE/$dir"
  is_linked=$(jq --arg p "$folder" 'any(.vaults[]; .path == $p)' <<<"$local_links")
  [ "$is_linked" = true ] || continue
  if [ ! -d "$folder" ]; then
    echo "!! $dir: $folder is missing, but it is still linked to an Obsidian Sync vault. A sync that starts on an empty or part-filled folder there deletes the missing notes and attachments from Obsidian on every device." >&2
    missing_recovery "$dir" >&2
  elif [ -n "$guarded" ] && [ ! -e "$folder/$LINKED_MARK" ]; then
    echo "!! $dir: $folder is linked to an Obsidian Sync vault, but it has no $LINKED_MARK, the file this script writes when it links a folder. It may be a folder recreated in the vault's place, and a sync that starts on part of the notes deletes the rest from Obsidian on every device." >&2
    first_stop "$dir" >&2
    echo "   If every note and attachment is in it, mark it: touch $(printf '%q' "$folder")/$LINKED_MARK" >&2
    echo "   Otherwise move it aside and unlink it, and the next run links a new folder and downloads the notes: ob sync-unlink --path $(printf '%q' "$folder")" >&2
  else
    linked_dirs+=("$dir")
    continue
  fi
  unsafe=1
done
[ -z "$unsafe" ] || die "Do this for every vault named above, then run this again."

login_step="Owner's step: run ob login in a box-user session on their own laptop (ssh $BOX_USER@<box name>),
   with the screen share paused, and type the Obsidian email, password and any 2FA code it asks for.
   Then run this again."
# ob login checks a stored sign-in before it asks for anything, and stops if
# Obsidian refuses it.
refused_step="After a refusal, the owner runs ob logout first, then ob login. If Obsidian couldn't be reached, run this again once the box is online.
   $login_step"
if [ -n "$session_token" ]; then
  env_note="OBSIDIAN_AUTH_TOKEN is set in this session, and ob login and ob logout would use it in place of the stored sign-in
   the syncs need. Unset it first, and take it out of any login file that sets it."
  login_step="$env_note
   $login_step"
  refused_step="$env_note
   $refused_step"
fi

# Exits 2 with no stored sign-in. Lists the vaults over the network, so a
# stored sign-in Obsidian refuses fails here too. ob's own message goes to the
# terminal: it holds no credential.
rc=0
remote=$(ob sync-list-remote --json) || rc=$?
case $rc in
  0) ;;
  2) die "Obsidian is not signed in on this box. $login_step" ;;
  *) die "Obsidian refused the stored sign-in, or couldn't be reached (ob's message is above). $refused_step" ;;
esac
# The vaults the account owns and those shared with it, as one list.
all_vaults=$(jq -ce '[.vaults[] | .whose = "yours"] + [(.shared // [])[] | .whose = "shared with you"]' <<<"$remote" 2>/dev/null) ||
  die "ob sync-list-remote --json printed something that isn't its vault list"

# Each VAULTS entry's remote part, as an ID first, else as the one vault of
# that name.
VAULT_IDS=()
VAULT_NAMES=()
for i in "${!VAULT_DIRS[@]}"; do
  dir=${VAULT_DIRS[$i]}
  want=${VAULT_REMOTES[$i]}
  matches=$(jq -r --arg w "$want" '
    . as $all
    | ([$all[] | select(.id == $w)] | if length > 0 then . else [$all[] | select(.name == $w)] end)
    | .[] | "\(.id)\t\(.name)"' <<<"$all_vaults")
  if [ -z "$matches" ]; then
    echo "!! VAULTS entry for $dir: no remote vault in this Obsidian account has the ID or name '$want'. Its vaults:" >&2
    jq -r '.[] | "!!   \(.name)"' <<<"$all_vaults" >&2
    die "Fix the name in VAULTS, then run this again."
  fi
  if [ "$(wc -l <<<"$matches")" -gt 1 ]; then
    echo "!! VAULTS entry for $dir: '$want' names more than one remote vault:" >&2
    jq -r --arg w "$want" '.[] | select(.name == $w) | "!!   \(.id)  (\(.whose), region \(.region))"' <<<"$all_vaults" >&2
    die "Put the ID of the one to sync in VAULTS in place of the name, then run this again."
  fi
  VAULT_IDS+=("${matches%%$'\t'*}")
  VAULT_NAMES+=("${matches#*$'\t'}")
done

# ob keeps one link per remote vault, so linking a vault that is linked
# elsewhere would move the link and leave the other folder's sync failing.
free_lines() { # the folder to free
  local d
  d=$(basename "$1")
  if [ "$(dirname "$1")" = "$WORKSPACE" ] && [[ $d =~ ^[A-Za-z0-9._-]+$ && $d != *..* ]]; then
    echo "     systemctl --user disable --now obsidian-sync@$d.service"
  fi
  echo "     ob sync-unlink --path $(printf '%q' "$1")"
}
# Unlinking leaves a folder's notes where they are. The fix this names is a
# new, empty folder rather than moving notes, so nothing ends up inside another
# synced folder or under a running Remote Control session.
merge_warning() { # the folder to free, which holds another vault's notes
  local i
  for i in "${!VAULT_DIRS[@]}"; do
    if [ "$1" = "$WORKSPACE/${VAULT_DIRS[$i]}" ]; then
      echo "   Freed, it still holds that vault's notes, and VAULTS names it for ${VAULT_NAMES[$i]}, so the next run links it there and merges those notes in."
      echo "   To keep them apart, give ${VAULT_NAMES[$i]} a new local dir in VAULTS, which starts empty."
    fi
  done
}
# Before the link checks, which would otherwise send the owner to unlink a
# folder that is only one of two entries for the same vault.
for i in "${!VAULT_DIRS[@]}"; do
  for ((j = 0; j < i; j++)); do
    [ "${VAULT_IDS[$j]}" = "${VAULT_IDS[$i]}" ] || continue
    echo "!! VAULTS entries ${VAULT_DIRS[$j]} and ${VAULT_DIRS[$i]} both name the remote vault ${VAULT_NAMES[$i]} (${VAULT_IDS[$i]}), and a remote vault syncs to one folder." >&2
    echo "   Keep one of them in VAULTS." >&2
    linked=$(jq -r --arg id "${VAULT_IDS[$i]}" '.vaults[] | select(.id == $id) | .path' <<<"$local_links")
    if [ -n "$linked" ]; then
      echo "   It is linked to $linked now. If that is the one you drop, free it with:" >&2
      free_lines "$linked" >&2
    fi
    die "Then run this again."
  done
done
for i in "${!VAULT_DIRS[@]}"; do
  dir=${VAULT_DIRS[$i]}
  id=${VAULT_IDS[$i]}
  name=${VAULT_NAMES[$i]}
  elsewhere=$(jq -r --arg id "$id" --arg p "$WORKSPACE/$dir" '.vaults[] | select(.id == $id and .path != $p) | .path' <<<"$local_links")
  if [ -n "$elsewhere" ]; then
    echo "!! The remote vault $name ($id) is already linked to $elsewhere, not $WORKSPACE/$dir. To free it:" >&2
    free_lines "$elsewhere" >&2
    merge_warning "$elsewhere" >&2
    die "Then run this again."
  fi
  other=$(jq -r --arg id "$id" --arg p "$WORKSPACE/$dir" '.vaults[] | select(.path == $p and .id != $id) | .id' <<<"$local_links" | head -1)
  if [ -n "$other" ]; then
    other_name=$(jq -r --arg id "$other" '.[] | select(.id == $id) | .name' <<<"$all_vaults" | head -1)
    echo "!! $WORKSPACE/$dir is linked to the remote vault ${other_name:-(not in this account)} ($other), not $name ($id)." >&2
    echo "   This script never unlinks a folder. To link it to $name instead, free it:" >&2
    free_lines "$WORKSPACE/$dir" >&2
    merge_warning "$WORKSPACE/$dir" >&2
    die "Then run this again."
  fi
done

mkdir -p "$STARTED"
for i in "${!VAULT_DIRS[@]}"; do
  dir=${VAULT_DIRS[$i]}
  id=${VAULT_IDS[$i]}
  if [ -n "$(jq -r --arg id "$id" --arg p "$WORKSPACE/$dir" '.vaults[] | select(.id == $id and .path == $p) | .id' <<<"$local_links")" ]; then
    echo "==> $dir: linked to ${VAULT_NAMES[$i]}"
    continue
  fi
  echo "==> $dir: linking to ${VAULT_NAMES[$i]} ($id)"
  echo "    An end-to-end encrypted vault asks for its encryption password now. The owner types it, with the screen share paused."
  # A sync running on an earlier link of this folder has to restart.
  rm -f "$STARTED/$dir.started"
  # In the foreground on this terminal, so ob asks for the password itself.
  ob sync-setup --vault "$id" --path "$WORKSPACE/$dir" --device-name "Cloud box" ||
    die "ob sync-setup for $dir failed (its message is above). Run this again to retry"
  : >"$WORKSPACE/$dir/$LINKED_MARK"
done

note_stray_units
# A sync for a folder not in VAULTS acts only on a folder with a plain name,
# as the box skill's steps make them, that is there.
stray_folder() { # dir
  [[ $1 =~ ^[A-Za-z0-9._-]+$ && $1 != . && $1 != *..* ]] && [ -d "$WORKSPACE/$1" ]
}

mkdir -p "$UNITS"
# bash -lc, because nvm's Node reaches PATH only through ~/.profile. A login
# file could also export OBSIDIAN_AUTH_TOKEN, so the unit clears it and uses
# the stored sign-in this script checked. WorkingDirectory stops a start in a
# missing folder: ob would recreate it, read it as every note deleted, and
# delete them from the remote vault. A start also needs LINKED_MARK in the
# folder, which this script writes when it links one, so a folder recreated at
# that path, empty or part-filled, doesn't start a sync on part of the vault.
# A start on a missing or unmarked folder is skipped and leaves the unit
# inactive, with nothing retrying it. Exit 200 is systemd's own status for a
# failed chdir, so a folder that goes missing between the check and the start
# also leaves the unit down.
unit_text=$(
  cat <<'UNIT'
[Unit]
Description=Obsidian Sync for ~/Workspace/%i
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=%h/Workspace/%i
ExecCondition=/usr/bin/test -e %h/Workspace/%i/.obsidian-sync-linked
ExecStart=/bin/bash -lc 'unset OBSIDIAN_AUTH_TOKEN; exec ob sync --continuous --path %h/Workspace/%i'
Restart=always
RestartPreventExitStatus=200
RestartSec=30

[Install]
WantedBy=default.target
UNIT
)
if [ "$(cat "$UNIT_FILE" 2>/dev/null)" != "$unit_text" ]; then
  # The run that installs the check marks every folder already linked, so
  # each sync starts as it did before. No later run marks one: that would pass
  # a folder recreated since.
  if [ -z "$guarded" ]; then
    marking=(${linked_dirs[@]+"${linked_dirs[@]}"})
    # A folder in REPOS gets past the REPOS stop only with its sync stopped,
    # and holds a clone: marked, it would sync if the unit started again.
    for dir in ${STRAY_DIRS[@]+"${STRAY_DIRS[@]}"}; do
      if stray_folder "$dir" && ! in_list "$dir" ${REPO_DIRS[@]+"${REPO_DIRS[@]}"}; then marking+=("$dir"); fi
    done
    for dir in ${marking[@]+"${marking[@]}"}; do
      [ ! -e "$WORKSPACE/$dir/$LINKED_MARK" ] || continue
      : >"$WORKSPACE/$dir/$LINKED_MARK"
      echo "==> $dir: marked as linked ($LINKED_MARK)"
    done
  fi
  rm -rf "$STARTED"
  # Written whole, then moved into place: a unit cut short would read as one
  # that doesn't check for LINKED_MARK.
  printf '%s\n' "$unit_text" >"$UNIT_FILE.new"
  mv "$UNIT_FILE.new" "$UNIT_FILE"
  systemctl --user daemon-reload
fi

# A running sync keeps the sign-in it started with, and retries one Obsidian
# refuses without exiting, so a new sign-in reaches it only through a restart.
# The file's time, never its content.
signed_in_at=$(stat -c %Y "${XDG_CONFIG_HOME:-$HOME/.config}/obsidian-headless/auth_token" 2>/dev/null || echo 0)
started_after_sign_in() { # unit
  local since
  # Called under !, which turns off set -e here.
  since=$(systemctl --user show -p ActiveEnterTimestamp --value --timestamp=unix "$1") || exit
  since=${since#@}
  [[ $since =~ ^[0-9]+$ ]] || since=0
  # Both times are whole seconds, so a start in the same second as the
  # sign-in counts as before it.
  [ "$since" -gt "$signed_in_at" ]
}

mkdir -p "$STARTED"
started=
for dir in "${VAULT_DIRS[@]}"; do
  unit="obsidian-sync@$dir.service"
  stamp="$STARTED/$dir.started"
  systemctl --user enable --quiet "$unit"
  why=
  if [ "$(cat "$stamp" 2>/dev/null)" != "$OBSIDIAN_HEADLESS_VERSION" ]; then
    why="it is new, or its link, the client or the unit file changed"
  elif ! systemctl --user is-active --quiet "$unit"; then
    why="it wasn't running"
  elif ! started_after_sign_in "$unit"; then
    why="the owner signed in to Obsidian since it started"
  fi
  if [ -z "$why" ]; then
    echo "==> $dir: running, unchanged"
    continue
  fi
  echo "==> $dir: (re)starting its sync – $why"
  systemctl --user restart "$unit"
  printf '%s\n' "$OBSIDIAN_HEADLESS_VERSION" >"$stamp"
  started=1
done

# A sync for a folder not in VAULTS, such as one a session added with the box
# skill's steps, restarts for the same reasons, but its link isn't this
# script's to track. Only a running one is restarted: one the owner stopped
# stays stopped, and none is ever enabled or started.
restarted_strays=()
for dir in ${STRAY_DIRS[@]+"${STRAY_DIRS[@]}"}; do
  stray_folder "$dir" || continue
  unit="obsidian-sync@$dir.service"
  systemctl --user is-active --quiet "$unit" || continue
  stamp="$STARTED/$dir.started"
  if [ "$(cat "$stamp" 2>/dev/null)" != "$OBSIDIAN_HEADLESS_VERSION" ]; then
    why="it is new, or the client or the unit file changed"
  elif ! started_after_sign_in "$unit"; then
    why="the owner signed in to Obsidian since it started"
  else
    continue
  fi
  echo "==> $dir (not in VAULTS): (re)starting its sync – $why"
  systemctl --user restart "$unit"
  printf '%s\n' "$OBSIDIAN_HEADLESS_VERSION" >"$stamp"
  restarted_strays+=("$dir")
  started=1
done

if [ -n "$started" ]; then
  echo "==> Waiting ${SETTLE_SECONDS}s, then checking each sync stayed up"
  sleep "$SETTLE_SECONDS"
fi

# The lines that relink a folder not in VAULTS, which a run never links, so
# the owner does. ob takes a link's ID from its config folder's name, which can
# be anything, newlines included, and the owner pastes these lines.
relink_lines() { # dir
  local id
  id=$(jq -r --arg p "$WORKSPACE/$1" 'first(.vaults[] | select(.path == $p)) | .id | select(test("\\A[A-Za-z0-9._-]+\\z"))' <<<"$local_links")
  echo "     ob sync-unlink --path $WORKSPACE/$1"
  echo "     ob sync-setup --vault \"${id:-<ID>}\" --path $WORKSPACE/$1 --device-name \"Cloud box\""
  [ -n "$id" ] || echo "   ob sync-list-remote lists the vault IDs."
}

down=0
checked=("${VAULT_DIRS[@]}" ${restarted_strays[@]+"${restarted_strays[@]}"})
for i in "${!checked[@]}"; do
  dir=${checked[$i]}
  unit="obsidian-sync@$dir.service"
  # A folder not in VAULTS has no remote vault name here. A later run restarts
  # and checks its sync only while it is running, so a down one's report names
  # no rerun outside the sign-in steps, which the syncs in VAULTS need.
  if [ "$i" -lt ${#VAULT_DIRS[@]} ]; then
    up="${VAULT_NAMES[$i]}, active"
    vault_gone="The remote vault ${VAULT_NAMES[$i]} was deleted or renamed in Obsidian Sync. Fix its entry in VAULTS, then run this again."
    rerun=", then run this again"
    retry=
  else
    up=active
    vault_gone="The remote vault linked at $WORKSPACE/$dir was deleted or renamed in Obsidian Sync."
    rerun=
    retry="   $dir isn't in VAULTS, so running this again skips it while it is down. Its sync retries every 30 seconds, so it comes back by itself once the cause is fixed. Check with: systemctl --user status $unit"
  fi
  if systemctl --user is-active --quiet "$unit"; then
    echo "    $dir ($WORKSPACE/$dir): $up"
    continue
  fi
  down=1
  # Its latest start only: an earlier start's cause may no longer hold.
  log=$(journalctl --user -u "$unit" -I -n 30 --no-pager -o cat 2>/dev/null || true)
  echo "!! $dir: not active" >&2
  # The latest line that names a cause. ob reports the subscription and a
  # deleted vault through its sign-in error, "Failed to authenticate: <reason>",
  # so those are matched first.
  cause=$(grep -E "subscription to Obsidian Sync has expired|no longer exists|Vault not found|Encryption key not found|Another sync instance|No account logged in|Failed to authenticate|Skipped due to 'exec-condition'" <<<"$log" | tail -1 || true)
  case $cause in
    *"subscription to Obsidian Sync has expired"*)
      echo "   Owner's step: the Obsidian Sync subscription has expired. Renew it in Obsidian's account settings$rerun." >&2
      ;;
    *"no longer exists"* | *"Vault not found"*)
      echo "   $vault_gone" >&2
      # Retrying never brings back a deleted remote vault, and the note above
      # names how to remove a sync not in VAULTS.
      retry=
      ;;
    *"Encryption key not found"*)
      if [ -n "$rerun" ]; then
        echo "   The vault's stored encryption key is missing. Unlink it, then run this again and the owner types the encryption password:" >&2
        echo "     ob sync-unlink --path $WORKSPACE/$dir" >&2
      else
        echo "   The vault's stored encryption key is missing. The owner relinks it in their own box-user session and types the encryption password when asked (the box skill's \"A new Obsidian vault\", step 2):" >&2
        relink_lines "$dir" >&2
      fi
      ;;
    *"Another sync instance"*)
      echo "   Another ob sync is running for this vault. Find it with: pgrep -af 'ob sync'" >&2
      ;;
    *"No account logged in"* | *"Failed to authenticate"*)
      echo "   Obsidian is signed out, or refused the stored sign-in. $refused_step" >&2
      ;;
    *"Skipped due to 'exec-condition'"*)
      # Logged for a folder with no LINKED_MARK, and for a missing one, whose
      # chdir fails inside the condition. This run checked each folder was
      # there before starting it, so a missing one went during the settle
      # wait, and a touch there would fail. A later run skips a sync not in
      # VAULTS while it is down, so its report names a way to relink it.
      if [ ! -d "$WORKSPACE/$dir" ]; then
        echo "   Its start was skipped: $WORKSPACE/$dir is missing. A sync that starts on an empty or part-filled folder there deletes the missing notes and attachments from Obsidian on every device." >&2
        if [ -n "$rerun" ]; then
          missing_recovery "$dir" >&2
        else
          missing_recovery "$dir" \
            "   Then put the whole folder back, every note and attachment, and start it again: systemctl --user enable --now $unit" \
            "   Or relink it in the owner's own box-user session, which downloads the notes into a new folder, then mark it and start it (the box skill's \"A new Obsidian vault\", steps 2 and 3):" \
            "$(relink_lines "$dir")" >&2
        fi
      else
        echo "   Its start was skipped: $WORKSPACE/$dir has no $LINKED_MARK, so it may not be the folder that was linked. If every note and attachment is there: touch $(printf '%q' "$WORKSPACE/$dir")/$LINKED_MARK${rerun:-", then: systemctl --user restart $unit"}" >&2
        if [ -z "$rerun" ]; then
          echo "   Otherwise move it aside and relink it in the owner's own box-user session, which downloads the notes into a new folder, then mark it and start it (the box skill's \"A new Obsidian vault\", steps 2 and 3):" >&2
          relink_lines "$dir" >&2
        fi
      fi
      # A skipped start doesn't retry.
      retry=
      ;;
    *)
      echo "   The last lines of its journal:" >&2
      printf '%s\n' "$log" | sed 's/^/     /' >&2
      echo "   Then: ob sync-status --path $WORKSPACE/$dir" >&2
      ;;
  esac
  [ -z "$retry" ] || echo "$retry" >&2
done
[ "$down" -eq 0 ] || exit 1

echo
echo "Obsidian Sync carries no file or folder whose name starts with a dot, so a vault's"
echo ".obsidian settings stay where they are unless ob sync-config turns them on."
echo "Copy each vault's .claude folder once, from the owner's laptop (README, step 5)."
echo "scp -r follows symlinks and copies hard-linked files, so first run this there,"
echo "and copy the folder only if it prints nothing:"
echo '  find <vault on the laptop>/.claude \( -type l -o -type f -links +1 \)'
echo "Then:"
for dir in "${VAULT_DIRS[@]}"; do
  echo "  scp -r <vault on the laptop>/.claude $BOX_USER@<box name>:Workspace/$dir/"
done
echo "Watch a sync: journalctl --user -u obsidian-sync@<dir>.service -f"
