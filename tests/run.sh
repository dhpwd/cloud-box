#!/usr/bin/env bash
# Tests for the scripts' checks, the laptop script's selection, the ending of
# idle sessions and the key and lockdown handling. Needs no root and no network,
# and is safe on a live box: every script runs under env -i with HOME and TMPDIR
# in a temporary directory, no session sockets, and a stub directory first on
# PATH that holds every command a script under test could use to change a host.
# kill is part of bash, so a script that uses it is given only processes these
# tests started. The temporary directory is removed at the end.
#
#   tests/run.sh

# Stub bodies and bash -c scripts are single-quoted on purpose: they expand
# when they run, not here.
# shellcheck disable=SC2016
set -euo pipefail
trap 'echo "tests/run.sh stopped at line $LINENO" >&2' ERR

REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
STUBS="$T/stubs"
LOG="$T/calls.log"
mkdir -p "$STUBS" "$T/tmp" "$T/keys" "$T/sshd/d"

pass=0
fail=0
ok() {
  pass=$((pass + 1))
  echo "ok   $1"
}
bad() {
  fail=$((fail + 1))
  echo "FAIL $1"
  [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/     | /'
}

# ---- stubs -------------------------------------------------------------------

stub() {
  printf '#!/bin/bash\necho "%s $*" >>"$STUB_LOG"\n%s\n' "$1" "${2:-exit 0}" >"$STUBS/$1"
  chmod +x "$STUBS/$1"
}

for c in apt apt-get pre-commit scp logger hostnamectl; do stub "$c"; done
stub journalctl 'printf "%s\n" "${STUB_JOURNAL:-}"'
# An install of obsidian-headless leaves the ob stub reporting its version.
stub npm 'case "$1 $2" in
  "install -g") mkdir -p "$STUB_DIR/ob"; echo "${3#obsidian-headless@}" >"$STUB_DIR/ob/version" ;;
  "config get") case "${STUB_NPM_REPLACE:-npmjs}" in fails) echo "{ error }"; exit 1 ;; blank) echo ;; *) echo "${STUB_NPM_REPLACE:-npmjs}" ;; esac ;;
  "install-scripts ls") printf "%s\n" "${STUB_NPM_SCRIPTS:-{\"allowScripts\": []\}}" ;;
esac'
# Obsidian's headless client. Remote vaults come from $STUB_DIR/ob-remote.json,
# and each link sync-setup makes is a file in $STUB_DIR/ob/links named by the
# vault ID, holding the folder. sync-setup reads an encryption password from
# its standard input, as the real one prompts for it, and stores a key made
# from it where the real one does. With STUB_OB_SETUP_FAIL, it makes the folder
# and then fails.
stub ob 'st="$STUB_DIR/ob"; mkdir -p "$st/links"
case $1 in
  --version) if [ -f "$st/version" ]; then cat "$st/version"; else echo "ob: command not found" >&2; exit 127; fi ;;
  sync-list-remote)
    # Signed in through the stored token or, ahead of it, OBSIDIAN_AUTH_TOKEN.
    if [ -z "${OBSIDIAN_AUTH_TOKEN:-}" ] && [ ! -f "$HOME/.config/obsidian-headless/auth_token" ]; then
      echo "No account logged in. Run \"ob login\" first." >&2; exit 2
    fi
    [ -z "${STUB_OB_REFUSED:-}" ] || { echo "Failed to list vaults: Error: HTTP Error 401" >&2; exit 1; }
    cat "$STUB_DIR/ob-remote.json" ;;
  sync-list-local)
    for f in "$st"/links/*; do
      [ -f "$f" ] || continue
      jq -n --arg id "${f##*/}" --arg path "$(cat "$f")" "{id: \$id, path: \$path, host: \"sync-1.obsidian.md\"}"
    done | jq -cs "{vaults: .}" ;;
  sync-setup)
    shift; id=; path=
    while [ $# -gt 0 ]; do case $1 in --vault) id=$2; shift 2 ;; --path) path=$2; shift 2 ;; *) shift ;; esac; done
    read -r pw || pw=
    mkdir -p "$path" "$HOME/.config/obsidian-headless/sync/$id"
    [ -z "${STUB_OB_SETUP_FAIL:-}" ] || { echo "Failed to set up sync: HTTP Error 500" >&2; exit 1; }
    printf "{\"encryptionKey\": \"key-of-%s\"}\n" "$pw" >"$HOME/.config/obsidian-headless/sync/$id/config.json"
    printf "%s" "$path" >"$st/links/$id" ;;
esac'
# As pnpm 12 does, the modules folder comes from pnpm-workspace.yaml's
# modulesDir, as written, and modules-dir in .npmrc is ignored. With
# STUB_PNPM_PURGE, node_modules was made by another version, which pnpm won't
# rebuild without a terminal to ask in unless it is told not to ask. With
# STUB_PNPM_NESTED, a pnpm that a postinstall script runs prints its skipped
# builds before the install itself fails: with pnpm 12's code, an older
# pnpm's ELIFECYCLE (between thin spaces, as pnpm 9 prints it), or killed
# with no code.
stub pnpm 'm=$(sed -n "s/^modulesDir:[[:space:]]*//p" pnpm-workspace.yaml 2>/dev/null)
if [ "$1 $2 $3" = "config get modules-dir" ]; then [ -z "${STUB_PNPM_CONFIG_FAIL:-}" ] || exit 1; echo "${m:-undefined}"; exit 0; fi
[ "$1" = install ] || exit 0
if [ -n "${STUB_PNPM_PURGE:-}" ] && [[ " $* " != *" --config.confirmModulesPurge=false "* ]]; then
  echo "ERR_PNPM_ABORTED_REMOVE_MODULES_DIR_NO_TTY"
  exit 1
fi
[ -z "${STUB_PNPM_FAIL:-}" ] || exit 1
[ -z "${STUB_PNPM_NOOP:-}" ] || { echo "Already up to date"; exit 0; }
[ -z "${STUB_PNPM_IGNORED_AGAIN:-}" ] || { echo "Error: ERR_PNPM_IGNORED_BUILDS"; exit 1; }
m=${m:-node_modules}
mkdir -p "$m"
if [ -n "${STUB_PNPM_NESTED:-}" ]; then
  echo "{}" >"$m/.modules.yaml"
  echo ". postinstall: Error: ERR_PNPM_IGNORED_BUILDS"
  case $STUB_PNPM_NESTED in
    elifecycle) printf "\xe2\x80\x89ELIFECYCLE\xe2\x80\x89 Command failed with exit code 1.\n" ;;
    killed) exit 137 ;;
    *) echo "Error: ERR_PNPM_EXECUTOR_LIFECYCLE_SCRIPT_FAILED" ;;
  esac
  exit 1
fi
if [ -n "${STUB_PNPM_YAML:-}" ]; then
  printf "layoutVersion: 5\nignoredBuilds:\n  - %s\nincluded:\n  dependencies: true\n" "$STUB_PNPM_YAML" >"$m/.modules.yaml"
  exit 0
fi
if [ -n "${STUB_PNPM_YAML_FLOW:-}" ]; then
  printf "layoutVersion: 5\nignoredBuilds: [%s]\n" "$STUB_PNPM_YAML_FLOW" >"$m/.modules.yaml"
  exit 0
fi
if [ -n "${STUB_PNPM_IGNORED:-}" ]; then
  jq -n --arg s "$STUB_PNPM_IGNORED" "{ignoredBuilds: (\$s | split(\" \"))}" >"$m/.modules.yaml"
  if [ -n "${STUB_PNPM_HOOKFAIL:-}" ]; then echo " ELIFECYCLE  Command failed: postinstall"; exit 1; fi
  echo "Error: ERR_PNPM_IGNORED_BUILDS"
  echo "  ╰─▶ Ignored build scripts: $STUB_PNPM_IGNORED"
  exit 1
fi
echo "{}" >"$m/.modules.yaml"'
stub bun 'case "$1 $2" in
  "pm untrusted") printf "%s\n" "${STUB_BUN_UNTRUSTED:-}" ;;
  "install --frozen-lockfile") exit "${STUB_BUN_INSTALL:-0}" ;;
esac'
stub npx 'case "$*" in
  *pnpm@*" install "* | *pnpm@*" config get "*) shift 2; exec pnpm "$@" ;;
  *bun@*" pm untrusted"*) printf "%s\n" "${STUB_BUN_UNTRUSTED:-}"; exit 0 ;;
esac
exit "${STUB_NPX_INSTALL:-0}"'
printf '#!/bin/bash\n[ "$*" != "-w 60 8" ] || touch "$STUB_DIR/keys-lock-tried"\nexec /usr/bin/flock "$@"\n' >"$STUBS/flock"
chmod +x "$STUBS/flock"
stub ufw 'case "$1 $2" in "--force reset")
  if [ -n "${STUB_UFW_SLOW:-}" ]; then (sleep 3; echo "ufw helper wrote rules late" >>"$STUB_LOG") & wait; fi ;;
  "--force disable") exit "${STUB_UFW_DISABLE:-0}" ;;
esac'
for c in sudo dpkg adduser useradd usermod gpasswd passwd locale-gen update-locale; do
  stub "$c" 'echo "stub: $0 must not run in tests" >&2; exit 1'
done
# Resolves only the hosts in STUB_RESOLVES. Looking up an account would find
# this machine's own, so that is refused.
stub getent '[ "$1" = hosts ] || { echo "stub: $0 $1 must not run in tests" >&2; exit 1; }
case " ${STUB_RESOLVES:-} " in *" $2 "*) echo "10.0.0.5 $2" ;; *) exit 2 ;; esac'
stub uv 'case $1 in tool) exit 0 ;; esac'
stub tmux 'case $1 in -V) echo "tmux 3.7" ;; esac'
# Serves laptop/push.sh from the commit a raw.githubusercontent.com URL names,
# as GitHub would, and refuses anything else. With STUB_CURL_FAIL it writes the
# file and then fails, as a transfer cut off part-way can.
stub curl 'out=; url=
while [ $# -gt 0 ]; do case $1 in -o) out=$2; shift 2 ;; -*) shift ;; *) url=$1; shift ;; esac; done
case $url in
  https://raw.githubusercontent.com/*/laptop/push.sh) sha=${url%/laptop/push.sh}; git -C "$STUB_REPO" show "${sha##*/}:laptop/push.sh" >"$out" ;;
  *) echo "stub: unexpected curl $url" >&2; exit 1 ;;
esac
[ -z "${STUB_CURL_FAIL:-}" ] || exit 22'
stub nft 'echo "table inet filter { chain input { policy drop; } }"'
stub iptables 'echo "-P INPUT DROP"'
stub ip6tables 'echo "-P INPUT DROP"'
stub id 'case $1 in -u) echo "${STUB_UID:-1000}" ;; -un) echo "${STUB_USER:-agent}" ;; *) exec /usr/bin/id "$@" ;; esac'
stub runuser 'while [ "$1" != -- ]; do shift; done; shift; exec "$@"'
stub loginctl 'echo "${STUB_LINGER:-yes}"'
# A unit started or restarted is active from then on, unless STUB_DOWN is set
# or $STUB_DIR/stays-down/<unit> exists, or, as systemd skips it, an
# obsidian-sync unit with an ExecCondition= line starts in a folder with no
# link file. A unit reports it became active at STUB_STARTED_AT, or now, and
# its own name as its main PID. Reading the start time of the unit named in
# STUB_SHOW_FAILS fails with status 4. Listing units fails with
# STUB_LIST_UNITS_FAIL set, and lists only those matching the pattern given.
stub systemctl 'u=${!#}
case " $* " in
  *" is-active "*) [ -z "${STUB_DOWN:-}" ] && { [ "${STUB_ACTIVE:-no}" = yes ] || [ -e "$STUB_DIR/active/$u" ]; } ;;
  *" start "* | *" restart "*) mkdir -p "$STUB_DIR/active"; rm -f "$STUB_DIR/active/$u"
    [ ! -e "$STUB_DIR/stays-down/$u" ] || exit 0
    case $u in obsidian-sync@*.service)
      d=${u#obsidian-sync@}
      if grep -q "^ExecCondition=" "$HOME/.config/systemd/user/obsidian-sync@.service" 2>/dev/null &&
        [ ! -e "$HOME/Workspace/${d%.service}/.obsidian-sync-linked" ]; then exit 0; fi ;;
    esac
    touch "$STUB_DIR/active/$u" ;;
  *" show "*ActiveEnterTimestamp*) [ "$u" != "${STUB_SHOW_FAILS:-}" ] || exit 4; echo "@${STUB_STARTED_AT:-$(date +%s)}" ;;
  *" show "*) echo "$u" ;;
  *list-units*)
    [ -z "${STUB_LIST_UNITS_FAIL:-}" ] || exit 1
    pat="*"
    for a in "$@"; do case $a in *@*) pat=$a ;; esac; done
    for e in ${STUB_RC_UNITS:-}; do
      case ${e%%:*} in $pat) ;; *) continue ;; esac
      case " $* " in *" --all "*) ;; *) [ "${e#*:}" = active ] || continue ;; esac
      echo "${e%%:*} loaded ${e#*:}"
    done ;;
esac'
# A process's arguments are $STUB_DIR/ps/<pid>, or STUB_PS_ARGS, and its
# parent is in <pid>.ppid, given only while the process runs. Once that has been
# given, the lines in <pid>.then there run, with $s set to its session file.
stub ps 'f="$STUB_DIR/ps/${!#}" s="$HOME/.claude/sessions/${!#}.json"
case " $* " in
  *" ppid= "*) kill -0 "${!#}" 2>/dev/null || exit 1
    cat "$f.ppid"
    [ ! -f "$f.then" ] || . "$f.then" ;;
  *" -ww "*) if [ -f "$f" ]; then cat "$f"; else printf "%s\n" "${STUB_PS_ARGS:-}"; fi ;;
  *) printf "%s\n" "${STUB_PS_ARGS:0:40}" ;;
esac'
# Put first on PATH for a 05-remote-control.sh run that waits for a start,
# which has no setting to shorten its wait.
mkdir -p "$T/nosleep"
STUBS="$T/nosleep" stub sleep
NO_SLEEP="PATH=$T/nosleep:$STUBS:/usr/bin:/bin:/usr/sbin:/sbin"
# Real git for everything but pull, which would reach a network or, from an
# empty .git, a repository above the temporary directory.
stub git 'case " $* " in
  *" pull "*) exit "${STUB_GIT_PULL:-0}" ;;
  *" remote get-url origin "*) echo "${STUB_ORIGIN:-https://github.com/example-org/cloud-box.git}"; exit 0 ;;
  *" status --porcelain "*) exit 0 ;;
  *" hash-object --no-filters laptop/push.sh "*) echo "${STUB_PUSH_DIFF:+changed-}blob"; exit 0 ;;
  *" rev-parse "*":laptop/push.sh "*) echo blob; exit 0 ;;
esac
exec /usr/bin/git "$@"'
stub tailscale 'case $1 in ip) echo 100.64.0.1 ;; status) echo "{\"Self\":{\"DNSName\":\"box.example.ts.net.\"}}" ;; esac'
stub sshd 'case $1 in -T) printf "passwordauthentication %s\nkbdinteractiveauthentication no\npermitrootlogin %s\nlistenaddress 100.64.0.1:22\nallowusers agent\n" "${STUB_SSHD_PASSWORD:-no}" "${STUB_SSHD_ROOT:-no}" ;; esac'
stub gh 'case "$1 $2" in
  "auth status") [ "${STUB_GH_AUTH:-in}" = in ] ;;
  "repo clone") mkdir -p "$4/.git" && touch "$4/package-lock.json" "$4/uv.lock" ;;
