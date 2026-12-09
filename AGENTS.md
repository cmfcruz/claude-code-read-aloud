# Repository Guidelines

This file is guidance for people and agents working on claude-code-read-aloud. It holds what the
code cannot say on its own: invariants, conventions, and deliberate oddities. If it stops matching
the code, decide which one is right and fix the other in the same change.

## Documentation Ownership

Keep the README user-oriented: what the hook does, engines, installation, settings, limits, and
troubleshooting. Put contribution material here and link to it from the README instead of
duplicating it.

## Layout

- `speak-reply.sh` is the Claude Code Stop hook. It reads the hook JSON on stdin, cleans
  `last_assistant_message` for speech, and re-runs itself detached with `--speak` to drive the
  engine. All engine-specific code lives in its `--speak` branch. The same script is the
  `UserPromptExpansion` hook for `/read-aloud` (`--command`) and a small CLI (`--stop`, `--off`,
  `--status`).
- `skills/read-aloud/SKILL.md` defines `/read-aloud`. Its body is only a fallback: when the
  expansion hook is registered, the hook blocks the expansion and the model never sees it.
- `install.sh` installs an engine (espeak-ng or Piper) and a voice, installs the hook script and the
  `/read-aloud` skill (always: speech is off by default, so the command is the only way to turn it
  on), and registers the hooks in `~/.claude/settings.json` (or `$CLAUDE_CONFIG_DIR/settings.json`).
  Every decision goes through the wizard helpers (`ask_yn`, `ask_choice`, `ask_text`), so `-y` can
  answer it. The helpers read the terminal inside `$(...)`, where `die` cannot stop the script, so
  the main code opens `/dev/tty` once before the first question; keep that check in front of any new
  question.
- `tests/install_test.sh` tests both scripts in a temporary `HOME`.

## Commands

There is no build step. From the repository root:

- `tests/install_test.sh` runs the suite. It needs `jq` and `setsid`, but no audio device,
  network, or `sudo`.
- `shellcheck install.sh speak-reply.sh tests/*.sh` lints the scripts.
- `pre-commit install` enables the local hygiene and ShellCheck hooks.

## Style

Bash with `#!/usr/bin/env bash`, two-space indentation, and `snake_case` functions. Uppercase is
for script-level settings and constants. Keep comments to one line unless they explain why the
code protects a contract. `install.sh` runs under `set -euo pipefail`: a pipeline that may match
nothing, such as `grep`, needs `|| true`, or the script exits silently. `speak-reply.sh` does not
use `set -e`, because a hook must stay quiet and fail soft.

## Testing

The suite replaces `espeak-ng` with a stub on `PATH` that records its arguments and stdin. Use the
stub to check what the hook would speak, not real audio. Run every `install.sh` call with
`</dev/null`, because a stub that reads stdin hangs on an open terminal. A fake `piper_tts` package
on `PYTHONPATH`, with a fake voice downloader, covers the Piper install path; real Piper and real
audio still need a test by hand, so say so in the PR. Helpers that read `settings.json` must skip
entries and handlers that are not objects, as the installer does.

## Invariants

**Hook contract.** The Stop hook reads only `session_id` and `last_assistant_message`, with one `jq`
call in `read_fields`, NUL-separated, so the text may hold newlines. It does not check
`stop_hook_active`: it never blocks, so it cannot loop, and when another Stop hook makes Claude
continue, the next Stop carries the final reply, which must be read. It returns at once: the reader
runs in a new session (`setsid`), so its PID is its process group ID, and stopping a reading kills
that whole group, which stops any engine and its player. The reader gets the text on stdin, never as
an argument (arguments are visible to other users and limited to 128 KiB), and each Piper reading
writes its own temporary WAV, which the reader removes when it exits or is stopped.

