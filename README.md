# Set up a computer for BacAlt

Two steps get a computer ready for BacAlt work. First, connect it to the BacAlt network, so it can reach BacAlt's shared machines. Second, install the AI agents, the BacAlt skills and the tools for T3 Code, and connect the agents to the BacAlt team proxy. Do them in this order, because the team proxy is on the BacAlt network.

## Step 1: connect to the BacAlt network

The BacAlt network is a private Tailscale network with its own login server, `https://hs.bacalt.ai`. One command points the Tailscale app at that server, starts Tailscale and signs you in. It prints each step in the window as it goes, so you can see where it is. You sign in with your bacalt.bio Google account.

### Connect a Mac

1. Open Terminal: press Command and Space, type Terminal and press Return.
2. Paste this line and press Return:

   ```sh
   curl -fsSL --connect-timeout 10 https://raw.githubusercontent.com/bacaltHQ/install/main/tailscale.sh | bash
   ```

3. If Tailscale isn't installed, your browser opens its download page. Install either version. Terminal waits until it's installed.
4. If Tailscale asks you to allow a VPN configuration or a system extension, click Allow.
5. Your browser opens a Google sign-in page. Sign in with your bacalt.bio account.
6. Terminal says "Done" and shows your computer's name and address on the BacAlt network.

### Connect a Windows PC

1. Open PowerShell: press the Windows key, type PowerShell and press Enter.
2. Paste this line and press Enter:

   ```powershell
   [Net.ServicePointManager]::SecurityProtocol = 'Tls12'; irm https://raw.githubusercontent.com/bacaltHQ/install/main/tailscale.ps1 | iex
   ```

3. If Tailscale isn't installed, your browser opens its download page. Install it. PowerShell waits until it's installed.
4. Windows asks "Do you want to allow this app to make changes to your device?" Click Yes. It's for the one setting that tells Tailscale where to sign in.
5. Your browser opens a Google sign-in page. Sign in with your bacalt.bio account.
6. PowerShell says "Done" and shows your computer's name and address on the BacAlt network.

To set up a Windows PC without PowerShell, send the person the [tailscale-windows-setup](tailscale-windows-setup) folder as a zip. Its `README.txt` walks them through three steps: install Tailscale, double-click `Setup-Tailscale-Server.reg`, then log in from the Tailscale icon.

### Connect a Linux computer

Install Tailscale first with `curl -fsSL https://tailscale.com/install.sh | sh`. Then paste the Mac command into a terminal. It asks for your password to sign in. If no browser opens, open the link it prints.

### If you already use Tailscale

If Tailscale is signed in to another network, the command adds the BacAlt network as a second account and switches to it. Your other account stays in the Tailscale menu, and you can switch back there.

### Go back to Tailscale's own server

This removes the login server setting. Your BacAlt account stays in the Tailscale menu until you log out of it there.

On a Mac:

```sh
curl -fsSL --connect-timeout 10 https://raw.githubusercontent.com/bacaltHQ/install/main/tailscale.sh | bash -s -- reset
```

On Windows, in PowerShell, or double-click `Reset-Tailscale-Server.reg` from the zip:

```powershell
[Net.ServicePointManager]::SecurityProtocol = 'Tls12'; & ([scriptblock]::Create((irm https://raw.githubusercontent.com/bacaltHQ/install/main/tailscale.ps1))) reset
```

On Linux, run `sudo tailscale logout`.

## Step 2: install the agents, skills and tools

One command does all of this:

- It installs Claude Code, Codex and the Antigravity CLI, the AI agents T3 Code uses, if they're missing. It connects them to the BacAlt team proxy with your own team key, so they use BacAlt's shared subscriptions. The agents reach the proxy only while this computer is on the BacAlt network.
- It installs the skills, which teach the agents how BacAlt does certain tasks.
- It installs the tools, which help the agents work with less noise. For example, they read Word and PDF files as short text, search PubMed and keep long command output out of the chat.

After that, your computer downloads new and changed skills and tools every hour without asking.

You don't need git or anything else installed first. On a Mac or Linux computer you don't need admin rights. On Windows, if the PC doesn't have the Microsoft Visual C++ runtime, Windows asks once for permission to install it, because one of the tools needs it. Click Yes. If you click No, everything else still installs.

### Before you start