esac'
# Records each call: its arguments in <n>.args and its standard input in <n>.in.
stub ssh 'd="$STUB_DIR/ssh"; mkdir -p "$d"; n=$(ls "$d" | wc -l); printf "%s\n" "$*" >"$d/$n.args"; cat >"$d/$n.in"
case $* in *"${STUB_SSH_FAIL:-no call matches this}"*) exit 1 ;; esac
case $* in *IFS*read*) printf "%s\n" "${STUB_BOX_PRESENT:-}" | grep -Fx -f "$d/$n.in" || true ;; esac'
# Keeps registrations as files, one per server, and lists them the way the real
# `claude mcp list` does: with each server's URL or full command line.
stub claude 'reg="$STUB_DIR/claude-registry"; mkdir -p "$reg"
case "$1 $2" in
  "auth status")
    if [ "${STUB_CLAUDE_AUTH:-in}" = in ]; then echo "{\"loggedIn\": true}"; else echo "{\"loggedIn\": false}"; exit 1; fi ;;
  "mcp get") [ -f "$reg/$3" ] ;;
  "mcp add-json") [ ! -f "$reg/$5" ] || exit 1; cat >"$reg/$5" ;;
  "mcp remove") rm -f "$reg/$5" ;;
  "mcp list")
    [ -z "${STUB_MCP_LIST_FAIL:-}" ] || exit 1
    echo "Checking MCP server health..."
    for f in "$reg"/*; do
      [ -f "$f" ] || continue
      echo "$(basename "$f"): $(jq -r "if .url then .url else ([.command] + (.args // []) + ((.env // {}) | [.[]])) | join(\" \") end" "$f") - ✔ Connected"
    done
    echo "claude.ai Example: https://claude.ai/mcp?token=CLAUDEAIKEY444 - ! Needs authentication"
    echo "claude.ai Broken: https://claude.ai/b - ✘ Failed to connect: https://claude.ai/b?token=DIAGKEY666" ;;
esac'

# ---- fixtures ----------------------------------------------------------------

ssh-keygen -q -t ed25519 -N '' -C operator@test -f "$T/keys/operator"
ssh-keygen -q -t ed25519 -N '' -C someone-else -f "$T/keys/other"
OPKEY=$(cat "$T/keys/operator.pub")
OTHERKEY=$(cat "$T/keys/other.pub")
OTHER_FP=$(ssh-keygen -l -f "$T/keys/other.pub" | awk '{ print $2 }')
OP_FP=$(ssh-keygen -l -f "$T/keys/operator.pub" | awk '{ print $2 }')
OP_BLOB=$(awk '{ print $2 }' <<<"$OPKEY")
OTHER_BLOB=$(awk '{ print $2 }' <<<"$OTHERKEY")

# Runs a script with nothing from this shell's environment but what is listed,
# plus any NAME=value arguments given before the script.
run() {
  env -i HOME="$T/home" TMPDIR="$T/tmp" LANG=C.UTF-8 PATH="$STUBS:/usr/bin:/bin:/usr/sbin:/sbin" GIT_CONFIG_NOSYSTEM=1 \
    STUB_LOG="$LOG" STUB_DIR="$T" STUB_REPO="$REPO" BOX_ENV_FILE="$T/no-box.env" \
    CLOUD_BOX_STATE_DIR="$T/state" CLOUD_BOX_RUN_DIR="$T/run" \
    SSHD_CONFIG="$T/sshd/sshd_config" SSHD_CONFIG_D="$T/sshd/d" \
    ROOT_AUTHORIZED_KEYS="$T/keys/root_ak" USER_AUTHORIZED_KEYS="$T/keys/user_ak" \
    CLOUD_BOX_TRUSTED_DIR="$(dirname "$REPO")" \
    BOX_USER=agent OPERATOR_PUBKEY="$OPKEY" REPOS="app=example-org/app api=example-org/api-server" \
    "$@"
}

fresh_home() {
  rm -rf "${T:?}/home" "$T/ssh" "$T/claude-registry" "$T/active" "$T/stays-down" "$T/ps" "$T/ob"
  mkdir -p "$T/home"
  : >"$LOG"
}

# <dir> <command>…: prints a PATH with every command run() offers except
# these, which /usr/bin, /bin and the stubs would otherwise supply.
path_without() {
  local d=$1 c
  shift
  mkdir -p "$d/bin" "$d/stubs"
  ln -s /usr/bin/* "$d/bin/"
  [ /bin -ef /usr/bin ] || ln -sf /bin/* "$d/bin/"
  ln -s "$STUBS"/* "$d/stubs/"
  for c; do rm -f "$d/bin/$c" "$d/bin/$c"-* "$d/stubs/$c"; done
  echo "$d/stubs:$d/bin:/usr/sbin:/sbin"
}

# Paths outside the temporary directory that a script under test would write if
# its isolation failed.
REAL_HOME=$HOME
watched() {
  for p in "$REAL_HOME/.config/systemd/user/claude-rc@.service" "$REAL_HOME/.config/systemd/user/obsidian-sync@.service" \
    "$REAL_HOME/.config/systemd/user/claude-rc-idle.service" "$REAL_HOME/.config/systemd/user/claude-rc-idle.timer" \
    "$REAL_HOME/.tmux.conf" "$REAL_HOME/.claude/skills/cloud-box/SKILL.md" \
    /etc/cloud-box /run/cloud-box \
    /etc/ssh/sshd_config.d/00-cloud-box-key-only.conf; do
    if [ -e "$p" ]; then printf '%s %s\n' "$p" "$(sha256sum "$p" 2>/dev/null | cut -c1-16 || echo dir)"; else echo "$p absent"; fi
  done
}
BEFORE=$(watched)

# ---- inputs ------------------------------------------------------------------

expect_refusal() { # name, expected text, then NAME=value overrides and the script
  local name=$1 want=$2 out
  shift 2
  fresh_home
  if out=$(run "$@" 2>&1); then
    bad "$name: exited 0" "$out"
  elif [[ $out != *"$want"* ]]; then
    bad "$name: no '$want' in the output" "$out"
  else
    ok "$name"
  fi
}

for s in scripts/01-base.sh scripts/02-tailscale-lockdown.sh scripts/03-repos.sh scripts/04-connectors.sh \
  scripts/05-remote-control.sh scripts/06-handover.sh optional/terminal.sh optional/playwright-mcp.sh \
  optional/obsidian-sync.sh; do
  expect_refusal "missing BOX_USER stops $s" "BOX_USER is missing" BOX_USER= bash "$REPO/$s"
done
expect_refusal "missing OPERATOR_PUBKEY is named" "OPERATOR_PUBKEY is missing" OPERATOR_PUBKEY= bash "$REPO/scripts/03-repos.sh"
expect_refusal "REPOS and VAULTS both empty is refused" "REPOS and VAULTS are both empty" REPOS= VAULTS= bash "$REPO/scripts/03-repos.sh"
expect_refusal "the example's placeholder key is refused" "OPERATOR_PUBKEY is not a valid SSH public key" \
  OPERATOR_PUBKEY="ssh-ed25519 <the builder's public key> <comment>" bash "$REPO/scripts/01-base.sh"
expect_refusal "BOX_USER=root is refused" "BOX_USER=root" BOX_USER=root bash "$REPO/scripts/01-base.sh"
expect_refusal "an empty local directory is refused" "the local directory is empty" REPOS="=org/app" bash "$REPO/scripts/03-repos.sh"
expect_refusal "a '.' local directory is refused" "the local directory is '.'" REPOS=".=org/app" bash "$REPO/scripts/03-repos.sh"
expect_refusal "a repeated local directory is refused" "the local directory 'app' is repeated" REPOS="app=org/app app=org/other" bash "$REPO/scripts/03-repos.sh"
expect_refusal "an absolute local directory is refused" "is an absolute path" REPOS="/srv/app=org/app" bash "$REPO/scripts/03-repos.sh"
expect_refusal "a local directory with '/' is refused" "contains '/'" REPOS="a/b=org/app" bash "$REPO/scripts/03-repos.sh"
expect_refusal "a local directory with '..' is refused" "contains '..'" REPOS="..=org/app" bash "$REPO/scripts/03-repos.sh"
expect_refusal "a BOX_HOSTNAME that isn't a hostname is refused" "BOX_HOSTNAME=Box_1: use lower-case letters" \
  BOX_HOSTNAME=Box_1 bash "$REPO/scripts/03-repos.sh"

# The hostname, automatic reboots and Tailscale updates, which 01-base.sh sets
# through lib.sh.
fresh_home
printf '127.0.0.1\tlocalhost\n127.0.1.1\tv2202511123456789.example.net v2202511123456789\n::1\tlocalhost\n' >"$T/hosts"
: >"$LOG"
run HOSTS_FILE="$T/hosts" bash -c '. "$1" && read_inputs && set_box_hostname && set_box_hostname' _ "$REPO/scripts/lib.sh" >/dev/null 2>&1 || true
if [ "$(grep -c '^127\.0\.1\.1' "$T/hosts")" != 1 ] || ! grep -qx $'127.0.1.1\tcloud-box' "$T/hosts" ||
  ! grep -qx $'127.0.0.1\tlocalhost' "$T/hosts" || ! grep -q '^hostnamectl set-hostname cloud-box$' "$LOG"; then
  bad "base sets the hostname to cloud-box and maps it in /etc/hosts once" "$(cat "$T/hosts" "$LOG")"
else
  ok "base sets the hostname to cloud-box and maps it in /etc/hosts once"
fi
run HOSTS_FILE="$T/hosts" BOX_HOSTNAME=box-1 bash -c '. "$1" && read_inputs && set_box_hostname' _ "$REPO/scripts/lib.sh" >/dev/null 2>&1 || true
if ! grep -qx $'127.0.1.1\tbox-1' "$T/hosts" || grep -q 'cloud-box' "$T/hosts"; then
  bad "base sets the hostname BOX_HOSTNAME names" "$(cat "$T/hosts")"
else
  ok "base sets the hostname BOX_HOSTNAME names"
fi
mkdir -p "$T/apt"
run APT_CONF_D="$T/apt" bash -c '. "$1" && read_inputs && write_auto_reboot && write_auto_reboot' _ "$REPO/scripts/lib.sh" >/dev/null 2>&1 || true
if [ "$(cat "$T/apt/52cloud-box-reboot" 2>/dev/null)" != $'Unattended-Upgrade::Automatic-Reboot "true";\nUnattended-Upgrade::Automatic-Reboot-Time "04:00";' ]; then
  bad "base turns on automatic reboots at 04:00 for security updates" "$(cat "$T/apt/52cloud-box-reboot" 2>&1)"
else
  ok "base turns on automatic reboots at 04:00 for security updates"
fi
run APT_CONF_D="$T/apt" bash -c '. "$1" && read_inputs && write_tailscale_updates && write_tailscale_updates' _ "$REPO/scripts/lib.sh" >/dev/null 2>&1 || true
if [ "$(cat "$T/apt/52cloud-box-tailscale" 2>/dev/null)" != 'Unattended-Upgrade::Origins-Pattern { "origin=Tailscale,label=Tailscale"; };' ]; then
  bad "base adds Tailscale's repo to the unattended upgrades" "$(cat "$T/apt/52cloud-box-tailscale" 2>&1)"
else
  ok "base adds Tailscale's repo to the unattended upgrades"
fi
rm -rf "$T/apt" "$T/hosts"
# 01-base.sh runs only on a real host, so its calls are checked as text.
if ! grep -qx 'set_box_hostname' "$REPO/scripts/01-base.sh" || ! grep -qx 'write_auto_reboot' "$REPO/scripts/01-base.sh" ||
  ! grep -qx 'write_tailscale_updates' "$REPO/scripts/01-base.sh"; then
  bad "01-base.sh sets the hostname and turns on automatic reboots and Tailscale updates" "$(grep -n 'set_box_hostname\|write_auto_reboot\|write_tailscale_updates' "$REPO/scripts/01-base.sh")"
else
  ok "01-base.sh sets the hostname and turns on automatic reboots and Tailscale updates"
fi
if ! grep -qE '^apt-get update && apt-get -o DPkg::Lock::Timeout=[1-9][0-9]* .*upgrade -y$' "$REPO/scripts/01-base.sh"; then
  bad "01-base.sh's upgrade waits for a lock an earlier run's apt still holds" "$(grep -n 'upgrade -y' "$REPO/scripts/01-base.sh")"
else
  ok "01-base.sh's upgrade waits for a lock an earlier run's apt still holds"
fi

expect_refusal "an RC_REPOS entry missing from REPOS and VAULTS is refused" "'web' is not a local directory in REPOS or VAULTS" \
  RC_REPOS="app web" bash "$REPO/scripts/05-remote-control.sh"

vault_refusal() { # name, expected text, VAULTS
  expect_refusal "a VAULTS entry $1 is refused" "$2" VAULTS="$3" bash "$REPO/scripts/03-repos.sh"
}
vault_refusal "with no '='" "VAULTS entry 'notes' is not <local dir>=<remote vault name or ID>" "notes"
vault_refusal "with an empty remote vault" "VAULTS entry 'notes =': the remote vault is empty" "notes = ;journal=Journal"
vault_refusal "with an empty local directory" "VAULTS entry '=Notes': the local directory is empty" "=Notes"
vault_refusal "with a '.' local directory" "VAULTS entry '.=Notes': the local directory is '.'" ".=Notes"
vault_refusal "with an absolute local directory" "VAULTS entry '/srv/n=Notes': the local directory is an absolute path" "/srv/n=Notes"
vault_refusal "with '/' in the local directory" "VAULTS entry 'a/b=Notes': the local directory contains '/'" "a/b=Notes"
vault_refusal "with '..' in the local directory" "VAULTS entry '..=Notes': the local directory contains '..'" "..=Notes"
vault_refusal "with other characters in the local directory" "VAULTS entry 'my notes=Notes': use only letters, digits" "my notes=Notes"
vault_refusal "repeating a local directory" "VAULTS entry 'notes=Other': the local directory 'notes' is repeated" "notes=Notes; notes=Other"
vault_refusal "naming a remote vault twice" "VAULTS entry 'b = My Notes': the remote vault 'My Notes' is named twice" "a=My Notes; b = My Notes"
vault_refusal "list over two lines" "VAULTS must be on one line" $'notes=Notes;\njournal=Journal'
vault_refusal "naming a dir also in REPOS" \
  "VAULTS entry 'app=App Notes': 'app' is also in REPOS. A folder on the box syncs one way: keep it in REPOS to clone it from GitHub, or in VAULTS to sync it with Obsidian Sync, and take it out of the other (README, \"Obsidian vaults\")" \
  "journal=Journal; app=App Notes"
expect_refusal "RC_SPAWN=worktree is refused for a vault" \
  "RC_SPAWN=worktree: the Remote Control entry 'notes' is a vault, and worktree mode is for repos in REPOS" \
  REPOS="app=org/app" VAULTS="notes=Notes" RC_SPAWN=worktree bash "$REPO/scripts/03-repos.sh"
expect_refusal "RC_SPAWN=worktree names an RC_REPOS entry with an agent" "the Remote Control entry 'notes:writer' is a vault" \
  REPOS="app=org/app" VAULTS="notes=Notes" RC_REPOS="app notes:writer" RC_SPAWN=worktree bash "$REPO/scripts/03-repos.sh"

# Prints the arrays read_inputs sets, one per line.
inputs() {
  fresh_home
  run "$@" bash -c '. "$1" && read_inputs && printf "%s\n" "repos=${REPO_DIRS[*]}" "vaults=${VAULT_DIRS[*]}" \
    "remotes=$(IFS="|"; echo "${VAULT_REMOTES[*]}")" "rc=${RC_DIRS[*]}" "agents=${RC_AGENTS[*]}"' _ "$REPO/scripts/lib.sh" 2>&1 || true
}
out=$(inputs REPOS= VAULTS="  notes = Personal Notes ;journal=Journal; ")
want=$'repos=\nvaults=notes journal\nremotes=Personal Notes|Journal\nrc=notes journal\nagents= '
if [ "$out" = "$want" ]; then
  ok "VAULTS alone passes, its entries trimmed, and each vault gets a Remote Control server"
else
  bad "VAULTS alone passes, its entries trimmed, and each vault gets a Remote Control server" "$out"
fi
out=$(inputs REPOS="app=org/app api=org/api" VAULTS="notes=Personal Notes; journal=Journal")
if [ "$(sed -n 's/^rc=//p' <<<"$out")" = "app api notes journal" ]; then
  ok "repos and vaults in separate dirs pass, and the default RC_REPOS lists the repos, then the vaults"
else
  bad "repos and vaults in separate dirs pass, and the default RC_REPOS lists the repos, then the vaults" "$out"
fi
out=$(inputs REPOS="app=org/app" VAULTS="notes=Notes" RC_REPOS="notes:writer")
if [ "$(sed -n 's/^rc=//p' <<<"$out")" = notes ] && [ "$(sed -n 's/^agents=//p' <<<"$out")" = writer ]; then
  ok "an RC_REPOS entry naming a vault-only dir passes"
else
  bad "an RC_REPOS entry naming a vault-only dir passes" "$out"
fi
out=$(inputs REPOS="app=org/app" VAULTS="notes=Notes" RC_REPOS=app RC_SPAWN=worktree)
if [ "$(sed -n 's/^rc=//p' <<<"$out")" = app ]; then
  ok "RC_SPAWN=worktree passes for a repo, with a vault that has no server"
else
  bad "RC_SPAWN=worktree passes for a repo, with a vault that has no server" "$out"
fi

fresh_home
printf 'BOX_USER=from-file\nREPOS="app=org/app"\n' >"$T/box.env"
out=$(run BOX_ENV_FILE="$T/box.env" bash -c 'unset BOX_USER REPOS; . "$1" && read_inputs && echo "$BOX_USER ${REPO_DIRS[*]}"' _ "$REPO/scripts/lib.sh" 2>&1 || true)
if [ "$out" = "from-file app" ]; then ok "box.env is read"; else bad "box.env is read" "$out"; fi
out=$(run BOX_ENV_FILE="$T/box.env" bash -c '. "$1" && read_inputs && echo "$BOX_USER"' _ "$REPO/scripts/lib.sh" 2>&1 || true)
if [ "$out" = agent ]; then
  ok "an environment variable wins over box.env"
else
  bad "an environment variable wins over box.env" "$out"
fi
printf 'VAULTS="notes=My Notes"\nBOX_HOSTNAME=box-1\n' >"$T/box.env"
out=$(run BOX_ENV_FILE="$T/box.env" bash -c '. "$1" && read_inputs && echo "${VAULT_DIRS[*]}|${VAULT_REMOTES[*]}|$BOX_HOSTNAME"' _ "$REPO/scripts/lib.sh" 2>&1 || true)
if [ "$out" = "notes|My Notes|box-1" ]; then
  ok "VAULTS and BOX_HOSTNAME are read from box.env"
else
  bad "VAULTS and BOX_HOSTNAME are read from box.env" "$out"
fi
printf 'RC_CAPACITY=3\n' >"$T/box.env"
out=$(run BOX_ENV_FILE="$T/box.env" RC_CAPACITY= bash -c '. "$1" && read_inputs && echo "[$RC_CAPACITY]"' _ "$REPO/scripts/lib.sh" 2>&1 || true)
if [ "$out" = "[]" ]; then
  ok "an empty environment variable wins over box.env"
else
  bad "an empty environment variable wins over box.env" "$out"
fi

# ---- the stops at an owner's sign-in -----------------------------------------

fresh_home
if out=$(run STUB_GH_AUTH=out bash "$REPO/scripts/03-repos.sh" 2>&1); then
  bad "03-repos.sh stops when GitHub is signed out: exited 0" "$out"
elif [[ $out != *"gh auth login --hostname github.com --git-protocol https --web"* ]]; then
  bad "03-repos.sh stops when GitHub is signed out: owner's step not named" "$out"
elif [ -e "$T/home/Workspace" ] || grep -q 'gh auth setup-git' "$LOG"; then
  bad "03-repos.sh stops when GitHub is signed out: wrote or configured before stopping" "$(cat "$LOG")"
else
  ok "03-repos.sh stops when GitHub is signed out, naming the owner's step"
fi

fresh_home
# The repos exist, so the sign-in check is the only thing left to stop it.
mkdir -p "$T/home/Workspace/app" "$T/home/Workspace/api"
if out=$(run STUB_CLAUDE_AUTH=out bash "$REPO/scripts/05-remote-control.sh" 2>&1); then
  bad "05-remote-control.sh stops when Claude is signed out: exited 0" "$out"
elif [[ $out != *"/login"* ]]; then
  bad "05-remote-control.sh stops when Claude is signed out: owner's step not named" "$out"
elif [ -e "$T/home/.config/systemd/user/claude-rc@.service" ] || grep -q '^systemctl' "$LOG"; then
  bad "05-remote-control.sh stops when Claude is signed out: wrote a unit before stopping" "$(cat "$LOG")"
elif [ -e "$T/home/.claude" ]; then
  bad "05-remote-control.sh stops when Claude is signed out: wrote the box skill before stopping" "$(find "$T/home/.claude")"
else
  ok "05-remote-control.sh stops when Claude is signed out, naming the owner's step"
fi

fresh_home
mkdir -p "$T/home/Workspace/app" "$T/home/Workspace/api"
if out=$(run STUB_LINGER=no bash "$REPO/scripts/05-remote-control.sh" 2>&1); then
  bad "05-remote-control.sh stops when lingering is off: exited 0" "$out"
elif [[ $out != *"lingering is off"* ]] || [ -e "$T/home/.config/systemd/user/claude-rc@.service" ]; then
  bad "05-remote-control.sh stops when lingering is off, before writing a unit" "$out"
elif [ -e "$T/home/.claude" ]; then
  bad "05-remote-control.sh stops when lingering is off: wrote the box skill before stopping" "$(find "$T/home/.claude")"
else
  ok "05-remote-control.sh stops when lingering is off, before writing a unit"
fi

fresh_home
rc="$T/home/.config/claude-rc"
mkdir -p "$T/home/Workspace/app" "$rc"
printf '{ "agent": "writer" }\n' >"$rc/app.json"
echo writer >"$rc/app.started-agent"
touch -d '2020-01-01' "$rc/app.json"
# A server already running as wanted, so no run waits for a start. NAME=value
# arguments add to the fixture.
rc_unchanged() {
  run REPOS="app=org/app" RC_REPOS="app:writer" STUB_ACTIVE=yes \
    STUB_PS_ARGS="claude remote-control --spawn same-dir --name app --settings $rc/app.json" \
    "$@" bash "$REPO/scripts/05-remote-control.sh" 2>&1
}
out=$(rc_unchanged) && st=0 || st=$?
if [[ $out != *"app: running, unchanged"* ]] || grep -q 'restart' "$LOG" || [ "$(stat -c %Y "$rc/app.json")" != "$(date -d 2020-01-01 +%s)" ]; then
  bad "05-remote-control.sh leaves an unchanged server and its settings file alone" "$out"
else
  ok "05-remote-control.sh leaves an unchanged server and its settings file alone"
fi
# The box skill. Every run rewrites the unit file, so a second run is checked
# by content.
skill="$T/home/.claude/skills/cloud-box/SKILL.md"
home_snapshot() {
  (cd "$T/home" && find . -printf '%y %m %p %l\n' | sort && find . -type f -exec sha256sum {} + | sort)
}
if [ "$st" -ne 0 ] || ! cmp -s "$REPO/skills/cloud-box/SKILL.md" "$skill" || [[ $out != *"installed at ~/.claude/skills/cloud-box/SKILL.md"* ]]; then
  bad "05-remote-control.sh installs the box skill as the repo has it, and says where" "$out"
else
  ok "05-remote-control.sh installs the box skill as the repo has it, and says where"
fi
mkdir -p "${skill%/*}"
printf -- '---\nname: cloud-box\ndescription: the laptop copy push.sh sent\n---\n' >"$skill"
out=$(rc_unchanged) && st=0 || st=$?
if [ "$st" -ne 0 ] || ! cmp -s "$REPO/skills/cloud-box/SKILL.md" "$skill"; then
  bad "05-remote-control.sh replaces a different skill of the same name" "$out"$'\n'"$(cat "$skill")"
else
  ok "05-remote-control.sh replaces a different skill of the same name"
fi
before=$(home_snapshot)
out=$(rc_unchanged) && st=0 || st=$?
if [ "$st" -ne 0 ] || ! cmp -s "$REPO/skills/cloud-box/SKILL.md" "$skill" || [ "$(home_snapshot)" != "$before" ]; then
  bad "05-remote-control.sh run again leaves the box skill as it is and changes nothing else" "$out"$'\n'"$(diff <(echo "$before") <(home_snapshot))"
else
  ok "05-remote-control.sh run again leaves the box skill as it is and changes nothing else"
fi
# The hourly check's units, on a box built before them and again on the next
# run, with the server running as wanted each time.
idle_units="$T/home/.config/systemd/user/claude-rc-idle"
for c in :10 4:3 10:9 20:10; do
  cap=${c%:*}
  name="05-remote-control.sh with RC_CAPACITY ${cap:-unset} installs the hourly timer to keep ${c#*:} sessions, and restarts no server then or on the next run"
  rm -f "$idle_units".*
  : >"$LOG"
  out=$(for _ in 1 2; do
    rc_unchanged RC_CAPACITY="$cap" STUB_PS_ARGS="claude remote-control --spawn same-dir${cap:+ --capacity $cap} --name app --settings $rc/app.json"
  done) && st=0 || st=$?
  if [ "$st" -ne 0 ] || [ "$(grep -c 'app: running, unchanged' <<<"$out")" -ne 2 ] || grep -qE ' (re)?start ' "$LOG"; then
    bad "$name" "$out"$'\n'"$(cat "$LOG")"
  elif [ "$(grep '^ExecStart=' "$idle_units.service")" != "ExecStart=\"$REPO/scripts/end-idle-sessions.sh\" ${c#*:}" ] ||
    ! grep -qx 'Type=oneshot' "$idle_units.service" ||
    ! grep -qx 'OnCalendar=hourly' "$idle_units.timer" || ! grep -qx 'WantedBy=timers.target' "$idle_units.timer"; then
    bad "$name: the units" "$(cat "$idle_units".*)"
  elif [ "$(grep -A1 -x 'systemctl --user daemon-reload' "$LOG" | grep -cx 'systemctl --user enable --quiet --now claude-rc-idle.timer')" -ne 2 ]; then
    bad "$name: enabled after the reload" "$(cat "$LOG")"
  else
    ok "$name"
  fi
done
out=$(rc_unchanged STUB_RC_UNITS="claude-rc@old.service:inactive") || true
if [[ $out != *"claude-rc@old is set up but not in RC_REPOS"* ]]; then
  bad "05-remote-control.sh names a stopped server that isn't in RC_REPOS" "$out"
else
  ok "05-remote-control.sh names a stopped server that isn't in RC_REPOS"
fi
mkdir -p "$T/home/.config/systemd/user/default.target.wants"
ln -sfn /dev/null "$T/home/.config/systemd/user/default.target.wants/claude-rc@gone.service"
out=$(rc_unchanged) || true
rm -f "$T/home/.config/systemd/user/default.target.wants/claude-rc@gone.service"
if [[ $out != *"claude-rc@gone is set up but not in RC_REPOS"* ]]; then
  bad "05-remote-control.sh names a server enabled on disk that isn't in RC_REPOS" "$out"
else
  ok "05-remote-control.sh names a server enabled on disk that isn't in RC_REPOS"
fi

# Servers for folders not in RC_REPOS, on top of the fixture above. Each
# <dir> given is a folder in ~/Workspace, and every other is removed.
rc_strays() {
  rm -rf "$T/active" "$T/stays-down" "$T/ps"
  find "$T/home/Workspace" -mindepth 1 -maxdepth 1 ! -name app -exec rm -rf {} +
  find "$rc" -name '*.json' ! -name app.json -delete
  : >"$LOG"
  local d
  for d; do mkdir -p "$T/home/Workspace/$d"; done
}
unit_args() { # unit, the arguments ps prints for its main process
  mkdir -p "$T/ps"
  printf '%s\n' "$2" >"$T/ps/$1"
}
rc_restart_line="settings changed – restarting its server. Its open sessions stop until each is next opened in the app, and a turn running now is lost"
unit_calls() { # the start, restart and enable calls whose unit matches the pattern
  grep -E "^systemctl --user (start|restart|enable) .*@($1)\.service$" "$LOG" || true
}

rc_strays old same oldj samej
printf '{ "agent": "reviewer" }\n' | tee "$rc/oldj.json" >"$rc/samej.json"
# old differs from the wanted line by its capacity only, oldj by its settings
# file only.
unit_args claude-rc@old.service "claude remote-control --spawn same-dir --name old"
unit_args claude-rc@same.service "claude remote-control --spawn same-dir --capacity 4 --name same"
unit_args claude-rc@oldj.service "claude remote-control --spawn same-dir --capacity 4 --name oldj"
unit_args claude-rc@samej.service "claude remote-control --spawn same-dir --capacity 4 --name samej --settings $rc/samej.json"
out=$(rc_unchanged "$NO_SLEEP" RC_CAPACITY=4 STUB_PS_ARGS="claude remote-control --spawn same-dir --capacity 4 --name app --settings $rc/app.json" \
  STUB_RC_UNITS="claude-rc@old.service:active claude-rc@same.service:active claude-rc@oldj.service:active claude-rc@samej.service:active") && st=0 || st=$?
name="05-remote-control.sh restarts a running server not in RC_REPOS whose arguments differ, with or without a settings file, and leaves one that matches"
if [ "$st" -ne 0 ] || [ "$(unit_calls 'old|oldj|same|samej')" != $'systemctl --user restart claude-rc@old.service\nsystemctl --user restart claude-rc@oldj.service' ]; then
  bad "$name" "$out"$'\n'"$(cat "$LOG")"
elif [[ $out != *"==> old (not in RC_REPOS): $rc_restart_line"* || $out != *"==> oldj (not in RC_REPOS): $rc_restart_line"* ||
  $out == *"==> same ("* || $out == *"==> samej ("* ]]; then
  bad "$name: the restart lines" "$out"
elif [[ $out != *"claude-rc@same is set up but not in RC_REPOS"* || $out != *"claude-rc@samej is set up but not in RC_REPOS"* ||
  $out != *"claude-rc@old is set up but not in RC_REPOS"* || $out != *"claude-rc@oldj is set up but not in RC_REPOS"* ]]; then
  bad "$name: the notes" "$out"
elif [[ $out != *"(not in RC_REPOS): settings changed"*"Waiting 20s"*"    old: active"* || $out != *"    oldj: active"* ]] || ! grep -qx 'sleep 20' "$LOG"; then
  bad "$name, before the wait, and checks they stayed up" "$out"$'\n'"$(cat "$LOG")"
else
  ok "$name"
fi

rc_strays nocommit committed matching
for d in nocommit committed matching; do run git init -q "$T/home/Workspace/$d" >/dev/null 2>&1; done
run git -C "$T/home/Workspace/committed" -c user.name=t -c user.email=t@t commit -q --allow-empty -m first >/dev/null 2>&1
unit_args claude-rc@nocommit.service "claude remote-control --spawn same-dir --name nocommit"
unit_args claude-rc@committed.service "claude remote-control --spawn same-dir --name committed"
unit_args claude-rc@matching.service "claude remote-control --spawn worktree --name matching"
out=$(rc_unchanged "$NO_SLEEP" RC_SPAWN=worktree STUB_PS_ARGS="claude remote-control --spawn worktree --name app --settings $rc/app.json" \
  STUB_RC_UNITS="claude-rc@nocommit.service:active claude-rc@committed.service:active claude-rc@matching.service:active") && st=0 || st=$?
if [ "$st" -ne 0 ] || [ "$(unit_calls 'nocommit|committed|matching')" != 'systemctl --user restart claude-rc@committed.service' ]; then
  bad "05-remote-control.sh with RC_SPAWN=worktree restarts no server not in RC_REPOS whose folder has no commit" "$out"$'\n'"$(cat "$LOG")"
elif [[ $out != *"    note: claude-rc@nocommit keeps its earlier settings until its next start, where it fails: RC_SPAWN=worktree needs a git repository with a commit in ~/Workspace/nocommit. Make a first commit there and run this again, or remove it: systemctl --user disable --now claude-rc@nocommit"* ||
  $out == *"claude-rc@matching keeps"* || $out == *"claude-rc@committed keeps"* ]]; then
  bad "05-remote-control.sh with RC_SPAWN=worktree names a server not in RC_REPOS that would fail at its next start, and only that one" "$out"
else
  ok "05-remote-control.sh with RC_SPAWN=worktree restarts no server not in RC_REPOS whose folder has no commit, and names it"
fi

# Each is running but for one condition: idle isn't running, nofolder has no
# folder, and the rest aren't plain names.
rc_strays idle x..y a+b
mkdir -p "$T/active"
for d in app . x..y a+b nofolder; do touch "$T/active/claude-rc@$d.service"; done
out=$(rc_unchanged STUB_ACTIVE=no \
  STUB_RC_UNITS="claude-rc@idle.service:inactive claude-rc@..service:active claude-rc@x..y.service:active claude-rc@a+b.service:active claude-rc@nofolder.service:active") && st=0 || st=$?
name="05-remote-control.sh restarts no server not in RC_REPOS that isn't running, has no folder or isn't a plain name, and names each"
if [ "$st" -ne 0 ] || [ -n "$(unit_calls 'idle|\.|x\.\.y|a\+b|nofolder')" ]; then
  bad "$name" "$out"$'\n'"$(cat "$LOG")"
elif [[ $out != *"claude-rc@idle is set up"* || $out != *"claude-rc@. is set up"* || $out != *"claude-rc@x..y is set up"* ||
  $out != *"claude-rc@a+b is set up"* || $out != *"claude-rc@nofolder is set up"* ]]; then
  bad "$name: the notes" "$out"
else
  ok "$name"
fi

# A restarted server not in RC_REPOS that stays down, with the journal given.
# A later run skips it while it is down, so its report names no rerun and ends
# by saying it retries by itself.
rc_stray_down() { # journal
  rc_strays old
  mkdir -p "$T/active" "$T/stays-down"
  touch "$T/active/claude-rc@app.service" "$T/active/claude-rc@old.service" "$T/stays-down/claude-rc@old.service"
  unit_args claude-rc@old.service "claude remote-control --spawn same-dir --capacity 4 --name old"
  rc_unchanged "$NO_SLEEP" STUB_ACTIVE=no STUB_RC_UNITS="claude-rc@old.service:active" STUB_JOURNAL="$1"
}
rc_stray_retry="   old isn't in RC_REPOS, so running this again skips it while it is down. Its server retries every 30 seconds, so it comes back by itself once the cause is fixed. Check with: systemctl --user status claude-rc@old.service"
rc_trust_choose="   Choose \"Yes, I trust this folder\" (down arrow, then Enter). If it asks to enable Remote Control, answer y."
out=$(rc_stray_down "Error: Workspace not trusted") && st=0 || st=$?
if [ "$st" -eq 0 ]; then
  bad "05-remote-control.sh reports a restarted server not in RC_REPOS that stayed down: exited 0" "$out"
elif [[ $out != *"!! old: not active"* || $out != *"The trust step was missed for old"* || $out != *"    app: active"* ]]; then
  bad "05-remote-control.sh reports a restarted server not in RC_REPOS that stayed down, with its cause" "$out"
elif [ "$st" -ne 1 ] || [[ $out != *"$rc_trust_choose"$'\n'"   Wait until it says Ready, then press Ctrl+C."$'\n'"$rc_stray_retry" ||
  $out == *"run this again"* ]]; then
  bad "05-remote-control.sh names no rerun for a restarted server not in RC_REPOS whose trust step was missed, and ends with its retry line" "exit $st"$'\n'"$out"
else
  ok "05-remote-control.sh reports a restarted server not in RC_REPOS that stayed down, with its cause, no rerun and its retry line, and exits 1"
fi
# Each cause's report, for a server in RC_REPOS and, but for the trust step
# above, one not in RC_REPOS.
for cause in trust policy other; do
  stray_want=
  case $cause in
    trust)
      journal="Error: Workspace not trusted"
      want="$rc_trust_choose"$'\n'"   Wait until it says Ready, press Ctrl+C, then run this again."
      ;;
    policy)
      journal="Error: Remote Control is disabled by your organization's policy."
      want="   the Remote Control toggle at https://claude.ai/admin-settings/claude-code, then run this again."
      stray_want="   the Remote Control toggle at https://claude.ai/admin-settings/claude-code."
      ;;
    other)
      journal="Error: connection reset"
      want="   First try the trust step for app (README, step 6), then run this again. Then: claude doctor"
      stray_want="   First try the trust step for old (README, step 6). Then: claude doctor"
      ;;
  esac
  out=$(rc_unchanged "$NO_SLEEP" STUB_DOWN=1 STUB_JOURNAL="$journal") && st=0 || st=$?
  name="05-remote-control.sh keeps the rerun for a server in RC_REPOS that stayed down ($cause), with no retry line"
  if [ "$st" -ne 1 ] || [[ $out != *"!! app: not active"* || $out != *"$want"* || $out == *"isn't in RC_REPOS"* ]]; then
    bad "$name" "exit $st"$'\n'"$out"
  else
    ok "$name"
  fi
  [ -n "$stray_want" ] || continue
  out=$(rc_stray_down "$journal") && st=0 || st=$?
  name="05-remote-control.sh names no rerun for a restarted server not in RC_REPOS that stayed down ($cause), and ends with its retry line"
  if [ "$st" -ne 1 ] || [[ $out != *"!! old: not active"* || $out != *"$stray_want"$'\n'*"$rc_stray_retry" || $out == *"run this again"* ]]; then
    bad "$name" "exit $st"$'\n'"$out"
  else
    ok "$name"
  fi
done

# ---- 03-repos.sh --clone-only ------------------------------------------------

fresh_home
if ! out=$(run bash "$REPO/scripts/03-repos.sh" --clone-only 2>&1); then
  bad "03-repos.sh --clone-only: exited non-zero" "$out"
elif [ ! -d "$T/home/Workspace/app/.git" ] || [ ! -d "$T/home/Workspace/api/.git" ]; then
  bad "03-repos.sh --clone-only: did not clone" "$out"
elif grep -qE '^(npm|pnpm|bun) |^uv sync' "$LOG"; then
  bad "03-repos.sh --clone-only: ran an install" "$(cat "$LOG")"
else
  ok "03-repos.sh --clone-only clones and runs no install"
fi
: >"$LOG"
out=$(run bash "$REPO/scripts/03-repos.sh" 2>&1 || true)
if grep -q '^npm ci' "$LOG" && grep -q '^uv sync --frozen' "$LOG"; then
  ok "03-repos.sh without --clone-only installs by lockfile"
else
  bad "03-repos.sh without --clone-only installs by lockfile" "$out"
fi
: >"$LOG"
if out=$(run STUB_GIT_PULL=1 bash "$REPO/scripts/03-repos.sh" 2>&1); then
  bad "03-repos.sh stops on a failed pull: exited 0" "$out"
elif [[ $out != *"app: git pull --ff-only failed"* ]] || grep -qE '^(npm|pnpm|bun) |^uv sync' "$LOG"; then
  bad "03-repos.sh names a failed pull and installs nothing on top of it" "$out"
else
  ok "03-repos.sh names a failed pull and installs nothing on top of it"
fi

# A folder that isn't a clone, and api, which is empty: app holds a note, as a
# vault's folder would, or only a file whose name is a newline, or is a link
# to a folder holding a note, or is an empty folder whose listing fails.
mkdir -p "$T/findfail"
STUBS="$T/findfail" stub find 'case " $* " in *"/Workspace/app "*) exit 1 ;; esac
exec /usr/bin/find "$@"'
for fixture in note newline link unlisted; do
  fresh_home
  rm -rf "$T/linked"
  mkdir -p "$T/home/Workspace/app" "$T/home/Workspace/api"
  over=()
  case $fixture in
    note) touch "$T/home/Workspace/app/note.md" ;;
    newline) touch "$T/home/Workspace/app/"$'\n' ;;
    link)
      rmdir "$T/home/Workspace/app"
      mkdir -p "$T/linked"
      touch "$T/linked/note.md"
      ln -s "$T/linked" "$T/home/Workspace/app"
      ;;
    unlisted) over=("PATH=$T/findfail:$STUBS:/usr/bin:/bin:/usr/sbin:/sbin") ;;
  esac
  name="03-repos.sh stops on a folder that isn't a clone ($fixture), clones nothing into it, and clones into an empty one"
  if out=$(run ${over[@]+"${over[@]}"} bash "$REPO/scripts/03-repos.sh" --clone-only 2>&1); then
    bad "$name: exited 0" "$out"
  elif [[ $out != *"!!   app: ~/Workspace/app already holds files and isn't a git clone, so example-org/app can't be cloned into it. If it is a vault this box syncs, stop and unlink its sync first (README, \"Obsidian vaults\"). Then move the folder aside and run this again"* ]] ||
    grep -q '^gh repo clone example-org/app ' "$LOG"; then
    bad "$name: no stop named, or a clone into it" "$out"$'\n'"$(cat "$LOG")"
  elif ! grep -qx "gh repo clone example-org/api-server $T/home/Workspace/api" "$LOG" || [ ! -d "$T/home/Workspace/api/.git" ]; then
    bad "$name: the empty folder wasn't cloned" "$out"$'\n'"$(cat "$LOG")"
  else
    ok "$name"
  fi
done
# A linked worktree or a --separate-git-dir clone, whose .git is a file.
fresh_home
rm -rf "$T/elsewhere"
mkdir -p "$T/home/Workspace/app/.git"
git init -q --separate-git-dir "$T/elsewhere" "$T/home/Workspace/api"
if ! out=$(run bash "$REPO/scripts/03-repos.sh" --clone-only 2>&1) || [[ $out != *"==> api exists, pulling"* ]] || grep -q '^gh repo clone' "$LOG"; then
  bad "03-repos.sh pulls a checkout whose .git is a file" "$out"$'\n'"$(cat "$LOG")"
else
  ok "03-repos.sh pulls a checkout whose .git is a file"
fi
# A .git file whose repository has gone, as in a copied worktree.
fresh_home
mkdir -p "$T/home/Workspace/app/.git" "$T/home/Workspace/api"
echo "gitdir: $T/gone" >"$T/home/Workspace/api/.git"
if out=$(run bash "$REPO/scripts/03-repos.sh" --clone-only 2>&1) ||
  [[ $out != *"!!   api: ~/Workspace/api already holds files and isn't a git clone"* ]] ||
  [[ $out == *"==> api exists, pulling"* ]] || grep -q '^gh repo clone' "$LOG"; then
  bad "03-repos.sh stops on a .git file that points at no repository" "$out"$'\n'"$(cat "$LOG")"
else
  ok "03-repos.sh stops on a .git file that points at no repository"
fi

# A repo folder whose Obsidian Sync is still set up: app's unit is running, or
# only enabled, and app is a clone it would pull or a missing folder it would
# clone into. api is missing either way.
repos_synced="!!   app: Obsidian Sync is still set up for ~/Workspace/app, so git and Obsidian Sync would both write to it, and org/app isn't pulled or cloned there. Stop its sync and unlink it: systemctl --user disable --now obsidian-sync@app.service, then ob sync-unlink --path ~/Workspace/app (README, \"Obsidian vaults\"). Then run this again"
for how in running enabled; do
  for app in clone missing; do
    fresh_home
    over=()
    if [ "$how" = running ]; then
      over=(STUB_RC_UNITS="obsidian-sync@app.service:active")
    else
      mkdir -p "$T/home/.config/systemd/user/default.target.wants"
      ln -s ../obsidian-sync@.service "$T/home/.config/systemd/user/default.target.wants/obsidian-sync@app.service"
    fi
    args=()
    label="app is missing, --clone-only"
    if [ "$app" = clone ]; then
      mkdir -p "$T/home/Workspace/app/.git"
      label="app is a clone"
    else
      args=(--clone-only)
    fi
    name="03-repos.sh neither pulls nor clones a repo whose folder has an Obsidian Sync unit $how ($label), names its stop and unlink, and handles the rest"
    out=$(run REPOS="app=org/app api=org/api" ${over[@]+"${over[@]}"} bash "$REPO/scripts/03-repos.sh" ${args[@]+"${args[@]}"} 2>&1) && rc=0 || rc=$?
    if [ "$rc" -ne 1 ] || [[ $out != *"$repos_synced"* ]]; then
      bad "$name" "exit $rc"$'\n'"$out"
    elif grep -qE "^git -C $T/home/Workspace/app pull|^gh repo clone org/app " "$LOG" || [[ $out == *"==> app exists, pulling"* ]]; then
      bad "$name: pulled or cloned app" "$(cat "$LOG")"
    elif ! grep -qx "gh repo clone org/api $T/home/Workspace/api" "$LOG"; then
      bad "$name: api wasn't cloned" "$out"$'\n'"$(cat "$LOG")"
    else
      ok "$name"
    fi
  done
done
# Units that don't stop it: one for a dir in neither list, running and
# enabled, app's failed and api's inactive, neither enabled.
fresh_home
mkdir -p "$T/home/.config/systemd/user/default.target.wants"
ln -s ../obsidian-sync@.service "$T/home/.config/systemd/user/default.target.wants/obsidian-sync@other.service"
name="03-repos.sh clones the folders in REPOS whose units are failed or inactive and not enabled, with another folder's sync running"
if ! out=$(run REPOS="app=org/app api=org/api" STUB_RC_UNITS="obsidian-sync@other.service:active obsidian-sync@app.service:failed obsidian-sync@api.service:inactive" bash "$REPO/scripts/03-repos.sh" --clone-only 2>&1) ||
  ! grep -qx "gh repo clone org/app $T/home/Workspace/app" "$LOG" || ! grep -qx "gh repo clone org/api $T/home/Workspace/api" "$LOG" ||
  [[ $out == *"Obsidian Sync"* ]]; then
  bad "$name" "$out"$'\n'"$(cat "$LOG")"
else
  ok "$name"
fi
fresh_home
name="03-repos.sh stops, pulling and cloning nothing, when systemd can't list the Obsidian Sync units"
if out=$(run STUB_LIST_UNITS_FAIL=1 bash "$REPO/scripts/03-repos.sh" 2>&1) ||
  [[ $out != *"!! systemctl --user list-units failed, so this can't check which folders Obsidian Sync still syncs. Run this in a session as agent (ssh agent@<box name>)"* ]]; then
  bad "$name" "$out"
elif grep -qE '^gh repo clone|^git .*pull' "$LOG"; then
  bad "$name: pulled or cloned" "$(cat "$LOG")"
else
  ok "$name"
fi

fresh_home
if ! out=$(run REPOS= VAULTS="notes=Notes" STUB_GH_AUTH=out bash "$REPO/scripts/03-repos.sh" 2>&1); then
  bad "03-repos.sh with only vaults exits 0" "$out"
elif grep -qE '^(gh|git|uv|pre-commit) ' "$LOG" || [ -e "$T/home/Workspace" ] || [[ $out != *"no repos to clone"* ]]; then
  bad "03-repos.sh with only vaults says so and calls no gh, before writing anything" "$out"$'\n'"$(cat "$LOG")"
else
  ok "03-repos.sh with only vaults says so and calls no gh, before writing anything"
fi

# Repos and vaults together: the pinned install, the stop on skipped install
# scripts, and the vault step named only once the repos are done.
fresh_home
mkdir -p "$T/home/Workspace/app/.git"
touch "$T/home/Workspace/app/pnpm-lock.yaml"
echo '{"packageManager": "pnpm@12.2.0"}' >"$T/home/Workspace/app/package.json"
out=$(run REPOS="app=org/app" VAULTS="notes=Notes" STUB_PNPM_IGNORED=esbuild@0.25.0 bash "$REPO/scripts/03-repos.sh" 2>&1) && rc=0 || rc=$?
rm -rf "$T/home/Workspace/app/node_modules"
out2=$(run REPOS="app=org/app" VAULTS="notes=Notes" bash "$REPO/scripts/03-repos.sh" 2>&1) && rc2=0 || rc2=$?
if [ "$rc" -eq 0 ] || [[ $out != *"app (pnpm): esbuild@0.25.0. Approve"* || $out == *"optional/obsidian-sync.sh"* ]]; then
  bad "03-repos.sh with repos and vaults stops on skipped install scripts" "$out"
elif [ "$rc2" -ne 0 ] || [[ $out2 != *"==> Done. Next: optional/obsidian-sync.sh"* ]] || [ "$(grep -c '^npx --yes pnpm@12.2.0 install --frozen-lockfile' "$LOG")" != 2 ]; then
  bad "03-repos.sh with repos and vaults installs with the pinned manager and names the vault step" "$out2"$'\n'"$(cat "$LOG")"
else
  ok "03-repos.sh with repos and vaults keeps the pinned install and its stops, and names the vault step when done"
fi

# ---- 05-remote-control.sh with vaults ----------------------------------------

fresh_home
mkdir -p "$T/home/Workspace/notes"
out=$(run REPOS="app=org/app" VAULTS="notes=Notes; journal=Journal" bash "$REPO/scripts/05-remote-control.sh" 2>&1) || true
mkdir -p "$T/home/Workspace/app"
out2=$(run REPOS="app=org/app" VAULTS="notes=Notes; journal=Journal" bash "$REPO/scripts/05-remote-control.sh" 2>&1) || true
if [[ $out != *"Workspace/app is missing – run 03-repos.sh first"* ]] ||
  [[ $out2 != *"Workspace/journal is missing – run optional/obsidian-sync.sh, which links a new vault or, for one whose folder has gone missing, stops and names the recovery"* ]]; then
  bad "05-remote-control.sh names the step that makes a missing repo or vault folder" "$out"$'\n'"$out2"
else
  ok "05-remote-control.sh names the step that makes a missing repo or vault folder"
fi
# Its server already running as wanted, so the script doesn't wait for a start.
fresh_home
mkdir -p "$T/home/Workspace/notes"
if ! out=$(run REPOS= VAULTS="notes=Notes" STUB_ACTIVE=yes STUB_PS_ARGS="claude remote-control --spawn same-dir --name notes" \
  bash "$REPO/scripts/05-remote-control.sh" 2>&1); then
  bad "05-remote-control.sh serves a vault with no repos: exited non-zero" "$out"
elif ! grep -qx 'systemctl --user enable --quiet claude-rc@notes.service' "$LOG" || [[ $out != *"    notes: active"* ]]; then
  bad "05-remote-control.sh serves a vault with no repos" "$out"$'\n'"$(cat "$LOG")"
else
  ok "05-remote-control.sh serves a vault with no repos"
fi

# ---- end-idle-sessions.sh ----------------------------------------------------

# Each session is a sleep these tests start. Bash starts it ignoring SIGINT, so
# only the right signal ends it.
declare -A session_pid=()
sessions_reset() {
  local p
  for p in "${session_pid[@]}"; do kill "$p" 2>/dev/null || true; done
  session_pid=()
  fresh_home
  mkdir -p "$T/home/.claude/sessions"
  unit_args 101 "claude remote-control --spawn same-dir --name app --settings $T/home/.config/claude-rc/app.json"
  unit_args 102 "claude remote-control --spawn same-dir --name docs"
  unit_args 103 "claude remote-control --spawn same-dir --name docs-old"
  unit_args 104 "tmux new -d claude remote-control --spawn same-dir --name app"
  unit_args 105 "claude remote-control --spawn worktree --name app"
  unit_args 106 "claude remote-control --continue --name app"
}
session() { # name, status, minutes since the status changed, its parent's pid
  sleep 300 >/dev/null 2>&1 &
  session_pid[$1]=$!
  disown "$!"
  jq -n --argjson pid "$!" --arg status "$2" --argjson at "$((($(date +%s) - $3 * 60) * 1000))" --arg id "session_$1" \
    '{pid: $pid, status: $status, statusUpdatedAt: $at, bridgeSessionId: $id}' >"$T/home/.claude/sessions/$!.json"
  printf '%7s\n' "$4" >"$T/ps/${session_pid[$1]}.ppid"
}
session_then() { # name, what happens to it once the script has listed it
  printf '%s\n' "$2" >"$T/ps/${session_pid[$1]}.then"
}
# Passes only if the script exits 0, prints exactly this and leaves exactly
# these sessions running.
expect_sessions() { # name, output, the names left running in order, then the script's arguments
  local name=$1 want=$2 left=$3 out st=0 got n
  shift 3
  out=$(run "$REPO/scripts/end-idle-sessions.sh" "$@" 2>&1) || st=$?
  # A process takes a moment to go once it is signalled.
  for _ in {1..50}; do
    got=$(for n in "${!session_pid[@]}"; do if kill -0 "${session_pid[$n]}" 2>/dev/null; then echo "$n"; fi; done | sort | xargs)
    [ "$got" != "$left" ] || break
    sleep 0.1
  done
  if [ "$st" -ne 0 ] || [ "$out" != "$want" ] || [ "$got" != "$left" ]; then
    bad "$name" "exit $st, left running: $got"$'\n'"$out"
  else
    ok "$name"
  fi
}

sessions_reset
session a idle 90 101
session b idle 300 102
session c idle 120 101
session d busy 1 102
expect_sessions "end-idle-sessions.sh --dry-run names what it would end and ends nothing" \
  $'would end session_b, idle for 300 minutes\nwould end session_c, idle for 120 minutes' "a b c d" 2 --dry-run
expect_sessions "end-idle-sessions.sh ends the longest idle first, across servers, and stops at the number to keep" \
  $'ended session_b, idle for 300 minutes\nended session_c, idle for 120 minutes' "a d" 2

sessions_reset
session busy busy 3000 101
session shell shell 3000 101
session recent idle 59 101
expect_sessions "end-idle-sessions.sh never ends a working session, or one idle for under an hour, and says how many are over" \
  "3 still open, over 0: the rest are working, or were used too recently to end" "busy recent shell" 0

sessions_reset
session day waiting 1500 101
session hours waiting 1380 101
session idle idle 61 101
expect_sessions "end-idle-sessions.sh ends an idle session before one that has waited longer for an answer" \
  "ended session_idle, idle for 61 minutes" "day hours" 2
expect_sessions "end-idle-sessions.sh ends a session waiting for an answer after 25 hours, not after 23" \
  $'ended session_day, waiting for 1500 minutes\n1 still open, over 0: the rest are working, or were used too recently to end' "hours" 0

for p in "104:a terminal" "105:a server started with --spawn worktree" "106:a server started without --spawn"; do
  sessions_reset
  session served idle 120 101
  session other idle 5000 "${p%%:*}"
  expect_sessions "end-idle-sessions.sh neither counts nor ends a session whose parent is ${p#*:}" "" "other served" 1
done

sessions_reset
session app idle 500 101
session docs idle 400 102
session docsold idle 600 103
expect_sessions "end-idle-sessions.sh --server looks only at the sessions of the server with exactly that name" \
  "ended session_docs, idle for 400 minutes" "app docsold" 0 --server docs

# One has only a new time, by a millisecond, and the other only a new status.
sessions_reset
session used idle 300 101
session_then used 'jq ".statusUpdatedAt += 1" "$s" >"$s.new" && mv "$s.new" "$s"'
session working idle 200 101
session_then working 'jq ".status = \"busy\"" "$s" >"$s.new" && mv "$s.new" "$s"'
session next idle 100 101
expect_sessions "end-idle-sessions.sh leaves a session whose status or time changed after it was listed, and ends the next" \
  "ended session_next, idle for 100 minutes" "used working" 2

# One is first in the list, and the other is working, so never up for ending.
sessions_reset
for s in "closed idle 300" "working busy 1"; do
  # shellcheck disable=SC2086 # name, status and minutes
  session $s 101
  session_then "${s%% *}" 'rm "$s"; kill "${!#}"; for _ in {1..500}; do kill -0 "${!#}" 2>/dev/null || break; /usr/bin/sleep 0.01; done'
done
session next idle 100 101
expect_sessions "end-idle-sessions.sh ends no other session in place of ones that closed by themselves after they were listed" "" "next" 1
sessions_reset

# ---- optional/obsidian-sync.sh -----------------------------------------------

OB_PIN=$(sed -n 's/^OBSIDIAN_HEADLESS_VERSION=//p' "$REPO/optional/obsidian-sync.sh")
OB_TOKEN=OBTOKENSENTINEL555
OB_PASSWORD=OBPASSWORDSENTINEL666
cat >"$T/ob-remote.json" <<'JSON'
{"vaults": [{"id": "id-notes", "name": "Personal Notes", "region": "eu"},
            {"id": "id-journal", "name": "Journal", "region": "eu"},
            {"id": "id-dup1", "name": "Shared Name", "region": "eu"}],
 "shared": [{"id": "id-dup2", "name": "Shared Name", "region": "us"},
            {"id": "id-team", "name": "Team", "region": "us"}]}
JSON
# Signed in, with the pinned client installed and nothing linked.
ob_fixture() {
  fresh_home
  mkdir -p "$T/ob/links" "$T/home/.config/obsidian-headless"
  echo "$OB_PIN" >"$T/ob/version"
  printf '%s' "$OB_TOKEN" >"$T/home/.config/obsidian-headless/auth_token"
  touch -d 2020-01-01 "$T/home/.config/obsidian-headless/auth_token"
}
OB_SIGNED_IN_AT=$(date -d 2020-01-01 +%s)
# Two vaults, one named and one given by ID, and the owner's encryption
# password ready on standard input for each sync-setup.
obsync() {
  printf '%s\n%s\n' "$OB_PASSWORD" "$OB_PASSWORD" |
    run REPOS= VAULTS="notes=Personal Notes; journal=id-journal" OBSIDIAN_SYNC_SETTLE_SECONDS=0 "$@" \
      bash "$REPO/optional/obsidian-sync.sh" 2>&1
}
OB_UNIT="$T/home/.config/systemd/user/obsidian-sync@.service"
# The unit's check for the file that marks a folder as linked.
OB_GUARD='ExecCondition=/usr/bin/test -e %h/Workspace/%i/.obsidian-sync-linked'
leaks() { [[ $1 != *"$OB_TOKEN"* && $1 != *"$OB_PASSWORD"* ]]; }
restarted_each_vault() {
  grep -qx 'systemctl --user restart obsidian-sync@notes.service' "$LOG" &&
    grep -qx 'systemctl --user restart obsidian-sync@journal.service' "$LOG"
}
# Links a folder as sync-setup does, which makes the folder. A link to a
# missing folder in VAULTS meets the missing-folder stop before any other.
ob_link() { # vault ID, folder
  mkdir -p "$2"
  printf '%s' "$2" >"$T/ob/links/$1"
}
# The unit file's text, or "none" if there is no file, so an empty one differs.
ob_unit_state() {
  if [ -e "$OB_UNIT" ]; then echo "file:$(cat "$OB_UNIT")"; else echo none; fi
}
# [--guarded] name, each expected text, --, then NAME=value overrides. Passes
# only if the script stops before linking anything, writing or changing the
# unit or starting a sync. With --guarded, for a box whose unit is installed,
# it must also stop before the sign-in check.
expect_ob_stop() {
  local name out w unit_before wants=() calls='^ob sync-setup|^systemctl --user (daemon-reload|enable|start|restart)'
  if [ "$1" = --guarded ]; then
    calls="^ob sync-list-remote|$calls"
    shift
  fi
  name=$1
  shift
  while [ "$1" != -- ]; do
    wants+=("$1")
    shift
  done
  shift
  unit_before=$(ob_unit_state)
  if out=$(obsync "$@"); then
    bad "$name: exited 0" "$out"
    return
  fi
  for w in "${wants[@]}"; do
    if [[ $out != *"$w"* ]]; then
      bad "$name: no '$w' in the output" "$out"
      return
    fi
  done
  if grep -qE "$calls" "$LOG" || [ "$(ob_unit_state)" != "$unit_before" ]; then
    bad "$name: made a call matching $calls, or changed the unit, before stopping" "$out"$'\n'"$(cat "$LOG")"
  elif ! leaks "$out"; then
    bad "$name: printed the sign-in token or a password" "$out"
  else
    ok "$name"
  fi
}

ob_fixture
rm "$T/home/.config/obsidian-headless/auth_token"
expect_ob_stop "obsidian-sync.sh stops when Obsidian is signed out, naming ob login" \
  "Obsidian is not signed in on this box. Owner's step: run ob login" --
ob_fixture
rm "$T/home/.config/obsidian-headless/auth_token"
expect_ob_stop "obsidian-sync.sh checks the stored sign-in the units use, not OBSIDIAN_AUTH_TOKEN, and says to unset it" \
  "Obsidian is not signed in on this box" "OBSIDIAN_AUTH_TOKEN is set in this session" "Unset it first" \
  -- OBSIDIAN_AUTH_TOKEN=from-the-session
ob_fixture
expect_ob_stop "obsidian-sync.sh stops when Obsidian refuses the stored sign-in, naming ob logout and ob login" \
  "Obsidian refused the stored sign-in, or couldn't be reached" "HTTP Error 401" \
  "After a refusal, the owner runs ob logout first, then ob login" "Owner's step: run ob login" -- STUB_OB_REFUSED=1
ob_fixture
expect_ob_stop "obsidian-sync.sh stops on a vault the account doesn't have, listing its vaults, shared ones included" \
  "no remote vault in this Obsidian account has the ID or name 'Nope'" "!!   Personal Notes" "!!   Team" -- VAULTS="notes=Nope"
ob_fixture
expect_ob_stop "obsidian-sync.sh stops on a name two vaults share, listing their IDs and whose each is" \
  "'Shared Name' names more than one remote vault" "!!   id-dup1  (yours, region eu)" \
  "!!   id-dup2  (shared with you, region us)" "Put the ID" -- VAULTS="notes=Shared Name"
ob_fixture
expect_ob_stop "obsidian-sync.sh stops on two dirs that resolve to one vault" \
  "VAULTS entries notes and again both name the remote vault Personal Notes (id-notes)" -- VAULTS="notes=Personal Notes; again=id-notes"
# The later entry's folder holds the link, so the link checks alone would send
# the owner to free it.
ob_fixture
ob_link id-notes "$T/home/Workspace/again"
expect_ob_stop "obsidian-sync.sh names two entries for one vault before any link the second one holds" \
  "VAULTS entries notes and again both name the remote vault Personal Notes (id-notes)" \
  "It is linked to $T/home/Workspace/again now" -- VAULTS="notes=Personal Notes; again=id-notes"

# A linked vault whose folder is missing: the lines the stop prints for <dir>,
# then the stop itself.
ob_missing_lines() {
  local p="$T/home/Workspace/$1"
  printf '%s\n' \
    "!! $1: $p is missing, but it is still linked to an Obsidian Sync vault. A sync that starts on an empty or part-filled folder there deletes the missing notes and attachments from Obsidian on every device." \
    "   First stop its sync: systemctl --user disable --now obsidian-sync@$1.service" \
    "   Then put the whole folder back, every note and attachment, or unlink it, and the next run links a new folder and downloads the notes: ob sync-unlink --path $(printf '%q' "$p")" \
    "   A download brings back only what the remote vault still has. Notes a sync already deleted come back from Obsidian Sync's version history or the owner's own copy (README, \"Obsidian vaults\")."
}
ob_missing_stop="!! Do this for every vault named above, then run this again."
ob_fixture
ob_link id-journal "$T/home/Workspace/journal"
printf '%s' "$T/home/Workspace/notes" >"$T/ob/links/id-notes"
expect_ob_stop "obsidian-sync.sh stops on a linked vault whose folder is missing, naming its unit's stop and then the recovery" \
  "$(ob_missing_lines notes)"$'\n'"$ob_missing_stop" --
# A folder there would get past the stop on the next run.
if [ -e "$T/home/Workspace/notes" ]; then
  bad "obsidian-sync.sh leaves a linked vault's missing folder missing when it stops"
else
  ok "obsidian-sync.sh leaves a linked vault's missing folder missing when it stops"
fi
# ob takes a link's ID from a folder name, which can be only newlines.
ob_fixture
printf '%s' "$T/home/Workspace/notes" >"$T/ob/links/"$'\n'
expect_ob_stop "obsidian-sync.sh stops on a linked vault's missing folder whatever the link's ID holds" \
  "$(ob_missing_lines notes)"$'\n'"$ob_missing_stop" --
ob_fixture
printf '%s' "$T/home/Workspace/notes" >"$T/ob/links/id-notes"
printf '%s' "$T/home/Workspace/journal" >"$T/ob/links/id-journal"
expect_ob_stop "obsidian-sync.sh names every linked vault whose folder is missing in one run" \
  "$(ob_missing_lines notes)"$'\n'"$(ob_missing_lines journal)"$'\n'"$ob_missing_stop" --
ob_fixture
printf '%s' "$T/home/Workspace/notes" >"$T/ob/links/id-team"
expect_ob_stop "obsidian-sync.sh stops on a missing folder linked to another vault than VAULTS names" \
  "$(ob_missing_lines notes)"$'\n'"$ob_missing_stop" --
ob_fixture
rm "$T/home/.config/obsidian-headless/auth_token"
printf '%s' "$T/home/Workspace/notes" >"$T/ob/links/id-notes"
expect_ob_stop "obsidian-sync.sh stops on a linked vault's missing folder before it checks the sign-in" \
  "$(ob_missing_lines notes)"$'\n'"$ob_missing_stop" --

# The two vaults' first run, which installs the unit with its check and marks
# each folder it links.
ob_guarded() {
  local out rc
  ob_fixture
  out=$(obsync) && rc=0 || rc=$?
  if [ "$rc" -ne 0 ] || ! grep -qxF "$OB_GUARD" "$OB_UNIT" 2>/dev/null ||
    [ ! -e "$T/home/Workspace/notes/.obsidian-sync-linked" ] || [ ! -e "$T/home/Workspace/journal/.obsidian-sync-linked" ]; then
    bad "ob_guarded: the setup run failed or left no unit check or no link files, so the test after it checks nothing" "exit $rc"$'\n'"$out"
  fi
  : >"$LOG"
}
# A linked vault whose folder has no link file: the lines the stop prints for
# <dir>.
ob_unmarked_lines() {
  local p="$T/home/Workspace/$1"
  printf '%s\n' \
    "!! $1: $p is linked to an Obsidian Sync vault, but it has no .obsidian-sync-linked, the file this script writes when it links a folder. It may be a folder recreated in the vault's place, and a sync that starts on part of the notes deletes the rest from Obsidian on every device." \
    "   First stop its sync: systemctl --user disable --now obsidian-sync@$1.service" \
    "   If every note and attachment is in it, mark it: touch $(printf '%q' "$p")/.obsidian-sync-linked" \
    "   Otherwise move it aside and unlink it, and the next run links a new folder and downloads the notes: ob sync-unlink --path $(printf '%q' "$p")"
}
ob_guarded
rm -f "$T/home/Workspace/notes/.obsidian-sync-linked"
expect_ob_stop --guarded "obsidian-sync.sh stops on a linked vault's folder with no link file once the unit checks for one, naming its unit's stop and then the recovery" \
  "$(ob_unmarked_lines notes)"$'\n'"$ob_missing_stop" --
if [ -e "$T/home/Workspace/notes/.obsidian-sync-linked" ]; then
  bad "obsidian-sync.sh leaves a linked folder with no link file unmarked when it stops"
else
  ok "obsidian-sync.sh leaves a linked folder with no link file unmarked when it stops"
fi
# A unit file it can't read may be one that checks for the link file, and so
# may one in a folder it can't search.
for blocked in "$OB_UNIT" "${OB_UNIT%/*}"; do
  ob_guarded
  rm -f "$T/home/Workspace/notes/.obsidian-sync-linked"
  mode=$(stat -c %a "$blocked")
  chmod 000 "$blocked"
  out=$(obsync) && rc=0 || rc=$?
  empty=$(obsync REPOS="app=example-org/app" VAULTS=) && rc_empty=0 || rc_empty=$?
  chmod "$mode" "$blocked"
  name="obsidian-sync.sh stops when it can't read the installed unit (${blocked##*/} blocked), marking no folder"
  if [ "$rc" -eq 0 ] || [[ $out != *"Can't read $OB_UNIT"* ]] || [ -e "$T/home/Workspace/notes/.obsidian-sync-linked" ] ||
    ! grep -qxF "$OB_GUARD" "$OB_UNIT" || grep -qE '^ob sync-setup|^systemctl --user (daemon-reload|enable|start|restart)' "$LOG"; then
    bad "$name" "exit $rc"$'\n'"$out"
  elif [ "$rc_empty" -ne 0 ] || [[ $empty != *"==> VAULTS is empty: no vaults to sync"* ]]; then
    bad "$name: an empty VAULTS no longer exits before the unit check" "exit $rc_empty"$'\n'"$empty"
  else
    ok "$name, and an empty VAULTS still exits before the check"
  fi