**Switch.** Speech is off unless the session turned it on. A session is on when the file
`${XDG_STATE_HOME:-~/.local/state}/claude-read-aloud/sessions/<session_id>` exists. The session ID
becomes a path, so `session_file` accepts only `[A-Za-z0-9-]`; keep every path through it. The Stop
hook checks the file early to exit fast, and checks it again under the reader lock just before it
starts the reader. So `/read-aloud off` and `--off` can remove switches first, without the lock, and
then stop the current reading under the lock: no reading can start after the removal. If that stop
fails, speech is still off, and the message says that the reply being read could not be stopped.
Speaking updates the file's time with `touch -c`, which never creates it, so a late reply cannot
bring back a switch that off removed. Turning a session on deletes files older than 30 days. A
switch can outlive its session, so `--status` reports switches, not running sessions. `/read-aloud`
changes the switch inside a hook, not inside the skill: hooks run outside the Claude Code sandbox,
but an injected skill command runs through the Bash tool, which a sandbox can stop from writing the
switch or killing the reader. The hook then blocks the expansion, so the command costs no model
turn. `command_args` arrive as JSON data, so never put them in a shell string. Only a successful
change to on speaks a confirmation.

**Readings.** One reading plays at a time, for all sessions: a new reply stops the current one.
Runtime files live in a private directory, `${XDG_RUNTIME_DIR:-~/.cache}/claude-read-aloud` (mode
700, refused if another user owns it or can write to it), never in a shared `/tmp` path.
`reader.pid` records the reader's PID, its start time from `/proc/<pid>/stat`, and the session that
started it. A stop signals the group only when the start time still matches, so a reused PID is
never signalled; `/read-aloud off` stops only a reading from its own session, while `--stop` and
`--off` stop any. `reader.lock` (`flock`) covers stop, launch, and record update together, and the
launcher keeps it until the new reader leads its own group, so two replies that end at the same time
cannot both play. Nothing that outlives the launch may hold the lock: start the reader with `9>&-`
and feed it with a here-string, not a pipeline, whose writer would inherit the lock and could
deadlock with a reader that takes the lock on exit.

**Settings.** Engine options reach the hook only as environment variables in the hook command
(`SPEAK_ENGINE`, `SPEAK_SPEED`, and the per-engine variables). The installer writes every one of
them, defaults included, because Claude Code passes its own environment to hooks and an exported
variable would otherwise win. The `/read-aloud` hook command is the Stop hook command plus
`--command`, with the matcher `^read-aloud$`. `install.sh` changes only the Stop and
`UserPromptExpansion` entries that hold one of its own handlers: a command that runs the installed
hook path, written as the installer writes it or with `~/` (as in the README's manual setup),
optionally followed by `--command`. A basename match is not enough, because other tools can have a
`speak-reply.sh` too; any other entry, even one without a `hooks` array or with an empty one, stays
exactly as it is. The installer's default speed comes from the registered read-aloud Stop command,
never from another hook, and only when that command uses the same engine. It keeps every other
setting and hook, reads `settings.json` again just before it merges (an engine install can take
minutes), keeps one backup, `settings.json.bak`, replaced on each run so old copies of tokens do not
pile up, and replaces the file atomically: it follows a symlink, writes a temporary file in the same
directory with the same mode, and renames it over the target.

**Speed.** `SPEAK_SPEED` is one multiplier for every engine. Each engine converts it in the hook
(`espeak-ng` words per minute, Piper `--length-scale = 1 / speed`). The range is 0.5 to 3, checked
once at the top of the hook for every mode; `install.sh` runs the same check through `speak-reply.sh
--check`, so never copy the range into the installer. The default is 1.5 for Piper and 1 for
espeak-ng. Only the hook holds that default; `install.sh` asks for it with `speak-reply.sh
--default-speed`.

**Piper detection.** A `piper` command counts only if its Python can import `piper_tts`. This
rejects the unrelated Ubuntu `piper` package, a gaming mouse tool.

## Commits & Pull Requests

Use Conventional Commit subjects (`feat: add ...`, `fix: handle ...`, `docs: clarify ...`);
`feat!:` or a `BREAKING CHANGE:` footer for incompatible changes. Target `main` with a concise
problem/solution description and verification commands. Keep PRs scoped, with tests and
ShellCheck passing.

Release Please automates versioning: merging `feat:` or `fix:` to `main` opens a release PR that
bumps `version.txt` and the changelog; merging that PR tags and releases.
