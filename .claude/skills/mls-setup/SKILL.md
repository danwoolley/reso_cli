---
name: mls-setup
description: Add a new MLS RESO Web API connection (name, endpoint, credentials) to reso_cli, from connection details the user pastes (or a Postman collection), and handle first-time setup. Use when the user wants to add, connect or set up an MLS ("add another MLS", "connect to Bright MLS", "here are my MLS API credentials"), or replace an existing MLS's credentials, e.g. an expired token.
allowed-tools: Bash(./reso_cli help), Bash(./reso_cli setup), Bash(./reso_cli doctor), Bash(./reso_cli doctor *), Bash(./reso_cli mls), Bash(./reso_cli add *), Bash(./reso_cli postman *), Bash(./reso_cli test), Bash(./reso_cli use *), Bash(./reso_cli remove *), Bash(./reso_cli filter *), Bash(./reso_cli feedback), Bash(./reso_cli feedback *)
---

# MLS Setup Skill

Each run adds **one MLS connection** to reso_cli and makes it the active one. Connections are saved by `./reso_cli add` in `~/.config/reso_cli/mls.yml`, outside the repo, with private file permissions.

The person may not be technical. Keep it friendly: ask one short question at a time, accept answers in whatever form they come (a pasted email from the MLS is fine), and never ask them to edit YAML or files.

## Rules for credentials

- **Never read or edit the config file directly.** Use only the `./reso_cli` commands listed in this skill.
- **Never repeat a secret, token or password back** in your replies, not even partly. Refer to them as "your client secret", "your token", and so on.
- Pasting connection details into the chat is the normal path and is fine. If the user happens to have a Postman collection, `./reso_cli add --from-postman` copies the credentials straight from the file, so the secrets never appear in the conversation.

## Step 0: Make sure reso_cli can run

Run `./reso_cli doctor --offline`. It checks everything reso_cli needs and marks each problem with ✗, followed by → lines that say how to fix it. Lines marked ! are only notes (for example "none yet" for MLS connections, which is expected the first time). If there are no ✗ lines, go to Step 1. Otherwise, fix each ✗ with the user, in plain words:

- **Ruby** ("needs Ruby 3.3 or newer"):
  - **macOS**: run `brew --version` to check for Homebrew. If it's installed, ask the user whether you may run `brew install ruby`, and run it if they agree. They don't need to change their PATH, because `./reso_cli` finds Homebrew's Ruby automatically. If Homebrew isn't installed, ask the user to install it from https://brew.sh. Its installer asks for their Mac password, so they must run it themselves in Terminal. Then continue with `brew install ruby`.
  - **Linux**: on Debian 13 or Ubuntu 24.10 and later, ask the user to run `sudo apt install ruby-full`, or their distribution's equivalent. It needs their password. Older releases, such as Ubuntu 24.04, package a Ruby older than 3.3, so point the user to a version manager such as rbenv or mise (https://www.ruby-lang.org/en/documentation/installation/) instead.
  - **Windows**: reso_cli needs WSL (Windows Subsystem for Linux). Point the user to the README.
- **Bundler** ("not installed"): ask whether you may run `gem install bundler`.
- **Ruby gems** ("not installed (or out of date)"): run `./reso_cli setup`. It installs the gems using the right Ruby.
- **Anything else**: follow its → lines.

Then run `./reso_cli doctor --offline` again, and continue once it shows no ✗ lines.

## Step 1: See what's already set up

Run `./reso_cli mls` and note the existing names, so you can avoid duplicates.

## Step 2: Get the connection details

Start with the common case. Ask:

"Please paste the connection details your MLS or data vendor sent you: the **API URL**, plus either an **access token** or a **client ID and client secret**. Pasting the whole email is fine. (If they sent a **Postman collection** file instead, just tell me where it is.)"

If the user says they have a Postman collection, or gives a `.json` file path, follow **Path B**. Otherwise follow **Path A**.

### Path A: Pasted or typed details (default)

If the user pastes a whole email or note, pick the values out of it yourself, and only ask about anything missing, one question at a time.

1. **API endpoint URL**: the OData service root, e.g. `https://api.example.com/odata`. If they give a request URL like `https://api.example.com/odata/Property?$top=10`, use the part through `/odata`.
2. **Name** (Step 3).
3. **Credentials**, in one of two kinds. Work out which from what they pasted, and ask only if it's unclear:
   - **Bearer token**: a single long access token.
   - **OAuth2 client credentials**: a token URL, client ID and client secret, plus a scope if the MLS specified one. Leave the scope out if none was given; most servers want none.

Then run one of these:

```bash
./reso_cli add "<NAME>" --endpoint "<URL>" --token "<TOKEN>"
./reso_cli add "<NAME>" --endpoint "<URL>" --token-url "<TOKEN URL>" --client-id "<ID>" --client-secret "<SECRET>" [--scope "<SCOPE>"]
```

### Path B: Postman collection

