---
name: mls-debug
description: Turn reso_cli's debug mode on or off, or say whether it's on. In debug mode every MLS command also shows a report with each request's URL, status, round-trip time, records returned and size, plus an estimate of the tokens the output adds to the conversation. Use for "/mls-debug on", "/mls-debug off", "turn debug on", "turn off debug mode", "is debug on?", "show me the queries you're sending".
argument-hint: "on | off | status"
allowed-tools: Bash(./reso_cli debug), Bash(./reso_cli debug *)
---

# MLS Debug Skill

Switch reso_cli's debug mode. It is off by default, and the setting is remembered between sessions until it is turned off.

## Step 1: Work out what the user wants

From the skill argument or their message: **on**, **off**, or **status** (no argument, or "is debug on?").

## Step 2: Run the command

```bash
./reso_cli debug on      # or: off, status
```

It prints `{"debug": true}` or `{"debug": false}`. If it also shows `overridden_by: RESO_CLI_DEBUG`, an environment variable is forcing the setting; say so.

## Step 3: Tell the user

- **On:** say debug mode is on, and that from now on every MLS query will be followed by a debug report: a table of each request's status, round trip in milliseconds, records returned and response size, an estimate of the tokens the result adds to the conversation, and each URL sent, in readable form.
- **Off:** say debug mode is off.
- **Status:** say whether it is on.

How the debug report is shown is described in the `/mls` skill, under **Debug mode**.
