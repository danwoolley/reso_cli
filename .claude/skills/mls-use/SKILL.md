---
name: mls-use
description: List, check, switch or remove the user's configured MLS connections in reso_cli. Use for requests like "switch to CRMLS", "use my other MLS", "which MLS am I using?", "what MLSs do I have set up?", "are all my MLSs working?", "when does my token expire?", "rename CRMLS", "remove ACTRIS", or to add, show, check or remove an MLS's standing filters (e.g. "only show CRMLS listings from cdl-crmls-bo"). To add an MLS or replace its credentials, use mls-setup instead.
argument-hint: "[MLS name] | list | check | remove [MLS name]"
allowed-tools: Bash(./reso_cli mls), Bash(./reso_cli use *), Bash(./reso_cli remove *), Bash(./reso_cli rename *), Bash(./reso_cli test), Bash(./reso_cli test --all), Bash(./reso_cli filter *)
---

# MLS Use Skill

Manage which MLS `reso_cli` queries: list the configured MLSs, switch the active one, or remove one. MLS connections are added with `/mls-setup`. Never read the config file directly, because it contains credentials. Use only the CLI commands below.

## Step 1: List the configured MLSs

```bash
./reso_cli mls
```

This prints each MLS's `name`, `endpoint`, `auth` type, and whether it is `active`. For bearer tokens that carry an expiry date, it also shows `token_expires`, `token_expired` and `token_expires_in`. It never shows credentials. If the list is empty, tell the user to run `/mls-setup` and stop.

## Step 2: Work out what the user wants

From the skill argument or their message:

- **List / "which one am I using?"**: show the MLSs as a short table (name, endpoint, auth type, standing filters if any, and token expiry when known) and say which one is active. Flag tokens that have expired or expire within a day. Stop there, unless they also asked to switch.
- **Check / "are my MLSs working?"**: run `./reso_cli test --all`. It makes a live request to every MLS, prints one result each (`ok`, plus an `error` when one fails), and exits non-zero if any failed. Show a table with ✅/❌ and, for each failure, the fix in plain words: rejected credentials or an expired token means replace them with `/mls-setup`; "could not connect" means check the URL or network, or ask the MLS to approve the user's IP address.
- **Remove** (e.g. "remove ACTRIS", `/mls-use remove ACTRIS`): go to **Remove an MLS**.
- **Rename** (e.g. "rename CRMLS to trestle-crmls"): run `./reso_cli rename "<OLD>" "<NEW>"`. Only the name changes; the endpoint, credentials, filters and active status stay the same.
- **Standing filters** (e.g. "only show CRMLS listings on CDL", "add a filter to cdl-crmls-bo", "what filters does it have?", "remove that filter"): go to **Standing filters**.
- **Switch**, either with a name (e.g. `/mls-use CRMLS`, "switch to crmls") or with no argument at all: go to **Switch MLS**.

## Switch MLS

1. **Choose the MLS.**
   - If the user gave a name, match it against the listed names. Matching is case-insensitive, and a clear partial match is fine, e.g. `crm` matches `CRMLS`. If more than one name matches, or none does, ask using the list below.
   - Otherwise, ask the user to pick one, using AskUserQuestion with one option per MLS. Each option's label is the MLS name, and its description is the endpoint, plus "(currently active)" for the active one. AskUserQuestion allows at most 4 options. If there are more than 4 MLSs, show them as a numbered list in your message and ask the user to reply with a name or number.
   - If the chosen MLS is already active, say so and stop.
2. **Switch:** `./reso_cli use "<NAME>"`
3. **Confirm the connection:** run `./reso_cli test`, which makes a real, authenticated request. If it succeeds, tell the user which MLS is now active, along with its endpoint. If it fails, explain the error in plain words and suggest running `/mls-setup` to replace that MLS's credentials. Expired bearer tokens are a common cause.

MLS-specific quirks in the `/mls` skill (e.g., the CRMLS notes) apply based on the active endpoint.

## Remove an MLS

1. **Match the name** the same way as for switching. If it's unclear which MLS they mean, ask.
2. **Confirm first.** Removing deletes that MLS's saved credentials and standing filters, its cached metadata (unless another MLS with the same credentials uses it) and its cached comps pages. Getting it back means entering the credentials again with `/mls-setup`. Ask, e.g. with AskUserQuestion: "Remove <NAME> (<endpoint>)? Its saved credentials will be deleted." Only continue if they confirm.
3. **Remove:** `./reso_cli remove "<NAME>"`. The output shows the new active MLS, if any, and under `cleaned_up` how many cached metadata files and comps pages were deleted. Metadata files no MLS uses any more, including any left by older versions of reso_cli, are deleted too.
4. **Report:** say which MLS was removed and what was cleaned up. If it was the active one, say which MLS is active now, or that none are left and they can add one with `/mls-setup`. Mention that details and photo pages, and MLS comparison reports, are kept, because they aren't named after one MLS (or are reports the user may still need).

## Standing filters

An MLS can have **standing filters**: OData `$filter` expressions that reso_cli ANDs into **every** query it sends to that MLS. A common one is limiting a nationwide feed to one source MLS, e.g. `OriginatingSystemName eq 'CRMLS'`. A filter is only sent to resources that have all the fields it names, so a Property filter never breaks a query to a resource without those fields. Filters are kept when credentials are replaced (`add --replace`) or the MLS is renamed.

All of these take `--mls NAME`; without it they work on the active MLS.

- **Show**: `./reso_cli filter list`. The numbers it shows are what `remove` takes.
- **Add**: `./reso_cli filter add "<EXPR>"`. Before saving, it checks the filter:
  1. against the metadata: every field must exist (it fixes field-name case, and suggests close names for typos), and an enum value must be one of the field's values (a display name like `'Active Under Contract'` is changed to the value the MLS expects);
  2. against the live feed: it counts Property listings without filters, with the current ones, and with the new one. A filter the MLS rejects, or one that matches no listings, isn't saved.

  Tell the user what changed (`changed_from`, `notes`), the listing counts (e.g. "6,457,150 listings in the feed, 1,974,243 with this filter"), and which resources it applies to (`applies_to`).
- **Help choosing a value**: if the user doesn't know the exact value (e.g. how the feed spells their MLS's name), run `./reso_cli filter values <FIELD>` first. It shows an enum's allowed values and the values found in a sample of listings (`--sample N`, default 1000). A sample of a nationwide feed may show only one or two sources, so a value missing from it can still exist; say so.
- **Remove**: `./reso_cli filter remove <NUMBER>` (or the exact expression). **Remove all**: `./reso_cli filter clear`. Confirm with the user before clearing more than one.
- **Re-check**: `./reso_cli filter test` re-runs every saved filter against the live feed, one at a time and all together, and exits non-zero if any fails.

Build the expression from the user's plain request; don't ask them to write OData. Combine conditions on different fields as separate filters (they're ANDed). Use one filter with `or` for "this or that" on the same field, e.g. `OriginatingSystemName eq 'CRMLS' or OriginatingSystemName eq 'SANDICOR'`.

**When a check fails**, explain it in plain words:
- `has no field named X. Did you mean …?`: offer the suggestion.
- `isn't a value of X`: offer the suggestion, or show the choices from `filter values`.
- `The MLS rejected the filter: HTTP 403 …`: the MLS refused this value for these credentials. On aggregated feeds like CDL, `unauthorised OSN provided in filter` means the account isn't licensed for that source MLS's data; the user needs to ask the data provider to grant access. Don't retry with `--force`.
- `matches no listings`: the value is probably spelled differently; the error lists values seen in a sample. `--force` saves it anyway, but only use it if the user insists.