1. Ask for the file's location if they didn't give it. Expand `~` and turn any relative path into an absolute one.
2. Run `./reso_cli postman "<ABSOLUTE PATH>"`. It lists each usable auth setup in the collection, with its token URL, client ID, scope and the OData endpoints its requests use. It never shows secrets.
3. If there's more than one usable auth setup, ask the user which one to use, using AskUserQuestion with one option per auth. Explain the differences in plain words when the names hint at them (e.g. "IDX & VOW" is public listing data; "BO" is the back-office feed).
4. Ask for a name (see Step 3), then run:
   ```bash
   ./reso_cli add "<NAME>" --from-postman "<ABSOLUTE PATH>" --postman-auth "<AUTH NAME>"
   ```
   The endpoint is taken from the collection. If the collection listed no endpoint, ask for it and add `--endpoint "<URL>"`.

## Step 3: Choose a name

Suggest a short name based on the MLS or the endpoint's host (e.g. `CRMLS`, `ACTRIS`, `Bright`), and let the user accept it or type their own.

If the name already exists (`./reso_cli add` reports it), ask whether to **replace** that connection (re-run with `--replace`) or use a different name.

## Step 4: Test the connection

Run `./reso_cli test`. It makes a real, authenticated request to the new (now active) MLS.

- **Success**: tell the user that `<NAME>` is set up and active, and how many resources it has (e.g. Property, Member, Office). Then go to Step 5.
- **Failure**: explain the error in plain words and suggest a fix:
  - `Access denied: invalid_client` / `invalid_scope` / `unauthorized`, or HTTP 401/403: a credential or scope problem. Double-check the values with the user, or ask the MLS which scope to use. To fix it, re-run the `add` command with `--replace`.
  - `Could not connect`: the URL may be wrong, or the network may be blocking it. Some MLSs only allow approved IP addresses.
  - `Received 404`: the endpoint URL is probably missing or has an extra path segment.
- If the user gives up on this MLS, offer to remove it with `./reso_cli remove "<NAME>"`.

## Step 5: Optional standing filters

Some feeds carry more than the user wants, most often a **nationwide or multi-MLS feed** (e.g. CDL, or a Bridge or Trestle dataset covering several MLSs). reso_cli can add **standing filters** that go into every query to this MLS, e.g. `OriginatingSystemName eq 'CRMLS'` to see only one MLS's listings.

Ask once: "Should every search on <NAME> be limited in some way, for example to listings from just one MLS? (Most people say no.)" If they say no, mention that they can now ask questions like "show me active listings in <city>", and switch MLSs any time with `/mls-use`. Then go to Step 6.

If yes, turn their answer into an OData expression (don't ask them to write it), and if you're unsure of the exact value run `./reso_cli filter values <FIELD>` to see the values in use. Then:

```bash
./reso_cli filter add "<EXPR>" --mls "<NAME>"
```

It checks the filter against the metadata and the live feed before saving it, and reports the listing counts with and without it. Follow **Standing filters** in the `/mls-use` skill for explaining the result or a failure. The same command adds filters to an MLS later; `add` also takes `--filter "<EXPR>"` (repeatable), but adding them after the connection test gives clearer errors.

When **replacing** an MLS's credentials (`--replace`), its standing filters are kept, so don't add them again.

## Step 6: Offer to let the author know (once)

reso_cli runs only on the user's computer, so its author can't tell who uses it. After the first MLS that works, offer once to star the repo on GitHub or add the MLS to a public list. Skip this step if the connection test didn't pass.

Run `./reso_cli feedback status`. If `offer` is false, skip this step. It's false once the user has been asked, whatever they answered.

Otherwise, ask with AskUserQuestion (header "Feedback"): "reso_cli is working! It's free and runs only on your computer, so its author can't see who uses it. Would you like to let them know?" Options:

- **Star it on GitHub**: a quick thumbs-up.
- **Add my MLS to the list**: a short public comment on the "MLSs where this is working" discussion.
- **Both**
- **No thanks**

Whatever they pick, finish by running `./reso_cli feedback done`, so they're never asked again. Don't ask a second time, and don't push.

**Star:** run `./reso_cli feedback star`.
- `"starred": true`: thank them.
- Otherwise the repo page was opened in their browser. Tell them what `next` says: click ★ Star, signing in to GitHub first if needed. If `opened` is false, give them the `url` to open.

**Comment:**
1. Draft a short comment and let them change it. Ask, in one question, what they'd like to include. Everything is optional:
   - Which MLS. Suggest its real name, and the data vendor if you know it from setup (e.g. "CRMLS, via Trestle"), not necessarily the name they gave it in reso_cli.
   - Their name or initials.
   - Their area or company.

   Never include the endpoint URL, credentials, or anything else from the setup beyond what they agree to. A draft looks like: `✅ Working with **CRMLS** (via Trestle). Jane D., Orange County`.
2. Show the exact text and say plainly that it will be **public**, under their GitHub account. Post it only after they say yes.
3. Run `./reso_cli feedback comment "<TEXT>"`, passing the text as one argument.
   - `"posted": true`: thank them and give them the `url`.
   - Otherwise the comment was copied to their clipboard (`copied_to_clipboard`) and the discussion page was opened. Tell them what `next` says. If `copied_to_clipboard` is false, show the text so they can copy it. If `opened` is false, give them the `url`.

If they ask later ("star reso_cli", "how do I give feedback?"), run the same commands. The user can turn the offer back on with `./reso_cli feedback on`.
