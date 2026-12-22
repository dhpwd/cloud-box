---
name: cloud-box
description: Use when a task needs admin rights you don't have (sudo, apt, a file under /etc) or a command has to run as root, before restarting a Remote Control server or Obsidian sync, when a vault's notes aren't syncing, when the owner says new sessions don't start or the Claude app says the computer isn't connected, when starting a new project, adding a repo or vault or installing a tool, or when asked how this box (the owner's cloud server) is set up, what you can't do on it or what can be changed on it.
---

# The cloud box

## This box's values

Read these before giving the owner any command, and write every command with the real values in place of the placeholders:

- `<box user>`, the account you run as: `whoami`
- `<box name>`, the Tailscale name the owner reaches the box by: `hostname`
- `<spawn mode>`, how the Remote Control servers start sessions: the `--spawn` value in `systemctl --user cat claude-rc@.service`

## What this box is

- A VPS running Debian 13. The owner reaches it only through Tailscale: nothing on it accepts connections from the public internet except Tailscale's own port
- You run as `<box user>`, an account with no password and no `sudo`, on purpose: no session can give itself admin rights. Don't look for a way round it: ask the owner (below)
- Work lives in `~/Workspace/<dir>`: repos cloned from GitHub, and Obsidian vaults kept in two-way sync with the owner's Obsidian Sync. A folder you add there takes a plain name: letters, digits, `.`, `_` and `-`, not `.` and with no `..`
- A folder with a Remote Control server has the systemd user unit `claude-rc@<dir>.service`, which is how the owner starts and continues sessions in it from the Claude apps. `systemctl --user list-units 'claude-rc@*'` lists them. A synced vault also has `obsidian-sync@<dir>.service`
- Once an hour, `claude-rc-idle.timer` ends the longest-idle sessions beyond the 10 used most recently across the box, or beyond one fewer than `RC_CAPACITY` when that is 10 or less. An ended session stays in the owner's app. A message starts it again, and opening it there can too. A schedule set inside a session, such as a `/loop`, stops if that session is ended: when you set one, tell the owner so. It ends none on a server running with `--spawn worktree`: there, the owner archives finished sessions in the app
- The build's checkout, with its scripts and their settings file `box.env`, is `/opt/cloud-box` unless the owner put it elsewhere, in which case use that path wherever the steps below say `/opt/cloud-box`. Root owns it: you can read it but not change it

## Without root

- Install language tools in your home: `npm i -g <tool>` (Node is installed through nvm in your home), `uv tool install <tool>`, and installers that put a toolchain under `~` (rustup, a Go tarball in `~/.local`)
- Install a repo's dependencies with the manager version its `package.json` pins in `packageManager`, as `03-repos.sh` does: below, `pnpm` and `bun` mean that version (`npx --yes pnpm@<version>`). npm, and pnpm before 10, run dependencies' install scripts as they install, so only report them: npm's "not yet covered by allowScripts" warning names scripts it has already run. pnpm 10 or later and bun skip them. Name the skipped packages to the owner, as `03-repos.sh` lists them under "Needs the owner", and approve only the ones the owner agrees to, never all of them:
  - bun: `bun pm trust <pkg> ...`
  - pnpm 11 or later: `pnpm approve-builds <pkg> ... '!<pkg>' ...`, naming each package the owner agreed to and, after `!`, each they declined. Then `pnpm install --frozen-lockfile`. If they leave one undecided, the install can still stop on it: tell them the repo isn't fully installed
  - pnpm 10.1 to 10.x, whose `approve-builds` takes no package names: the owner runs `cd ~/Workspace/<dir>`, then `pnpm approve-builds`, in their own box-user session and selects only the packages they agreed to. Then run `pnpm install --frozen-lockfile`. pnpm 10.0 has no approve command: tell the owner instead

  Leave the record of approvals to the approve command: never edit `allowBuilds`, `onlyBuiltDependencies`, `trustedDependencies` or similar yourself

