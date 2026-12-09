---
name: read-aloud
description: Turn reading Claude Code replies aloud on or off
disable-model-invocation: true
argument-hint: "[on|off|status]"
model: claude-haiku-4-5-20251001
effort: low
---

The read-aloud hook did not handle this command, so the `UserPromptExpansion` hook for
`read-aloud` is not registered. Tell the user in one sentence to run `install.sh` from the
claude-code-read-aloud repository again and to answer yes to installing the /read-aloud command.
Do nothing else.
