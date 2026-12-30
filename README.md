# Cloud box

The scripts I run to set up a cloud box for someone, and the do-it-yourself route for anyone who wants to build their own. Run on a fresh Debian 13 server with the inputs file filled in and no script edited, they produce a box whose Claude Code sessions you start and continue from the Claude desktop and phone apps through Remote Control. Your repos or Obsidian vaults, your Claude Code config and the key-based connectors you choose are on it, the agents run as an account without admin rights, and nothing on the box is open to the internet except through Tailscale.

The owner never needs a terminal once the box is built. The why behind the setup is in the blog post: [Running AI agents on a €30 Linux box](https://danhopwood.com/posts/running-ai-agents-on-a-30-euro-linux-box).

## Notices

> **27/10/2026:** Tailscale v1.104.4 fixes the Tailscale SSH root-escalation bug (Tailworm). If you built a box before then, update Tailscale and follow [issue #1](https://github.com/dhpwd/cloud-box/issues/1) to check Tailscale SSH is back on.

## Two roles

- **The operator** builds the box. That's me when I set one up for you, or you when you build your own
- **The owner** holds the accounts: the server, Tailscale, Claude, GitHub or Obsidian Sync, the laptop and the phone

A step on the owner's laptop is run by the owner. When I build a box for you, I send each command that runs there as a message for you to paste into Terminal, with your screen shared. You type your own passwords and sign-in codes and never send them to me. The one exception is Netcup's emailed root password, which you send me and I use once, to add my SSH key before the base build. Steps that need no secret of yours, such as the GitHub sign-in, run in my own session on the box, and you enter the code it shows in your browser.

## Before you start

**The server.** A Netcup VPS 2000 G12.5 (8 vCores, 16GB RAM, 256GB SSD), on a 1-month term, at about €31 a month including UK VAT (netcup.com, read 21/11/2026). Netcup installs Debian 13 minimal on it by default, so there is no image to pick at checkout. The image name, "Debian 13.8.0 BIOS amd64 (Minimal)", matters only for a reinstall: the delivered server boots BIOS, and the image install page also offers a UEFI version. A reinstall replaces the emailed root password with the one the control panel shows at the install, and the host key with a new one. Use that password wherever the steps say the emailed one, and before step 1's first connection, read the new fingerprint in the console with `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`. Netcup provisions only after an advance payment approved with 3-D Secure: Customer Control Panel → Invoices → the card icon next to the invoice → approve in the bank app. Only an email asks for it. Once paid, the server can arrive within about 20 minutes.

**The SSH key.** Netcup's order takes no SSH key, so the steps start from the root password Netcup emails. The owner sends the operator the server's IP address, and the root password and ED25519 host key fingerprint from Netcup's delivery email. The operator uses that password once, to add their key with `ssh-copy-id` before the base build (step 1, which also covers a server that already has the key), and deletes the message once the key alone gets in. At the end of the call, after the handover, the owner sets a new root password in Netcup's Server Control Panel, which retires the emailed one.

**The owner needs:**

- A paid Claude plan. On a Team or Enterprise plan, an Owner of the Claude organisation turns on the Remote Control toggle at [claude.ai/admin-settings/claude-code](https://claude.ai/admin-settings/claude-code) first – it is off by default
- Their work in GitHub, in an Obsidian vault on Obsidian Sync, or both. On the Obsidian route (see [Obsidian vaults](#obsidian-vaults)): their own paid Obsidian Sync plan, Obsidian on the phone, the encryption password of any end-to-end encrypted vault (without it the box can't link the vault), and a copy of each vault folder made on the laptop before the first sync
- A Tailscale account, and the Tailscale app on the laptop
- The Claude app on their phone
- A Mac or Linux laptop. `laptop/push.sh` doesn't run on Windows

**The operator needs:** the server's IP address, the root password and ED25519 host key fingerprint from Netcup's delivery email, the repo list, each vault's local dir and the name it has in Obsidian Sync, the names of the connectors to bring across (`laptop/push.sh` lists them by name when it runs without `--connectors`, and `claude mcp list` would show their keys on a shared screen), and any env files or folders with no git remote, with where each one goes on the box.

## The inputs

Everything that differs between owners lives in one file, `box.env` at the repo root, which the scripts read. Copy `box.env.example` and fill it in. An environment variable of the same name wins over the file, even an empty one. The file holds no secret, and git ignores it.

| Input             | Required                    | What it is                                                                                                                                                                                                                                                                                                                                                                        |
| ----------------- | --------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `BOX_USER`        | yes                         | The account the agents run as. Not `root`. It gets a locked password and no `sudo`                                                                                                                                                                                                                                                                                                |
| `OPERATOR_PUBKEY` | yes                         | The operator's SSH public key, one line. `01-base.sh` lets it sign in as `BOX_USER`, and `06-handover.sh` removes it from root and `BOX_USER`                                                                                                                                                                                                                                     |
| `REPOS`           | yes, unless `VAULTS` is set | The repos, space-separated, each `<local dir>=<github owner/repo>`. The local dir is a plain name under `~/Workspace`                                                                                                                                                                                                                                                             |
| `VAULTS`          | no                          | The Obsidian vaults to keep in sync with Obsidian Sync, separated by `;`, each `<local dir>=<remote vault name or ID>`, such as `notes=Personal Notes; journal=Journal`. A local dir can't also be in `REPOS`                                                                                                                                                                     |
| `RC_REPOS`        | no                          | Which repos and vaults get a Remote Control server, each `<dir>` or `<dir>:<agent>`, where `<dir>` is a local dir from `REPOS` or `VAULTS`. Default: every repo in `REPOS`, then every vault, no agent                                                                                                                                                                            |
| `RC_SPAWN`        | no                          | `same-dir` (default): sessions work in the repo's checkout, with its dependencies and env files. `worktree`: each session gets a git worktree, so it is refused for a vault                                                                                                                                                                                                       |
| `RC_CAPACITY`     | no                          | The most sessions one repo's server runs at once. Unset leaves Claude Code's own default, 32                                                                                                                                                                                                                                                                                      |
| `BOX_HOSTNAME`    | no                          | The box's hostname, which becomes its Tailscale name and the name the Claude apps show for it. Default: `cloud-box`. Lower-case letters, digits and hyphens. `01-base.sh` sets it and Tailscale takes it at step 2, so set it before step 1. Changed before step 2, run `01-base.sh` again. Changed later, run `01-base.sh` again, then `tailscale set --hostname=<name>` as root |

Every script on the box that uses the inputs checks them before it does anything and stops, naming the input, if one is missing or wrong. `end-idle-sessions.sh` uses none.

## Order of operations

This is the order when I build a box for someone else. "Root" and "box user" are SSH sessions on the box: the operator opens them over public SSH with their key until the close.

| Step | Who and where                                                                                                                             | What                                                                                                                                                                                                                                 |
| ---- | ----------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| 1    | Operator, root                                                                                                                            | Add the operator's key with `ssh-copy-id`, unless it is already there, then clone this repo to `/opt/cloud-box`, write `box.env`, run `01-base.sh`. Public SSH is key-only from here, before anything of the owner's reaches the box |
| 2    | Operator, root, then owner                                                                                                                | `02-tailscale-lockdown.sh up`. The owner signs in to Tailscale and proves one route in: their laptop to the box user over the tailnet                                                                                                |
| 3    | Owner, box user                                                                                                                           | Claude sign-in, and GitHub sign-in when there are repos                                                                                                                                                                              |
| 4    | Operator, box user. On the Obsidian route, then the owner, in a box-user session on their laptop, pasting the commands the operator sends | `03-repos.sh` clones the repos and installs their dependencies. On the Obsidian route, `optional/obsidian-sync.sh` installs Obsidian's client, stops for the owner's Obsidian sign-in, then links each vault and starts its sync     |
| 5    | Owner's laptop                                                                                                                            | `laptop/push.sh` copies the Claude Code config, the chosen connectors and the git identity. Then the copy lines for env files, folders with no remote and each vault's `.claude` folder                                              |
| 6    | Owner, then operator, box user                                                                                                            | Connector sign-ins. Then the trust step for each repo and vault                                                                                                                                                                      |
| 7    | Operator, box user                                                                                                                        | `05-remote-control.sh` starts a Remote Control server per repo and vault                                                                                                                                                             |
| 8    | Owner, phone                                                                                                                              | Try it out, then archive each startup session. On the Obsidian route, check a note crosses both ways between the box and Obsidian on the phone                                                                                       |
| 9    | Operator, root, with the owner's laptop                                                                                                   | `02-tailscale-lockdown.sh close`. Public SSH closes. This is the last configuration step                                                                                                                                             |
| 10   | Operator, root, then owner                                                                                                                | `06-handover.sh` removes the operator's key. The operator disconnects and the owner repeats one short operation from the phone, then sets root's new password and tests it once in the provider's web console                        |

**Building your own box,** you are both roles and the order changes: run step 9 straight after step 2, then steps 3 to 8 over Tailscale (`ssh <box user>@<box name>`), the Obsidian route's vault step and `.claude` copy included, and skip step 10 except setting root's new password in Netcup's "Set Root Password" form and testing it once in the web console, as step 10 describes. The two orders differ because of who can get back in. You are on your own tailnet, so if a connection drops after the close you open another. An operator building for someone else is not on the owner's tailnet, so after the close a dropped session is gone for good, and the rest of the call would move onto commands the owner pastes on their own laptop. So for them the close comes last, and the base build has already made public SSH key-only before any of the owner's sign-ins arrive.

### 1. Base build (operator, root)

On the operator's laptop, with the root password from Netcup's delivery email to hand. The same command covers a server that already has the key and one that doesn't:

```bash
ssh-copy-id -i <operator key>.pub -o PreferredAuthentications=password root@<server ip>
```

At this first connection, check the ED25519 fingerprint SSH shows against the one in the delivery email before accepting it. Connect without `-o BatchMode=yes`, which fails on a new host key. If it then asks for a password, use the emailed one. If it says "All keys were skipped", the key is already there and the password isn't needed here. In both cases, check the key works on its own, and only then delete the message that held the password:

```bash
ssh -F none -S none -i <operator key> -o IdentitiesOnly=yes -o PreferredAuthentications=publickey root@<server ip> true
```

If that check fails, run the same `ssh-copy-id` again with `-f`, which skips its test login, and the emailed password, then repeat the check.

Paste each block on its own: pasted together, `apt-get` reads the lines after it as its input.

```bash
ssh -i <operator key> root@<server ip>
```

```bash
apt-get update && apt-get install -y git </dev/null && git clone https://github.com/dhpwd/cloud-box /opt/cloud-box && cp /opt/cloud-box/box.env.example /opt/cloud-box/box.env
```

```bash
nano /opt/cloud-box/box.env
```

```bash
/opt/cloud-box/scripts/01-base.sh
```

To build from a particular revision, `git -C /opt/cloud-box checkout <commit>` before running anything.

The checkout and `box.env` stay owned by root and not writable by the box user: root runs scripts from there later, and the agents' account must not be able to change what root runs. Every root script checks this and stops if it isn't so.

`01-base.sh` sets the hostname to `BOX_HOSTNAME`, installs git, the build tools, the GitHub CLI, ufw (left off until the close) and unattended upgrades for Debian and Tailscale, which restart the box at 04:00 when an update needs it, creates the box user and adds `OPERATOR_PUBKEY` to its `authorized_keys`, turns on lingering so the user's services survive logout, and makes public SSH key-only. It then installs, as the box user, Node (pinned, through nvm), pnpm, bun, uv, pre-commit and Claude Code (the native installer). It prints sshd's effective settings for root and the box user and stops if either still allows a password. It ends by printing the commit the checkout is at and the laptop line for step 5. It needs no terminal and is safe to run again.

### 2. Tailscale (operator, root – then the owner)

```bash
/opt/cloud-box/scripts/02-tailscale-lockdown.sh up
```

The owner opens the URL it prints and signs in to their Tailscale account, then installs Tailscale on the laptop under the same account. One proof, now, while public SSH is still there as a way back: from the owner's laptop, `ssh <box user>@<box name>`, where the box name is the MagicDNS name the script printed. On a new tailnet Tailscale may print a link to approve in the browser first.

### 3. Claude and GitHub sign-ins (owner, box user)

Claude's sign-in asks for a code to be pasted back, so the owner does it in a box-user session opened on their own laptop, with the screen share paused:

```bash
ssh <box user>@<box name>
claude          # open the URL it shows, sign in, paste the code back, then /exit
```

After the sign-in it asks whether to trust the home folder. Answer yes: it lasts that session only.

GitHub, for repos, in the operator's box-user session:

```bash
gh auth login --hostname github.com --git-protocol https --web
```

It says it can't copy the code to the clipboard or open a browser, which is expected on the box: the owner enters the code it prints at [github.com/login/device](https://github.com/login/device) in their own browser.

### 4. Repos and vaults (operator, box user – then, for vaults, the owner)

```bash
/opt/cloud-box/scripts/03-repos.sh
```

With `REPOS` empty it says there is nothing to clone and stops there. Otherwise it clones each repo in `REPOS` into `~/Workspace`, installs dependencies with the manager the lockfile names (bun, pnpm or npm, and `uv sync` where there is a `uv.lock`), installs each repo's pre-commit hooks, and lets a session's `git push` use the owner's GitHub sign-in. Where a repo's `package.json` names a bun or pnpm version in `packageManager`, it installs with that version, since a lockfile written by another version can fail a frozen install. Each manager keeps its own default for dependencies' install scripts, as on the owner's laptop. npm, and pnpm before 10, run them by default, and it lists the unreviewed ones for information. pnpm 10 and later and bun skip them until approved: it lists those per repo under "Needs the owner", with the approve command for the repo's pinned manager, and that repo doesn't count as installed until the owner approves the ones they trust on the call. It never approves them all. A repo with no lockfile it recognises gets a review line: confirm nothing needs installing, or install it by hand. A bun workspace gets a review line too, which doesn't stop the run: bun lists no install scripts it skipped in a workspace's packages, so check by hand that they built. A repo whose folder still has an Obsidian Sync unit set up isn't pulled or cloned: it names the commands that stop and unlink that sync, since git and Obsidian Sync would both write to the folder. A repo whose npm or bun lockfile fetches packages from a private address the box can't reach, such as Replit's internal mirror, isn't installed: it names the address and the fix. If a clone or an install fails it carries on through the list, then stops naming what failed. Run it again once that's fixed: an existing clone is pulled fast-forward only, never overwritten.

It runs apart from your connection, so a dropped one doesn't stop it. Reconnect and follow it with `tail -f ~/cloud-box-03-repos.log`, which keeps the last run's output, the summary included. Ctrl+C in the window that started it stops it, and a second run is refused while one is going.

**A repo that needs an env file before its install:** an install hook can succeed with the wrong defaults when the file is missing, so copy it in between two runs:

```bash
/opt/cloud-box/scripts/03-repos.sh --clone-only
# copy the env file with the file copy line in step 5
/opt/cloud-box/scripts/03-repos.sh
```

A repo's own tracked `.mcp.json` arrives with its clone. If it reads environment variables, the box needs them too.

**On the Obsidian route,** after `03-repos.sh`, the operator runs the first `optional/obsidian-sync.sh` in their own box-user session: on a box not yet signed in to Obsidian, it installs the client and stops for the sign-in. The sign-in and every run after it happen in a box-user session opened on the owner's laptop (`ssh <box user>@<box name>`), because Obsidian's client asks there for passwords only the owner types. None of it waits on install scripts `03-repos.sh` left for the owner to approve. The operator sends each command as a message, and the owner pastes it into that session, one block at a time: a command that asks for input reads a line pasted after it as its answer. At each prompt for a password, the owner pauses the screen share and types it. Building your own box, you run all of it:

```bash
/opt/cloud-box/optional/obsidian-sync.sh    # operator's session: installs the client, then stops for the sign-in
```

```bash
ob login                                    # owner's session: the owner types the Obsidian sign-in, screen share paused
```

```bash
/opt/cloud-box/optional/obsidian-sync.sh    # owner's session: links each vault and starts its sync
```

The Obsidian sign-in is here and not with step 3's because the client isn't on the box until the script installs it. `ob login` asks for the owner's Obsidian email, password and any 2FA code, which the owner types with the share paused. On the second run, a vault with end-to-end encryption asks for its encryption password, which the owner types the same way. A vault with standard encryption asks for nothing.

**If a vault needs a new remote vault,** such as when an end-to-end encrypted one's password is lost, the owner creates it in Obsidian and lets the notes sync to it. Before the script links anything, the operator puts its name in `box.env`, as root:

```bash
sed -i 's/^VAULTS=.*/VAULTS="<vault dir>=<remote vault name>"/' /opt/cloud-box/box.env; grep '^VAULTS=' /opt/cloud-box/box.env
```

It replaces the whole line, so put every vault's entry in it, separated by `;`. For a name that holds `/`, `&`, `\` or a quote, edit the file with `nano` instead.

The script links each vault in `VAULTS` to its remote vault once, under the device name "Cloud box", creating `~/Workspace/<vault dir>` if it isn't there. It then starts a systemd user unit, `obsidian-sync@<vault dir>.service`, which keeps the folder in two-way sync and comes back after a reboot, and checks each one stayed up. If one didn't, it names the cause it can see in the journal: the Sync subscription, a remote vault that no longer exists, a missing encryption key, a second sync of the same vault or the sign-in. It first stops on a folder in `REPOS` that still has a sync set up, naming the commands that stop and unlink it. It stops before linking anything, naming the fix, for a vault name the account doesn't have, a name two vaults share (it lists their IDs: put the right one in `VAULTS`), two entries that are the same vault, a vault or folder already linked elsewhere and a linked vault whose folder has gone missing or has lost its link file (`.obsidian-sync-linked`), for which it names the recovery. It never unlinks anything itself. Run again, it restarts only what changed: a new link, a new pin in the script (which reinstalls the client), a changed unit file, a sync that isn't running, and a sync that started before the owner last signed in to Obsidian. A run that stops part-way leaves those restarts to the next run.

If Obsidian refuses the stored sign-in, `ob login` stops on it before asking for anything, so the owner pastes `ob logout` first and then `ob login`, and types the sign-in again. More in [Obsidian vaults](#obsidian-vaults).

### 5. Config, connectors and files (owner's laptop)

The laptop takes `push.sh` from GitHub at the commit the box runs, so it is always the box's revision. It never copies it through a session on the box: the agents can change what a session as the box user serves. `01-base.sh` prints the commit and this line with it filled in, and `06-handover.sh` prints them again. To see the commit later, as root on the box: `git -C /opt/cloud-box rev-parse HEAD`.

```bash
( d=$(mktemp -d) || exit 1; trap 'rm -rf "$d"' EXIT; curl -fsSL -o "$d/push.sh" https://raw.githubusercontent.com/dhpwd/cloud-box/<commit>/laptop/push.sh && /bin/bash "$d/push.sh" <box user>@<box name> --connectors <name,name> )
```

A failed download runs nothing, and the line's exit status is the download's or the script's. Building from a fork, use the fork's owner and name in the URL (`01-base.sh` takes them from the checkout's `origin`). If the checkout isn't at `/opt/cloud-box`, set `BOX_REPO` to its path in front of `/bin/bash`.

Arguments after `<box user>@<box name>`:

- `--connectors <name,name>` – the user-scope connectors to send, by name. `--connectors none` sends none, and the box still lists the status of the claude.ai connectors. With neither, it lists the names and asks. Nothing is sent by default, because a laptop can hold another business's connectors
- `--replace` – replace a connector already registered on the box under the same name. Without it, an existing one is left as it is
- `--exclude <path under ~/.claude>` – leave out a file or folder, such as `skills/client-work` or `~/.claude/skills/client-work`. Repeat it for more. A path that names nothing under `~/.claude` stops the run before anything is sent

It copies from the laptop's `~/.claude/` into the box user's: `CLAUDE.md`, `settings.json`, `keybindings.json` and the `skills`, `agents`, `commands`, `rules`, `output-styles` and `hooks` folders, following symlinks. It overwrites files of the same name on the box and deletes nothing. It also sets the box's git identity from the laptop's, so a session can commit. If that email is a placeholder, such as `you@example.com`, or the laptop has no identity, it prints a line to run on the box that sets it from the owner's GitHub account. Before anything leaves the laptop it lists what it will send, by name and with any symlink's target, and sends nothing on any answer but `yes`. The config files it sends are the bytes it read for that list, so a file added or changed while it waits isn't sent: to send a change, answer no and run it again. Connectors go by name, and a chosen connector's definition is read when it is sent. A file with more than one hard link is left out and named, since its other names can't be checked. The connectors go to `scripts/04-connectors.sh` on the box, which registers them without printing a key, URL or command line. Afterwards it lists what it copied and names anything to fix by hand, leaving out placeholders such as `~/Workspace/<repo>`: files that mention `/Users/` or the laptop's home directory, imports and `~` paths that point at something that wasn't sent, plugins `settings.json` turns on, and servers registered for one project on the laptop.

It needs `ssh` and `python3` on the laptop, and `git` only to copy the git identity: without `git` it says the identity is skipped and sends the rest. A Mac has `python3` once Apple's command line tools are installed (`xcode-select --install`).

**What is not copied:** the Claude sign-in, `~/.claude.json` (only the chosen connectors' definitions cross), session history and auto memory (`~/.claude/projects`), plugins, shell and Claude history, anything under `~/.ssh`, servers registered for one project, a skill named `cloud-box` (05 installs the box's own), env files and folders with no git remote. Connectors added in claude.ai follow the Claude sign-in and need nothing copied.

**The copy lines,** from the laptop, for env files, folders with no git remote that aren't vaults in `VAULTS`, and each vault's `.claude` folder. They are copied once, at setup:

```bash
scp <file on the laptop> <box user>@<box name>:Workspace/<repo>/<path in the repo>
scp -r <folder on the laptop> <box user>@<box name>:<where it goes, such as Workspace/>
scp -r <vault on the laptop>/.claude <box user>@<box name>:Workspace/<vault dir>/
```

The last one is for the Obsidian route, after `optional/obsidian-sync.sh` has created the vault's folder: the sync doesn't carry `.claude`, so it lives only on the box from then on. `scp -r` follows symlinks and copies hard-linked files, so first run `find <vault on the laptop>/.claude \( -type l -o -type f -links +1 \)`, and copy the folder only if it prints nothing: a link can lead to files `push.sh` leaves out, such as a sign-in or session history. Never copy a whole vault folder with the second line. Sync already carries its notes, and a copy over the synced folder can overwrite newer notes, which Sync then sends back to the remote vault.

### 6. Connector sign-ins and the trust step (box user)

`04-connectors.sh` ends by listing each connector's status and the sign-ins still needed. The operator starts each one in their own box-user session, and the owner completes it in their browser:

- A claude.ai connector: `claude mcp login "claude.ai <Name>" --no-browser`, then the owner opens the link it prints
- Any other connector that needs a browser sign-in: run `claude`, then `/mcp`, choose it and follow the steps. A sign-in that asks for a code or address to be pasted back waits in the session that started it, so the owner starts that one in their own box-user session, as for Claude's sign-in. If the prompt appears in the operator's session, cancel it there and start again in the owner's

Then the operator runs the trust step, once per repo or vault in `RC_REPOS`, in a terminal as the box user. Under systemd a Remote Control server can't ask its first-run questions and exits instead, so they are answered here:

```bash
cd ~/Workspace/<repo or vault dir>
claude remote-control --no-create-session-in-dir --spawn <RC_SPAWN, same-dir unless you set it>
```

At "Trust this folder?", press the down arrow to move to "Yes, I trust this folder", then Enter: the menu starts on "No, cancel". If it asks "Enable Remote Control? (y/n)", which it does once per box, answer `y`. If the menu lists settings from a repo the owner may not have written, get the owner's yes before you accept. Wait until it says "Ready", then press Ctrl+C. This is a normal step, not a repair.

### 7. Remote Control (operator, box user)

```bash
/opt/cloud-box/scripts/05-remote-control.sh
```

It installs a systemd user unit, `claude-rc@<dir>.service`, for each repo or vault in `RC_REPOS` and starts it. Each server shows in the Claude apps and starts a session in its folder whenever one is opened there. Sessions follow `defaultMode` in the owner's `settings.json`, and a `<dir>:<agent>` entry has every session that server starts run as that agent. The script then waits and checks each server stayed up. If one didn't, it names the cause it can see: the trust step missed, Remote Control off for the owner's organisation, or the journal lines to read. Run again, it restarts only the servers whose settings changed, and says that their open sessions stop until next opened in the app. It also installs an hourly timer, `claude-rc-idle.timer`, which ends the longest-idle sessions when many are open (see [Memory](#memory)).

Every run also installs the box skill, `skills/cloud-box/SKILL.md`, as the box user's `~/.claude/skills/cloud-box/SKILL.md`, replacing any skill of the same name there. `push.sh` leaves a laptop skill of that name out. It tells a session on the box what the box is and what it can't do without root, and has it walk the owner through any step that needs them.

### 8. Try it (owner, phone)

1. With the laptop shut, continue on the phone a session started in the desktop app
2. Start a new session from the phone and ask it to read a file that exists only on the box
3. Use each connector once from a session
4. In each repo with a review line or a failed install from step 4, ask a session to install its dependencies, including any toolchain outside npm, pnpm, bun and uv. For a bun workspace's review line, ask it instead to check that its packages' install scripts built. A repo's own hooks can need global tools too, such as a formatter its pre-commit runs. Anything that needs `apt` the operator installs as root before the close
5. On the Obsidian route: ask a session to write a note in the vault and see it show up in Obsidian on the phone, then edit a note on the phone and ask a session to read it back from the box
6. Archive each repo's and vault's startup session in the app, which ends its process (see [Memory](#memory))

### 9. Close public SSH (operator, root, with the owner's laptop open)

The agents have run on the box by now (step 8), so the line first checks the checkout and the directories above it from root's own shell, and runs nothing if the check fails or finds anything that is a symlink, isn't root's, or can be written by another account:

```bash
if out=$(find /opt/cloud-box \( -type l -o ! -uid 0 -o -perm /022 \) -print -quit && find / /opt -maxdepth 0 \( -type l -o ! -uid 0 -o -perm /022 \) -print) && [ -z "$out" ]; then /opt/cloud-box/scripts/02-tailscale-lockdown.sh close; else echo "refusing: ${out:-the checkout scan failed} (a symlink, not root's, or writable by another account). Make a fresh clone"; false; fi
```

It binds sshd to the Tailscale address, turns off root login and passwords for sshd, allows only `BOX_USER`, and sets ufw to accept only Tailscale's interface. No service on the server can be reached from the public internet. The only open port is Tailscale's, which answers nothing but your own devices. Before it changes anything it arms a revert: unless a second prompt confirms a fresh connection worked, the whole change is undone after 300 seconds. When it asks, the owner opens a new connection from their laptop (`ssh -S none <box user>@<box name>`, where `-S none` keeps SSH from reusing a connection it already has open), and the operator answers `yes` only once that has worked. If the 300 seconds run out first, the revert stops the close, mid-step or at the prompt, and reopens public SSH: run the close again. The shell then prints "[1]+ Stopped" and "Killed" for the close (in the image's language, such as "Angehalten" and "Getötet" on a German one), which is expected.

### 10. Handover (operator, root – then the owner)

Run it in the root session that ran the close: after the close root can't sign in over SSH, and the operator isn't on the tailnet. It checks the checkout first, the same way as step 9's line:

```bash
if out=$(find /opt/cloud-box \( -type l -o ! -uid 0 -o -perm /022 \) -print -quit && find / /opt -maxdepth 0 \( -type l -o ! -uid 0 -o -perm /022 \) -print) && [ -z "$out" ]; then /opt/cloud-box/scripts/06-handover.sh; else echo "refusing: ${out:-the checkout scan failed} (a symlink, not root's, or writable by another account). Make a fresh clone"; false; fi
```

It refuses until the close has been confirmed with no revert pending, and while sshd would still allow a root login or a password, naming the file responsible. It also stops if it can't read a key file or the operator's key is still there after removal. Then it removes the operator's key from root and the box user, prints the fingerprints of the keys left (fingerprints only), and prints the box's final state: the Remote Control servers, the Tailscale name, the sshd settings, the laptop line for any later re-run of `push.sh` and every firewall rule for IPv4 and IPv6. It leaves a marker so `01-base.sh` never adds the operator's key again, and sets up nothing for later access. The operator then closes every session, and the owner repeats one short operation from the phone to show the box works as delivered.

Then the owner sets root's new password, in Netcup's Server Control Panel, their server → Access → "Set Root Password", in the web form (a password manager works there). If the form needs the server powered off, power it off, set the password, then start it: every server comes back by itself. Until then the emailed password still opens the console.

The owner then tests the new password once, in Netcup's web console (Server Control Panel → Screen): click into it, press Enter, type `root` and the new password, then `exit`. On a Mac, paste into the console with Ctrl+V: Cmd+V doesn't reach it. Keep the console window in front while typing the password, since switching away part-way loses what was typed. If the sign-in is refused, set the password again and repeat the test. See [Root on the box](#root-on-the-box).

If the operator's root session was lost after the close, the owner runs the handover line instead, as root over Tailscale SSH from their laptop: `ssh root@<box name>`.

## The owner's steps, in one list

- Before the call: order the server and approve its advance payment with 3-D Secure. Send the operator its IP address, and the root password and host key fingerprint from Netcup's delivery email. The operator uses the password once, to add their key before the base build. Sign up for Tailscale and install it on the laptop, check the Claude plan (and the Remote Control toggle on a Team or Enterprise plan), install the Claude app on the phone. On the Obsidian route: check the Obsidian Sync plan, install Obsidian on the phone, have the encryption password of any end-to-end encrypted vault to hand and copy each vault folder on the laptop as a backup
- Step 2: sign in to Tailscale from the link, connect once from the laptop
- Step 3: the Claude sign-in (screen share paused) and, for repos, the GitHub device code
- Step 4: approve the install scripts `03-repos.sh` lists under "Needs the owner", only the ones they trust
- Step 4, on the Obsidian route: paste the commands the operator sends into a box-user session on the laptop, and type the Obsidian email, password and any 2FA code when `ob login` asks, then each end-to-end encrypted vault's password when the script asks (screen share paused for both)
- Step 5: paste the `push.sh` line the operator sends into Terminal, with the screen shared, and answer `yes` to what it will send
- Step 6: each connector's sign-in, in their browser
- Step 8: the checks from the phone
- Step 9: a fresh connection from the laptop when the close asks for it
- Step 10: one short operation from the phone. Then set root's new password in Netcup's Server Control Panel (Access → "Set Root Password"), which retires the emailed one, and sign in once as root with the new password in Netcup's web console (Screen)
- After the handover, nothing: when a security update needs a restart, the box restarts itself at 04:00 box time, in the time zone `01-base.sh` prints. The Remote Control servers come back on their own, and a session running at that moment ends. Tailscale updates itself between 06:00 and 07:00 box time, usually within two days of a release, which drops any open SSH session. Remote Control sessions don't go through Tailscale

## Sign-ins the owner makes themselves

Tailscale, Claude, GitHub, Obsidian (with each end-to-end encrypted vault's password) and each connector. The operator never holds the owner's passwords, codes or tokens, other than the emailed root password until the owner replaces it at the end of the call. The operator uses it once, to add their key before the base build. The box user has no password at all.

## Root on the box

The owner signs in as root in the provider's web console once at the end of the call, to test root's new password, and again for a repair, so they need root's password. Nothing here sets it.

The owner sets their own at the end of the call, after the handover, in Netcup's Server Control Panel, their server → Access → "Set Root Password", in the web form (a password manager works there). If the form needs the server powered off, power it off, set the password, then start it: every server comes back by itself. Until then the emailed password still opens the console. Then they sign in once with the new password in the web console, as step 10 describes.

From Netcup's help pages (read 25/11/2026: [accessing your server](https://www.netcup.com/en/helpcenter/documentation/server/accessing-server), [setting a new password](https://www.netcup.com/en/helpcenter/documentation/server/access), [media](https://www.netcup.com/en/helpcenter/documentation/server/media)): for a server delivered with its default image, the email titled "Ihr vServer bei netcup ist bereit gestellt." contains the root password, and the console is the "Screen" item in the Server Control Panel. The form didn't need the server powered off when tried (06/12/2026). After an image is installed from the control panel, it shows the new root password. A key saved on the Server Control Panel's SSH Keys page can be selected when an image is installed, and goes onto the server with it (the page's help text, read 06/12/2026). Step 1 covers a server with the key and one without.

## Memory

Every Remote Control server opens one session in its repo or vault the first time it starts, and open sessions are what use memory: each one is a full Claude Code process with its own copy of every stdio connector, many times the size of an idle server. Ten repos' startup sessions could take most of a 16GB box. So once the phone checks pass, archive each repo's startup session in the app. A reboot doesn't bring them back. The server stays up and starts a new session whenever one is opened.

Sessions left open don't pile up. Once an hour the box ends the longest-idle ones until the 10 used most recently are left, across all its servers. It leaves alone any that is working or was used in the last hour, and ends one waiting for your answer only after a day. An ended session stays in the app. A message starts it again in a few seconds with its conversation, and opening it there can start it too. The desktop app may first show a notice about sending a message, which clears by itself. Two things don't come back: a question it was waiting on, so ask it to put the question again, and a schedule set inside the session, such as a `/loop`, which stops. This keeps each server under its limit of open sessions, where a new one waits and nothing says why.

The box ends none on a server running with `RC_SPAWN=worktree`, because it isn't known whether a session's worktree keeps all its files when the session is ended this way. Archive finished sessions there in the app, so the server doesn't reach its limit.

`RC_CAPACITY` caps how many sessions one repo's server runs at once. With a cap of 10 or less, the box keeps one fewer than the cap. Change it in `box.env` and run `05-remote-control.sh` again, which restarts the servers.

## Adding a repo or a vault later

As root, add it to `REPOS` or `VAULTS` (and `RC_REPOS`, if that is set) in `/opt/cloud-box/box.env`. Then, as the box user: for a repo, `03-repos.sh`. For a vault, `optional/obsidian-sync.sh` in a box-user session on the owner's laptop, where the owner pastes the commands and types an end-to-end encrypted vault's password. It links only the new vault and starts its sync. Then its `.claude` copy line from step 5. Then the trust step for the new repo or vault, and `05-remote-control.sh`. The servers and syncs already running are left alone, except that a sync a session added restarts the first time `optional/obsidian-sync.sh` finds it running. For an owner who doesn't use a terminal, a helper does it on a call, sending each command for the owner to paste (see below).

To move a folder from `REPOS` to `VAULTS` or back: if it is a vault, stop its sync and unlink it, with the commands under [Obsidian vaults](#obsidian-vaults). If it has a Remote Control server, stop that too, with `systemctl --user disable --now claude-rc@<dir>.service`, since a running server keeps working in the old folder. Take it out of the input it is in, move the folder aside, add it to the other input, then run that input's script as above.

A session on the box can also add a folder, or a vault once one already syncs, for the Claude apps without root: the box skill has the steps. Such a folder isn't in `box.env`, so `05-remote-control.sh` and `optional/obsidian-sync.sh` name its unit in their "not in RC_REPOS" or "not in VAULTS" note. If it is running, they restart it with the others after a new Obsidian sign-in, a client update or a change to `RC_SPAWN` or `RC_CAPACITY` – except a server in a folder with no commit under `RC_SPAWN=worktree`, which would fail to start, so `05-remote-control.sh` leaves it running and names it.

## Updating a built box

A box stays at the commit it was built from until its checkout is updated. To update it, as root (`ssh root@<box name>`, or the provider's console), check the checkout and pull it:

```bash
if out=$(find /opt/cloud-box \( -type l -o ! -uid 0 -o -perm /022 \) -print -quit && find / /opt -maxdepth 0 \( -type l -o ! -uid 0 -o -perm /022 \) -print) && [ -z "$out" ]; then git -C /opt/cloud-box pull --ff-only; else echo "refusing: ${out:-the checkout scan failed} (a symlink, not root's, or writable by another account). Make a fresh clone"; false; fi
```

The pull lists the files it changed. Run again, in the order of the build's steps, each listed script the box uses, by its full path under `/opt/cloud-box`: `scripts/01-base.sh` as root, through the same line with `/opt/cloud-box/scripts/01-base.sh` in place of the pull, `scripts/03-repos.sh` as the box user, `optional/obsidian-sync.sh` in a box-user session on the owner's laptop (first check that each synced vault without a `.obsidian-sync-linked` file holds all its notes, as [Obsidian vaults](#obsidian-vaults) says), and an optional script as its section says. `scripts/04-connectors.sh` runs only through step 5's laptop line. Don't run `scripts/end-idle-sessions.sh` by hand: its timer picks up the new version. A change to `scripts/lib.sh` means every script the box uses, except the two below. Then, whatever the list says, finish with `/opt/cloud-box/scripts/05-remote-control.sh` as the box user: it installs the box skill from the checkout and restarts only the servers whose settings changed. If the connection drops while `01-base.sh` runs, it has updated Tailscale: connect again after a minute and run the same line again.

Never run `02-tailscale-lockdown.sh` or `06-handover.sh` again on a built box. A change to either that built boxes need comes with a notice at the top of this README.

If the line refuses or the pull fails (on a box built from a particular revision it has no branch to pull), make a fresh clone: move `/opt/cloud-box` aside, clone it again as in step 1, and write its `box.env` as step 1 does, so it sets exactly what the old one sets, typing each value in rather than copying the file. After a failed pull, list the changes with `git -C /opt/cloud-box diff --stat <old commit> HEAD`, where the old commit is what `git -C <old checkout> rev-parse HEAD` prints, then go on as above. After a refusal, or if that diff fails, treat every script the box uses, except the two above, as listed.

A box that ran `optional/supervisor.sh`, which this repo no longer has, still has its unit. It does no harm, but it doesn't bring anything back: a `claude --bg` job running when the box restarts stops. To remove the unit, as the box user: `systemctl --user disable --now claude-supervisor.service; rm ~/.config/systemd/user/claude-supervisor.service; systemctl --user daemon-reload`.

## If a setup is interrupted

Every script is safe to run again and stops, naming the step to resume, when something it needs is missing.

One rule wherever a setup stops: if the owner's laptop has reached the box over the tailnet and public SSH is still open, run the close before leaving, so nothing waits on a public port. If the close is already confirmed (an owner building their own box does it straight after step 2), leave it alone: running it again arms a revert that reopens public SSH unless it is confirmed again. The operator's key stays until the handover, whatever step the setup stops at.

- **After step 1:** public SSH is key-only, the operator's key is on the box user, and nothing of the owner's is on the box
- **After step 2:** Tailscale is up on the owner's tailnet, and public SSH is still open, key-only, unless the close has been run
- **After step 3:** the owner's Claude sign-in, and GitHub's when there are repos, are on the box
- **After step 4:** the repos are cloned. A repo left at `--clone-only` has no dependencies yet: run `03-repos.sh` again once its env file is in place. On the Obsidian route, `optional/obsidian-sync.sh` stops for the Obsidian sign-in (`ob login`) and names any vault it can't link. Run it again once that's fixed: a vault already linked is left linked, and its sync is restarted only if something changed
- **After step 5:** the config, connectors and git identity are on the box. Running `push.sh` again overwrites files of the same name and leaves registered connectors alone
- **After steps 6 and 7:** any repo whose trust step was missed has no running server. `05-remote-control.sh` names it, and running it again after the trust step starts it
- **After step 8:** the box is in use
- **After step 9, before step 10:** the box is closed but the operator's key is still on it. The owner runs step 10's line as root over Tailscale SSH

## Getting back in, and getting help

The owner reaches the box over Tailscale SSH from any laptop signed in to their Tailscale account: `ssh <box user>@<box name>`, and `ssh root@<box name>`, which may first ask for an approval in the browser. If Tailscale or SSH is the fault, root signs in through the provider's web console. A new or replaced laptop needs only Tailscale signed in, with no key file to carry across.

After the handover, someone helping the owner has no access of their own. The owner shares their screen on a call, and the helper sends each command as a message for the owner to paste into Terminal, run over that route, or in the provider's console if Tailscale or SSH is the fault. The owner types their own passwords and codes.

From root in the console, run a box-user step with `runuser`, such as `05-remote-control.sh`, which starts any Remote Control server that isn't running and leaves a running, unchanged one alone:

```bash
runuser -l <box user> -c 'XDG_RUNTIME_DIR=/run/user/$(id -u) /opt/cloud-box/scripts/05-remote-control.sh'
```

**Granting sudo.** The box user has no password and isn't in the `sudo` group, so the agents can't give themselves admin rights. To grant it deliberately, as root: `passwd <box user>`, then `usermod -aG sudo <box user>`. Every session on the box runs as that account, so think before you do. `01-base.sh` refuses to run while the box user has sudo, so take it away again before re-running the base build.

**Tailscale SSH and root.** sshd's settings, including `PermitRootLogin no`, govern only sshd. Tailscale SSH is a separate listener that never reads them: its control is the tailnet's SSH policy. Under Tailscale's default policy the owner can reach root on their own machine after a browser approval when Tailscale asks for one, which is reused for a period ([Tailscale SSH docs](https://tailscale.com/docs/features/tailscale-ssh), read 24/11/2026).

## Scripts

| Script                                   | Runs as                                      | Needs first                                              |
| ---------------------------------------- | -------------------------------------------- | -------------------------------------------------------- |
| `scripts/01-base.sh`                     | root                                         | `box.env`                                                |
| `scripts/02-tailscale-lockdown.sh up`    | root                                         | –                                                        |
| `scripts/03-repos.sh`                    | box user                                     | GitHub sign-in, when `REPOS` is set                      |
| `optional/obsidian-sync.sh`              | box user, in a session on the owner's laptop | `03-repos.sh`. It stops for `ob login` when it is needed |
| `laptop/push.sh`                         | the owner's laptop                           | Tailscale on the laptop                                  |
| `scripts/04-connectors.sh`               | box user                                     | run by `push.sh`                                         |
| `scripts/05-remote-control.sh`           | box user                                     | Claude sign-in, the trust step                           |
| `scripts/end-idle-sessions.sh`           | box user, by `claude-rc-idle.timer`          | `05-remote-control.sh`, which installs the timer         |
| `scripts/02-tailscale-lockdown.sh close` | root                                         | the owner's laptop connected over the tailnet            |
| `scripts/06-handover.sh`                 | root                                         | a confirmed close                                        |

`scripts/lib.sh` is sourced by the scripts that use the inputs, so not by `end-idle-sessions.sh`: it reads and checks them. `skills/cloud-box/SKILL.md` is the box skill, which `05-remote-control.sh` installs for the box user on every run, replacing one of the same name. Its first-vault steps source `lib.sh` as the box user and call `read_inputs` to check a new `VAULTS` value, so `read_inputs` must change nothing on the box. `tests/run.sh` tests the checks, the laptop script, the vault script, the ending of idle sessions and the key and lockdown handling without root, network or a server.

## Optional scripts

Not part of a standard setup.

- `optional/playwright-mcp.sh` – a browser for the agents: two Playwright MCP servers (`playwright`, with a persistent profile, and `playwright-isolated`) at a pinned version, on a display of their own. As root first (the system packages), then as the box user (the browser and the registrations):

  ```bash
  /opt/cloud-box/optional/playwright-mcp.sh     # as root
  /opt/cloud-box/optional/playwright-mcp.sh     # then as the box user
  ```

- `optional/terminal.sh` – the terminal route: mosh, tmux 3.7 with a session per repo and vault, and the shell helpers. As root first (packages and the tmux build), then as the box user:

  ```bash
  /opt/cloud-box/optional/terminal.sh     # as root
  /opt/cloud-box/optional/terminal.sh     # then as the box user
  ```

  Its `killagents` helper stops every `claude` process, the Remote Control servers included, which systemd then restarts. `shell/` holds the laptop side: source `shell/laptop.zsh` from `~/.zshrc`, add `shell/gitconfig` as a global `include.path`, point `core.excludesFile` at `shell/gitignore` and symlink `shell/starship.toml` to `~/.config/starship.toml`. The helpers need `mosh`, `fzf`, `fd`, `bat`, `starship` and `pngpaste` from Homebrew

`optional/obsidian-sync.sh` lives here too, but on the Obsidian route it is part of the standard setup, at step 4.

## Obsidian vaults

Work in an Obsidian vault on Obsidian Sync needs no GitHub repo. `optional/obsidian-sync.sh` keeps each vault in `VAULTS` in two-way sync with the owner's remote vault through Obsidian's headless client, `ob`, which is in open beta ([obsidian.md/help/headless](https://obsidian.md/help/headless), read 27/11/2026), so the script pins its version. A setup with vaults and no repos at all runs every step: `03-repos.sh` has nothing to clone, and `laptop/push.sh` runs on a laptop without git.

A folder is in `REPOS` or `VAULTS`, not both, and the scripts refuse one in both: on one folder the two would carry every edit twice and stop `03-repos.sh`'s pulls. A vault that is already a GitHub repo goes on the box as one or the other. In `VAULTS`, notes reach Obsidian on the phone as they change, and the agents' edits are committed from the owner's laptop. In `REPOS`, sessions commit and push, and the app's diff pane and `RC_SPAWN=worktree` work. To move a folder already on the box from one to the other, follow the steps under [Adding a repo or a vault later](#adding-a-repo-or-a-vault-later). A box set up before the scripts refused this may already have a folder in both. To keep it in `REPOS`, stop its sync and unlink it with the stop and unlink commands below, then take it out of `VAULTS`, and the clone stays where it is. `03-repos.sh` and `optional/obsidian-sync.sh` stop on a folder in `REPOS` whose sync is still set up, and name both commands. To keep it in `VAULTS`, take it out of `REPOS`.

Obsidian's help says to back up a vault before syncing it headless ([obsidian.md/help/sync/headless](https://obsidian.md/help/sync/headless)). The owner's copy of the vault folder on the laptop is that backup. Sync needs the owner's own active Obsidian Sync plan.

**What the sync doesn't carry:** files and folders whose names start with a dot. Obsidian's help excepts the vault's `.obsidian` settings folder ([obsidian.md/help/sync/settings](https://obsidian.md/help/sync/settings)), but the headless client carries settings only where `ob sync-config` turns a category on, and this setup turns on none (read from the 0.0.14 source). So `.git`, `.claude`, and a vault's settings and plugins stay where they are. A vault's `.claude` folder is copied once with step 5's last copy line, after the script has created the folder, and then lives only on the box. Nor does the sync carry attachments other than images, audio, video and PDFs, so a Word or Excel file in the vault doesn't reach the box.

**Remote Control in a vault:** a server runs there like one in a repo, except that the inputs check refuses `RC_SPAWN=worktree` while a vault has a server, since worktree mode is for repos in `REPOS`. The app's diff pane shows changes only in a git repository, so it stays empty in a vault without one ([Remote Control docs](https://code.claude.com/docs/en/remote-control), read 27/11/2026).

**Checking, stopping and signing out,** as the box user:

```bash
ob sync-status --path ~/Workspace/<vault dir>              # the vault's link and its settings
journalctl --user -u obsidian-sync@<vault dir>.service -f          # the sync as it runs
systemctl --user disable --now obsidian-sync@<vault dir>.service   # stop the sync
ob sync-unlink --path ~/Workspace/<vault dir>              # then remove the link and its stored key
ob logout                                                  # sign the box out of Obsidian
```

**Don't move, rename, delete or replace a synced vault's folder on the box.** Obsidian Sync copies deletions as well as edits. If notes go missing from that folder, Sync can delete them from Obsidian on every device: the phone, the laptop and the rest.

The box has two guards. A sync starts only in a folder holding `.obsidian-sync-linked`, a file the box writes when it links the folder and that Obsidian Sync never carries. `optional/obsidian-sync.sh` also adds it to the box user's global git ignore, so a vault put on GitHub doesn't carry it into a clone. It stops, naming what to do, if it can't read git's config or `core.excludesFile` isn't a full path. When the ignore file lacks the line, it also stops if a git repo tracks that file or it can't write to it. An empty or half-filled folder recreated in its place has no such file, so no start or reboot syncs it. And `optional/obsidian-sync.sh` stops on a vault in `VAULTS` that is still linked but whose folder is missing or has no link file, and names the recovery. What still gets past both is a folder holding the file but not all the vault's notes: a half-filled one put back from the box's own copy, which keeps the file, or another vault's folder copied into its place. Sync then deletes the notes that aren't in it. A box set up before this check gets it on its next run of `optional/obsidian-sync.sh` with a vault in `VAULTS`, which writes the file in every linked folder already there, so check each one holds all its notes before that run.

- To move or remove a vault on the box, stop its sync and unlink it first, with the commands above. The notes in Obsidian stay as they are. Then change or take out its entry in `VAULTS` (and `RC_REPOS`, if that names it) in `box.env`, or the next run of `optional/obsidian-sync.sh` links it again. If it had a Remote Control server, stop that too: `systemctl --user disable --now claude-rc@<vault dir>.service`
- If a folder has already gone missing, stop the sync of every vault affected before anything else, and don't put an empty folder in its place. For a vault in `VAULTS` that is still linked, `optional/obsidian-sync.sh` run while the folder is missing stops and prints the recovery: put every file back, or unlink the vault with `ob sync-unlink`, and the next run downloads its notes into a new folder. A folder put back from the box's own copy (moved back, or copied with `cp -a` or `rsync -a`) keeps its link file, while one copied from the laptop doesn't, since Sync never carries it, and the script names the one-line fix. Never run it with an empty or part-filled folder in the vault's place, because it starts every vault's sync
- Notes already deleted come back from Obsidian Sync's version history, or from the owner's own copy of the vault

**A sign-in Obsidian refuses after setup** doesn't stop a sync: `ob` keeps retrying, `systemctl` still shows the unit active, and its journal shows "Failed to authenticate". The fix is `ob logout`, `ob login`, then `optional/obsidian-sync.sh` again, which restarts every sync that started before the new sign-in.

**Putting back a note an agent changed:** Obsidian Sync's version history, where the box's edits show under the device name "Cloud box".

## Coming from the blog post

The post describes six scripts and the terminal route: mosh, tmux and Termius, with my agents and my connector set. That route is now in `optional/`, and the repo as the post describes it is at [cb2cd46](https://github.com/dhpwd/cloud-box/tree/cb2cd46).

## If you lock yourself out

`02-tailscale-lockdown.sh close` is the only step that can. It arms a revert before it changes anything: unless a second prompt confirms a fresh connection worked, the whole change is undone after 300 seconds, so a wrong rule costs a five-minute wait rather than a trip to the provider's remote console. If it does come to that, sign in there as root and run:

```bash
rm /etc/ssh/sshd_config.d/99-tailscale.conf
systemctl restart ssh
ufw disable
rm /etc/cloud-box/closed
```

The last line matters: without it, a later handover would pass its check on a box whose public SSH you have reopened by hand.

## Secrets

Nothing in this repo holds a secret value, and `box.env` holds none. Connector keys go from the laptop's `~/.claude.json` to the box's over SSH, in memory, and no script prints one.

On the Obsidian route, the box user's sessions can read the Obsidian sign-in token and each linked vault's stored encryption key, as they can the GitHub sign-in. No script takes the Obsidian password, a 2FA code or a vault's encryption password, writes one to a file or prints one: `ob login` and `ob sync-setup` ask for them, and the owner types them with the screen share paused.

## Licence

MIT.