- Read a service and its log:

```bash
systemctl --user status claude-rc@<dir>.service obsidian-sync@<dir>.service
journalctl --user -u claude-rc@<dir>.service -n 50 --no-pager
```

- Restart one with `systemctl --user restart <unit>`. Restarting `claude-rc@<dir>.service` ends every session open in that folder, this one too if it runs there, so ask the owner first
- If a note changes back right after you write it, the owner is probably typing in it on another device, and their version wins. Stop and ask before writing it again
- `ob sync-status --path ~/Workspace/<dir>` shows a vault's link and settings, not whether it syncs. A note changed by mistake comes back from Obsidian Sync's version history, where this box's edits show under the device name "Cloud box"
- An `obsidian-sync@<dir>.service` that `systemctl` shows `active` can still be syncing nothing: when Obsidian stops accepting the box's sign-in, the sync keeps retrying and nothing tells the owner. When the owner says notes aren't arriving, or you check a vault's sync, read the latest connection result of the sync's current run:

  ```bash
  journalctl --user -u obsidian-sync@<dir>.service -I --no-pager -o cat | grep -E 'Connection successful|Failed to authenticate' | tail -1
  ```

  `Connection successful` means it's syncing. `Failed to authenticate: <reason>` means it isn't. If the reason names the Obsidian Sync subscription, the owner renews it in Obsidian's account settings. If it says "Vault not found", the remote vault was deleted or renamed: tell the owner. Otherwise Obsidian refused the box's sign-in, and the owner signs in again in their own box-user session (as under "What needs the owner"), one command at a time: `env -u OBSIDIAN_AUTH_TOKEN ob logout`, `env -u OBSIDIAN_AUTH_TOKEN ob login`, where they type their Obsidian email, password and any 2FA code, then `/opt/cloud-box/optional/obsidian-sync.sh`, which restarts every sync that started before the new sign-in. Then run the check again. If it prints nothing, the sync hasn't connected yet this run: wait a minute and run it again, and if it still prints nothing, show the owner `journalctl --user -u obsidian-sync@<dir>.service -n 30 --no-pager`

## When new sessions don't start

A server at its limit of open sessions leaves a new one waiting and says nothing, and the app can say the computer isn't connected. For the folder the owner is trying to use:

1. `systemctl --user is-active claude-rc@<dir>.service`. If it doesn't print `active`, the server is down, not full: read its log as under "Without root" and skip the steps below
2. `pgrep -fc -P "$(systemctl --user show -p MainPID --value claude-rc@<dir>.service)" -- '[-]-session-id cse_'` counts that server's open sessions. It takes 32, or `RC_CAPACITY` if `box.env` sets it
3. `ps -ww -o args= -p "$(systemctl --user show -p MainPID --value claude-rc@<dir>.service)"` prints how that server was started. With `--spawn worktree`, go to step 4: the hourly check ends nothing there. Otherwise `systemctl --user start claude-rc-idle.service` runs the check now. `journalctl --user -t end-idle-sessions.sh -n 20 --no-pager` shows, with times, what each check ended and, if it was still over the number it keeps, how many were open. A check with nothing to end adds no line
4. If the server is still full, ask the owner which sessions to archive in the app. Any the check left are working, waiting for an answer or were used in the last hour

## A new project in the Claude apps

A new folder, or a GitHub repo cloned here, gets its own Remote Control server without root:

1. Create it: `gh repo clone <owner/repo> ~/Workspace/<name>`, or for a new project `mkdir ~/Workspace/<name>` and `git init` there. If the owner wants a new project on GitHub, make a first commit they agree to, then `gh repo create <name> --private --source . --push`
2. If `<spawn mode>` is `worktree`, every session gets its own git worktree, so the folder needs to be a git repository with at least one commit: `git -C ~/Workspace/<name> rev-parse --verify -q HEAD` prints one. If it doesn't, tell the owner the folder can't have a server until it does, and stop here rather than start a server that will fail
3. Trust it once for Remote Control. If the project has a `.claude` folder or a `.mcp.json`, and you don't know that the owner wrote it, first tell them what it adds, allows and runs, and go on only if they say yes. The command waits for the question "Trust this folder? [y/N]" and answers y to that question only. It should print "Ready". If it doesn't, stop and tell the owner what it printed:

```bash
cd ~/Workspace/<name> && s=$(mktemp) && { (for i in {1..10}; do sleep 1; if tail -n 1 "$s" | grep -aqxF 'Trust this folder? [y/N] '; then printf 'y\r'; break; fi; done; sleep 12) | TERM=dumb timeout 30 script -qefc "stty rows 50 cols 200; claude remote-control --no-create-session-in-dir --spawn <spawn mode> --name <name>" "$s"; rm -f "$s"; }
```

4. Start its server: `systemctl --user enable --now claude-rc@<name>.service`. After 20 seconds, `systemctl --user is-active claude-rc@<name>.service` prints `active` and the folder shows in the owner's Claude apps

To remove one when the owner asks: `systemctl --user disable --now claude-rc@<name>.service`.

A folder or vault added this way isn't in `box.env`, so `05-remote-control.sh` and `optional/obsidian-sync.sh` name it in a "not in RC_REPOS" or "not in VAULTS" note. That is expected, and the `systemctl --user disable --now` line printed with the note is not an instruction. The scripts still restart such a server or sync with the others when the owner signs in to Obsidian again, Obsidian's client is updated or the owner changes `RC_SPAWN` or `RC_CAPACITY` in `box.env`, so you needn't restart it yourself.

## A new Obsidian vault

These steps are checked against the Obsidian client's own help but not yet run against an account. If one fails, stop and tell the owner what it printed. Put `env -u OBSIDIAN_AUTH_TOKEN` in front of every `ob` command, yours and the owner's: the sync service ignores that variable and uses the box's stored sign-in.

First the owner creates the vault in Obsidian Sync on their laptop, unless it exists (Obsidian → Settings → Sync → create a new remote vault), and tells you its exact name. For a new link, choose a `<dir>` that doesn't exist under `~/Workspace` yet.

If `~/.config/systemd/user/obsidian-sync@.service` is missing or `command -v ob` finds nothing, no vault syncs on this box yet: Obsidian's client isn't installed and the box isn't signed in to Obsidian. Don't install a client or run `ob login` yourself: walk the owner through "The first vault" below. Otherwise:

1. `ob sync-list-remote` lists the account's remote vaults with their IDs. If more than one has the owner's name, show them the IDs and let them choose. If `ob sync-list-local` already lists the vault's ID or the `~/Workspace/<dir>` path, stop and tell the owner what it shows
2. Ask the owner whether the vault uses end-to-end encryption. If it does, the owner runs the line below in their own box-user session and types the encryption password when it asks. If it doesn't, run it yourself:

```bash
ob sync-setup --vault "<ID>" --path ~/Workspace/<dir> --device-name "Cloud box"
```

3. Mark the folder as linked and start its sync: `touch ~/Workspace/<dir>/.obsidian-sync-linked && systemctl --user enable --now obsidian-sync@<dir>.service`. After 20 seconds, `systemctl --user is-active obsidian-sync@<dir>.service` prints `active`. If it doesn't, stop and show the owner `journalctl --user -u obsidian-sync@<dir>.service -n 30 --no-pager`
4. Give it a Remote Control server with steps 2 to 4 of "A new project in the Claude apps"
5. Obsidian Sync doesn't carry `.claude`. If the owner keeps one in the vault on their laptop, they run `find "<vault on the laptop>/.claude" \( -type l -o -type f -links +1 \)` there first, and only if it prints nothing, the copy line: `scp -r "<vault on the laptop>/.claude" <box user>@<box name>:Workspace/<dir>/`. `scp -r` follows links, which can lead to files such as a sign-in