done
ob_guarded
rm -f "$T/home/Workspace/notes/.obsidian-sync-linked" "$T/home/.config/obsidian-headless/auth_token"
expect_ob_stop --guarded "obsidian-sync.sh stops on a linked vault's folder with no link file before it checks the sign-in" \
  "$(ob_unmarked_lines notes)"$'\n'"$ob_missing_stop" --
ob_guarded
rm -r "$T/home/Workspace/notes"
rm -f "$T/home/Workspace/journal/.obsidian-sync-linked"
expect_ob_stop --guarded "obsidian-sync.sh names a linked vault's missing folder and another's folder with no link file in one run" \
  "$(ob_missing_lines notes)"$'\n'"$(ob_unmarked_lines journal)"$'\n'"$ob_missing_stop" --
ob_guarded
out=$(obsync) && rc=0 || rc=$?
if [ "$rc" -ne 0 ] || [[ $out == *"!!"* ]]; then
  bad "obsidian-sync.sh doesn't stop on linked folders that hold their link file" "$out"
else
  ok "obsidian-sync.sh doesn't stop on linked folders that hold their link file"
fi
ob_fixture
ob_link id-team "$T/home/Workspace/notes"
expect_ob_stop "obsidian-sync.sh stops on a dir linked to another vault, naming the unlink and the merge it would make" \
  "$T/home/Workspace/notes is linked to the remote vault Team (id-team), not Personal Notes (id-notes)" \
  "ob sync-unlink --path $T/home/Workspace/notes" \
  "VAULTS names it for Personal Notes, so the next run links it there and merges those notes in" \
  "give Personal Notes a new local dir in VAULTS" --
ob_fixture
printf '%s' "$T/home/Workspace/elsewhere" >"$T/ob/links/id-notes"
expect_ob_stop "obsidian-sync.sh stops on a vault linked to another folder, naming the unit and the unlink that free it" \
  "The remote vault Personal Notes (id-notes) is already linked to $T/home/Workspace/elsewhere" \
  "systemctl --user disable --now obsidian-sync@elsewhere.service" "ob sync-unlink --path $T/home/Workspace/elsewhere" --
# The folder to free is the one another entry wants for another vault.
ob_fixture
ob_link id-notes "$T/home/Workspace/notes"
expect_ob_stop "obsidian-sync.sh warns that a folder it says to free will merge into the vault VAULTS now names for it" \
  "The remote vault Personal Notes (id-notes) is already linked to $T/home/Workspace/notes" \
  "VAULTS names it for Team, so the next run links it there and merges those notes in" -- VAULTS="archive=Personal Notes; notes=Team"
ob_fixture
printf '%s' "$T/home/Workspace/My Vault" >"$T/ob/links/id-notes"
expect_ob_stop "obsidian-sync.sh quotes a linked folder's path in the unlink it names" \
  "ob sync-unlink --path $T/home/Workspace/My\ Vault" --
out=$(obsync) || true
ob_fixture
printf '%s' "$T/home/Workspace/notes..old" >"$T/ob/links/id-notes"
out2=$(obsync) || true
if [[ $out == *"obsidian-sync@My"* || $out2 == *"obsidian-sync@notes..old"* || $out2 != *"ob sync-unlink --path $T/home/Workspace/notes..old"* ]]; then
  bad "obsidian-sync.sh names no unit for a folder no VAULTS entry could name" "$out"$'\n'"$out2"
else
  ok "obsidian-sync.sh names no unit for a folder no VAULTS entry could name"
fi
ob_fixture
expect_ob_stop "obsidian-sync.sh stops when lingering is off, naming 01-base.sh" "Run 01-base.sh as root" -- STUB_LINGER=no

ob_fixture
if ! out=$(run REPOS="app=org/app" VAULTS= STUB_RC_UNITS="obsidian-sync@old.service:active" bash "$REPO/optional/obsidian-sync.sh" 2>&1) ||
  [[ $out != *"no vaults to sync"* ]] || grep -q '^ob \|^npm ' "$LOG"; then
  bad "obsidian-sync.sh with VAULTS empty does nothing and exits 0" "$out"
elif [[ $out != *"note: obsidian-sync@old.service is set up but not in VAULTS"*"systemctl --user disable --now obsidian-sync@old.service"* ]]; then
  bad "obsidian-sync.sh with VAULTS empty still names a sync left running" "$out"
else
  ok "obsidian-sync.sh with VAULTS empty does nothing but name a sync left running"
fi