1. Make sure you have a GitHub account. If you don't, create one at [github.com/signup](https://github.com/signup).
2. Send your GitHub username to a bacaltHQ admin and ask for access to the BacAlt skills.
3. Accept the invitation. It arrives by email, and it's also at [github.com/orgs/bacaltHQ/invitation](https://github.com/orgs/bacaltHQ/invitation).
4. Ask a BacAlt admin for your team key. They create it for you on the team proxy's Fair Share page. The install command asks you to paste it.
5. Install T3 Code and open it once, so the command can turn on Antigravity in it too. If you forget, the hourly update does it after you first open T3 Code.

### Install on a Mac

1. Open Terminal: press Command and Space, type Terminal and press Return.
2. Paste this line and press Return:

   ```sh
   curl -fsSL --connect-timeout 10 https://raw.githubusercontent.com/bacaltHQ/install/main/install.sh | bash
   ```

3. Your browser opens a GitHub page that asks for a code. The code is already copied, so paste it with Command and V. Click Continue, then Authorize GitHub CLI. If GitHub asks you to sign in first, sign in.
4. Terminal asks for your team key. Paste it with Command and V and press Return. It stays hidden as you paste. If you don't have it yet, press Return to skip, and run the command again once you do.
5. Terminal says "Done" and lists the skills. Quit T3 Code with Command and Q, open it again, then start a new thread to use them.

### Install on Linux

