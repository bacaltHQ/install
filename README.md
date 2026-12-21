# Install the BacAlt skills

Skills teach the AI agents in T3 Code how BacAlt does certain tasks. One command installs them. After that, your computer downloads new and changed skills every hour without asking.

You don't need admin rights, git or anything else installed first.

## Before you start

1. Make sure you have a GitHub account. If you don't, create one at [github.com/signup](https://github.com/signup).
2. Send your GitHub username to a bacaltHQ admin and ask for access to the BacAlt skills.
3. Accept the invitation. It arrives by email, and it's also at [github.com/orgs/bacaltHQ/invitation](https://github.com/orgs/bacaltHQ/invitation).

## Install on a Mac

1. Open Terminal: press Command and Space, type Terminal and press Return.
2. Paste this line and press Return:

   ```sh
   curl -fsSL https://raw.githubusercontent.com/bacaltHQ/install/main/install.sh | bash
   ```

3. Your browser opens a GitHub page that asks for a code. The code is already copied, so paste it with Command and V. Click Continue, then Authorize GitHub CLI. If GitHub asks you to sign in first, sign in.
4. Terminal says "Done" and lists the skills. Start a new thread in T3 Code to use them.

## Install on Windows

1. Open PowerShell: press the Windows key, type PowerShell and press Enter.
2. Paste this line and press Enter:

   ```powershell
   [Net.ServicePointManager]::SecurityProtocol = 'Tls12'; irm https://raw.githubusercontent.com/bacaltHQ/install/main/install.ps1 | iex
   ```

3. Your browser opens a GitHub page that asks for a code. The code is already copied, so paste it with Ctrl and V. Click Continue, then Authorize GitHub CLI. If GitHub asks you to sign in first, sign in.
4. PowerShell says "Done" and lists the skills. Start a new thread in T3 Code to use them.

## Or let T3 Code do it

Paste this into a new T3 Code thread:

> Install the BacAlt skills on this computer by running the install command for my operating system from https://github.com/bacaltHQ/install. When it shows a GitHub code, tell me the code.

## Updates

Every hour, and each time you sign in to your computer, it downloads any skill that was added or changed and removes any skill that was taken out. A changed skill shows up in T3 Code from the next new thread on.

## What the command sets up

- A `.bacalt` folder in your home folder, with the skills and a copy of the installer. It also holds the GitHub CLI if you didn't have it already.
- A link to each skill in `.claude/skills` and `.agents/skills`, where T3 Code's agents look for skills. If you already have a skill with the same name, yours stays and the BacAlt one isn't linked there.
- The hourly update: a launchd job called `bio.bacalt.skills-update` on a Mac, and a scheduled task called "BacAlt skills update" on Windows.
- Your GitHub sign-in, kept by the GitHub CLI in the macOS keychain or Windows Credential Manager. The installer uses it only to download the skills.

## If something goes wrong

Run the install command again. It repairs a broken install and signs you in again when needed, and it's safe to run as many times as you like.

If it says your GitHub account can't open bacaltHQ/skills, accept the invitation from "Before you start", or ask a bacaltHQ admin to add your account.

If that doesn't help, send the update log to the person who set this up. On a Mac it's `~/Library/Logs/bacalt-skills.log`. On Windows it's `C:\Users\<your name>\.bacalt\update.log`.

## Uninstall

On a Mac, paste this into Terminal:

```sh
bash ~/.bacalt/install.sh uninstall
```

On Windows, paste this into PowerShell:

```powershell
powershell -ExecutionPolicy Bypass -File "$HOME\.bacalt\install.ps1" uninstall
```

This removes the skills, the hourly update and the `.bacalt` folder. Your GitHub sign-in stays.

## For maintainers

The skills live in the private repo [bacaltHQ/skills](https://github.com/bacaltHQ/skills), whose MAINTAINING.md explains how to add one. This public repo holds only the installer, so never put anything private here.

Every staff machine downloads `install.sh` or `install.ps1` from `main` every hour and runs it. A change merged here therefore runs on every machine within an hour. Make changes through a pull request. CI runs `test/test.sh` and `test/test.ps1` on Mac and Windows, including a real download of the GitHub CLI and a snapshot of this repo.

- Run `test/test.sh` before you push a change to `install.sh`. `GH_TOKEN=$(gh auth token) test/test.sh real` also downloads the GitHub CLI and the real skills into a throwaway home folder.
- You can't run `test/test.ps1` on a Mac, so wait for the Windows job before you merge a change to `install.ps1`.
- Keep `install.ps1` ASCII only, because Windows PowerShell 5.1 reads files without a byte order mark as ANSI. It must never call `exit` when piped into `iex`, because that would close the user's PowerShell window.
- Keep the last line of `install.sh` as `main "$@"; exit $?`. Bash reads a script while it runs it, and that line stops bash from reading past it, both from a curl pipe and after an update rewrites the file.