# A folder in REPOS whose sync is still running, on a box whose unit predates
# the link-file check, where a run that went on would mark app's folder and
# restart its sync along with the vaults'.
ob_repo_stop="!! app: Obsidian Sync is still set up for $(printf '%q' "$T/home/Workspace/app"), which is in REPOS, so git and Obsidian Sync both write to it.
   Stop its sync: systemctl --user disable --now obsidian-sync@app.service
   Then unlink it: ob sync-unlink --path $(printf '%q' "$T/home/Workspace/app")
!! Do this for every folder named above, then run this again."
for vaults in "notes=Personal Notes; journal=id-journal" ""; do
  ob_fixture
  mkdir -p "$T/home/Workspace/app/.git" "$T/active"
  touch "$T/active/obsidian-sync@app.service"
  expect_ob_stop --guarded "obsidian-sync.sh stops on a folder in REPOS whose sync is running, with VAULTS ${vaults:+not }empty, naming its stop and unlink" \
    "$ob_repo_stop" -- REPOS="app=org/app" VAULTS="$vaults" STUB_RC_UNITS="obsidian-sync@app.service:active"
  if [ -e "$T/home/Workspace/app/.obsidian-sync-linked" ] || grep -qE '^ob |^npm ' "$LOG"; then
    bad "obsidian-sync.sh marks no folder and runs no ob before the REPOS stop, with VAULTS ${vaults:+not }empty" "$(ls -A "$T/home/Workspace/app")"$'\n'"$(cat "$LOG")"
  elif [ "$(cat "$T/home/.config/git/ignore" 2>/dev/null)" != .obsidian-sync-linked ]; then
    bad "obsidian-sync.sh git-ignores the link file before the REPOS stop, with VAULTS ${vaults:+not }empty" "$(cat "$T/home/.config/git/ignore" 2>&1)"
  else
    ok "obsidian-sync.sh marks no folder, runs no ob and still git-ignores the link file before the REPOS stop, with VAULTS ${vaults:+not }empty"
  fi
done
ob_fixture
mkdir -p "$T/home/Workspace/app/.git" "$T/home/Workspace/api/.git"
out=$(obsync REPOS="app=org/app api=org/api" STUB_RC_UNITS="obsidian-sync@app.service:failed obsidian-sync@api.service:inactive") && rc=0 || rc=$?
name="obsidian-sync.sh doesn't stop on the folders in REPOS whose units are failed or inactive and not enabled, and marks neither"
if [ "$rc" -ne 0 ] || [[ $out == *"which is in REPOS"* ]] || ! restarted_each_vault ||
  [ -e "$T/home/Workspace/app/.obsidian-sync-linked" ] || [ -e "$T/home/Workspace/api/.obsidian-sync-linked" ]; then
  bad "$name" "exit $rc"$'\n'"$out"
else
  ok "$name"
fi
ob_fixture
out=$(obsync STUB_RC_UNITS="obsidian-sync@side.timer:active") && rc=0 || rc=$?
name="obsidian-sync.sh names no unit for a folder but a service, leaving out a timer named like one"
if [ "$rc" -ne 0 ] || [[ $out == *"side.timer"* ]]; then
  bad "$name" "exit $rc"$'\n'"$out"
else
  ok "$name"
fi
ob_fixture
expect_ob_stop --guarded "obsidian-sync.sh stops when systemd can't list the Obsidian Sync units" \
  "!! systemctl --user list-units failed, so this can't check which folders Obsidian Sync still syncs. Run this in a session as agent (ssh agent@<box name>)" \
  -- STUB_LIST_UNITS_FAIL=1

# The link file in the box user's global git ignore: the default file, once
# however often it runs, or the file core.excludesFile names, after a last
# line with no newline, also when an include sets it. A git config that can't
# be read, a relative core.excludesFile, an ignore file a git repo tracks and
# one that can't be written each stop the run.
ob_ignore="$T/home/.config/git/ignore"
fresh_home
first=$(run REPOS="app=org/app" VAULTS= bash "$REPO/optional/obsidian-sync.sh" 2>&1) && rc=0 || rc=$?
again=$(run REPOS="app=org/app" VAULTS= bash "$REPO/optional/obsidian-sync.sh" 2>&1) && rc2=0 || rc2=$?
name="obsidian-sync.sh lists the link file once in the default global git ignore, however often it runs"
if [ "$rc" -ne 0 ] || [ "$rc2" -ne 0 ] || [ "$(cat "$ob_ignore" 2>/dev/null)" != .obsidian-sync-linked ]; then
  bad "$name" "exit $rc, $rc2"$'\n'"$first"$'\n'"$again"$'\n'"$(cat "$ob_ignore" 2>&1)"
elif [[ $first != *"==> git ignores .obsidian-sync-linked for the box user ($ob_ignore), so a vault put on GitHub doesn't carry it"* || $again == *"git ignores"* ]]; then
  bad "$name: the line it prints" "$first"$'\n'"$again"
else
  ok "$name"
fi
fresh_home
printf '[core]\n\texcludesFile = ~/my-ignore\n' >"$T/home/.gitconfig"
printf '*.log' >"$T/home/my-ignore"
out=$(run REPOS="app=org/app" VAULTS= bash "$REPO/optional/obsidian-sync.sh" 2>&1) && rc=0 || rc=$?
if [ "$rc" -ne 0 ] || [ "$(cat "$T/home/my-ignore")" != $'*.log\n.obsidian-sync-linked' ] || [ -e "$ob_ignore" ]; then
  bad "obsidian-sync.sh adds the link file to the git ignore core.excludesFile names, on a line of its own" "exit $rc"$'\n'"$out"$'\n'"$(cat "$T/home/my-ignore")"
else
  ok "obsidian-sync.sh adds the link file to the git ignore core.excludesFile names, on a line of its own"
fi
fresh_home
printf '[include]\n\tpath = ~/inc.gitconfig\n' >"$T/home/.gitconfig"
printf '[core]\n\texcludesFile = ~/my-ignore\n' >"$T/home/inc.gitconfig"
out=$(run REPOS="app=org/app" VAULTS= bash "$REPO/optional/obsidian-sync.sh" 2>&1) && rc=0 || rc=$?
name="obsidian-sync.sh adds the link file to the git ignore a core.excludesFile set through include.path names"
if [ "$rc" -ne 0 ] || [ "$(cat "$T/home/my-ignore" 2>&1)" != .obsidian-sync-linked ] || [ -e "$ob_ignore" ]; then
  bad "$name" "exit $rc"$'\n'"$out"
else
  ok "$name"
fi
fresh_home
printf '[core]\n\texcludesFile = .gitignore\n' >"$T/home/.gitconfig"
if out=$(cd "$T/home" && run REPOS="app=org/app" VAULTS= bash "$REPO/optional/obsidian-sync.sh" 2>&1) ||
  [[ $out != *"!! core.excludesFile is .gitignore, not a full path, so this can't tell which file git reads in a vault. Set it to a full path or one starting ~/, then run this again"* ]] ||
  [ -e "$T/home/.gitignore" ] || [ -e "$ob_ignore" ]; then
  bad "obsidian-sync.sh stops on a relative core.excludesFile, writing no ignore file" "$out"
else
  ok "obsidian-sync.sh stops on a relative core.excludesFile, writing no ignore file"
fi
fresh_home
mkdir -p "$T/home/.config"
: >"$T/home/.config/git"
if out=$(run REPOS="app=org/app" VAULTS= bash "$REPO/optional/obsidian-sync.sh" 2>&1) ||
  [[ $out != *"!! Can't write $ob_ignore, so git doesn't ignore .obsidian-sync-linked. Add that line to it by hand, then run this again"* ]]; then
  bad "obsidian-sync.sh stops when it can't write the global git ignore" "$out"
else
  ok "obsidian-sync.sh stops when it can't write the global git ignore"
fi
rm -f "$T/home/.config/git"
fresh_home
mkdir -p "$T/home/dotfiles"
printf '*.log\n' >"$T/home/dotfiles/gitignore"
run git init -q "$T/home/dotfiles" >/dev/null 2>&1
run git -C "$T/home/dotfiles" add gitignore >/dev/null 2>&1
tracked="!! $(realpath "$T/home/dotfiles/gitignore") is tracked in a git repo, so this doesn't change it. Add the line .obsidian-sync-linked to it there and commit it, then run this again"
printf '[core]\n\texcludesFile = ~/dotfiles/gitignore\n' >"$T/home/.gitconfig"
if out=$(run REPOS="app=org/app" VAULTS= bash "$REPO/optional/obsidian-sync.sh" 2>&1) || [[ $out != *"$tracked"* ]] ||
  [ "$(cat "$T/home/dotfiles/gitignore")" != '*.log' ] || [ -e "$ob_ignore" ]; then
  bad "obsidian-sync.sh stops on a global git ignore a git repo tracks, leaving it unchanged" "$out"
else
  ok "obsidian-sync.sh stops on a global git ignore a git repo tracks, leaving it unchanged"
fi
rm "$T/home/.gitconfig"
mkdir -p "$T/home/.config/git"
ln -s ../../dotfiles/gitignore "$ob_ignore"
if out=$(run REPOS="app=org/app" VAULTS= bash "$REPO/optional/obsidian-sync.sh" 2>&1) || [[ $out != *"$tracked"* ]] ||
  [ "$(cat "$T/home/dotfiles/gitignore")" != '*.log' ]; then
  bad "obsidian-sync.sh stops on a default git ignore linked to a file a git repo tracks, leaving it unchanged" "$out"
else
  ok "obsidian-sync.sh stops on a default git ignore linked to a file a git repo tracks, leaving it unchanged"
fi
fresh_home
printf '[core\n' >"$T/home/.gitconfig"
if out=$(run REPOS="app=org/app" VAULTS= bash "$REPO/optional/obsidian-sync.sh" 2>&1) ||
  [[ $out != *"!! git config failed, so this can't git-ignore .obsidian-sync-linked"* ]] || [ -e "$ob_ignore" ]; then
  bad "obsidian-sync.sh stops when it can't read the global git config" "$out"
else
  ok "obsidian-sync.sh stops when it can't read the global git config"
fi

ob_fixture
out=$(obsync STUB_OB_SETUP_FAIL=1) && rc=0 || rc=$?
if [ "$rc" -eq 0 ] || [[ $out != *"ob sync-setup for notes failed"* ]] || [ ! -d "$T/home/Workspace/notes" ] ||
  [ -e "$T/home/Workspace/notes/.obsidian-sync-linked" ]; then
  bad "obsidian-sync.sh writes no link file in a folder whose sync-setup failed" "$out"$'\n'"$(ls -A "$T/home/Workspace/notes" 2>&1)"
else
  ok "obsidian-sync.sh writes no link file in a folder whose sync-setup failed"
fi

ob_fixture
rm "$T/ob/version"
first=$(obsync REPOS="app=org/app") && rc=0 || rc=$?
setups=$(grep '^ob sync-setup' "$LOG" || true)
if [ "$rc" -ne 0 ]; then
  bad "obsidian-sync.sh first run: exited non-zero" "$first"
elif ! grep -qx "npm install -g obsidian-headless@$OB_PIN" "$LOG"; then
  bad "obsidian-sync.sh first run installs the pinned client" "$(cat "$LOG")"
elif [ "$setups" != "ob sync-setup --vault id-notes --path $T/home/Workspace/notes --device-name Cloud box"$'\n'"ob sync-setup --vault id-journal --path $T/home/Workspace/journal --device-name Cloud box" ]; then
  bad "obsidian-sync.sh first run links each vault once, by its resolved ID" "$setups"
elif [ ! -f "$OB_UNIT" ] || ! grep -qxF "ExecStart=/bin/bash -lc 'unset OBSIDIAN_AUTH_TOKEN; exec ob sync --continuous --path %h/Workspace/%i'" "$OB_UNIT"; then
  bad "obsidian-sync.sh first run writes the unit" "$(cat "$OB_UNIT" 2>&1)"
elif ! grep -qxF 'WorkingDirectory=%h/Workspace/%i' "$OB_UNIT" || ! grep -qxF 'RestartPreventExitStatus=200' "$OB_UNIT" ||
  ! grep -qxF "$OB_GUARD" "$OB_UNIT"; then
  bad "obsidian-sync.sh first run's unit starts only in a folder that exists and holds its link file, and stays down without one" "$(cat "$OB_UNIT")"
elif [ ! -f "$T/home/Workspace/notes/.obsidian-sync-linked" ] || [ ! -f "$T/home/Workspace/journal/.obsidian-sync-linked" ]; then
  bad "obsidian-sync.sh first run writes the link file in each folder it links" "$(ls -A "$T/home/Workspace"/* 2>&1)"
elif ! restarted_each_vault; then
  bad "obsidian-sync.sh first run starts each unit" "$(cat "$LOG")"
elif [[ $first != *"notes ($T/home/Workspace/notes): Personal Notes, active"* || $first != *"journal ($T/home/Workspace/journal): Journal, active"* ]]; then
  bad "obsidian-sync.sh first run ends naming each vault active" "$first"
elif [[ $first != *'  find <vault on the laptop>/.claude \( -type l -o -type f -links +1 \)'*"scp -r <vault on the laptop>/.claude agent@<box name>:Workspace/notes/"* ]]; then
  bad "obsidian-sync.sh first run ends with the link check, then the .claude copy line" "$first"
elif [[ $first != *"so a vault's"$'\n'".obsidian settings stay where they are unless ob sync-config turns them on."* || $first == *except* ]]; then
  bad "obsidian-sync.sh first run says a vault's .obsidian settings don't sync" "$first"
elif ! leaks "$first"; then
  bad "obsidian-sync.sh first run prints no sign-in token or password" "$first"
else
  ok "obsidian-sync.sh first run installs the client, links each vault once by ID, marks its folder and starts each unit"
fi

: >"$LOG"
again=$(obsync REPOS="app=org/app") && rc=0 || rc=$?
if [ "$rc" -ne 0 ] || grep -qE '^ob sync-setup|^npm install|^systemctl --user (re)?start' "$LOG" ||
  [ "$(grep -c ': running, unchanged' <<<"$again")" != 2 ]; then
  bad "obsidian-sync.sh run again with nothing changed links, installs and restarts nothing" "$again"$'\n'"$(cat "$LOG")"
else
  ok "obsidian-sync.sh run again with nothing changed links, installs and restarts nothing"
fi

: >"$LOG"
echo 0.0.0-older >"$T/ob/version"
bumped=$(obsync REPOS="app=org/app") && rc=0 || rc=$?
if [ "$rc" -ne 0 ] || ! grep -qx "npm install -g obsidian-headless@$OB_PIN" "$LOG" || grep -q '^ob sync-setup' "$LOG" ||
  ! restarted_each_vault; then
  bad "obsidian-sync.sh with the pin changed reinstalls and restarts every unit" "$bumped"$'\n'"$(cat "$LOG")"
else
  ok "obsidian-sync.sh with the pin changed reinstalls and restarts every unit"
fi

# The install happens, then the sign-in check stops the run before any
# restart. The next run still owes every unit a restart.
: >"$LOG"
echo 0.0.0-older >"$T/ob/version"
obsync REPOS="app=org/app" STUB_OB_REFUSED=1 >/dev/null || true
: >"$LOG"
resumed=$(obsync REPOS="app=org/app") && rc=0 || rc=$?
if [ "$rc" -ne 0 ] || grep -q '^npm install' "$LOG" || ! restarted_each_vault; then
  bad "obsidian-sync.sh restarts every unit on the run after one that installed the client and stopped" "$resumed"$'\n'"$(cat "$LOG")"
else
  ok "obsidian-sync.sh restarts every unit on the run after one that installed the client and stopped"
fi

: >"$LOG"
# Started in the same second as the sign-in, which may be before it.
signed=$(obsync REPOS="app=org/app" STUB_STARTED_AT="$OB_SIGNED_IN_AT") && rc=0 || rc=$?
if [ "$rc" -ne 0 ] || ! restarted_each_vault || [[ $signed != *"the owner signed in to Obsidian since it started"* ]]; then
  bad "obsidian-sync.sh restarts each running sync that started before the latest Obsidian sign-in" "$signed"$'\n'"$(cat "$LOG")"
else
  ok "obsidian-sync.sh restarts each running sync that started before the latest Obsidian sign-in"
fi

# Every unit reports active, so the new link is the only reason to restart one.
: >"$LOG"
added=$(obsync REPOS="app=org/app" VAULTS="notes=Personal Notes; journal=id-journal; team=Team" STUB_ACTIVE=yes) && rc=0 || rc=$?
if [ "$rc" -ne 0 ] || [ "$(grep '^ob sync-setup' "$LOG")" != "ob sync-setup --vault id-team --path $T/home/Workspace/team --device-name Cloud box" ] ||
  [ "$(grep '^systemctl --user restart' "$LOG")" != "systemctl --user restart obsidian-sync@team.service" ]; then
  bad "obsidian-sync.sh links a vault added later, a shared one, and restarts only its unit" "$added"$'\n'"$(cat "$LOG")"
else
  ok "obsidian-sync.sh links a vault added later, a shared one, and restarts only its unit"
fi

# notes was unlinked by hand while its sync ran, so the new link has to reach
# the running process.
: >"$LOG"
rm "$T/ob/links/id-notes"
relinked=$(obsync REPOS="app=org/app" STUB_ACTIVE=yes) && rc=0 || rc=$?
if [ "$rc" -ne 0 ] || [ "$(grep '^ob sync-setup' "$LOG")" != "ob sync-setup --vault id-notes --path $T/home/Workspace/notes --device-name Cloud box" ] ||
  [ "$(grep '^systemctl --user restart' "$LOG")" != "systemctl --user restart obsidian-sync@notes.service" ]; then
  bad "obsidian-sync.sh restarts a running sync whose folder it links again" "$relinked"$'\n'"$(cat "$LOG")"
else
  ok "obsidian-sync.sh restarts a running sync whose folder it links again"
fi

: >"$LOG"
mkdir -p "$(dirname "$OB_UNIT")"
echo "# edited by hand" >>"$OB_UNIT"
fixed=$(obsync REPOS="app=org/app" STUB_RC_UNITS="obsidian-sync@team.service:active") && rc=0 || rc=$?
if [ "$rc" -ne 0 ] || grep -q 'edited by hand' "$OB_UNIT" || grep -q '^ob sync-setup' "$LOG" ||
  ! restarted_each_vault; then
  bad "obsidian-sync.sh puts back a changed unit file and restarts every unit" "$fixed"$'\n'"$(cat "$LOG")"
else
  ok "obsidian-sync.sh puts back a changed unit file and restarts every unit"
fi
# team's folder and running unit are left from when VAULTS named it, above.
if [[ $fixed == *"note: obsidian-sync@team.service is set up but not in VAULTS"*"systemctl --user disable --now obsidian-sync@team.service"* &&
  $fixed == *"==> team (not in VAULTS): (re)starting its sync – it is new, or the client or the unit file changed"* ]] &&
  [ "$(unit_calls team)" = 'systemctl --user restart obsidian-sync@team.service' ]; then
  ok "obsidian-sync.sh names a running unit for a vault no longer in VAULTS, and restarts it after a unit-file change"
else
  bad "obsidian-sync.sh names a running unit for a vault no longer in VAULTS, and restarts it after a unit-file change" "$fixed"$'\n'"$(cat "$LOG")"
fi

# Boxes built before the unit checked for the link file, before it kept a sync
# whose folder is missing down, and before it named a working directory.
for older in ExecCondition 'ExecCondition RestartPreventExitStatus' 'ExecCondition WorkingDirectory RestartPreventExitStatus'; do
  : >"$LOG"
  for line in $older; do sed -i "/^$line=/d" "$OB_UNIT"; done
  upgraded=$(obsync REPOS="app=org/app") && rc=0 || rc=$?
  name="obsidian-sync.sh rewrites an older box's unit without ${older// / or } and restarts every sync"
  if [ "$rc" -ne 0 ] || ! grep -qxF 'WorkingDirectory=%h/Workspace/%i' "$OB_UNIT" || ! grep -qxF 'RestartPreventExitStatus=200' "$OB_UNIT" ||
    ! grep -qxF "$OB_GUARD" "$OB_UNIT" ||
    ! grep -qx 'systemctl --user daemon-reload' "$LOG" || grep -q '^ob sync-setup' "$LOG" || ! restarted_each_vault; then
    bad "$name" "$upgraded"$'\n'"$(cat "$LOG")"
  else
    ok "$name"
  fi
done

# A box whose unit predates the check: notes is linked with no link file, side
# is a running sync a session added, and journal's file is left from a run that
# marked it and then stopped.
ob_guarded
rm -f "$T/home/Workspace/notes/.obsidian-sync-linked"
sed -i '/^ExecCondition=/d' "$OB_UNIT"
mkdir -p "$T/home/Workspace/side"
touch "$T/active/obsidian-sync@side.service"
out=$(obsync STUB_RC_UNITS="obsidian-sync@side.service:active") && rc=0 || rc=$?
name="obsidian-sync.sh marks each linked folder and each other sync's folder as it installs the unit's check, then restarts every sync"
if [ "$rc" -ne 0 ] || [[ $out == *"!!"* ]] || ! grep -qxF "$OB_GUARD" "$OB_UNIT" ||
  ! grep -qx 'systemctl --user daemon-reload' "$LOG" || ! restarted_each_vault ||
  [ "$(unit_calls side)" != 'systemctl --user restart obsidian-sync@side.service' ]; then
  bad "$name" "$out"$'\n'"$(cat "$LOG")"
elif [ ! -f "$T/home/Workspace/notes/.obsidian-sync-linked" ] || [ ! -f "$T/home/Workspace/side/.obsidian-sync-linked" ] ||
  [[ $out != *"==> notes: marked as linked (.obsidian-sync-linked)"*"==> notes: (re)starting its sync"* ||
  $out != *"==> side: marked as linked (.obsidian-sync-linked)"*"==> side (not in VAULTS): (re)starting its sync"* ||
  $out == *"==> journal: marked"* ]]; then
  bad "$name: the link files" "$out"
else
  ok "$name"
fi

# Once the unit has the check, rewriting it marks nothing: side's sync lost its
# link file while running, so its restart is skipped.
ob_guarded
mkdir -p "$T/home/Workspace/side"
touch "$T/active/obsidian-sync@side.service"
echo "# edited by hand" >>"$OB_UNIT"
out=$(obsync STUB_RC_UNITS="obsidian-sync@side.service:active" STUB_JOURNAL="obsidian-sync@side.service: Skipped due to 'exec-condition'.") && rc=0 || rc=$?
name="obsidian-sync.sh marks no folder when it rewrites a unit that already checks for the link file, and names the skipped start"
if [ "$rc" -ne 1 ] || grep -q 'edited by hand' "$OB_UNIT" || [ -e "$T/home/Workspace/side/.obsidian-sync-linked" ] ||
  [[ $out == *"marked as linked"* || $out != *"!! side: not active"$'\n'"   Its start was skipped: $T/home/Workspace/side has no .obsidian-sync-linked"* ]]; then
  bad "$name" "exit $rc"$'\n'"$out"
else
  ok "$name"
fi

# A unit that is down after the wait: ob puts the subscription and a deleted
# vault behind its sign-in error, so each is named by its own cause.
ob_down() { # name, journal, expected text
  ob_fixture
  local out
  if out=$(obsync STUB_DOWN=1 STUB_JOURNAL="$2"); then
    bad "$1: exited 0" "$out"
  elif [[ $out != *"!! notes: not active"* || $out != *"$3"* || $out == *"isn't in VAULTS"* ]]; then
    bad "$1" "$out"
  else
    ok "$1"
  fi
}
ob_down "obsidian-sync.sh names an expired Sync subscription, not the sign-in" \
  "Failed to authenticate: Your subscription to Obsidian Sync has expired" "the Obsidian Sync subscription has expired"
ob_down "obsidian-sync.sh names a deleted remote vault, not the sign-in" \
  $'Failed to authenticate: Vault not found\nThe connected remote vault no longer exists.' "was deleted or renamed in Obsidian Sync"
ob_down "obsidian-sync.sh names a refused sign-in with ob logout and ob login" \
  "Failed to authenticate: Invalid token" "After a refusal, the owner runs ob logout first, then ob login"
ob_down "obsidian-sync.sh names the cause in the latest failed start, not an earlier one" \
  $'Encryption key not found. Run setup again.\nNo account logged in. Run "ob login" first.' "Obsidian is signed out, or refused the stored sign-in"

if grep -q '^journalctl --user -u obsidian-sync@notes.service -I ' "$LOG"; then
  ok "obsidian-sync.sh reads only a down unit's latest start from the journal"
else
  bad "obsidian-sync.sh reads only a down unit's latest start from the journal" "$(cat "$LOG")"
fi
ob_down "obsidian-sync.sh keeps the rerun for an expired subscription on a vault in VAULTS" \
  "Failed to authenticate: Your subscription to Obsidian Sync has expired" \
  "   Owner's step: the Obsidian Sync subscription has expired. Renew it in Obsidian's account settings, then run this again."
ob_down "obsidian-sync.sh names the unlink and a rerun for a missing encryption key on a vault in VAULTS" \
  "Encryption key not found. Run setup again." \
  "   The vault's stored encryption key is missing. Unlink it, then run this again and the owner types the encryption password:
     ob sync-unlink --path $T/home/Workspace/notes"
ob_down "obsidian-sync.sh names a start skipped for want of the link file, with the touch and a rerun, on a vault in VAULTS" \
  "obsidian-sync@notes.service: Skipped due to 'exec-condition'." \
  "   Its start was skipped: $T/home/Workspace/notes has no .obsidian-sync-linked, so it may not be the folder that was linked. If every note and attachment is there: touch $(printf '%q' "$T/home/Workspace/notes")/.obsidian-sync-linked, then run this again"

# A folder removed during the settle wait, whose start systemd skips because
# its chdir fails inside the condition: put first on PATH, this sleep removes
# ~/Workspace/$STUB_SLEEP_RM.
mkdir -p "$T/rmsleep"
STUBS="$T/rmsleep" stub sleep 'rm -rf "$HOME/Workspace/${STUB_SLEEP_RM:?}"'
RM_SLEEP="PATH=$T/rmsleep:$STUBS:/usr/bin:/bin:/usr/sbin:/sbin"
ob_fixture
mkdir -p "$T/stays-down"
touch "$T/stays-down/obsidian-sync@notes.service"
out=$(obsync "$RM_SLEEP" STUB_SLEEP_RM=notes STUB_JOURNAL="obsidian-sync@notes.service: Skipped due to 'exec-condition'.") && rc=0 || rc=$?
name="obsidian-sync.sh names the missing-folder recovery, and no touch, for a vault in VAULTS whose folder went missing during the wait"
if [ "$rc" -ne 1 ] || [ -e "$T/home/Workspace/notes" ] ||
  [[ $out != *"!! notes: not active"$'\n'"   Its start was skipped: $T/home/Workspace/notes is missing. A sync that starts on an empty or part-filled folder there deletes the missing notes and attachments from Obsidian on every device."$'\n'"$(ob_missing_lines notes | tail -n +2)"$'\n'"    journal ("* ]] ||
  [[ $out == *"touch "* ]]; then
  bad "$name" "exit $rc"$'\n'"$out"
else
  ok "$name"
fi

# A sync that started under an earlier pin restarts, even with the pinned
# client already installed.
ob_fixture
obsync >/dev/null || true
mkdir -p "$T/home/.config/obsidian-sync/started"
printf '0.0.0-older\n' >"$T/home/.config/obsidian-sync/started/notes.started"
: >"$LOG"
out=$(obsync) && rc=0 || rc=$?
if [ "$rc" -ne 0 ] || grep -q '^npm install' "$LOG" || [ "$(grep '^systemctl --user restart' "$LOG")" != "systemctl --user restart obsidian-sync@notes.service" ]; then
  bad "obsidian-sync.sh restarts a sync that started under an earlier pin" "$out"$'\n'"$(cat "$LOG")"
else
  ok "obsidian-sync.sh restarts a sync that started under an earlier pin"
fi

# An install clears the restart records and nothing beside them.
ob_fixture
obsync >/dev/null || true
echo kept >"$T/home/.config/obsidian-sync/other-file"
echo 0.0.0-older >"$T/ob/version"
obsync >/dev/null || true
if [ "$(cat "$T/home/.config/obsidian-sync/other-file" 2>/dev/null)" = kept ]; then
  ok "obsidian-sync.sh clears only its own restart records"
else
  bad "obsidian-sync.sh clears only its own restart records" "$(ls -la "$T/home/.config/obsidian-sync" 2>&1)"
fi

# A vault dir whose name starts with a dot still restarts after an install.
ob_fixture
obsync VAULTS=".hidden=Personal Notes" >/dev/null || true
echo 0.0.0-older >"$T/ob/version"
: >"$LOG"
out=$(obsync VAULTS=".hidden=Personal Notes") || true
if grep -qx 'systemctl --user restart obsidian-sync@.hidden.service' "$LOG"; then
  ok "obsidian-sync.sh restarts a dot-named vault's sync after an install"
else
  bad "obsidian-sync.sh restarts a dot-named vault's sync after an install" "$out"$'\n'"$(cat "$LOG")"
fi

# Syncs for folders not in VAULTS, on top of the two vaults' first run. Each
# <dir> given is a folder in ~/Workspace whose unit is running.
ob_records="$T/home/.config/obsidian-sync/started"
ob_strays() {
  ob_guarded
  local d
  for d; do
    mkdir -p "$T/home/Workspace/$d"
    touch "$T/home/Workspace/$d/.obsidian-sync-linked" "$T/active/obsidian-sync@$d.service"
  done
}
ob_stray_line="==> side (not in VAULTS): (re)starting its sync – "

