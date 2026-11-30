# Setting up reso_cli with Claude Code

These are step-by-step instructions for **Claude Code**. They set up reso_cli on a new computer. You start them by pasting this into Claude Code:

```text
Clone https://github.com/danwoolley/reso_cli into ~/reso_cli and follow the steps in its SETUP_WITH_CLAUDE.md.
```

A person can follow them too. The [README](README.md#manual-setup) has the same setup in more detail.

---

## Instructions for Claude

The person may not be technical. Use plain words, do one step at a time, and say briefly what each step is for. Ask before installing anything. Don't change their shell profile or PATH. reso_cli doesn't need that.

### Step 1: Get the code

- If `~/reso_cli` doesn't exist, clone it: `git clone https://github.com/danwoolley/reso_cli.git ~/reso_cli`.
- If it already exists and is a reso_cli clone (it has `reso_cli` and `SETUP_WITH_CLAUDE.md`), update it with `git -C ~/reso_cli pull --ff-only`. If that fails because of local changes, tell the person and continue with the code as it is.
- If it exists but is something else, ask where to put reso_cli instead, and use that folder in place of `~/reso_cli` from here on.
- **macOS, no git:** running `git` opens a dialog offering to install the Command Line Tools. Ask the person to click **Install** and tell you when it's done, then try again.
- **Windows:** reso_cli runs inside WSL (Windows Subsystem for Linux). If you're not in WSL, stop and point the person to https://learn.microsoft.com/windows/wsl/install, then to these steps inside WSL.

### Step 2: Check what's missing

Run:

```bash
~/reso_cli/reso_cli doctor --offline
```

It works from any folder. It checks Ruby, Bundler, reso_cli's Ruby gems, the MLS config, the cache folder and Google Chrome. Each line starts with one of these marks:

- **✓** fine.
- **!** a note. reso_cli works, but something is worth knowing (for example, no MLS added yet, or Chrome missing).
- **✗** a problem. reso_cli won't work until it's fixed. The lines marked **→** under it say how.

### Step 3: Fix each ✗, then check again

Work through the ✗ lines from the top, since later ones often depend on earlier ones. Run `~/reso_cli/reso_cli doctor --offline` again after each fix.

- **Ruby is missing or too old.** On macOS, if Homebrew is installed, ask whether you may run `brew install ruby`, then run it. If Homebrew isn't installed, the person must install it themselves, because its installer asks for their Mac password. Ask them to open Terminal, run the command from https://brew.sh, and tell you when it's finished. Then run `brew install ruby`. On Linux, ask them to run `sudo apt install ruby-full` in a terminal, or their distribution's equivalent, since it needs their password. That gives Ruby 3.3 or newer on Debian 13 and Ubuntu 24.10 and later; on older releases, such as Ubuntu 24.04, point them to a version manager such as rbenv or mise instead. `./reso_cli` finds Homebrew's Ruby on its own, so no PATH changes are needed.
- **Bundler is missing.** Ask, then run `gem install bundler`. Homebrew's Ruby already includes Bundler.
- **Ruby gems aren't installed.** Run `~/reso_cli/reso_cli setup`. It downloads and installs reso_cli's gems, which can take a minute or two.
- **Anything else.** Follow the → lines. If a fix needs the person's password, ask them to run it in a terminal.

Mention the **!** notes and offer to help, but don't push. Chrome, for example, is only needed for PDF copies of reports.

When there are no ✗ lines left, tell the person that reso_cli is installed.

### Step 4: Add the first MLS

Adding an MLS uses the `/mls-setup` skill that comes with reso_cli. The skill, and the safeguards that keep Claude from reading saved MLS credentials, load only in a Claude Code session **started in the reso_cli folder**.

- **If this session was started in `~/reso_cli`** (the working directory is that folder and `/mls-setup` is available), run the mls-setup skill now.
- **Otherwise**, don't ask for MLS credentials here. Tell the person to start a new Claude Code session in the reso_cli folder and type `/mls-setup` there:
  - **Claude desktop app:** start a new session in the Code tab, choose the `reso_cli` folder in their home folder, and type `/mls-setup`.
  - **Terminal:** `cd ~/reso_cli && claude`, then type `/mls-setup`.

  If they paste credentials here anyway, don't use them or repeat them. Point them to the new session.

`/mls-setup` asks for the MLS's connection details, saves them, and tests the connection.

### Step 5: Wrap up

Tell the person, briefly:

- reso_cli is in `~/reso_cli`, and Claude Code sessions started there can search their MLS (for example, "show me active listings in Austin under $500k").
- `./reso_cli doctor`, run from that folder, checks the setup at any time. Without `--offline`, it also tests each MLS connection.
- To update later, type `/mls-update` (or ask "update my MLS app") in a session started in that folder. From a terminal: `~/reso_cli/reso_cli update`.