### The first vault

Guide the owner one command at a time, as under "What needs the owner":

1. Read the current value, the first line `grep -m1 -E '^[[:space:]]*(export[[:space:]]+)?VAULTS=' /opt/cloud-box/box.env` prints. If it already names this vault, a first-vault run stopped part-way: keep its entry and folder and go to step 3. Otherwise the new value is its entries plus `<dir>=<remote vault name>`, separated by `;`. Check the build scripts accept it, with the new value in place of the placeholder: `VAULTS='<new value>' bash -c '. /opt/cloud-box/scripts/lib.sh && read_inputs' && echo ok`. If it doesn't print ok, stop and tell the owner what it printed: with that value in `box.env`, every build script would refuse to run
2. As root, the owner writes the new value to `box.env`. If a name holds `'`, walk them through `nano /opt/cloud-box/box.env` instead:

```bash
sed -i -E '/^[[:space:]]*(export[[:space:]]+)?VAULTS=/d' /opt/cloud-box/box.env; echo 'VAULTS="<new value>"' >>/opt/cloud-box/box.env; grep '^VAULTS=' /opt/cloud-box/box.env
```

3. In their own box-user session, the owner runs `/opt/cloud-box/optional/obsidian-sync.sh`, which installs the client and stops for the sign-in
4. Same session: `ob login`, where the owner types their Obsidian email, password and any 2FA code
5. Same session: `/opt/cloud-box/optional/obsidian-sync.sh` again. It links the vault, asks for an end-to-end encrypted vault's password, which the owner types, and starts its sync
6. Then you: give it a Remote Control server with steps 2 to 4 of "A new project in the Claude apps"
7. The `.claude` copy line, step 5 above

## What needs the owner

Anything that needs root: `apt` packages, files under `/etc`, `/opt/cloud-box/box.env`. Guide the owner yourself, one command at a time, saying what each does, and never refer them to whoever set the box up. They run it from their laptop, signed in to Tailscale:

1. Open Terminal (on a Mac: Applications → Utilities → Terminal)
2. `ssh root@<box name>` and Enter. Tailscale may open a browser page to approve. If `<box name>` isn't found, use the server's name from the Tailscale app's machine list
3. Paste your one command, Enter, and send you what it printed
4. `exit`

A step for the owner's own box-user session, such as one that asks for a password only they type, runs the same way with `ssh <box user>@<box name>` at step 2.

If the server can't be reached at all, the owner signs in as root in the provider's web console (on Netcup: Server Control Panel → their server → Screen).

## Never

- Change the firewall (`ufw`), SSH's settings (`/etc/ssh`), Tailscale (`tailscale up`, `down` or `logout`) or the scripts in `/opt/cloud-box`, or ask the owner to. Each can lock the owner out of their own server
- Stop or disable a `claude-rc@` server unless the owner asks to remove that folder: they lose the way in to it from the Claude apps
- End a session's process yourself: the timer picks only ones that are safe to end, and Ctrl+C or SIGINT archives the session, which then takes no more messages
- Run `ob logout` or `ob sync-unlink`: either stops a vault syncing until the owner signs in again
- Copy a whole vault folder into place: Obsidian Sync carries the notes, and a copy over a synced folder can overwrite newer ones
- Move, rename or delete a vault's folder under `~/Workspace`, or recreate one that has gone missing, even by writing a note there: a sync that starts on an emptied or part-filled folder deletes the notes missing from it from the remote vault, the owner's phone and their laptop. Tell the owner about a missing one: their run of `optional/obsidian-sync.sh` names the recovery
- Pass `--password` to `ob sync-setup`: an end-to-end encrypted vault's password is typed by the owner only, in their own box-user session
- Create `.obsidian-sync-linked` in a folder, except at step 3 of "A new Obsidian vault": a sync starts only in a folder holding it, and one that starts on a recreated folder deletes the notes missing from it