ob_strays side
first=$(obsync STUB_RC_UNITS="obsidian-sync@side.service:active") && rc=0 || rc=$?
: >"$LOG"
again=$(obsync STUB_RC_UNITS="obsidian-sync@side.service:active") && rc2=0 || rc2=$?
name="obsidian-sync.sh restarts a running sync not in VAULTS once it has no record, then leaves it while its record matches and it started after the sign-in"
if [ "$rc" -ne 0 ] || [[ $first != *"${ob_stray_line}it is new, or the client or the unit file changed"*"==> Waiting 0s"*"    side ($T/home/Workspace/side): active"* ]] ||
  [ "$(cat "$ob_records/side.started" 2>/dev/null)" != "$OB_PIN" ]; then
  bad "$name: the first run" "$first"
elif [ "$rc2" -ne 0 ] || [ -n "$(unit_calls side)" ] || [[ $again == *"==> side"* || $again == *"    side ("* ||
  $again != *"note: obsidian-sync@side.service is set up but not in VAULTS"* ]]; then
  bad "$name" "$again"$'\n'"$(cat "$LOG")"
else
  ok "$name"
fi

for when in "a day before" "in the same second as"; do
  at=$OB_SIGNED_IN_AT
  [ "$when" != "a day before" ] || at=$((at - 86400))
  ob_strays side
  mkdir -p "$ob_records"
  echo "$OB_PIN" >"$ob_records/side.started"
  touch -d 2020-01-01 "$ob_records/side.started"
  out=$(obsync STUB_RC_UNITS="obsidian-sync@side.service:active" STUB_STARTED_AT="$at") && rc=0 || rc=$?
  name="obsidian-sync.sh restarts a running sync not in VAULTS that started $when the latest Obsidian sign-in, and writes its record"
  if [ "$rc" -ne 0 ] || [ "$(unit_calls side)" != 'systemctl --user restart obsidian-sync@side.service' ] ||
    [[ $out != *"${ob_stray_line}the owner signed in to Obsidian since it started"* ]]; then
    bad "$name" "$out"$'\n'"$(cat "$LOG")"
  elif [ "$(cat "$ob_records/side.started")" != "$OB_PIN" ] || [ "$(stat -c %Y "$ob_records/side.started")" = "$OB_SIGNED_IN_AT" ]; then
    bad "$name: the record" "$(ls -l --time-style=+%s "$ob_records")"
  else
    ok "$name"
  fi
done

ob_strays side
echo "$OB_PIN" >"$ob_records/side.started"
out=$(obsync STUB_RC_UNITS="obsidian-sync@side.service:active" STUB_SHOW_FAILS=obsidian-sync@side.service 2>&1) && rc=0 || rc=$?
if [ "$rc" -ne 4 ] || [ -n "$(unit_calls side)" ] || [[ $out == *"==> side"* ]]; then
  bad "obsidian-sync.sh stops, restarting nothing, when it can't read a running sync's start time" "rc=$rc"$'\n'"$out"$'\n'"$(cat "$LOG")"
else
  ok "obsidian-sync.sh stops, restarting nothing, when it can't read a running sync's start time"
fi

ob_strays side other
for d in side other; do echo "$OB_PIN" >"$ob_records/$d.started"; done
echo 0.0.0-older >"$T/ob/version"
out=$(obsync STUB_RC_UNITS="obsidian-sync@side.service:active obsidian-sync@other.service:active") && rc=0 || rc=$?
if [ "$rc" -ne 0 ] || [ "$(unit_calls 'side|other')" != $'systemctl --user restart obsidian-sync@side.service\nsystemctl --user restart obsidian-sync@other.service' ] ||
  [[ $out != *"${ob_stray_line}it is new, or the client or the unit file changed"* ]]; then
  bad "obsidian-sync.sh restarts each running sync not in VAULTS after a client install" "$out"$'\n'"$(cat "$LOG")"
else
  ok "obsidian-sync.sh restarts each running sync not in VAULTS after a client install"
fi

# Each would restart, having no record, but for one condition: idle isn't
# running, nofolder has no folder, and the rest aren't plain names.
ob_strays x..y a+b
mkdir -p "$T/home/Workspace/idle"
touch "$T/active/obsidian-sync@..service" "$T/active/obsidian-sync@nofolder.service"
out=$(obsync STUB_RC_UNITS="obsidian-sync@idle.service:inactive obsidian-sync@..service:active obsidian-sync@x..y.service:active obsidian-sync@a+b.service:active obsidian-sync@nofolder.service:active") && rc=0 || rc=$?
name="obsidian-sync.sh restarts no sync not in VAULTS that isn't running, has no folder or isn't a plain name, and names each"
if [ "$rc" -ne 0 ] || [ -n "$(unit_calls 'idle|\.|x\.\.y|a\+b|nofolder')" ]; then
  bad "$name" "$out"$'\n'"$(cat "$LOG")"
elif [[ $out != *"obsidian-sync@idle.service is set up"* || $out != *"obsidian-sync@..service is set up"* || $out != *"obsidian-sync@x..y.service is set up"* ||
  $out != *"obsidian-sync@a+b.service is set up"* || $out != *"obsidian-sync@nofolder.service is set up"* ]]; then
  bad "$name: the notes" "$out"
else
  ok "$name"
fi

# A restarted sync not in VAULTS that stays down. A later run skips it while
# it is down, so its report names no rerun, except in the sign-in steps, and
# ends by saying it retries by itself, except when its remote vault is gone.
ob_stray_stays_down() {
  ob_strays side
  mkdir -p "$T/stays-down"
  touch "$T/stays-down/obsidian-sync@side.service"
}
ob_stray_retry="   side isn't in VAULTS, so running this again skips it while it is down. Its sync retries every 30 seconds, so it comes back by itself once the cause is fixed. Check with: systemctl --user status obsidian-sync@side.service"
# Leaves the run's output in out.
ob_stray_down() { # name, journal, expected text, what ends the output after it (default: the retry line), then any more overrides
  local st tail=${4-$'\n'"$ob_stray_retry"}
  out=$(obsync STUB_RC_UNITS="obsidian-sync@side.service:active" STUB_JOURNAL="$2" "${@:5}") && st=0 || st=$?
  if [ "$st" -ne 1 ] || [[ $out != *"!! side: not active"$'\n'* || $out != *"$3$tail" ]]; then
    bad "$1" "exit $st"$'\n'"$out"
  elif [[ $3 != *"run this again"* && $out == *"run this again"* ]]; then
    bad "$1: names a rerun" "$out"
  else
    ok "$1"
  fi
}

ob_stray_stays_down
if out=$(obsync STUB_RC_UNITS="obsidian-sync@side.service:active" STUB_JOURNAL="Failed to authenticate: Vault not found"); then
  bad "obsidian-sync.sh reports a restarted sync not in VAULTS that stayed down: exited 0" "$out"
elif [[ $out != *"!! side: not active"* || $out != *"   The remote vault linked at $T/home/Workspace/side was deleted or renamed in Obsidian Sync."* ||
  $out == *"Fix its entry in VAULTS"* || $out != *"    notes ($T/home/Workspace/notes): Personal Notes, active"* ]]; then
  bad "obsidian-sync.sh reports a restarted sync not in VAULTS that stayed down, naming its folder for the vault" "$out"
elif [[ $out == *"so running this again skips it"* ]]; then
  bad "obsidian-sync.sh gives a restarted sync not in VAULTS whose remote vault is gone no retry line" "$out"
else
  ok "obsidian-sync.sh reports a restarted sync not in VAULTS that stayed down, naming its folder for the vault and no retry line, and exits 1"
fi

ob_stray_stays_down
ob_stray_down "obsidian-sync.sh names no rerun for an expired subscription on a restarted sync not in VAULTS, and ends with its retry line" \
  "Failed to authenticate: Your subscription to Obsidian Sync has expired" \
  "   Owner's step: the Obsidian Sync subscription has expired. Renew it in Obsidian's account settings."
ob_stray_stays_down
printf '%s' "$T/home/Workspace/side" >"$T/ob/links/id-side"
ob_stray_down "obsidian-sync.sh names the relink, with the linked vault's ID, for a missing encryption key on a restarted sync not in VAULTS" \
  "Encryption key not found. Run setup again." \
  "   The vault's stored encryption key is missing. The owner relinks it in their own box-user session and types the encryption password when asked (the box skill's \"A new Obsidian vault\", step 2):
     ob sync-unlink --path $T/home/Workspace/side
     ob sync-setup --vault \"id-side\" --path $T/home/Workspace/side --device-name \"Cloud box\""
ob_stray_stays_down
ob_stray_down "obsidian-sync.sh names the relink, and where to find the vault's ID, for a missing encryption key on a restarted sync not in VAULTS with no link" \
  "Encryption key not found. Run setup again." \
  "     ob sync-setup --vault \"<ID>\" --path $T/home/Workspace/side --device-name \"Cloud box\"
   ob sync-list-remote lists the vault IDs."
ob_stray_stays_down
printf '%s' "$T/home/Workspace/side" >"$T/ob/links/id-\$(touch pwned)"
ob_stray_down "obsidian-sync.sh prints no linked vault ID that isn't safe to paste for a missing encryption key on a restarted sync not in VAULTS" \
  "Encryption key not found. Run setup again." \
  "     ob sync-setup --vault \"<ID>\" --path $T/home/Workspace/side --device-name \"Cloud box\"
   ob sync-list-remote lists the vault IDs."
ob_stray_stays_down
printf '%s' "$T/home/Workspace/side" >"$T/ob/links/id-side"$'\n'"backup"
ob_stray_down "obsidian-sync.sh prints no part of a linked vault ID that holds a newline for a missing encryption key on a restarted sync not in VAULTS" \
  "Encryption key not found. Run setup again." \
  "     ob sync-setup --vault \"<ID>\" --path $T/home/Workspace/side --device-name \"Cloud box\"
   ob sync-list-remote lists the vault IDs."
ob_stray_stays_down
printf '%s' "$T/home/Workspace/side" >"$T/ob/links/id-side"
ob_stray_down "obsidian-sync.sh names a skipped start of a restarted sync not in VAULTS with the touch and its restart, then the move-aside and relink with the linked vault's ID, and no retry line" \
  "obsidian-sync@side.service: Skipped due to 'exec-condition'." \
  "   Its start was skipped: $T/home/Workspace/side has no .obsidian-sync-linked, so it may not be the folder that was linked. If every note and attachment is there: touch $(printf '%q' "$T/home/Workspace/side")/.obsidian-sync-linked, then: systemctl --user restart obsidian-sync@side.service
   Otherwise move it aside and relink it in the owner's own box-user session, which downloads the notes into a new folder, then mark it and start it (the box skill's \"A new Obsidian vault\", steps 2 and 3):
     ob sync-unlink --path $T/home/Workspace/side
     ob sync-setup --vault \"id-side\" --path $T/home/Workspace/side --device-name \"Cloud box\"" ""
ob_stray_stays_down
printf '%s' "$T/home/Workspace/side" >"$T/ob/links/id-side"
ob_stray_down "obsidian-sync.sh names the put-back and the relink, and no retry line, for a restarted sync not in VAULTS whose folder went missing during the wait" \
  "obsidian-sync@side.service: Skipped due to 'exec-condition'." \
  "   Its start was skipped: $T/home/Workspace/side is missing. A sync that starts on an empty or part-filled folder there deletes the missing notes and attachments from Obsidian on every device.
$(ob_missing_lines side | sed -n 2p)
   Then put the whole folder back, every note and attachment, and start it again: systemctl --user enable --now obsidian-sync@side.service
   Or relink it in the owner's own box-user session, which downloads the notes into a new folder, then mark it and start it (the box skill's \"A new Obsidian vault\", steps 2 and 3):
     ob sync-unlink --path $T/home/Workspace/side
     ob sync-setup --vault \"id-side\" --path $T/home/Workspace/side --device-name \"Cloud box\"
$(ob_missing_lines side | tail -n 1)" "" "$RM_SLEEP" STUB_SLEEP_RM=side
name="obsidian-sync.sh leaves the missing folder of a sync not in VAULTS missing, and names no touch for it"
if [ -e "$T/home/Workspace/side" ] || [[ $out == *"touch "* ]]; then
  bad "$name" "$out"
else
  ok "$name"
fi
ob_stray_stays_down
ob_stray_down "obsidian-sync.sh keeps the sign-in steps' rerun for a restarted sync not in VAULTS, and ends with its retry line" \
  "Failed to authenticate: Invalid token" \
  "   Obsidian is signed out, or refused the stored sign-in. After a refusal, the owner runs ob logout first, then ob login. If Obsidian couldn't be reached, run this again once the box is online.
   Owner's step: run ob login in a box-user session on their own laptop (ssh agent@<box name>),
   with the screen share paused, and type the Obsidian email, password and any 2FA code it asks for.
   Then run this again."

# ---- optional/terminal.sh with vaults ----------------------------------------

fresh_home
mkdir -p "$T/home/Workspace/app" "$T/home/Workspace/notes"
out=$(run REPOS="app=org/app" VAULTS="notes=Notes" bash "$REPO/optional/terminal.sh" 2>&1) || true
if [ "$(grep '^tmux new-session' "$LOG")" = "tmux new-session -d -s agents -c $T/home/Workspace"$'\n'"tmux new-session -d -s app -c $T/home/Workspace/app"$'\n'"tmux new-session -d -s notes -c $T/home/Workspace/notes" ]; then
  ok "optional/terminal.sh opens one tmux session per repo and vault"
else
  bad "optional/terminal.sh opens one tmux session per repo and vault" "$out"$'\n'"$(cat "$LOG")"
fi

# ---- 03-repos.sh: package managers ------------------------------------------

repo_fixture() { # <dir> <lockfile> [package.json]
  fresh_home
  mkdir -p "$T/home/Workspace/$1/.git"
  touch "$T/home/Workspace/$1/$2"
  [ -z "${3:-}" ] || printf '%s\n' "$3" >"$T/home/Workspace/$1/package.json"
  : >"$LOG"
}
repos() { run REPOS="app=org/app" "$@" bash "$REPO/scripts/03-repos.sh" 2>&1; }

repo_fixture app bun.lock '{"packageManager": "bun@1.4.2+sha512.abc"}'
out=$(repos) || true
if ! grep -q '^npx --yes bun@1.4.2 install --frozen-lockfile' "$LOG" || grep -q '^bun install' "$LOG"; then
  bad "03-repos.sh installs with the bun version a repo's packageManager pins" "$(cat "$LOG")"
else
  ok "03-repos.sh installs with the bun version a repo's packageManager pins"
fi
repo_fixture app pnpm-lock.yaml '{"packageManager": "pnpm@12.2.0"}'
out=$(repos) || true
if ! grep -q '^npx --yes pnpm@12.2.0 install --frozen-lockfile' "$LOG"; then
  bad "03-repos.sh installs with the pnpm version a repo's packageManager pins" "$(cat "$LOG")"
else
  ok "03-repos.sh installs with the pnpm version a repo's packageManager pins"
fi
repo_fixture app bun.lock
if out=$(repos STUB_BUN_INSTALL=1); then
  bad "03-repos.sh names a frozen install that failed: exited 0" "$out"
elif [[ $out != *"app: bun install --frozen-lockfile failed. If the lockfile was written by another bun version, add \"packageManager\": \"bun@<that version>\" to its package.json, or ask a session in app to install its dependencies"* ]]; then
  bad "03-repos.sh names a frozen install that failed, and what to do" "$out"
else
  ok "03-repos.sh names a frozen install that failed, and what to do"
fi
repo_fixture app bun.lock '{"packageManager": "bun@1.4.2"}'
if out=$(repos STUB_NPX_INSTALL=1); then
  bad "03-repos.sh names a pinned frozen install that failed: exited 0" "$out"
elif [[ $out != *"app: npx --yes bun@1.4.2 install --frozen-lockfile failed. If the lockfile was written by another bun version than the bun@1.4.2 its package.json pins, correct the pin"* ]]; then
  bad "03-repos.sh names a pinned frozen install that failed, and what to do" "$out"
else
  ok "03-repos.sh names a pinned frozen install that failed, and what to do"
fi
# What ran without review is information: the install still counts.
repo_fixture app package-lock.json
out=$(repos STUB_NPM_SCRIPTS='{"allowScripts": [{"name": "prisma", "changes": [{"key": "prisma@6.1.0", "change": "pending"}, {"key": "esbuild@0.25.0", "change": "pending"}]}, {"name": "ok", "changes": [{"key": "ok@1.0.0", "change": "allowed"}]}]}') && rc=0 || rc=$?
if [ "$rc" -ne 0 ] || [[ $out != *"==> For information: dependencies' install scripts no one has reviewed"*"app (npm): prisma@6.1.0, esbuild@0.25.0"* ]] ||
  [[ $out != *"==> Done"* ]] || grep -q 'install-scripts approve' "$LOG"; then
  bad "03-repos.sh lists the install scripts npm ran without review, for information" "$out"
else
  ok "03-repos.sh lists the install scripts npm ran without review, for information"
fi
repo_fixture app package-lock.json
out=$(repos STUB_NPM_SCRIPTS='not json') && rc=0 || rc=$?
if [ "$rc" -ne 0 ] || [[ $out != *"app (npm): couldn't be listed, as npm install-scripts ls failed"* ]]; then
  bad "03-repos.sh says when npm's install scripts can't be listed" "$out"
else
  ok "03-repos.sh says when npm's install scripts can't be listed"
fi
repo_fixture app pnpm-lock.yaml '{"packageManager": "pnpm@9.15.9"}'
out=$(repos) && rc=0 || rc=$?
if [ "$rc" -ne 0 ] || [[ $out != *"app (pnpm): 9.15.9 runs dependencies' install scripts by default"* ]] || [[ $out != *"==> Done"* ]]; then
  bad "03-repos.sh says a pin to pnpm before 10 runs install scripts, for information" "$out"
else
  ok "03-repos.sh says a pin to pnpm before 10 runs install scripts, for information"
fi
for noop in '{}' '{"ignoredBuilds": ["esbuild@0.25.0"]}'; do
  repo_fixture app pnpm-lock.yaml
  mkdir -p "$T/home/Workspace/app/node_modules"
  echo "$noop" >"$T/home/Workspace/app/node_modules/.modules.yaml"
  touch -d '2020-01-01' "$T/home/Workspace/app/node_modules/.modules.yaml"
  out=$(repos STUB_PNPM_NOOP=1) && rc=0 || rc=$?
  if [ "$noop" = '{}' ] && { [ "$rc" -ne 0 ] || [[ $out != *"==> Done"* ]]; }; then
    bad "03-repos.sh reads the inventory a no-op pnpm install left in place" "$out"
  elif [ "$noop" != '{}' ] && { [ "$rc" -eq 0 ] || [[ $out != *"app (pnpm): esbuild@0.25.0. Approve"* ]]; }; then
    bad "03-repos.sh reads the inventory a no-op pnpm install left in place" "$out"
  else
    ok "03-repos.sh reads the inventory a no-op pnpm install left in place ($noop)"
  fi
done
# pnpm 12 on a re-run: the skipped-builds error, with last run's inventory
repo_fixture app pnpm-lock.yaml
mkdir -p "$T/home/Workspace/app/node_modules"
echo '{"ignoredBuilds": ["esbuild@0.25.0"]}' >"$T/home/Workspace/app/node_modules/.modules.yaml"
touch -d '2020-01-01' "$T/home/Workspace/app/node_modules/.modules.yaml"
out=$(repos STUB_PNPM_IGNORED_AGAIN=1) && rc=0 || rc=$?
if [ "$rc" -eq 0 ] || [[ $out != *"app (pnpm): esbuild@0.25.0. Approve"* ]] || [[ $out == *"Fix these"* ]]; then
  bad "03-repos.sh lists pnpm's skipped builds on a re-run that leaves its inventory in place" "$out"
else
  ok "03-repos.sh lists pnpm's skipped builds on a re-run that leaves its inventory in place"
fi
repo_fixture app pnpm-lock.yaml
out=$(repos STUB_PNPM_IGNORED='esbuild@0.25.0' STUB_PNPM_HOOKFAIL=1) && rc=0 || rc=$?
if [ "$rc" -eq 0 ] || [[ $out != *"app (pnpm): esbuild@0.25.0. Approve"* ]] || [[ $out != *"app: pnpm install --frozen-lockfile failed"* ]]; then
  bad "03-repos.sh reports a failed pnpm install beside the builds it skipped" "$out"
else
  ok "03-repos.sh reports a failed pnpm install beside the builds it skipped"
fi
repo_fixture app pnpm-lock.yaml
if out=$(repos STUB_PNPM_YAML_FLOW='sharp') || [[ $out != *"app (pnpm): unknown, as node_modules/.modules.yaml couldn't be read"* ]]; then
  bad "03-repos.sh doesn't read a YAML inventory it can't parse as empty" "$out"
else
  ok "03-repos.sh doesn't read a YAML inventory it can't parse as empty"
fi
repo_fixture app pnpm-lock.yaml
mkdir -p "$T/home/Workspace/app/node_modules"
echo '{"ignoredBuilds": ["old@1.0.0"]}' >"$T/home/Workspace/app/node_modules/.modules.yaml"
touch -d '2020-01-01' "$T/home/Workspace/app/node_modules/.modules.yaml"
if out=$(repos STUB_PNPM_FAIL=1) || [[ $out != *"app: pnpm install --frozen-lockfile failed"* ]] || [[ $out == *"old@1.0.0"* ]]; then
  bad "03-repos.sh reports a failed pnpm install as failed, not from an older inventory" "$out"
else
  ok "03-repos.sh reports a failed pnpm install as failed, not from an older inventory"
fi
for outer in pnpm-12 elifecycle killed; do
  repo_fixture app pnpm-lock.yaml
  if out=$(repos STUB_PNPM_NESTED=$outer) || [[ $out != *"app: pnpm install --frozen-lockfile failed"* ]]; then
    bad "03-repos.sh reports a pnpm install as failed when only a nested pnpm skipped builds ($outer)" "$out"
  else
    ok "03-repos.sh reports a pnpm install as failed when only a nested pnpm skipped builds ($outer)"
  fi
done
repo_fixture app pnpm-lock.yaml
printf 'modulesDir: %s\n' "$T/home/pnpm-modules" >"$T/home/Workspace/app/pnpm-workspace.yaml"
out=$(repos) && rc=0 || rc=$?
if [ "$rc" -ne 0 ] || [[ $out != *"==> Done"* ]] || [ "$(cat "$T/home/pnpm-modules/.modules.yaml" 2>&1)" != "{}" ]; then
  bad "03-repos.sh reads the inventory in an absolute modules folder" "$out"
else
  ok "03-repos.sh reads the inventory in an absolute modules folder"
fi
# Inventories pnpm doesn't write: empty, a YAML flow list on the line after the
# key, a YAML block scalar, JSON that isn't one object or whose ignoredBuilds
# isn't a list, one cut off part-way (neither JSON nor pnpm's YAML), and one
# the box user can't read.
for inv in empty next-line block-scalar null not-a-list object-value two-values cut-off unreadable; do
  repo_fixture app pnpm-lock.yaml
  mkdir -p "$T/home/Workspace/app/node_modules"
  f="$T/home/Workspace/app/node_modules/.modules.yaml"
  case $inv in
    empty) : >"$f" ;;
    next-line) printf 'layoutVersion: 5\nignoredBuilds:\n  [sharp]\n' >"$f" ;;
    block-scalar) printf 'layoutVersion: 5\nignoredBuilds: |\n  - sharp\n' >"$f" ;;
    null) echo null >"$f" ;;
    not-a-list) echo '{"ignoredBuilds": false}' >"$f" ;;
    object-value) echo '{"ignoredBuilds": {}}' >"$f" ;;
    two-values) printf '{}\n["sharp@0.33.0"]\n' >"$f" ;;
    cut-off) printf '{"ignoredBuilds": ["sharp@0.33.0"' >"$f" ;;
    unreadable) echo '{}' >"$f" && chmod 000 "$f" ;;
  esac
  out=$(repos STUB_PNPM_NOOP=1) && rc=0 || rc=$?
  if [ -r "$f" ] && [ "$inv" = unreadable ]; then
    bad "03-repos.sh reports an inventory it can't read as unknown ($inv): the test can read a mode-000 file"
  elif [ "$rc" -eq 0 ] || [[ $out != *"app (pnpm): unknown, as node_modules/.modules.yaml couldn't be read"* ]] || [[ $out == *"==> Done"* ]]; then
    bad "03-repos.sh reports an inventory it can't read as unknown ($inv)" "$out"
  else
    ok "03-repos.sh reports an inventory it can't read as unknown ($inv)"
  fi
done
# A failed lookup could point at an inventory the repo no longer uses.
repo_fixture app pnpm-lock.yaml
mkdir -p "$T/home/Workspace/app/node_modules"
echo '{}' >"$T/home/Workspace/app/node_modules/.modules.yaml"
out=$(repos STUB_PNPM_NOOP=1 STUB_PNPM_CONFIG_FAIL=1) && rc=0 || rc=$?
if [ "$rc" -eq 0 ] || [[ $out != *"app (pnpm): unknown, as pnpm config get modules-dir failed"* ]] || [[ $out == *"==> Done"* ]]; then
  bad "03-repos.sh reports the skipped builds as unknown when pnpm's modules folder can't be looked up" "$out"
else
  ok "03-repos.sh reports the skipped builds as unknown when pnpm's modules folder can't be looked up"
fi
BUN_WS_REVIEW="==> Review: bun can't list the install scripts it skipped in a workspace's packages:"$'\n'"    app (bun): check by hand that each workspace's dependencies with an install script (native modules, engines) built, and approve the ones the owner trusts with: bun pm trust <pkg>"
repo_fixture app bun.lock '{"workspaces": ["packages/*"]}'
out=$(repos) && rc=0 || rc=$?
if [ "$rc" -ne 0 ] || [[ $out != *"$BUN_WS_REVIEW"* ]] || [[ $out != *"==> Done"* ]] || [[ $out == *"Needs the owner"* ]] ||
  ! grep -q '^bun pm untrusted' "$LOG"; then
  bad "03-repos.sh finishes a bun workspace with nothing listed, with a line to check it by hand" "$out"
else
  ok "03-repos.sh finishes a bun workspace with nothing listed, with a line to check it by hand"
fi
# What was skipped needs the owner, with the repo's pinned manager's command.
for case in pnpm pnpm-pinned pnpm-modules-dir pnpm-yaml bun bun-pinned bun-colour bun-workspace; do
  missing=
  case $case in
    pnpm) repo_fixture app pnpm-lock.yaml; out=$(repos STUB_PNPM_IGNORED='esbuild@0.25.0 sharp@0.33.0') && rc=0 || rc=$?
      want="app (pnpm): esbuild@0.25.0, sharp@0.33.0. Approve the ones the owner trusts with: pnpm approve-builds, then pnpm install --frozen-lockfile" ;;
    pnpm-pinned) repo_fixture app pnpm-lock.yaml '{"packageManager": "pnpm@12.2.0"}'
      out=$(repos STUB_PNPM_IGNORED='esbuild@0.25.0') && rc=0 || rc=$?
      want="app (pnpm): esbuild@0.25.0. Approve the ones the owner trusts with: npx --yes pnpm@12.2.0 approve-builds, then npx --yes pnpm@12.2.0 install --frozen-lockfile" ;;
    pnpm-modules-dir) repo_fixture app pnpm-lock.yaml '{"packageManager": "pnpm@12.2.0"}'
      echo "modulesDir: vendor" >"$T/home/Workspace/app/pnpm-workspace.yaml"
      echo "modules-dir=elsewhere" >"$T/home/Workspace/app/.npmrc"
      out=$(repos STUB_PNPM_IGNORED='esbuild@0.25.0') && rc=0 || rc=$?
      grep -qx 'npx --yes pnpm@12.2.0 config get modules-dir' "$LOG" || missing="config get not run with the pinned pnpm"
      want="app (pnpm): esbuild@0.25.0. Approve" ;;
    pnpm-yaml) repo_fixture app pnpm-lock.yaml; out=$(repos STUB_PNPM_YAML='esbuild@0.25.0') && rc=0 || rc=$?
      want="app (pnpm): esbuild@0.25.0. Approve" ;;
    bun-pinned) repo_fixture app bun.lock '{"packageManager": "bun@1.4.2"}'
      out=$(repos STUB_BUN_UNTRUSTED=$'./node_modules/core-js @3.40.0\n » [postinstall]: node x') && rc=0 || rc=$?
      grep -q '^npx --yes bun@1.4.2 pm untrusted' "$LOG" || missing="pm untrusted not run with the pinned bun"
      want="app (bun): core-js@3.40.0. Approve the ones the owner trusts with: npx --yes bun@1.4.2 pm trust <pkg>" ;;
    bun-colour) repo_fixture app bun.lock
      out=$(repos STUB_BUN_UNTRUSTED=$'\e[2m./node_modules/core-js @3.40.0\e[0m\n \e[33m»\e[0m [postinstall]\e[2m:\e[0m node x') && rc=0 || rc=$?
      want="app (bun): core-js@3.40.0. Approve the ones the owner trusts with: bun pm trust <pkg>" ;;
    bun) repo_fixture app bun.lock; out=$(repos STUB_BUN_UNTRUSTED=$'bun pm untrusted v1.4.2\n\n./node_modules/core-js @3.40.0\n » [postinstall]: node x\n\n./node_modules/protobufjs @7.4.0\n » [postinstall]: node y') && rc=0 || rc=$?
      want="app (bun): core-js@3.40.0, protobufjs@7.4.0. Approve the ones the owner trusts with: bun pm trust <pkg>" ;;
    bun-workspace) repo_fixture app bun.lock '{"workspaces": ["packages/*"]}'
      out=$(repos STUB_BUN_UNTRUSTED=$'./node_modules/core-js @3.40.0\n » [postinstall]: node x') && rc=0 || rc=$?
      [[ $out == *"$BUN_WS_REVIEW"* ]] || missing="no line to check the workspaces' packages by hand"
      want="app (bun): core-js@3.40.0. Approve the ones the owner trusts with: bun pm trust <pkg>" ;;
  esac
  if [ "$rc" -eq 0 ] || [[ $out != *"==> Needs the owner"*"$want"* ]] || [[ $out == *"==> Done"* ]] || [[ $out == *"Fix these"* ]] ||
    [ -n "$missing" ] ||
    grep -qE 'install-scripts approve|approve-builds|pm trust' "$LOG"; then
    bad "03-repos.sh lists the install scripts $case skipped for the owner, approves none and doesn't report success" "$missing"$'\n'"$out"
  else
    ok "03-repos.sh lists the install scripts $case skipped for the owner, approves none and doesn't report success"
  fi