Paste the Mac command into a terminal. If no browser opens, open [github.com/login/device](https://github.com/login/device) on any device and type the code the terminal shows.

### Install on Windows

1. Open PowerShell: press the Windows key, type PowerShell and press Enter.
2. Paste this line and press Enter:

   ```powershell
   [Net.ServicePointManager]::SecurityProtocol = 'Tls12'; irm https://raw.githubusercontent.com/bacaltHQ/install/main/install.ps1 | iex
   ```

3. Your browser opens a GitHub page that asks for a code. The code is already copied, so paste it with Ctrl and V. Click Continue, then Authorize GitHub CLI. If GitHub asks you to sign in first, sign in.
4. PowerShell asks for your team key. Paste it with Ctrl and V and press Enter. It stays hidden as you paste. If you don't have it yet, press Enter to skip, and run the command again once you do.
5. PowerShell says "Done" and lists the skills. Close T3 Code, open it again, then start a new thread to use them.

## Or let T3 Code do both steps

This needs an agent in T3 Code that already works, so on a new computer use the commands above instead. Paste this into a new T3 Code thread:

> Connect this computer to the BacAlt network, then install the BacAlt skills, by running the commands for my operating system from https://github.com/bacaltHQ/install. When it shows a GitHub code, tell me the code. When I need to sign in or click something, tell me what to do.

## Updates

Every hour, and each time you sign in to your computer, it downloads any skill or tool that was added or changed and removes any that were taken out. A changed skill shows up in T3 Code from the next new thread on.

## What the skills command sets up

- A `.bacalt` folder in your home folder. It holds the skills and tools, a copy of the installer and the `bacalt` command. It also holds the GitHub CLI and Node.js, but only if your computer didn't have them already.
- A link to each skill in `.claude/skills` and `.agents/skills`, where T3 Code's agents look for skills. If you already have a skill with the same name, yours stays and the BacAlt one isn't linked there.
- Claude Code, Codex and the Antigravity CLI, if they were missing, each from its maker's own installer. Fair Share's setup script connects them to the BacAlt team proxy. It also turns on T3 Code's Antigravity provider, connects it to the proxy and hides the Antigravity models the proxy doesn't serve. It saves your team key in `~/.config/fairshare/key` on a Mac or Linux, and in the `FAIRSHARE_KEY` user variable on Windows. The hourly update runs that script again when the proxy moves to a new Fair Share version, when T3 Code is opened for the first time, and when T3 Code's list of Antigravity models changes.
- The tools, added to Claude Code's and Codex's settings and approved for use, so the agents don't stop to ask about them.
- The hourly update: a launchd job called `bio.bacalt.tooling-update` on a Mac, a systemd timer or crontab line on Linux, and a scheduled task called "BacAlt tooling update" on Windows.
- Your GitHub sign-in, kept by the GitHub CLI in the macOS keychain, the Linux keyring or Windows Credential Manager. The installer uses it only to download the skills and tools.

## If something goes wrong

If a tool is blocked or broken, the agent in T3 Code tells you, along with what to do. You can also check yourself. Open a new Terminal or PowerShell window and run:

```sh
bacalt check
```

To fix what it finds, run `bacalt repair`. To download the latest version right away, run `bacalt update`.

If that doesn't help, run the install command again. It repairs a broken install and signs you in again when needed, and it's safe to run as many times as you like.

If it says your GitHub account can't open bacaltHQ/tooling, accept the invitation from "Before you start", or ask a bacaltHQ admin to add your account.

If it says it couldn't reach the BacAlt team proxy, connect to the BacAlt network (step 1) and run the command again. If it says the proxy didn't accept your team key, check the key with a BacAlt admin.

If the network step fails, the window says why and what to do. Running the command again is safe. If Tailscale says it's connected but you can't reach a BacAlt machine, check that the Tailscale menu shows your bacalt.bio account as the active one.

If you're still stuck, send these files to the person who set this up:

- `.bacalt/STATUS.md` in your home folder.
- The update log: `~/Library/Logs/bacalt-tooling.log` on a Mac, `~/.local/state/bacalt/tooling.log` on Linux, or `C:\Users\<your name>\.bacalt\update.log` on Windows.

## Uninstall

On a Mac or Linux, paste this into a terminal:

```sh
bash ~/.bacalt/install.sh uninstall
```

On Windows, paste this into PowerShell:

```powershell
powershell -ExecutionPolicy Bypass -File "$HOME\.bacalt\install.ps1" uninstall
```

This removes the skills, the tools, the hourly update and the `.bacalt` folder. It also disconnects the agents from the BacAlt team proxy and removes your team key. The agents and your GitHub sign-in stay. On Linux, so does the setting that keeps your background services running after you sign out, because other programs may need it. `loginctl disable-linger` turns it off.

## Let a BacAlt admin connect to this computer (optional)

Do this only when a BacAlt admin asks, for example to test or fix a setup. It lets that admin sign in to this computer over SSH, from the BacAlt network only, with their own key. The skills don't need it, and the hourly update never turns it on.

You need an admin account on the computer, and the computer must be on the BacAlt network (Step 1). The admin sends you their public SSH key, which is one line that starts with `ssh-ed25519`. Paste it in place of `ssh-ed25519 AAAA... name` below, and keep the quotes around it.

### For the admin: send your public key

Run this on your own computer, in Terminal on a Mac or Linux:

```sh
cat ~/.ssh/id_ed25519.pub || { ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519 && cat ~/.ssh/id_ed25519.pub; }
```

On Windows, run this in PowerShell:

```powershell
$k = "$HOME\.ssh\id_ed25519"; if (-not (Test-Path "$k.pub")) { ssh-keygen -t ed25519 -f $k }; Get-Content "$k.pub"
```

It prints your public key, and makes one first if you don't have one yet. When `ssh-keygen` asks for a passphrase, you can set one or press Enter twice to skip it. Send the printed line, which starts with `ssh-ed25519`, by chat or email. It's safe to share. Never send the file without `.pub` at the end, because that one is your private key.

### Turn it on

On a Mac or Linux, paste this into a terminal, then type your computer password when asked:

```sh
curl -fsSL --connect-timeout 10 https://raw.githubusercontent.com/bacaltHQ/install/main/remote-access.sh | sudo bash -s -- on 'ssh-ed25519 AAAA... name'
```

On Windows, press the Windows key, type PowerShell, click Run as administrator, and paste this:

```powershell
[Net.ServicePointManager]::SecurityProtocol = 'Tls12'; & ([scriptblock]::Create((irm https://raw.githubusercontent.com/bacaltHQ/install/main/remote-access.ps1))) on 'ssh-ed25519 AAAA... name'
```

It shows the key's fingerprint and the command the admin connects with, `ssh bacalt-admin@` followed by this computer's name. Send both to the admin.

What it changes:

- It adds an admin account called `bacalt-admin`. Its password is random and nobody knows it, so only the admin's key signs in.
- The key works only from the BacAlt network. Password sign-in over SSH turns off for every account on the computer.
- It turns on the SSH server: Remote Login on a Mac, the OpenSSH server on Linux and OpenSSH Server on Windows. Windows installs OpenSSH Server from its optional features if needed, and its firewall lets SSH in from the BacAlt network only.

To turn it off, run the same command with `off` in place of `on` and the key. It deletes the `bacalt-admin` account and its files, and puts the SSH server back the way it was. If Windows is still using the account's folder, Windows deletes it the next time the PC starts. Run it from your own account, not over the admin's SSH session.

## For maintainers

The skills and tools live in the private repo [bacaltHQ/tooling](https://github.com/bacaltHQ/tooling), whose MAINTAINING.md explains how to add them. This public repo holds only the installer, so never put anything private here.

The installer does the parts that need no Node.js:

1. It downloads the GitHub CLI when it's missing and signs the person in.
2. It downloads a snapshot of bacaltHQ/tooling's `main` into `~/.bacalt/tooling` and links the skills.
3. It makes sure a new enough Node.js is installed, using the version pinned in the snapshot's `tools/node.json`.
4. It runs Fair Share's `setup.sh` or `setup.ps1` from [isinghmitesh/cli-proxy-plugins](https://github.com/isinghmitesh/cli-proxy-plugins), at the release tag the team proxy's usage page names. That script installs the agents and connects them to the proxy, so it runs before the tools, which need the agents. The installer reads the person's proxy address and Antigravity models from the proxy, as the usage page does. On a Mac or Linux, it runs the script again with `--no-install` after the tools step if rtk only just arrived, so Fair Share adds its savings report. Uninstall runs it with `--undo`.
5. It runs the snapshot's `scripts/tools/main.mjs` with `update`, or with `remove` on uninstall. It sets `BACALT_NODE` to that Node.js and `BACALT_INSTALLER` to the saved installer, which is what `bacalt update` runs.
6. It adds the hourly job. The hourly update runs Fair Share's script again only when the proxy names a new release tag, because every run backs up each settings file it changes, and those backups hold the key.

Every machine downloads `install.sh` or `install.ps1` from `main` every hour and runs it. A change merged here therefore runs on every machine within an hour. Make changes through a pull request. CI runs `test/test.sh` on Mac and Linux and `test/test.ps1` on Windows. Each run includes real downloads of the GitHub CLI, the pinned Node.js and a snapshot of this repo.

- Run `test/test.sh` before you push a change to `install.sh`. `GH_TOKEN=$(gh auth token) test/test.sh real` also does the real downloads into a throwaway home folder.
- You can't run `test/test.ps1` on a Mac, so wait for the Windows job before you merge a change to `install.ps1`.
- The tests run Fair Share against `test/fake-proxy.mjs` and a fake setup script. To move to another team proxy, change `https://proxy.tail.bacalt.ai` in both installers. `FAIRSHARE_URL` overrides it for one run.
- Keep `install.ps1` ASCII only, because Windows PowerShell 5.1 reads files without a byte order mark as ANSI. It must never call `exit` when piped into `iex`, because that would close the user's PowerShell window.
- `tailscale.sh` and `tailscale.ps1` connect a computer to the BacAlt network. On a Mac and Windows they set Tailscale's `LoginURL` system policy, the same setting an MDM profile sets, then run `tailscale login --login-server`. The `.reg` files in `tailscale-windows-setup` set and remove the same Windows value. To move to another login server, change `https://hs.bacalt.ai` in both scripts, both test files and `Setup-Tailscale-Server.reg`.
- `test/tailscale.sh` runs against a fake Tailscale in a throwaway folder, so it's safe on your own Mac. `test/tailscale.ps1` writes the real policy to the registry, so it runs only on CI.
- Keep the files in `tailscale-windows-setup` ASCII with CRLF line endings. `.gitattributes` stores them byte for byte, and `test/tailscale.sh` checks them.
- `remote-access.sh` and `remote-access.ps1` are opt-in, and nothing else here runs them. They take the admin's key as an argument, so no key is stored in this public repo. Their tests, `test/remote-access.sh` and `test/remote-access.ps1`, turn on the CI runner's real SSH server and sign in over it, so they refuse to run outside CI.
- Keep the last line of `install.sh` as `main "$@"; exit $?`. Bash reads a script while it runs it, and that line stops bash from reading past it, both from a curl pipe and after an update rewrites the file.
