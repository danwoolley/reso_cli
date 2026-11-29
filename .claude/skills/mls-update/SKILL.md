---
name: mls-update
description: Update reso_cli (the MLS app) to the latest version, install anything new it needs, check the setup, and summarize what changed in plain words. Use for "/mls-update", "update my mls app", "update reso_cli", "get the latest version", "is there a newer version?", "what's new in reso_cli?".
allowed-tools: Bash(./reso_cli update), Bash(./reso_cli doctor), Bash(./reso_cli doctor *), Bash(git diff *), Bash(git status *)
---

# MLS Update Skill

Brings this copy of reso_cli up to date. The person may not be technical, so keep the summary short and in plain words.

## Step 1: Update

Run `./reso_cli update`. It:

1. Stops with a message, changing nothing, if any of reso_cli's files have local edits (see Step 3).
2. Downloads the latest version with `git pull`, and lists each change by its commit message.
3. If the README changed, prints a line like `The README changed. To see how: git diff <OLD> <NEW> -- README.md`.
4. Installs any new or updated Ruby gems.
5. Runs `./reso_cli doctor --offline` from the new version.

If it says **already up to date**, tell the person that, mention any ✗ lines from the doctor output, and stop.

## Step 2: Summarize what's new

If the README changed, run the `git diff` command the update printed, exactly as printed. Read the diff and pick out what matters to the person: new things they can ask for, changed commands or setup steps, and anything they need to do. Use the commit list for anything the README doesn't cover.

Write a short summary, for example:

> reso_cli is up to date. What's new:
> - You can now ask for … (for example, "…").
> - `…` was renamed to `…`.

Leave out internal changes (tests, refactoring, CI) unless they affect the person. Don't paste the raw diff or commit list.

Then:

- If the doctor output has **✗** lines, help fix them. The **→** lines under each one say how.
- If any files under `.claude/skills/` changed (`git diff --stat <OLD> <NEW> -- .claude/skills`), suggest starting a new Claude Code session in this folder, so the updated skills are sure to load.

## Step 3: If the update stopped because of local changes

The update lists the edited files. Don't discard anything without asking. Explain in plain words that some of reso_cli's own files were edited on this computer, and that updating could overwrite those edits. Then offer the choices:

- **Keep the edits and update anyway:** run `git stash`, then `./reso_cli update`, then `git stash pop` to put the edits back. If `git stash pop` reports a conflict, stop and explain it.
- **Throw the edits away:** only if the person says so clearly. Run `git checkout -- <the files listed>`, then `./reso_cli update`.
- **Leave it for now.**

## Other problems

- **"wasn't downloaded with git"**: this copy can't update itself. Suggest a fresh copy: `git clone https://github.com/danwoolley/reso_cli.git`. MLS connections are stored outside the repo, in `~/.config/reso_cli`, so they carry over.
- **"Couldn't download the update"**: usually a network problem. Show git's message in plain words and suggest trying again.