done

# A lockfile that fetches packages from a private host this box can't resolve.
# The repo's other steps still run, and so do the other repos.
unreachable_entry() { # dir, its lockfile, the host and what it is
  echo "!!   $1: its $2 fetches packages from $3 this box can't reach, so its install was skipped. Ask a session in $1 to point those URLs at https://registry.npmjs.org (for Replit's mirror, replace the start of each URL, up to and including /npm/, with https://registry.npmjs.org/), then commit and push"
}
repo_fixture app package-lock.json
mkdir -p "$T/home/Workspace/web/.git" "$T/home/Workspace/api/.git"
printf '{"packages": {"node_modules/ms": {"resolved": "http://package-firewall.replit.internal/npm/ms/-/ms-2.1.3.tgz"}}}\n' >"$T/home/Workspace/app/package-lock.json"
touch "$T/home/Workspace/app/uv.lock" "$T/home/Workspace/app/.pre-commit-config.yaml" "$T/home/Workspace/api/pnpm-lock.yaml"
printf '{"packages": {"ms": ["ms@2.1.3", "http://package-firewall.replit.local/npm/ms/-/ms-2.1.3.tgz", {}, "sha512-x"]}}\n' >"$T/home/Workspace/web/bun.lock"
out=$(run REPOS="app=org/app web=org/web api=org/api" bash "$REPO/scripts/03-repos.sh" 2>&1) && rc=0 || rc=$?
name="03-repos.sh names a lockfile that fetches from a private host the box can't reach, skips only that install and handles the rest"
if [ "$rc" -ne 1 ] || ! grep -qxF "$(unreachable_entry app package-lock.json "package-firewall.replit.internal, a private address")" <<<"$out" ||
  ! grep -qxF "$(unreachable_entry web bun.lock "package-firewall.replit.local, a private address")" <<<"$out"; then
  bad "$name" "exit $rc"$'\n'"$out"
elif grep -qE '^(npm ci|npx |bun )' "$LOG"; then
  bad "$name: ran an install" "$(cat "$LOG")"
elif ! grep -q '^pnpm install --frozen-lockfile' "$LOG" || ! grep -q '^uv sync --frozen' "$LOG" || ! grep -qx 'pre-commit install' "$LOG"; then
  bad "$name: left out another step or repo" "$(cat "$LOG")"
else
  ok "$name"
fi
# bun's binary lockfile. Only the hosts that don't resolve are named, and never
# a sign-in from a URL.
repo_fixture app bun.lockb
printf '\0\1\377http://up.internal/a.tgz\0https://me:SE!CR$ET@down-1.internal:8443?b=1\0https://down-2.LOCAL/c.tgz\0' >"$T/home/Workspace/app/bun.lockb"
out=$(repos STUB_RESOLVES=up.internal) && rc=0 || rc=$?
name="03-repos.sh names every private host the box can't reach in a bun.lockb"
if [ "$rc" -ne 1 ] || grep -q '^bun ' "$LOG" ||
  ! grep -qxF "$(unreachable_entry app bun.lockb "down-1.internal and down-2.LOCAL, each a private address")" <<<"$out"; then
  bad "$name" "exit $rc"$'\n'"$out"
else
  ok "$name"
fi
# bun ignores a bun.lockb left beside a bun.lock.
cp "$T/home/Workspace/app/bun.lockb" "$T/stale.lockb"
repo_fixture app bun.lock
mv "$T/stale.lockb" "$T/home/Workspace/app/bun.lockb"
out=$(repos) && rc=0 || rc=$?
name="03-repos.sh installs from a bun.lock beside a bun.lockb that names a private host the box can't reach"
if [ "$rc" -ne 0 ] || ! grep -q '^bun install --frozen-lockfile' "$LOG" || grep -q '^getent ' "$LOG"; then
  bad "$name" "exit $rc"$'\n'"$out"
else
  ok "$name"
fi
# A private host on the owner's own network, and public ones with .internal
# inside the name or .local in the sign-in, which aren't looked up.
repo_fixture app package-lock.json
printf '"https://npm.corp.internal/a.tgz"\n"https://x.internal.example.com/b.tgz"\n"https://dev.local:pw@registry.npmjs.org/c.tgz"\n' >"$T/home/Workspace/app/package-lock.json"
out=$(repos STUB_RESOLVES=npm.corp.internal) && rc=0 || rc=$?
name="03-repos.sh installs a repo whose lockfile fetches from a private host that resolves"
if [ "$rc" -ne 0 ] || ! grep -q '^npm ci' "$LOG" || [ "$(grep '^getent ' "$LOG")" != "getent hosts npm.corp.internal" ]; then
  bad "$name" "exit $rc"$'\n'"$out"$'\n'"$(cat "$LOG")"
else
  ok "$name"
fi

# A repo that has npm swap a lockfile's hosts for its registry can install.
for swap in always https://other.internal/npm/ never blank fails; do
  repo_fixture app package-lock.json
  echo '"https://npm.corp.internal/a.tgz"' >"$T/home/Workspace/app/package-lock.json"
  out=$(repos STUB_NPM_REPLACE=$swap) && rc=0 || rc=$?
  ran=no
  ! grep -q '^npm ci' "$LOG" || ran=yes
  want="0 yes"
  name="03-repos.sh leaves npm to try a private host it can't reach where the repo sets replace-registry-host=$swap"
  case $swap in never | blank | fails)
    want="1 no"
    name="03-repos.sh skips an npm install from a private host it can't reach where replace-registry-host is never, blank or can't be read ($swap)" ;;
  esac
  if [ "$rc $ran" != "$want" ]; then
    bad "$name" "exit $rc"$'\n'"$out"
  else
    ok "$name"
  fi
done
repo_fixture app pnpm-lock.yaml
if ! out=$(repos STUB_PNPM_PURGE=1); then
  bad "03-repos.sh has pnpm rebuild a node_modules another pnpm version made, with no terminal to ask in" "$out"
else
  ok "03-repos.sh has pnpm rebuild a node_modules another pnpm version made, with no terminal to ask in"
fi

# ---- 03-repos.sh: its own session --------------------------------------------

# An npm ci that prints nothing and lasts until the test lets it go, for at most
# 30 seconds. Like node, it puts the hangup signal back to its default, so it
# would die under nohup. Like npm with a download that is stuck, it carries on
# after the first signal to end. With STUB_OWN_GROUP it leaves the script's
# process group, as a command run by timeout does. It records the session it
# runs in, and that it was told to end.
mkdir -p "$T/slow"
STUBS="$T/slow" stub npm '[ "$1" = ci ] || exit 0
exec python3 -c "import os, signal, sys, time
d = sys.argv[1]
def mark(name, text):
    with open(d + \"/new\", \"w\") as f:
        f.write(text)
    os.rename(d + \"/new\", d + \"/\" + name)
def told_to_end(*_):
    signal.signal(signal.SIGTERM, signal.SIG_DFL)
    mark(\"ending\", \"\")
signal.signal(signal.SIGHUP, signal.SIG_DFL)
signal.signal(signal.SIGTERM, told_to_end)
if os.environ.get(\"STUB_OWN_GROUP\"):
    os.setpgrp()
mark(\"pid\", str(os.getpid()))
mark(\"session\", str(os.getsid(0)))
for _ in range(300):
    if os.path.exists(d + \"/go\"):
        sys.exit(0)
    time.sleep(0.1)
sys.exit(1)" "$STUB_DIR/slow"'
# The script sleeps only while it gives a stopped run time to clean up. Each
# sleep lasts until the test says so, for at most 20 seconds.
STUBS="$T/slow" stub sleep 'touch "$STUB_DIR/slow/waiting"
for _ in $(seq 400); do [ ! -e "$STUB_DIR/slow/kill" ] || exit 0; /usr/bin/sleep 0.05; done'
# Ctrl+C mustn't depend on what shows the log getting it too.
STUBS="$T/slow" stub tail 'trap "" INT; exec /usr/bin/tail "$@"'
# Runs the script in a terminal of its own and acts once its install is running
# and its output has reached the terminal:
#   close            closes the terminal
#   interrupt        presses Ctrl+C
#   interrupt-early  presses Ctrl+C at the script's first line instead
#   interrupt-close  presses Ctrl+C, and closes the terminal while the install
#                    is ending
# It then prints the script's exit status, or the signal that ended it as a
# negative number, except after interrupt-close, where the script lasts as long
# as the install. It takes in what the run orphans and never collects it, so
# what has ended stays a zombie until this exits. A suite started in the
# background can pass signals on as ignored, and bash can't trap one it was
# started ignoring, so they are put back to their defaults first.
cat >"$T/slow/in-terminal.py" <<'PY'
import ctypes, os, pty, select, signal, sys, time
how, slow, command = sys.argv[1], sys.argv[2], sys.argv[3:]
ctypes.CDLL(None).prctl(36, 1)  # PR_SET_CHILD_SUBREAPER
for s in (signal.SIGHUP, signal.SIGINT):
    signal.signal(s, signal.SIG_DFL)
pid, terminal = pty.fork()
if pid == 0:
    os.execvp(command[0], command)
shown, end, pressed = b"", time.time() + 20, False
while True:
    if time.time() > end:
        os.kill(pid, signal.SIGKILL)
        sys.exit("timed out: %r" % shown)
    if select.select([terminal], [], [], 0.05)[0]:
        try:
            shown += os.read(terminal, 65536)
        except OSError:
            break
    if not pressed and (b"==> If the connection" in shown if how == "interrupt-early" else
                        os.path.exists(slow + "/session") and b"exists, pulling" in shown):
        if how == "close":
            break
        os.write(terminal, b"\x03")
        pressed = True
    if how == "interrupt-close" and os.path.exists(slow + "/ending"):
        break
os.close(terminal)
if how != "interrupt-close":
    print(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
PY
slow_fixture() {
  repo_fixture app package-lock.json
  rm -f "$T"/slow/{session,ending,waiting,go,kill}
}
SLOW_PATH="PATH=$T/slow:$STUBS:/usr/bin:/bin:/usr/sbin:/sbin"
RUN_LOG="$T/home/cloud-box-03-repos.log"
FOLLOW="tail -f $RUN_LOG"
STARTED="==> If the connection drops, this carries on. Reconnect and follow it with: $FOLLOW"
REFUSED="!! a run is still going. Follow it with: $FOLLOW"
DONE="==> Done. Next: laptop/push.sh from the owner's laptop (see the README)"
repos_in_terminal() { # close, interrupt, interrupt-early or interrupt-close, then NAME=value overrides
  local how=$1
  shift
  repos "$SLOW_PATH" "$@" python3 "$T/slow/in-terminal.py" "$how" "$T/slow"
}
# Waits up to 10 seconds for a command to succeed.
wait_until() {
  for _ in $(seq 100); do
    "$@" && return 0
    sleep 0.1
  done
  return 1
}
run_over() { flock -n "$T/home/.cloud-box-03-repos.lock" true; }
session_gone() { ! pgrep -s "$(cat "$T/slow/session")" >/dev/null; }

slow_fixture
out=$(repos_in_terminal close) || true
touch "$T/slow/go"
wait_until run_over || true
name="03-repos.sh finishes when its terminal closes part-way, the install it was running included, and its log ends with the summary"
if [ "$out" != -1 ]; then
  bad "$name: the closed terminal didn't end the script it ran" "$out"
elif [ "$(tail -1 "$RUN_LOG")" != "$DONE" ]; then
  bad "$name" "$(cat "$RUN_LOG")"
else
  ok "$name"
fi

slow_fixture
touch "$T/slow/kill"
out=$(repos_in_terminal interrupt STUB_OWN_GROUP=1) || true
name="03-repos.sh stops on Ctrl+C with nothing of the run left, an install that prints nothing included"
if [ "$out" != 130 ] || ! wait_until session_gone; then
  bad "$name" "exit $out"$'\n'"$(pgrep -a -s "$(cat "$T/slow/session")" || true)"
  touch "$T/slow/go"
else
  ok "$name"
fi

# As the run starts, over and over, since the moment that matters is short.
slow_fixture
touch "$T/slow/kill"
name="03-repos.sh stops on Ctrl+C as soon as it has said it started"
early=
for _ in $(seq 10); do
  out=$(repos_in_terminal interrupt-early) || true
  if [ "$out" != 130 ] || ! wait_until run_over; then
    early="exit $out"$'\n'"$(cat "$RUN_LOG" 2>&1 || true)"
    break
  fi
done
touch "$T/slow/go"
if [ -n "$early" ]; then
  bad "$name" "$early"
else
  ok "$name"
fi

# The terminal closes while npm is still undoing its install.
slow_fixture
out=$(repos_in_terminal interrupt-close 2>&1) || out+=" (exit $?)"
wait_until test -e "$T/slow/waiting" || true
out2=$(repos) || true
# Empty, or Z once it has been killed.
install=$(ps -o stat= -p "$(cat "$T/slow/pid")") || true
touch "$T/slow/kill"
name="03-repos.sh gives an install time to end after Ctrl+C, stops it if the terminal then closes, and refuses another run until it has"
if [ -n "$out" ] || [ ! -e "$T/slow/ending" ] || [ "$out2" != "$REFUSED" ] || [[ $install != [!Z]* ]]; then
  bad "$name" "the install's state: $install"$'\n'"$out$out2"
elif ! wait_until session_gone; then
  bad "$name: something of the run is left" "$(pgrep -a -s "$(cat "$T/slow/session")" || true)"
  touch "$T/slow/go"
else
  ok "$name"
fi

slow_fixture
repos "$SLOW_PATH" >/dev/null &
first=$!
wait_until test -e "$T/slow/session" || true
before=$(cat "$RUN_LOG")
out=$(repos) && rc=0 || rc=$?
after=$(cat "$RUN_LOG")
touch "$T/slow/go"
wait "$first" && first_rc=0 || first_rc=$?
name="03-repos.sh refuses a second run while one is going, names how to follow it and leaves its log alone"
if [ "$rc" -ne 1 ] || [ "$out" != "$REFUSED" ]; then
  bad "$name" "exit $rc"$'\n'"$out"
elif [[ $before != *"==> app exists, pulling"* ]] || [ "$after" != "$before" ]; then
  bad "$name: the first run's log changed" "$after"
elif [ "$first_rc" -ne 0 ] || [ "$(tail -1 "$RUN_LOG")" != "$DONE" ]; then
  bad "$name: the first run didn't finish" "exit $first_rc"$'\n'"$(cat "$RUN_LOG")"
else
  ok "$name"
fi

slow_fixture
rm -f "$T"/slow/start.*
starts=()
for i in 1 2 3 4; do
  repos "$SLOW_PATH" >"$T/slow/start.$i" &
  starts+=($!)
done
others_ended() { [ "$(grep -lxF "$REFUSED" "$T"/slow/start.* | wc -l)" = 3 ]; }
wait_until others_ended || true
touch "$T/slow/go"
wait "${starts[@]}" || true
name="03-repos.sh lets one of several runs started at once through and refuses the rest"
if ! others_ended || [ "$(grep -lxF "$STARTED" "$T"/slow/start.* | wc -l)" != 1 ]; then
  bad "$name" "$(cat "$T"/slow/start.*)"
else
  ok "$name"
fi

# What shows the log lags behind the run.
mkdir -p "$T/lag"
STUBS="$T/lag" stub tail '/usr/bin/sleep 1; exec /usr/bin/tail "$@"'
LAG_PATH="PATH=$T/lag:$STUBS:/usr/bin:/bin:/usr/sbin:/sbin"
repo_fixture app bun.lock
out=$(repos "$LAG_PATH") && rc=0 || rc=$?
log=$(cat "$RUN_LOG")
out2=$(repos "$LAG_PATH" STUB_BUN_INSTALL=1) && rc2=0 || rc2=$?
log2=$(cat "$RUN_LOG")
name="03-repos.sh exits with the run's own status and shows everything in its log"
if [ "$rc" -ne 0 ] || [ "$out" != "$STARTED"$'\n'"$log" ] || [[ $log != *"$DONE" ]]; then
  bad "$name (a run that succeeds)" "exit $rc"$'\n'"$out"
elif [ "$rc2" -ne 1 ] || [ "$out2" != "$STARTED"$'\n'"$log2" ] || [[ $log2 != *"!!   app: bun install --frozen-lockfile failed."* ]]; then
  bad "$name (a run with a failed install)" "exit $rc2"$'\n'"$out2"
else
  ok "$name"
fi

# ---- laptop/push.sh ----------------------------------------------------------

SENTINEL=SENTINEL999
KEYS="HEADERKEY111 QUERYKEY222 ENVKEY333 $SENTINEL"

push_fixture() {
  fresh_home
  local h="$T/home"
  mkdir -p "$h/.claude/skills/good" "$h/.claude/projects/p" "$T/elsewhere/linked-skill"
  cat >"$h/.claude.json" <<JSON
{
  "mcpServers": {
    "http-header": {"type": "http", "url": "https://h.example/mcp", "headers": {"Authorization": "Bearer HEADERKEY111"}},
    "http-query": {"type": "http", "url": "https://q.example/mcp?api_key=QUERYKEY222"},
    "stdio-env": {"type": "stdio", "command": "npx", "args": ["-y", "some-server"], "env": {"TOKEN": "ENVKEY333"}},
    "mac-path": {"type": "stdio", "command": "/Users/someone/bin/server", "args": [], "env": {}},
    "not-chosen": {"type": "http", "url": "https://n.example/mcp", "headers": {"X-Key": "$SENTINEL"}}
  },
  "projects": {"/Users/someone/proj": {"mcpServers": {"proj-server": {"type": "http", "url": "https://p.example/mcp"}}}}
}
JSON
  printf '# Instructions\n@~/somewhere/else.md\n' >"$h/.claude/CLAUDE.md"
  echo '{}' >"$h/.claude/settings.json"
  echo "a skill" >"$h/.claude/skills/good/SKILL.md"
  ln -s "$h/.claude.json" "$h/.claude/skills/good/leak"
  echo "notes kept elsewhere" >"$T/elsewhere/notes.md"
  ln -s "$T/elsewhere/notes.md" "$h/.claude/skills/good/notes"
  mkdir -p "$h/.ssh"
  echo "$SENTINEL private key" >"$h/.ssh/id_test"
  ln "$h/.ssh/id_test" "$h/.claude/skills/good/sshlink"
  mkdir -p "$h/.claude/backups" "$h/.claude/skills/good/node_modules/dep"
  echo "{\"mcpServers\": {\"x\": {\"headers\": {\"K\": \"$SENTINEL\"}}}}" >"$h/.claude/backups/.claude.json.backup.1"
  ln -s "$h/.claude/backups/.claude.json.backup.1" "$h/.claude/skills/good/backup"
  echo "{\"mcpServers\": {\"x\": {\"headers\": {\"K\": \"$SENTINEL\"}}}}" >"$h/.claude.json.backup"
  ln -s "$h/.claude.json.backup" "$h/.claude/skills/good/oldbackup"
  echo "{\"mcpServers\": {\"x\": {\"headers\": {\"K\": \"$SENTINEL\"}}}}" >"$T/elsewhere/kept-backup"
  ln -s "$T/elsewhere/kept-backup" "$h/.claude.json.backup.2"
  ln -s "$T/elsewhere/kept-backup" "$h/.claude/skills/good/keptlink"
  echo "module.exports = 1" >"$h/.claude/skills/good/node_modules/dep/index.js"
  echo "$SENTINEL commands" >"$T/elsewhere/fish_history"
  ln -s "$T/elsewhere/fish_history" "$h/.claude/skills/good/fishlink"
  mkdir -p "$h/.claude/skills/git-history"
  echo "a skill about history" >"$h/.claude/skills/git-history/SKILL.md"
  echo "a linked skill" >"$T/elsewhere/linked-skill/SKILL.md"
  ln -s "$T/elsewhere/linked-skill" "$h/.claude/skills/linked"
  echo "$SENTINEL" >"$h/.claude/projects/p/history.jsonl"
  printf '[user]\n\tname = Test Owner\n\temail = owner@acme.test\n' >"$h/.gitconfig"
}

ssh_call_with() { # prints the number of the first ssh call whose arguments hold $1
  { grep -l -- "$1" "$T"/ssh/*.args 2>/dev/null || true; } | head -1 | xargs -r basename | cut -d. -f1
}

push_fixture
out=$(printf 'yes\n' | run bash "$REPO/laptop/push.sh" agent@box --connectors http-header,http-query,stdio-env,mac-path 2>&1) || true
n=$(ssh_call_with 04-connectors.sh)
leaked=
for k in $KEYS; do [[ $out != *"$k"* ]] || leaked+="$k "; done
if [ -z "$n" ]; then
  bad "push.sh sends the chosen connectors: no call to 04-connectors.sh" "$out"
elif [ "$(jq -r 'keys | join(",")' "$T/ssh/$n.in")" != "http-header,http-query,mac-path,stdio-env" ]; then
  bad "push.sh sends exactly the chosen connectors" "$(jq -r 'keys | join(",")' "$T/ssh/$n.in")"
elif grep -l "$SENTINEL" "$T"/ssh/*.in >/dev/null 2>&1; then
  bad "push.sh never sends the server that was not chosen" "$(grep -l "$SENTINEL" "$T"/ssh/*.in)"
elif [ -n "$leaked" ]; then
  bad "push.sh prints no connector value" "printed: $leaked"
elif [[ $out != *"http-header"* || $out != *"stdio-env"* ]]; then
  bad "push.sh previews the chosen connector names" "$out"
else
  ok "push.sh sends only the chosen connectors, previews names and prints no value"
fi
CHOSEN_JSON="$T/chosen.json"
cp "$T/ssh/$n.in" "$CHOSEN_JSON" 2>/dev/null || echo '{}' >"$CHOSEN_JSON"
want=$(jq -S '.mcpServers | with_entries(select(.key | IN("http-header", "http-query", "stdio-env", "mac-path")))' "$T/home/.claude.json")
if [ "$(jq -S . "$CHOSEN_JSON" 2>/dev/null)" = "$want" ]; then
  ok "push.sh sends each chosen definition whole"
else
  bad "push.sh sends each chosen definition whole" "$(cat "$CHOSEN_JSON")"
fi

c=$(ssh_call_with tar)
members=
[ -z "$c" ] || members=$(tar -tf "$T/ssh/$c.in" 2>/dev/null || true)
if [ -z "$c" ]; then
  bad "push.sh copies the config: no archive sent" "$out"
elif ! grep -qx 'skills/linked/SKILL.md' <<<"$members" || ! grep -qx 'skills/good/SKILL.md' <<<"$members"; then
  bad "push.sh sends a symlinked skill under its own name" "$members"
elif grep -qx 'skills/good/leak' <<<"$members"; then
  bad "push.sh drops a link to a forbidden file" "$members"
elif [[ $out != *"skills/good/leak"* ]]; then
  bad "push.sh names the dropped link" "$out"
elif grep -qx 'skills/good/sshlink' <<<"$members" || [[ $out != *"skills/good/sshlink: has other hard links"* ]]; then
  bad "push.sh drops and names a hard link to a file in ~/.ssh" "$members"
elif grep -qx 'skills/good/backup' <<<"$members" || [[ $out != *"skills/good/backup: points into ~/.claude/backups"* ]]; then
  bad "push.sh drops and names a link into ~/.claude/backups" "$out"
elif grep -qx 'skills/good/oldbackup' <<<"$members" || [[ $out != *"skills/good/oldbackup: points into a backup of Claude Code's state"* ]]; then
  bad "push.sh drops and names a link to a ~/.claude.json backup beside it" "$out"
elif grep -qx 'skills/good/keptlink' <<<"$members" || [[ $out != *"skills/good/keptlink: points into a backup of Claude Code's state"* ]]; then
  bad "push.sh drops a link to the file a ~/.claude.json backup links to" "$out"
elif grep -q 'skills/good/node_modules' <<<"$members" || [[ $out != *"skills/good/node_modules: not copied: install or clone it on the box"* ]]; then
  bad "push.sh leaves out a skill's node_modules and names it" "$out"
elif grep -qx 'skills/good/fishlink' <<<"$members"; then
  bad "push.sh drops a link to a shell history file" "$members"
elif grep -q "$SENTINEL" "$T/ssh/$c.in"; then
  bad "push.sh sends no content of a forbidden file" "$members"
elif ! grep -qx 'skills/git-history/SKILL.md' <<<"$members"; then
  bad "push.sh sends a skill whose name holds 'history'" "$members"
elif [[ $out != *"@~/somewhere/else.md"* ]]; then
  bad "push.sh names an import from outside what was sent" "$out"
else
  ok "push.sh sends a symlinked skill, drops and names a link to ~/.claude.json, names an outside import"
fi

if [[ $out == *"skills/good/notes  -> $T/elsewhere/notes.md"* ]]; then
  ok "push.sh previews a symlink inside a skill with its target"
else
  bad "push.sh previews a symlink inside a skill with its target" "$out"
fi
push_fixture
mkdir -p "$T/home/.claude/skills/synced/from-web" "$T/home/.claude/skills/.trash/old"
echo "synced" >"$T/home/.claude/skills/synced/from-web/SKILL.md"
echo "deleted" >"$T/home/.claude/skills/.trash/old/SKILL.md"
printf '@~/Workspace/cli-agents/shared/coding.md\n@~/Workspace/cli-agents/missing.md\n@~/Workspace/not-on-box/notes.md\n' >>"$T/home/.claude/CLAUDE.md"
ln -s "$T/home/.claude/skills/.trash/old" "$T/home/.claude/skills/good/trashlink"
out=$(printf 'yes\n' | run STUB_BOX_PRESENT='Workspace/cli-agents/shared/coding.md' bash "$REPO/laptop/push.sh" agent@box --connectors none 2>&1) || true
c=$(ssh_call_with tar)
members=
[ -z "$c" ] || members=$(tar -tf "$T/ssh/$c.in" 2>/dev/null || true)
if [ -z "$c" ] || grep -qE '^skills/(synced|\.trash)|trashlink' <<<"$members" ||
  [[ $out != *"skills/synced: points into claude.ai's synced skills"* ]] || [[ $out != *"skills/.trash: points into Claude Code's deleted skills"* ]] ||
  [[ $out != *"skills/good/trashlink: points into Claude Code's deleted skills"* ]]; then
  bad "push.sh leaves out skills/synced and skills/.trash, and names them" "$out"$'\n'"$members"
elif [[ $out == *"@~/Workspace/cli-agents/shared/coding.md"* ]] || [[ $out != *"@~/Workspace/cli-agents/missing.md"* ]] ||
  [[ $out != *"@~/Workspace/not-on-box/notes.md"* ]]; then
  bad "push.sh flags a ~/Workspace path only when it doesn't exist on the box" "$out"
else
  ok "push.sh leaves out skills/synced and skills/.trash, and flags a ~/Workspace path only when it doesn't exist on the box"
fi
push_fixture
rm "$T/home/.claude.json"
mkfifo "$T/home/.claude.json"
(
  exec 7>"$T/home/.claude.json"
  echo "{\"mcpServers\": {\"x\": {\"headers\": {\"K\": \"$SENTINEL\"}}}}" >"$T/home/.claude.json.backup.late"
  ln -s "$T/home/.claude.json.backup.late" "$T/home/.claude/skills/good/latelink"
  echo '{}' >&7
  exec 7>&-
  # Any later open reads a plain file, so nothing else waits on the pipe.
  rm -f "$T/home/.claude.json"
  echo '{}' >"$T/home/.claude.json"
) &
writer=$!
late=$(printf 'no\n' | run timeout 30 bash "$REPO/laptop/push.sh" agent@box --connectors none 2>&1) || true
kill "$writer" 2>/dev/null || true
wait "$writer" || true
if [[ $late != *"skills/good/latelink: points into a backup of Claude Code's state"* ]]; then
  bad "push.sh drops a link to a backup written after it listed the home directory" "$late"
else
  ok "push.sh drops a link to a backup written after it listed the home directory"
fi

# A laptop with no ~/.claude, no ~/.claude.json and no git identity: nothing
# of the owner's is sent, and 04-connectors.sh only lists the account's status.
fresh_home
out=$(printf 'yes\n' | run bash "$REPO/laptop/push.sh" agent@box --connectors none 2>&1) && rc=0 || rc=$?
n=$(ssh_call_with 04-connectors.sh)
if [ "$rc" -ne 0 ] || [ -n "$(ssh_call_with tar)" ] || [ -n "$(ssh_call_with 'git config')" ] ||
  [ -z "$n" ] || [ "$(cat "$T/ssh/$n.in")" != "{}" ] ||
  [[ $out != *"nothing to copy"* ]] || [[ $out != *"none on this laptop"* ]]; then
  bad "push.sh on a laptop with no Claude config and no git identity sends nothing" "$out"
else
  ok "push.sh on a laptop with no Claude config and no git identity sends nothing"
fi

# The identity sent as it is, with the way to set a working one where it is a
# placeholder or there is none.
RESET=$(cat <<'LINE'
n=$(gh api user --jq '.name // .login') && e=$(gh api user --jq '"\(.id)+\(.login)@users.noreply.github.com"') && git config --global user.name "$n" && git config --global user.email "$e" && git config --global --get-regexp '^user\.'
LINE
)
TO_RESET="To use the name and address of the GitHub account the box is signed in to, run this on the box as agent (after gh auth login, if it isn't signed in):"
for email in You@Example.com owner@acme.test none; do
  push_fixture
  printf '[user]\n\tname = Test Owner\n\temail = %s\n' "$email" >"$T/home/.gitconfig"
  case $email in
    none)
      rm "$T/home/.gitconfig"
      name="push.sh prints how to set an identity on the box when the laptop has none"
      want="    none on this laptop. $TO_RESET" ;;
    *@acme.test)
      name="push.sh copies a normal email and prints nothing about it"
      want= ;;
    *)
      name="push.sh copies a placeholder email, warns, prints how to replace it and exits 0"
      want="!! $email is a placeholder, so commits made on the box won't show as the owner's on GitHub. $TO_RESET" ;;
  esac
  out=$(printf 'yes\n' | run bash "$REPO/laptop/push.sh" agent@box --connectors none 2>&1) && rc=0 || rc=$?
  sent=$(ssh_call_with "git.*config.*user.email.*$email")
  if [ "$rc" -ne 0 ] || { [ "$email" != none ] && [ -z "$sent" ]; }; then
    bad "$name: exit $rc, or not copied" "$out"
  elif [ -n "$want" ] && [[ $out != *$'\n'"$want"$'\n'"$RESET"$'\n'* ]]; then
    bad "$name" "$out"
  elif [ -z "$want" ] && [[ $out == *placeholder* || $out == *"gh api user"* ]]; then
    bad "$name" "$out"
  else
    ok "$name"
  fi
done
out=$(run bash -c 'eval "$(sed -n "/^is_placeholder_email() {/,/^}/p" "$1")"; shift
  for e; do ! is_placeholder_email "$e" || printf "%s " "$e"; done' _ "$REPO/laptop/push.sh" \
  you@example.com me@EXAMPLE.org me@example.Net owner me@myexample.com me@mail.example.com me@example.com.au me@example.co 2>&1) || true
if [ "$out" = "you@example.com me@EXAMPLE.org me@example.Net owner " ]; then
  ok "push.sh takes an email for a placeholder only at example.com, .org or .net, or with no @"
else
  bad "push.sh takes an email for a placeholder only at example.com, .org or .net, or with no @" "$out"
fi

push_fixture
rm "$T/home/.claude.json"
mkfifo "$T/home/.claude.json"
(
  exec 7>"$T/home/.claude.json"
  mkdir -p "$T/home/.claude/skills/.trash/late"
  echo "deleted late" >"$T/home/.claude/skills/.trash/late/SKILL.md"
  echo '{}' >&7
  exec 7>&-
  rm -f "$T/home/.claude.json"
  echo '{}' >"$T/home/.claude.json"
) &
writer=$!
out=$(printf 'yes\n' | run timeout 30 bash "$REPO/laptop/push.sh" agent@box --connectors none 2>&1) || true
kill "$writer" 2>/dev/null || true
wait "$writer" || true
c=$(ssh_call_with tar)
if [ -z "$c" ] || tar -tf "$T/ssh/$c.in" 2>/dev/null | grep -q '^skills/\.trash' || [[ $out != *"skills/.trash: points into Claude Code's deleted skills"* ]]; then
  bad "push.sh leaves out a skills/.trash Claude Code creates while it runs" "$out"
else
  ok "push.sh leaves out a skills/.trash Claude Code creates while it runs"
fi

# The .trash push.sh saw at startup, renamed while it runs, has another path
# but the identity push.sh saved.
push_fixture
mkdir -p "$T/home/.claude/skills/.trash/old"
echo "deleted" >"$T/home/.claude/skills/.trash/old/SKILL.md"
rm "$T/home/.claude.json"
mkfifo "$T/home/.claude.json"
(
  exec 7>"$T/home/.claude.json"
  mv "$T/home/.claude/skills/.trash" "$T/home/.claude/skills/renamed"
  mkdir -p "$T/home/.claude/skills/.trash/late"
  echo "deleted late" >"$T/home/.claude/skills/.trash/late/SKILL.md"
  echo '{}' >&7
  exec 7>&-
  rm -f "$T/home/.claude.json"
  echo '{}' >"$T/home/.claude.json"
) &
writer=$!
out=$(printf 'yes\n' | run timeout 30 bash "$REPO/laptop/push.sh" agent@box --connectors none 2>&1) || true
kill "$writer" 2>/dev/null || true
wait "$writer" || true
c=$(ssh_call_with tar)
members=
[ -z "$c" ] || members=$(tar -tf "$T/ssh/$c.in" 2>/dev/null || true)
if [ -z "$c" ] || grep -qE '^skills/(\.trash|renamed)' <<<"$members" ||
  [[ $out != *"skills/.trash: points into Claude Code's deleted skills"* ]] || [[ $out != *"skills/renamed: points into Claude Code's deleted skills"* ]]; then
  bad "push.sh leaves out a skills/.trash renamed while it runs, and the new one" "$out"$'\n'"$members"
else
  ok "push.sh leaves out a skills/.trash renamed while it runs, and the new one"
fi

# A file left out by identity can go between two looks at it, as the pipe
# these tests use for ~/.claude.json does. push.sh's Python is run here with a
# stat that reports ~/.claude.json gone after the check's first look.
push_fixture
PUSH_PY=$(awk '/^PYEOF$/ { f = 0 } f; /<<.PYEOF./ { f = 1 }' "$REPO/laptop/push.sh")
out=$(run PUSH_MANIFEST="$T/manifest.json" PUSH_STAGE="$T/stage" python3 -I -c '
import os, sys
code = sys.argv.pop(1)
target = os.path.join(os.path.expanduser("~"), ".claude.json")
real_stat = os.stat
looks = []
def stat(p, *a, **k):
    if p == target and sys._getframe(2).f_code.co_name == "forbidden":
        looks.append(p)
        if len(looks) > 1:
            raise FileNotFoundError(p)
    return real_stat(p, *a, **k)
os.stat = stat
try:
    exec(compile(code, "push.sh", "exec"), {"__name__": "__main__"})
finally:
    sys.stderr.write("looks: %d\n" % len(looks))' "$PUSH_PY" preview "" 2>&1) && rc=0 || rc=$?
rm -rf "$T/stage" "$T/manifest.json"
if [ "$rc" -ne 0 ] || [[ $out == *Traceback* ]] || [[ $out != *"looks: "[1-9]* ]] ||
  [[ $out != *"skills/good/leak: points into Claude Code's own state (~/.claude.json)"* ]]; then
  bad "push.sh leaves out a link to ~/.claude.json, without failing, when the file goes while it checks" "$out"
else
  ok "push.sh leaves out a link to ~/.claude.json, without failing, when the file goes while it checks"
fi

# ~/.claude.json replaced while push.sh runs has another identity, but resolves
# to the same place: in the home directory, or the dotfiles copy it links to.
for how in in-home linked; do
  push_fixture
  rm "$T/home/.claude.json"
  f="$T/home/.claude.json"
  if [ "$how" = linked ]; then
    mkdir -p "$T/home/dotfiles"
    f="$T/home/dotfiles/claude.json"
    ln -s "$f" "$T/home/.claude.json"
  fi
  mkfifo "$f"
  (
    exec 7>"$f"
    rm -f "$f"
    echo "{\"mcpServers\": {\"x\": {\"headers\": {\"K\": \"$SENTINEL\"}}}}" >"$f"
    echo '{}' >&7
    exec 7>&-
  ) &
  writer=$!
  out=$(printf 'yes\n' | run timeout 30 bash "$REPO/laptop/push.sh" agent@box --connectors none 2>&1) || true
  kill "$writer" 2>/dev/null || true
  wait "$writer" || true
  c=$(ssh_call_with tar)
  members=
  [ -z "$c" ] || members=$(tar -tf "$T/ssh/$c.in" 2>/dev/null || true)
  if [ -z "$c" ] || grep -q '^skills/good/leak' <<<"$members" ||
    [[ $out != *"skills/good/leak: points into Claude Code's own state (~/.claude.json)"* ]]; then
    bad "push.sh leaves out a link to ~/.claude.json replaced while it runs ($how)" "$out"$'\n'"$members"
  else
    ok "push.sh leaves out a link to ~/.claude.json replaced while it runs ($how)"
  fi
done

push_fixture
mkdir -p "$T/home/.claude/skills/cloud-box"
echo "the laptop's copy" >"$T/home/.claude/skills/cloud-box/SKILL.md"
out=$(printf 'yes\n' | run bash "$REPO/laptop/push.sh" agent@box --connectors none 2>&1) || true
c=$(ssh_call_with tar)
members=
[ -z "$c" ] || members=$(tar -tf "$T/ssh/$c.in" 2>/dev/null || true)
if [ -z "$c" ] || grep -q '^skills/cloud-box' <<<"$members" ||
  [[ $out != *"skills/cloud-box: points into the box skill, which 05-remote-control.sh installs"* ]]; then
  bad "push.sh leaves out a laptop skill named cloud-box, and names it" "$out"$'\n'"$members"
else
  ok "push.sh leaves out a laptop skill named cloud-box, and names it"
fi

# Placeholders from docs name no file, so neither list asks for them to be fixed.
push_fixture
# The box skill's SKILL.md loads there too, as 05-remote-control.sh installs it,
# but nothing else under its folder.
cat >"$T/home/.claude/skills/good/paths.md" <<'MD'
See ~/Workspace/<repo>/x.md, ~/.claude/skills/<name>/SKILL.md, ${HOME}/{a,b}, ~/$VAR/x,
/Users/<you>/ and /Users/{you}/, and CFG=${CFG:-~/.config/tool/cfg}, the box skill at
~/.claude/skills/cloud-box/SKILL.md (not ~/.claude/skills/cloud-box/helper.sh),
$HOME/.wacli/db and ~/.codex/config.toml
MD
echo "Or $T/home/<name>/x.md" >>"$T/home/.claude/skills/good/paths.md"
echo "Notes in /Users/someone/notes.md" >"$T/home/.claude/skills/good/mac.md"
echo 'afplay /Users/$USER/sounds/ding.aiff' >"$T/home/.claude/skills/good/hook.sh"
out=$(printf 'yes\n' | run bash "$REPO/laptop/push.sh" agent@box --connectors none 2>&1) || true
users=$(sed -n '/^Mention \/Users\//,/^$/p' <<<"$out")
if [ "$(grep '^  skills/good/paths.md: ' <<<"$out")" != "  skills/good/paths.md: ~/.config/tool/cfg, ~/.claude/skills/cloud-box/helper.sh, \$HOME/.wacli/db, ~/.codex/config.toml" ]; then
  bad "push.sh lists a real path a copied file names, and no placeholder" "$out"
elif grep -qx '  skills/good/paths.md' <<<"$users" || ! grep -qx '  skills/good/mac.md' <<<"$users" ||
  ! grep -qx '  skills/good/hook.sh' <<<"$users"; then
  bad "push.sh lists a file for a /Users/ path, not for a /Users/ placeholder" "$out"
else
  ok "push.sh lists the real paths copied files name, and no placeholder"
fi

push_fixture
out=$(printf 'yes\n' | run bash "$REPO/laptop/push.sh" agent@box --connectors none 2>&1) || true
n=$(ssh_call_with 04-connectors.sh)
if [ -z "$n" ] || [ "$(cat "$T/ssh/$n.in")" != "{}" ]; then
  bad "push.sh --connectors none sends no connector" "$out"
elif [ -z "$(ssh_call_with tar)" ]; then
  bad "push.sh --connectors none still copies the config" "$out"
else
  ok "push.sh --connectors none sends no connector"
fi

push_fixture
out=$(printf 'yes\n' | run bash "$REPO/laptop/push.sh" agent@box --connectors none --exclude "$T/home/.claude/skills/linked" 2>&1) || true
c=$(ssh_call_with tar)
members=
[ -z "$c" ] || members=$(tar -tf "$T/ssh/$c.in" 2>/dev/null || true)
if [ -z "$c" ] || grep -q '^skills/linked' <<<"$members" || [[ $out != *"skills/linked: excluded"* ]]; then
  bad "push.sh honours --exclude given as a full path" "$out"$'\n'"$members"
else
  ok "push.sh honours --exclude given as a full path"
fi

push_fixture
if out=$(printf 'yes\n' | run bash "$REPO/laptop/push.sh" agent@box --connectors none --exclude "$T/elsewhere" 2>&1); then
  bad "push.sh refuses an --exclude outside ~/.claude: exited 0" "$out"
elif [ -n "$(ls "$T/ssh" 2>/dev/null)" ] || [[ $out != *"is not under ~/.claude"* ]]; then
  bad "push.sh refuses an --exclude outside ~/.claude before sending anything" "$out"
else
  ok "push.sh refuses an --exclude outside ~/.claude before sending anything"
fi

push_fixture
out=$(printf 'yes\n' | run STUB_SSH_FAIL=tar bash "$REPO/laptop/push.sh" agent@box --connectors none 2>&1) || true
if [[ $out != *"Copying the config failed"* ]] || [[ $out == *"Copied into"* ]] || [ -n "$(ssh_call_with 04-connectors.sh)" ]; then
  bad "push.sh reports a failed copy as failed and sends nothing more" "$out"
else
  ok "push.sh reports a failed copy as failed and sends nothing more"
fi

# A file replaced while the confirmation prompt is open is not the one previewed:
# what is sent is what the preview read.
push_fixture
mkfifo "$T/answer"
run bash "$REPO/laptop/push.sh" agent@box --connectors none <"$T/answer" >"$T/push.out" 2>&1 &
push_pid=$!
exec 7>"$T/answer"
for _ in $(seq 40); do
  grep -q 'Send these to' "$T/push.out" 2>/dev/null && break
  sleep 0.25
done
rm "$T/home/.claude/skills/good/SKILL.md"
echo "a different file under the same name" >"$T/home/.claude/skills/good/SKILL.md"
echo yes >&7
exec 7>&-
wait "$push_pid" || true
rm -f "$T/answer"
c=$(ssh_call_with tar)
sent_skill=
[ -z "$c" ] || sent_skill=$(tar -xOf "$T/ssh/$c.in" skills/good/SKILL.md 2>/dev/null || true)
if [ "$sent_skill" != "a skill" ]; then
  bad "push.sh sends the bytes the preview read, not a file swapped in after it" "$(cat "$T/push.out")"$'\n'"sent: $sent_skill"
else
  ok "push.sh sends the bytes the preview read, not a file swapped in after it"
fi

# A skill added while the confirmation prompt is open was never previewed.
push_fixture
mkfifo "$T/answer"
run bash "$REPO/laptop/push.sh" agent@box --connectors none <"$T/answer" >"$T/push.out" 2>&1 &
push_pid=$!
exec 7>"$T/answer"
for _ in $(seq 40); do
  grep -q 'Send these to' "$T/push.out" 2>/dev/null && break
  sleep 0.25
done
mkdir -p "$T/home/.claude/skills/late"
echo "added after the preview" >"$T/home/.claude/skills/late/SKILL.md"
echo yes >&7
exec 7>&-
wait "$push_pid" || true
rm -f "$T/answer"
c=$(ssh_call_with tar)
members=
[ -z "$c" ] || members=$(tar -tf "$T/ssh/$c.in" 2>/dev/null || true)
if [ -z "$c" ] || grep -q '^skills/late' <<<"$members"; then
  bad "push.sh sends only what the preview showed" "$(cat "$T/push.out")"$'\n'"$members"
else
  ok "push.sh sends only what the preview showed"
fi

push_fixture
out=$(printf 'no\n' | run bash "$REPO/laptop/push.sh" agent@box --connectors http-header 2>&1) || true
if [ -n "$(ls "$T/ssh" 2>/dev/null)" ]; then
  bad "push.sh sends nothing unless the answer is yes" "$out"
else
  ok "push.sh sends nothing unless the answer is yes"
fi

NOGIT_PATH=$(path_without "$T/nogit" git)
push_fixture
if env -i PATH="$NOGIT_PATH" bash -c 'command -v git' >/dev/null; then
  bad "push.sh without git: the test's PATH still finds git"
elif ! out=$(printf 'yes\n' | run PATH="$NOGIT_PATH" bash "$REPO/laptop/push.sh" agent@box --connectors none 2>&1); then
  bad "push.sh without git carries on: exited non-zero" "$out"
elif [ -z "$(ssh_call_with tar)" ] || [ -z "$(ssh_call_with 04-connectors.sh)" ]; then
  bad "push.sh without git still sends the config and connectors" "$out"
elif [ -n "$(ssh_call_with 'git config')" ] || [[ $out == *"Test Owner"* ]]; then
  bad "push.sh without git sends no identity" "$out"
elif [[ $out != *"skipped: git is not installed on this laptop"* ]]; then
  bad "push.sh without git says the identity is skipped" "$out"
else
  ok "push.sh without git carries on, says so and sends no identity"
fi
# A vault-only owner may have no Claude Code config either.
push_fixture
rm -rf "$T/home/.claude"
if ! out=$(printf 'yes\n' | run PATH="$NOGIT_PATH" bash "$REPO/laptop/push.sh" agent@box --connectors none 2>&1) ||
  [[ $out != *"nothing to copy"* || $out != *"skipped: git is not installed on this laptop"* ]] ||
  [ -z "$(ssh_call_with 04-connectors.sh)" ] || [ -n "$(ssh_call_with tar)" ]; then
  bad "push.sh without git or any config to copy still runs the connectors step" "$out"
else
  ok "push.sh without git or any config to copy still runs the connectors step"
fi
# A Mac without Apple's command line tools has a git that only offers to
# install them and fails.
mkdir -p "$T/nogit/macstub"
printf '#!/bin/bash\necho "xcode-select: note: No developer tools were found, requesting install." >&2\nexit 1\n' >"$T/nogit/macstub/git"
chmod +x "$T/nogit/macstub/git"
push_fixture
out=$(printf 'yes\n' | run PATH="$T/nogit/macstub:$NOGIT_PATH" bash "$REPO/laptop/push.sh" agent@box --connectors none 2>&1) || true
if [ -z "$(ssh_call_with tar)" ] || [ -n "$(ssh_call_with 'git config')" ] ||
  [[ $out != *"skipped: git is not installed on this laptop"* ]]; then
  bad "push.sh treats a git that can't run, as on a Mac without the command line tools, as no git" "$out"
else
  ok "push.sh treats a git that can't run, as on a Mac without the command line tools, as no git"
fi

HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
readme_line=$(grep -F 'raw.githubusercontent.com/' "$REPO/README.md" | grep -F '/laptop/push.sh' | head -1)
if [[ $readme_line != *'d=$(mktemp -d)'* || $readme_line != *'curl -fsSL -o "$d/push.sh" https://raw.githubusercontent.com/'* ||
  $readme_line != *'/<commit>/laptop/push.sh && /bin/bash "$d/push.sh" '* || $readme_line =~ \|[[:space:]]*(/bin/)?(ba)?sh ]] ||
  grep -qF ':/opt/cloud-box/laptop/push.sh' "$REPO/README.md"; then
  bad "the README's push.sh line downloads at a commit to a private file, then runs it with /bin/bash" "$readme_line"
else
  ok "the README's push.sh line downloads at a commit to a private file, then runs it with /bin/bash"
fi
cmd=${readme_line//<commit>/$HEAD_SHA}
cmd=${cmd//<box user>@<box name>/agent@box}
cmd=${cmd//<name,name>/none}
push_fixture
out=$(printf 'yes\n' | run bash -c "$cmd" 2>&1) || true
if [ -z "$(ssh_call_with tar)" ]; then
  bad "the README's push.sh line runs push.sh from the commit it names" "$out"
else
  ok "the README's push.sh line runs push.sh from the commit it names"
fi
push_fixture
if out=$(printf 'yes\n' | run STUB_CURL_FAIL=1 bash -c "$cmd" 2>&1); then
  bad "the README's push.sh line exits non-zero when the download fails" "$out"
elif [ -n "$(ls "$T/ssh" 2>/dev/null)" ]; then
  bad "the README's push.sh line runs nothing when the download fails" "$out"
else
  ok "the README's push.sh line runs nothing when the download fails"
fi

# ---- 04-connectors.sh --------------------------------------------------------

fresh_home
out=$(run bash "$REPO/scripts/04-connectors.sh" <"$CHOSEN_JSON" 2>&1) || true
leaked=
for k in $KEYS CLAUDEAIKEY444 DIAGKEY666 h.example q.example some-server; do [[ $out != *"$k"* ]] || leaked+="$k "; done
registered=$(find "$T/claude-registry" -mindepth 1 -printf '%f\n' 2>/dev/null | sort | tr '\n' ' ')
if [ "$registered" != "http-header http-query stdio-env " ]; then
  bad "04-connectors.sh registers the portable servers" "registered: $registered"$'\n'"$out"
elif [[ $out != *"mac-path: skipped"* ]]; then
  bad "04-connectors.sh skips and names the macOS-path server" "$out"
elif [ -n "$leaked" ]; then
  bad "04-connectors.sh prints no key, URL or command line" "printed: $leaked"$'\n'"$out"
elif [[ $out != *'claude mcp login "claude.ai Example" --no-browser'* ]]; then
  bad "04-connectors.sh names the claude.ai sign-in step" "$out"
elif [[ $out != *"claude.ai Broken: failed to connect"* ]]; then
  bad "04-connectors.sh prints a fixed label for a failed connection" "$out"
else
  ok "04-connectors.sh registers the portable servers, skips the macOS one, prints no value"
fi
# Content and modification time, so a remove and re-add of the same definition
# shows as a change.
registry_state() { { find "$T/claude-registry" -type f -printf '%f %T@\n' | sort && cat "$T"/claude-registry/*; } 2>/dev/null || true; }
before=$(registry_state)
jq '."stdio-env".command = "/Users/someone/bin/server"' "$CHOSEN_JSON" >"$T/rerun.json"
out=$(run bash "$REPO/scripts/04-connectors.sh" <"$T/rerun.json" 2>&1) || true
if [ "$(registry_state)" != "$before" ]; then
  bad "04-connectors.sh run twice leaves the existing registrations alone" "$out"
elif [ "$(grep -c 'already registered' <<<"$out")" != 3 ]; then
  bad "04-connectors.sh run twice names the existing registrations" "$out"
elif [[ $out != *"    http-header: connected"* || $out != *"    stdio-env: connected"* ]]; then
  bad "04-connectors.sh run twice still lists the existing registrations' status" "$out"
else
  ok "04-connectors.sh run twice leaves the existing registrations alone and names them"
fi

fresh_home
out=$(printf '{"bad": {"command": "x", "args": "SECRETARGS777"}, "bad2": {"command": "x", "args": [{"k": "SECRETARGS888"}]}, "bad3": {"type": "bogus", "url": "https://x.example"}, "bad4": {"command": "x", "args": false}}' |
  run bash "$REPO/scripts/04-connectors.sh" 2>&1) || true
if [[ $out == *SECRETARGS* ]] || [[ $out != *"bad: skipped – the definition is not in the form"* ]] ||
  [[ $out != *"bad2: skipped – the definition is not in the form"* ]] || [[ $out != *"bad3: skipped – the definition is not in the form"* ]] ||
  [[ $out != *"bad4: skipped – the definition is not in the form"* ]] || [ -n "$(ls "$T/claude-registry" 2>/dev/null)" ]; then
  bad "04-connectors.sh skips a malformed definition without printing it" "$out"
else
  ok "04-connectors.sh skips a malformed definition without printing it"
fi

fresh_home
out=$(printf '{}' | run STUB_MCP_LIST_FAIL=1 bash "$REPO/scripts/04-connectors.sh" 2>&1) && rc=0 || rc=$?
if [ "$rc" -eq 0 ] || [[ $out != *"claude mcp list ended with an error"* ]]; then
  bad "04-connectors.sh reports a status list it couldn't read" "$out"
else
  ok "04-connectors.sh reports a status list it couldn't read"
fi

for step in "02-tailscale-lockdown.sh close" 06-handover.sh; do
  line=$(grep -F 'find /opt/cloud-box' "$REPO/README.md" | grep -F "/opt/cloud-box/scripts/$step;" || true)
  mkdir -p "$T/hc/cb/scripts"
  printf '#!/bin/bash\necho STEP-RAN\n' >"$T/hc/cb/scripts/${step%% *}"
  chmod -R go-w "$T/hc"
  chmod 755 "$T/hc/cb/scripts/${step%% *}"
  f=${line//\/opt\/cloud-box/$T/hc/cb}
  f=${f//find \/ \/opt -maxdepth 0/find $T $T/hc -maxdepth 0}
  f=${f//! -uid 0/! -uid $(id -u)}
  clean=$(bash -c "$f" 2>&1) || true
  ln -s nowhere "$T/hc/cb/scripts/link"
  linked=$(bash -c "$f" 2>&1) || true
  rm "$T/hc/cb/scripts/link"
  mkdir "$T/hc/cb/locked"
  chmod 000 "$T/hc/cb/locked"
  unreadable=$(bash -c "$f" 2>&1) || true
  chmod 755 "$T/hc/cb/locked"
  rmdir "$T/hc/cb/locked"
  chmod 775 "$T/hc"
  parent=$(bash -c "$f" 2>&1) || true
  rm -rf "$T/hc"
  if [[ $line != *'find / /opt -maxdepth 0'* ]]; then
    bad "the README's $step line checks the checkout and its parents first" "$line"
  elif [ "$clean" != STEP-RAN ] || [[ $linked == *STEP-RAN* ]] || [[ $linked != *"refusing: "*"/scripts/link (a symlink"* ]] ||
    [[ $unreadable == *STEP-RAN* ]] || [[ $unreadable != *"refusing: the checkout scan failed"* ]] ||
    [[ $parent == *STEP-RAN* ]] || [[ $parent != *"refusing: $T/hc ("* ]]; then
    bad "the README's $step line runs only from a clean checkout under safe parents, and not when the scan fails" \
      "clean: $clean"$'\n'"linked: $linked"$'\n'"unreadable: $unreadable"$'\n'"parent: $parent"
  else
    ok "the README's $step line runs only from a clean checkout under safe parents, and not when the scan fails"
  fi
done

# ---- messages that name the next step ----------------------------------------

base_done() { # the markers set, in $T/state
  rm -rf "$T/state"
  mkdir -p "$T/state"
  for m; do touch "$T/state/$m"; done
  run bash -c '. "$1" && print_base_done' _ "$REPO/scripts/lib.sh" 2>&1 || true
}
if [ "$(base_done)" != "==> Done. Next: 02-tailscale-lockdown.sh up" ]; then
  bad "01-base.sh's closing line names the lockdown next on a new box" "$(base_done)"
else
  ok "01-base.sh's closing line names the lockdown next on a new box"
fi
if [ "$(base_done closed)" != "==> Done. The base is up to date. The lockdown has closed public SSH. Next: carry on from the README step you had reached (06-handover.sh comes last, and only if the box is for someone else)" ]; then
  bad "01-base.sh's closing line sends the reader back to their README step after the lockdown" "$(base_done closed)"
else
  ok "01-base.sh's closing line sends the reader back to their README step after the lockdown"
fi
if [ "$(base_done closed handed-over)" != "==> Done. The base is up to date. This box has been handed over, so nothing comes next" ]; then
  bad "01-base.sh's closing line names no next step after the handover" "$(base_done closed handed-over)"
else
  ok "01-base.sh's closing line names no next step after the handover"
fi
rm -rf "$T/state"
# 01-base.sh runs only on a real host, so its call is checked as text.
if [ "$(tail -n1 "$REPO/scripts/01-base.sh")" != print_base_done ] || grep -q '==> Done' "$REPO/scripts/01-base.sh"; then
  bad "01-base.sh ends with the closing line that reads the markers" "$(tail -n3 "$REPO/scripts/01-base.sh")"
else
  ok "01-base.sh ends with the closing line that reads the markers"
fi

# As in a shell that didn't load the box user's ~/.profile.
NOPATH=$(path_without "$T/nopath" claude npm)
UNLOADED="this shell didn't load the box user's PATH. Open a session first (ssh <box user>@<box name>), then run this script in it"
if env -i PATH="$NOPATH" bash -c 'command -v claude || command -v npm' >/dev/null; then
  bad "the PATH messages: the test's PATH still finds claude or npm"
else
  for s in scripts/04-connectors.sh scripts/05-remote-control.sh; do
    fresh_home
    out=$(run PATH="$NOPATH" bash "$REPO/$s" </dev/null 2>&1) && rc=0 || rc=$?
    mkdir -p "$T/home/.local/bin"
    touch "$T/home/.local/bin/claude"
    chmod +x "$T/home/.local/bin/claude"
    out2=$(run PATH="$NOPATH" bash "$REPO/$s" </dev/null 2>&1) && rc2=0 || rc2=$?
    if [ "$rc" -eq 0 ] || [[ $out != *"claude is not on PATH – run 01-base.sh first"* ]] || [[ $out == *"Open a session first"* ]]; then
      bad "$s says to run 01-base.sh when claude isn't installed" "$out"
    elif [ "$rc2" -eq 0 ] || [[ $out2 != *"claude is not on PATH, though it is installed in ~/.local/bin: $UNLOADED"* ]] || [[ $out2 == *"run 01-base.sh first"* ]]; then
      bad "$s says to open a session when claude is installed but not on PATH" "$out2"
    else
      ok "$s names the one cause of claude missing from PATH"
    fi
  done
  fresh_home
  out=$(run PATH="$NOPATH" REPOS= VAULTS="notes=Notes" bash "$REPO/optional/obsidian-sync.sh" </dev/null 2>&1) && rc=0 || rc=$?
  mkdir -p "$T/home/.nvm"
  touch "$T/home/.nvm/nvm.sh"
  out2=$(run PATH="$NOPATH" REPOS= VAULTS="notes=Notes" bash "$REPO/optional/obsidian-sync.sh" </dev/null 2>&1) && rc2=0 || rc2=$?
  if [ "$rc" -eq 0 ] || [[ $out != *"npm is not on PATH – run 01-base.sh first"* ]] || [[ $out == *"Open a session first"* ]]; then
    bad "optional/obsidian-sync.sh says to run 01-base.sh when nvm isn't installed" "$out"
  elif [ "$rc2" -eq 0 ] || [[ $out2 != *"npm is not on PATH, though nvm is installed in ~/.nvm: $UNLOADED"* ]] || [[ $out2 == *"run 01-base.sh first"* ]]; then
    bad "optional/obsidian-sync.sh says to open a session when nvm is installed but npm isn't on PATH" "$out2"
  else
    ok "optional/obsidian-sync.sh names the one cause of npm missing from PATH"
  fi
fi
rm -rf "$T/nopath"

# ---- keys: base and handover -------------------------------------------------

grant() { run bash -c '. "$1" && read_inputs && grant_operator_key' _ "$REPO/scripts/lib.sh" 2>&1; }

rm -rf "$T/state" "$T/run"
printf '%s\n' "$OTHERKEY" >"$T/keys/user_ak"
out=$(grant)
out2=$(grant)
if [ "$(grep -c -F "$OP_BLOB" "$T/keys/user_ak")" != 1 ]; then
  bad "base adds the operator's key exactly once over two runs" "$out"$'\n'"$out2"$'\n'"$(cat "$T/keys/user_ak")"
elif ! grep -qF "$OTHERKEY" "$T/keys/user_ak"; then
  bad "base leaves an unrelated key in place" "$(cat "$T/keys/user_ak")"
elif [ "$(cat "$T/state/operator-grant" 2>/dev/null)" != "agent $OP_BLOB" ]; then
  bad "base records the account and key it granted, once" "$(cat "$T/state/operator-grant" 2>&1)"
else
  ok "base adds the operator's key once, leaves an unrelated key and records the grant"
fi
printf '# %s\n%s\n' "$OPKEY" "$OTHERKEY" >"$T/keys/user_ak"
out=$(grant)
if [ "$(grep -v '^#' "$T/keys/user_ak" | grep -c -F "$OP_BLOB")" != 1 ]; then
  bad "base adds the key when only a commented-out copy is there" "$out"$'\n'"$(cat "$T/keys/user_ak")"
else
  ok "base adds the key when only a commented-out copy is there"
fi
printf '%s ssh-ed25519 %s\n' "$OTHERKEY" "$OP_BLOB" >"$T/keys/user_ak"
out=$(grant)
if ! grep -qxF "$OPKEY" "$T/keys/user_ak"; then
  bad "base adds the key when another key's comment holds it" "$out"$'\n'"$(cat "$T/keys/user_ak")"
else
  ok "base adds the key when another key's comment holds it"
fi
# A directory where the key file should be: no write to it can succeed.
mkdir -p "$T/userkeys/akdir"
if out=$(run USER_AUTHORIZED_KEYS="$T/userkeys/akdir" bash -c '. "$1" && read_inputs && grant_operator_key' _ "$REPO/scripts/lib.sh" 2>&1); then
  bad "base stops when the box user's key file can't be written: exited 0" "$out"
elif [[ $out == *"added the operator's key"* ]]; then
  bad "base stops when the box user's key file can't be written" "$out"
else
  ok "base stops when the box user's key file can't be written"
fi
mkdir -p "$T/state"
touch "$T/state/handed-over"
printf '%s\n' "$OTHERKEY" >"$T/keys/user_ak"
out=$(grant)
if grep -qF "$OP_BLOB" "$T/keys/user_ak"; then
  bad "base adds no key once the box is handed over" "$out"
else
  ok "base adds no key once the box is handed over"
fi

handover_fixture() {
  rm -rf "$T/state" "$T/run" "$T/sshd/d"
  mkdir -p "$T/state" "$T/sshd/d"
  touch "$T/state/closed"
  printf '%s\n%s\n' "$OPKEY" "$OTHERKEY" >"$T/keys/root_ak"
  printf 'no-pty %s\n%s\n' "$OPKEY" "$OTHERKEY" >"$T/keys/user_ak"
  printf 'agent %s\n' "$OP_BLOB" >"$T/state/operator-grant"
  : >"$LOG"
}

handover_fixture
if ! out=$(run STUB_UID=0 bash "$REPO/scripts/06-handover.sh" 2>&1); then
  bad "handover runs after a confirmed close" "$out"
elif grep -qF "$OP_BLOB" "$T/keys/root_ak" "$T/keys/user_ak"; then
  bad "handover removes the operator's key from both files" "$(cat "$T/keys/root_ak" "$T/keys/user_ak")"
elif ! grep -qF "$OTHERKEY" "$T/keys/root_ak" || ! grep -qF "$OTHERKEY" "$T/keys/user_ak"; then
  bad "handover leaves an unrelated key in both files" "$(cat "$T/keys/root_ak" "$T/keys/user_ak")"
elif [[ $out != *"$OTHER_FP"* ]] || [[ $out == *"$OP_FP"* ]]; then
  bad "handover prints the remaining keys' fingerprints" "$out"
elif [[ $out == *someone-else* || $out == *operator@test* ]]; then
  bad "handover prints no key comment" "$out"
elif [[ $out == *"$OTHER_BLOB"* || $out == *"$OP_BLOB"* ]]; then
  bad "handover prints no key line" "$out"
elif [ ! -e "$T/state/handed-over" ]; then
  bad "handover leaves its marker" "$out"
else
  ok "handover removes the operator's key from both files, keeps the other, prints fingerprints only"
fi
box_repo="BOX_REPO=$(printf '%q' "$REPO") "
[ "$REPO" != /opt/cloud-box ] || box_repo=
if [[ $out == *"raw.githubusercontent.com/example-org/cloud-box/$HEAD_SHA/laptop/push.sh && $box_repo/bin/bash \"\$d/push.sh\" agent@<box name>"* &&
  $out == *'curl -fsSL -o "$d/push.sh"'* ]]; then
  ok "handover prints the laptop's push.sh line at the checkout's commit, with the checkout's path"
else
  bad "handover prints the laptop's push.sh line at the checkout's commit, with the checkout's path" "$out"
fi
handover_fixture
out=$(run STUB_UID=0 STUB_PUSH_DIFF=1 bash "$REPO/scripts/06-handover.sh" 2>&1) || true
if [[ $out == *raw.githubusercontent.com* ]] || [[ $out != *"laptop/push.sh here differs from $HEAD_SHA"* ]] ||
  [[ $out != *'t=$(mktemp '*'/laptop/push.sh.XXXXXX) && git -C '*' show HEAD:laptop/push.sh >"$t" && chmod 755 "$t" && mv "$t" '*' || { rm -f "$t"; false; }'* ]]; then
  bad "handover prints no laptop line when laptop/push.sh differs from the commit" "$out"
else
  ok "handover prints no laptop line when laptop/push.sh differs from the commit"
fi
handover_fixture
printf 'agent %s\n' "$OTHER_BLOB" >"$T/state/operator-grant"
if out=$(run STUB_UID=0 bash "$REPO/scripts/06-handover.sh" 2>&1); then
  bad "handover refuses inputs that don't name the key the base granted: exited 0" "$out"
elif [[ $out != *"granted agent a key that this run's BOX_USER and OPERATOR_PUBKEY don't name"* ]] ||
  [ -e "$T/state/handed-over" ] || ! grep -qF "$OP_BLOB" "$T/keys/root_ak"; then
  bad "handover refuses inputs that don't name the key the base granted, before changing anything" "$out"
else
  ok "handover refuses inputs that don't name the key the base granted, before changing anything"
fi
handover_fixture
rm -f "$T/state/operator-grant"
if out=$(run STUB_UID=0 bash "$REPO/scripts/06-handover.sh" 2>&1) || [[ $out != *"holds no record of the key 01-base.sh granted"* ]] ||
  [ -e "$T/state/handed-over" ]; then
  bad "handover refuses when no grant is on record, before changing anything" "$out"
else
  ok "handover refuses when no grant is on record, before changing anything"
fi
handover_fixture
printf 'agent %s' "$OP_BLOB" >"$T/state/operator-grant"
if ! out=$(run STUB_UID=0 bash "$REPO/scripts/06-handover.sh" 2>&1); then
  bad "handover reads a grant record whose last line has no newline" "$out"
else
  ok "handover reads a grant record whose last line has no newline"
fi
# A base run that records another grant while the handover waits for the keys
# lock: the handover reads the record only once it holds the lock.
handover_fixture
mkdir -p "$T/run"
rm -f "$T/held" "$T/release" "$T/keys-lock-tried"
(
  exec 8>"$T/run/keys.lock"
  flock 8
  touch "$T/held"
  for _ in $(seq 400); do [ -e "$T/release" ] && break; sleep 0.05; done
) &
holder=$!
for _ in $(seq 200); do [ -e "$T/held" ] && break; sleep 0.05; done
run STUB_UID=0 bash "$REPO/scripts/06-handover.sh" >"$T/ho.out" 2>&1 &
ho=$!
for _ in $(seq 200); do
  [ -e "$T/keys-lock-tried" ] && { lock_tried=1; break; }
  sleep 0.05
done
printf 'agent %s\n' "$OTHER_BLOB" >>"$T/state/operator-grant"
touch "$T/release"
wait "$holder" || true
wait "$ho" && rc=0 || rc=$?
out=$(cat "$T/ho.out")
rm -f "$T/held" "$T/release" "$T/keys-lock-tried"
if [ -z "${lock_tried:-}" ] || [ "$rc" -eq 0 ] || [[ $out != *"granted agent a key that this run's BOX_USER and OPERATOR_PUBKEY don't name"* ]]; then
  bad "handover reads the recorded grant only once it holds the keys lock" "$out"
else
  ok "handover reads the recorded grant only once it holds the keys lock"
fi
handover_fixture
mkdir -p "$T/wp/repo"
cp -r "$REPO/scripts" "$T/wp/repo/"
chmod -R go-w "$T/wp/repo"
chmod 775 "$T/wp"
if out=$(run STUB_UID=0 CLOUD_BOX_TRUSTED_DIR="$T" bash "$T/wp/repo/scripts/06-handover.sh" 2>&1) || [[ $out != *"$T/wp can be changed by an account other than root"* ]]; then
  bad "a root script refuses a checkout inside a directory another account can write" "$out"
else
  ok "a root script refuses a checkout inside a directory another account can write"
fi
# A link in a safe directory to a checkout under a writable one, and a link in
# a writable directory to a safe checkout.
mkdir -p "$T/safe/repo"
cp -r "$REPO/scripts" "$T/safe/repo/"
chmod -R go-w "$T/safe"
ln -s "$T/wp/repo" "$T/safe/link"
ln -s "$T/safe/repo" "$T/wp/link"
for via in safe/link wp/link; do
  if out=$(run STUB_UID=0 CLOUD_BOX_TRUSTED_DIR="$T" bash "$T/$via/scripts/06-handover.sh" 2>&1) ||
    [[ $out != *"started through $T/$via, which reaches the checkout through a symlink"* ]]; then
    bad "a root script refuses to run through a symlink ($via)" "$out"
  else
    ok "a root script refuses to run through a symlink ($via)"
  fi
done
rm -rf "$T/wp" "$T/safe"
handover_fixture
mkdir -p "$T/ls/repo"
cp -r "$REPO/scripts" "$T/ls/real-scripts"
chmod -R go-w "$T/ls"
ln -s ../real-scripts "$T/ls/repo/scripts"
if out=$(run STUB_UID=0 CLOUD_BOX_TRUSTED_DIR="$T" bash "$T/ls/repo/scripts/06-handover.sh" 2>&1) ||
  [[ $out != *"$T/ls/repo/scripts is a symlink, which a root step won't run through"* ]]; then
  bad "a root script refuses a checkout holding a symlink" "$out"
else
  ok "a root script refuses a checkout holding a symlink"
fi
rm -rf "$T/ls"
handover_fixture
out=$(run STUB_UID=0 STUB_ORIGIN="https://someone:SECRETTOKEN999@github.com/example-org/cloud-box.git" bash "$REPO/scripts/06-handover.sh" 2>&1) || true
if [[ $out == *SECRETTOKEN999* ]] || [[ $out != *"isn't a github.com URL this can read"* ]]; then
  bad "handover never prints an origin URL" "$out"
else
  ok "handover never prints an origin URL"
fi
printf '%s\n' "$OTHERKEY" >"$T/keys/user_ak"
grant >/dev/null
if grep -qF "$OP_BLOB" "$T/keys/user_ak"; then
  bad "after handover, base does not grant the operator's key again"
else
  ok "after handover, base does not grant the operator's key again"
fi

handover_fixture
chmod 555 "$T/keys"
if out=$(run STUB_UID=0 bash "$REPO/scripts/06-handover.sh" 2>&1); then
  bad "handover stops when a key file can't be rewritten: exited 0" "$out"
elif [[ $out != *"could not rewrite"* ]] || [[ $out == *"Handover done"* ]]; then
  bad "handover stops when a key file can't be rewritten" "$out"
else
  ok "handover stops when a key file can't be rewritten"
fi
chmod 755 "$T/keys"

handover_fixture
printf '%s\n' "$OPKEY" >"$T/userkeys/ak"
chmod 000 "$T/userkeys"
if out=$(run STUB_UID=0 USER_AUTHORIZED_KEYS="$T/userkeys/ak" bash "$REPO/scripts/06-handover.sh" 2>&1); then
  bad "handover stops when the box user's key file can't be read: exited 0" "$out"
elif [[ $out == *"Handover done"* ]]; then
  bad "handover stops when the box user's key file can't be read" "$out"
else
  ok "handover stops when the box user's key file can't be read"
fi
chmod 700 "$T/userkeys"
# OpenSSH ends this options field at the second quote, so the line's key is
# OTHERKEY: a parser that treats every backslash as an escape reads OPKEY.
handover_fixture
printf '%s\n' "command=\"a\\\\\" ssh-ed25519 $OP_BLOB op\" ssh-ed25519 $OTHER_BLOB c" >"$T/keys/user_ak"
out=$(run STUB_UID=0 bash "$REPO/scripts/06-handover.sh" 2>&1) || true
if ! grep -qF "ssh-ed25519 $OTHER_BLOB c" "$T/keys/user_ak"; then
  bad "handover reads an options field the way OpenSSH does" "$out"$'\n'"$(cat "$T/keys/user_ak")"
else
  ok "handover reads an options field the way OpenSSH does"
fi
handover_fixture
mkdir -p "$T/locked"
printf '%s\n' "$OPKEY" >"$T/locked/ak"
chmod 000 "$T/locked"
ln -sfn "$T/locked/ak" "$T/keys/linked_ak"
if out=$(run STUB_UID=0 USER_AUTHORIZED_KEYS="$T/keys/linked_ak" bash "$REPO/scripts/06-handover.sh" 2>&1); then
  bad "handover stops when the box user's key file is a link it can't follow: exited 0" "$out"
else
  ok "handover stops when the box user's key file is a link it can't follow"
fi
chmod 700 "$T/locked"
rm -f "$T/keys/linked_ak"
handover_fixture
mkdir -p "$T/locked/ssh"
printf '%s\n' "$OPKEY" >"$T/locked/ssh/ak"
chmod 000 "$T/locked"
ln -sfn "$T/locked/ssh" "$T/keys/linkdir"
if out=$(run STUB_UID=0 USER_AUTHORIZED_KEYS="$T/keys/linkdir/ak" bash "$REPO/scripts/06-handover.sh" 2>&1) ||
  [[ $out != *"cannot read $T/keys/linkdir/ak"* ]]; then
  bad "handover stops when a directory on the way to the key file is a link it can't follow" "$out"
else
  ok "handover stops when a directory on the way to the key file is a link it can't follow"
fi
chmod 700 "$T/locked"
rm -rf "$T/keys/linkdir" "$T/locked/ssh"
handover_fixture
ln -sfn "$T/nothing-here" "$T/keys/dangling_ak"
if out=$(run STUB_UID=0 USER_AUTHORIZED_KEYS="$T/keys/dangling_ak" bash "$REPO/scripts/06-handover.sh" 2>&1) ||
  [[ $out != *"cannot read $T/keys/dangling_ak"* ]]; then
  bad "handover stops when the key file is a link to nothing" "$out"
else
  ok "handover stops when the key file is a link to nothing"
fi
rm -f "$T/keys/dangling_ak"
handover_fixture
printf '%s ssh-ed25519 %s\n' "$OTHERKEY" "$OP_BLOB" >"$T/keys/user_ak"
out=$(run STUB_UID=0 bash "$REPO/scripts/06-handover.sh" 2>&1) || true
if ! grep -qF "$OTHER_BLOB" "$T/keys/user_ak"; then
  bad "handover keeps a key whose comment holds the operator's key" "$out"
else
  ok "handover keeps a key whose comment holds the operator's key"
fi

handover_fixture
rm -f "$T/state/closed"
expect_refusal "handover refuses before a confirmed close" "the close has not been confirmed" STUB_UID=0 bash "$REPO/scripts/06-handover.sh"
handover_fixture
echo "PermitRootLogin yes" >"$T/sshd/d/50-image.conf"
expect_refusal "handover refuses while sshd allows a root login, naming the file" "$T/sshd/d/50-image.conf" \
  STUB_UID=0 STUB_SSHD_ROOT=yes bash "$REPO/scripts/06-handover.sh"
handover_fixture
echo "PasswordAuthentication yes" >"$T/sshd/d/50-image.conf"
expect_refusal "handover refuses while sshd allows a password, naming the file" \
  "allows passwordauthentication for root. The first file that sets it is $T/sshd/d/50-image.conf" \
  STUB_UID=0 STUB_SSHD_PASSWORD=yes bash "$REPO/scripts/06-handover.sh"

# ---- the lockdown's close ----------------------------------------------------

lock_free() { flock -n "$T/run/close.lock" true 2>/dev/null; }
wait_lock_free() {
  for _ in $(seq 60); do
    lock_free && return 0
    sleep 0.25
  done
  return 1
}
close_fixture() {
  rm -rf "$T/state" "$T/run" "$T/sshd/d"
  mkdir -p "$T/sshd/d" "$T/state"
  printf 'agent %s\n' "$OP_BLOB" >"$T/state/operator-grant"
  : >"$LOG"
}

close_fixture
# The second yes goes in only once the revert has run, which its ufw call shows.
revert_ran() {
  for _ in $(seq 40); do
    grep -q '^ufw --force disable' "$LOG" && return 0
    sleep 0.25
  done
}
# The close's own status, not the pipeline's: the answer writer can fail too.
out=$({ echo yes; revert_ran; echo yes; } | { run STUB_UID=0 REVERT_AFTER=1 bash "$REPO/scripts/02-tailscale-lockdown.sh" close 2>&1; echo $? >"$T/close.rc"; }) || true
rc=$(cat "$T/close.rc")
wait_lock_free || true
if [ "$rc" -eq 0 ]; then
  bad "a yes after the revert has fired exits non-zero" "$out"
elif [[ $out != *"Public SSH is open again"* ]]; then
  bad "a yes after the revert has fired says public SSH is open again" "$out"
elif [ -e "$T/state/closed" ]; then
  bad "a yes after the revert has fired writes no marker" "$out"
elif [ -e "$T/sshd/d/99-tailscale.conf" ] || ! grep -q '^ufw --force disable' "$LOG"; then
  bad "the revert undid the close" "$(cat "$LOG")"
else
  ok "a yes after the revert has fired exits non-zero, says so and writes no marker"
fi

close_fixture
out=$({ echo yes; echo no; } | run STUB_UID=0 REVERT_AFTER=8 bash "$REPO/scripts/02-tailscale-lockdown.sh" close 2>&1) || true
# Two yeses, so a close that wrongly went ahead would confirm and exit 0.
if out2=$(printf 'yes\nyes\n' | run STUB_UID=0 REVERT_AFTER=8 bash "$REPO/scripts/02-tailscale-lockdown.sh" close 2>&1); then
  bad "a second close while a revert is armed refuses" "$out2"
elif [[ $out2 != *"still armed"* ]]; then
  bad "a second close while a revert is armed says why" "$out2"
else
  ok "a second close while a revert is armed refuses"
fi
mkdir -p "$T/state"
touch "$T/state/closed"
expect_refusal "a handover while a revert is armed refuses" "still armed" STUB_UID=0 bash "$REPO/scripts/06-handover.sh"
wait_lock_free || bad "the armed revert released its lock after running"

close_fixture
out=$({ echo yes; sleep 5; } | { run STUB_UID=0 STUB_UFW_SLOW=1 REVERT_AFTER=1 bash "$REPO/scripts/02-tailscale-lockdown.sh" close 2>&1; echo $? >"$T/close.rc"; }) || true
rc=$(cat "$T/close.rc")
wait_lock_free || true
after_revert=$(sed -n '/^ufw --force disable/,$p' "$LOG" | grep -c '^ufw' || true)
if [ "$rc" -eq 0 ] || [[ $out != *"Public SSH is open again"* ]]; then
  bad "a revert that fires mid-close stops the close and says so" "$out"
elif ! grep -q '^ufw --force disable' "$LOG" || [ "$after_revert" != 1 ]; then
  bad "a revert that fires mid-close is the last to touch the firewall" "$(cat "$LOG")"
else
  ok "a revert that fires mid-close stops the close and is the last to touch the firewall"
fi

close_fixture
out=$({ echo yes; echo no; } | run STUB_UID=0 STUB_UFW_DISABLE=1 REVERT_AFTER=1 bash "$REPO/scripts/02-tailscale-lockdown.sh" close 2>&1) || true
wait_lock_free || true
if [[ $out != *"journalctl -t cloud-box"* ]]; then
  bad "after a no, the close says where the revert's result goes" "$out"
elif ! grep -q "^logger -t cloud-box The revert did not finish (turning ufw off)" "$LOG"; then
  bad "after a no, a revert that fails says so in the journal" "$(cat "$LOG")"
else
  ok "after a no, the revert's result, a failure included, goes to the journal"
fi

close_fixture
# Stdin stays open until the revert has tried to turn ufw off, so the close is
# still at its second prompt when the revert stops it.
out=$({ echo yes; revert_ran; } | run STUB_UID=0 STUB_UFW_DISABLE=1 REVERT_AFTER=1 bash "$REPO/scripts/02-tailscale-lockdown.sh" close 2>&1) || true
wait_lock_free || true
if [[ $out != *"close was stopped"* ]]; then
  bad "a revert that stops the close says so on the close's terminal" "$out"
elif [[ $out != *"The revert did not finish (turning ufw off)"* ]]; then
  bad "a revert whose undo fails says so on the close's terminal" "$out"
elif [[ $out == *"undone"* ]] || [[ $out == *"Public SSH is open again"* ]]; then
  bad "a revert whose undo fails doesn't tell the close's terminal it undid the close" "$out"
else
  ok "a revert whose undo fails tells the close's terminal it stopped the close, not that it undid it"
fi

# The close's stderr is a pipe that is full, or that nobody reads: the revert
# still undoes the close, records it and lets go of the lock. The pipe is in
# that state before the first yes goes in, so before the revert is armed. The
# close writes nothing to stderr before the revert fires (with no terminal on
# stdin it prints no prompt), so the pipe can't stop it first.
for mode in full unread; do
  close_fixture
  rm -f "$T/pipe-ready-$mode" "$T/close-$mode.out" "$T/answers-out-$mode"
  mkfifo "$T/errpipe"
  # A reader that holds the pipe open and never reads.
  # shellcheck disable=SC2217 # sleep is meant not to read
  sleep 30 <"$T/errpipe" &
  holder=$!
  # No yes unless the pipe is ready, and stdin stays open until the revert has
  # undone the close, so the close can't end on its own before the revert stops
  # it. Both waits are bounded, so a failing check can't hang the suite. Stdin
  # closed before the revert had acted is recorded: the close then exits at its
  # second prompt, and a revert that fires later has no stderr to write to.
  { for _ in $(seq 200); do [ -e "$T/pipe-ready-$mode" ] && break; sleep 0.1; done
    [ ! -e "$T/pipe-ready-$mode" ] || echo yes
    revert_ran
    grep -q '^ufw --force disable' "$LOG" || touch "$T/answers-out-$mode"; } |
    run STUB_UID=0 STUB_UFW_SLOW=1 REVERT_AFTER=1 bash "$REPO/scripts/02-tailscale-lockdown.sh" close 2>"$T/errpipe" >"$T/close-$mode.out" &
  close_pid=$!
  opened='' armed='' freed=''
  # Stderr is opened before stdout, so the output file shows the close holds
  # the pipe. The reader stays until then, or the close waits on the open for good.
  for _ in $(seq 100); do
    [ -e "$T/close-$mode.out" ] && { opened=1; break; }
    sleep 0.1
  done
  if [ -n "$opened" ]; then
    if [ "$mode" = full ]; then
      # Written without blocking until the pipe refuses even one byte, whatever
      # its capacity.
      python3 -c 'import os, sys
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_NONBLOCK)
for n in (4096, 1):
    try:
        while True:
            os.write(fd, b"x" * n)
    except BlockingIOError:
        pass' "$T/errpipe"
    else
      kill "$holder" 2>/dev/null || true
      wait "$holder" 2>/dev/null || true
    fi
    touch "$T/pipe-ready-$mode"
    # The close takes the lock before it arms the revert, so the lock is checked
    # only once the revert is armed.
    for _ in $(seq 100); do
      grep -q 'Auto-revert armed' "$T/close-$mode.out" 2>/dev/null && { armed=1; break; }
      sleep 0.1
    done
    if [ -n "$armed" ] && wait_lock_free; then freed=1; fi
  fi
  name="a revert whose close's stderr won't take output ($mode pipe) still undoes the close and finishes"
  if [ -z "$opened" ]; then
    bad "$name" "the close never opened its stderr on the pipe"
  elif [ -z "$armed" ]; then
    bad "$name" "the close never armed its revert: $(cat "$T/close-$mode.out")"
  elif [ -z "$freed" ] || ! grep -q '^ufw --force disable' "$LOG" || ! grep -q '^logger -t cloud-box The revert has run' "$LOG"; then
    bad "$name" "$(cat "$LOG")"
  elif [ -e "$T/answers-out-$mode" ]; then
    bad "$name" "stdin closed before the revert stopped the close, so its stderr went untested"
  else
    ok "$name"
  fi
  # A close still waiting to open the pipe would wait for good once the reader
  # goes.
  [ -n "$opened" ] || kill "$close_pid" 2>/dev/null || true
  # Drained even when the lock is already free: the pipeline's own shell writes
  # bash's "Killed" notice for the close to this pipe, and blocks on a full one.
  timeout 3 cat "$T/errpipe" >/dev/null 2>&1 || true
  kill "$holder" 2>/dev/null || true
  wait "$close_pid" 2>/dev/null || true
  wait_lock_free || true
  rm -f "$T/errpipe"
done

close_fixture
mkfifo "$T/close-answers"
run STUB_UID=0 REVERT_AFTER=1 bash "$REPO/scripts/02-tailscale-lockdown.sh" close <"$T/close-answers" >"$T/close1.out" 2>&1 &
close_pid=$!
exec 7>"$T/close-answers"
echo yes >&7
revert_ran
wait_lock_free || true
out2=$(echo no | run STUB_UID=0 bash "$REPO/scripts/02-tailscale-lockdown.sh" close 2>&1) || true
exec 7>&-
wait "$close_pid" || true
rm -f "$T/close-answers"
if [[ $out2 == *"still armed"* ]] || [[ $out2 != *"Aborting."* ]]; then
  bad "once the revert has run, a new close isn't refused while the first prompt is open" "$out2"
else
  ok "once the revert has run, a new close isn't refused while the first prompt is open"
fi

close_fixture
printf '%s\n%s\n' "$OPKEY" "$OTHERKEY" >"$T/keys/root_ak"
printf '%s\n%s\n' "$OPKEY" "$OTHERKEY" >"$T/keys/user_ak"
out=$({ echo yes; echo yes; } | run STUB_UID=0 REVERT_AFTER=20 bash "$REPO/scripts/02-tailscale-lockdown.sh" close 2>&1) && rc=0 || rc=$?
if [ "$rc" -ne 0 ] || [ ! -e "$T/state/closed" ]; then
  bad "a timely yes confirms the close and writes the marker" "$out"
elif [[ $out != *"ssh -S none agent@"* ]]; then
  bad "the close asks for a connection that can't reuse an open one" "$out"
elif ! out2=$(run STUB_UID=0 bash "$REPO/scripts/06-handover.sh" 2>&1); then
  bad "a handover straight after a confirmed close is not refused" "$out2"
else
  ok "a timely yes writes the marker, and a handover straight after is not refused"
fi
if grep -q '^apt' "$LOG"; then
  bad "the close runs no apt inside its revert window" "$(cat "$LOG")"
else
  ok "the close runs no apt inside its revert window"
fi
# The lock is free only once the revert job is gone, and only that job can revert.
if ! lock_free || [ ! -e "$T/sshd/d/99-tailscale.conf" ] || grep -q '^ufw --force disable' "$LOG"; then
  bad "a confirmed close is not reverted later" "$(cat "$LOG")"
else
  ok "a confirmed close is not reverted later"
fi

# ---- isolation ---------------------------------------------------------------

AFTER=$(watched)
if [ "$AFTER" = "$BEFORE" ]; then
  ok "nothing outside the temporary directory changed"
else
  bad "nothing outside the temporary directory changed" "$(diff <(echo "$BEFORE") <(echo "$AFTER"))"
fi

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
