# Claude Code: read replies aloud on Ubuntu

When Claude Code finishes a reply, your machine speaks the reply out loud. You can work in another tab and still hear the result.

Speech is off by default. Type `/read-aloud` in a Claude Code session to turn it on for that session only.

## How it works

The installer registers two [hooks](https://code.claude.com/docs/en/hooks) and one command. All of them use [`speak-reply.sh`](speak-reply.sh):

- **Stop hook.** Claude Code runs it each time Claude finishes a turn. If speech is on for that session, the hook takes the final text of the turn (`last_assistant_message`), removes code blocks and markdown symbols, and sends the text to a text-to-speech (TTS) engine in the background. Claude Code does not wait for the speech to finish.
- **`/read-aloud` command.** The skill in [`skills/read-aloud/`](skills/read-aloud/SKILL.md) defines the command.
- **`UserPromptExpansion` hook.** When you type `/read-aloud`, this hook turns speech on or off for the session and shows you the result. It then blocks the command, so nothing goes to Claude.

## Choose an engine

| Engine | Voice quality | Delay before speech | Install size |
| --- | --- | --- | --- |
| `espeak-ng` | Robotic | None | Small (apt package) |
| `piper` | Natural | About 1 to 2 seconds | About 100 MB with one voice |

The delays were measured on a laptop with an Intel Core i7-1185G7 CPU and no GPU. With `piper`, the script makes the full audio file before it plays anything, so a longer reply has a longer delay.

Use `piper` for daily use. Use `espeak-ng` if you want no setup beyond one apt package.

## Requirements

- Ubuntu with a working audio output and `aplay` (from `alsa-utils`). Use headphones if other people can hear your speakers.
- `jq` and `setsid` (from `util-linux`). `espeak-ng` for the `espeak-ng` engine.
- [uv](https://docs.astral.sh/uv/getting-started/installation/), for `piper` only.
- A Claude Code version that sends `last_assistant_message` to Stop hooks and supports `UserPromptExpansion` hooks.
- Your organization must not set `allowManagedHooksOnly` or `disableAllHooks` in managed settings. These settings block user hooks.

## Install

Run [`install.sh`](install.sh) from this directory with the engine and the voice:

```bash
./install.sh piper en_US-amy-medium
```

Options:

| Option | Use |
| --- | --- |
| `ENGINE` | `espeak-ng` or `piper` |
| `VOICE` | A voice for that engine. Piper: see the [voice samples](https://rhasspy.github.io/piper-samples/). espeak-ng: run `espeak-ng --voices`. |
| `--speed N` | How fast the voice speaks, from `0.5` to `3`. `1` is normal, and `1.5` is 1.5 times faster. The default is `1.5` for Piper, because Piper speaks slowly at normal speed, and `1` for espeak-ng. |
| `-y` | Do not ask questions. Use the default answer for each one. |
| `-h` | Show the usage. |

Other examples:

```bash
./install.sh piper en_US-amy-medium --speed 1.7
./install.sh espeak-ng en-us+f3
./install.sh            # the wizard asks for everything
```

The script does these steps:

1. Installs missing apt packages (`jq`, `alsa-utils`, `espeak-ng`) with `sudo apt-get update` and `sudo apt-get install`. With `-y`, apt does not ask either.
2. Installs the engine if it is not installed. For `piper`, it uses uv.
3. Downloads the voice.
4. Copies or symlinks `speak-reply.sh` to `~/.claude/hooks/`, and the `/read-aloud` skill to `~/.claude/skills/read-aloud/`.
5. Adds the Stop hook and the `UserPromptExpansion` hook to `~/.claude/settings.json`. It keeps your other settings and hooks, including hooks of other tools. It makes one backup, `settings.json.bak`, which each run replaces, so old copies of any tokens in `settings.json` do not pile up.
6. Plays a test sentence.

When the script needs a decision, it asks you. For example:

- Which engine, voice, and speed to use, if you did not give them.
- Whether to run `sudo apt install` for missing packages.
- Whether to install uv with its official installer, if uv is missing. The default answer is no.
- Whether to copy or symlink the files. A symlink follows changes in this directory.
- Whether to replace a file or a hook that is already installed and different.

You can run the script again to change the engine, the voice, or the speed. It skips the steps that are already done. When you do not give `--speed` and the engine does not change, the default is the speed of the read-aloud hook that is already registered. Without `-y`, the script needs a terminal for its questions. If you set `CLAUDE_CONFIG_DIR`, the script uses that directory in place of `~/.claude`.

After the install, run `/hooks` in Claude Code to make sure that the `Stop` and `UserPromptExpansion` hooks are there. Claude Code usually loads hook changes automatically. If they are not there, restart Claude Code.

## Turn speech on or off

Speech is off in every new session. Type `/read-aloud` in a session to turn it on:

| Command | Result |
| --- | --- |
| `/read-aloud` | Turns speech on for this session if it is off, and off if it is on |
| `/read-aloud on` | Turns speech on for this session, and says "Read-aloud is on for this session." |
| `/read-aloud off` | Turns speech off for this session, and stops a reply from this session that is being read |
| `/read-aloud status` | Shows whether speech is on or off for this session |

The arguments can be in any case, so `/read-aloud OFF` also works. The command does not send anything to Claude and does not change `settings.json`. The hook shows the result, such as "Read-aloud is off for this session.".

Each session that you turn on has a file in `~/.local/state/claude-read-aloud/sessions/` (or `$XDG_STATE_HOME/claude-read-aloud/sessions/`). The file name is the session ID. Each time you turn speech on, the hook deletes the files of sessions that have not spoken for 30 days.

From a shell or a keyboard shortcut, use these commands:

| Command | Result |
| --- | --- |
| `~/.claude/hooks/speak-reply.sh --stop` | Stops the reply that is being read. Speech stays on. |
| `~/.claude/hooks/speak-reply.sh --off` | Turns speech off for all sessions, and stops the reply that is being read |
| `~/.claude/hooks/speak-reply.sh --status` | Shows how many session switches are on. A switch can belong to a session that has ended. |

For example, add `--stop` as a custom shortcut in GNOME Settings > Keyboard, to stop a long reply with one key.

## Settings

The installer writes all the variables for your engine at the start of both hook commands in `settings.json`, even the ones at their default values. Claude Code passes its own environment to hooks, so this keeps a variable that is exported in your shell from changing the hook. To change them, run `install.sh` again, or edit both commands in the same way.

| Variable | Default | Use |
| --- | --- | --- |
| `SPEAK_ENGINE` | `espeak-ng` | `espeak-ng` or `piper` |
| `SPEAK_SPEED` | `1.5` for `piper`, `1` for `espeak-ng` | Speed multiplier, from `0.5` to `3` |
| `ESPEAK_VOICE` | espeak-ng default | espeak-ng voice, such as `en-us+f3` |
| `PIPER_VOICE` | `en_US-lessac-medium` | Piper voice name. The voice must be downloaded. |
| `PIPER_DATA_DIR` | `~/.local/share/piper-voices` | Directory with the Piper voice files |
| `PIPER_BIN` | `~/.local/bin/piper` | Path to the `piper` command |

For example: `"command": "SPEAK_ENGINE=piper PIPER_VOICE=en_US-amy-medium SPEAK_SPEED=1.7 ~/.claude/hooks/speak-reply.sh"`. A new Piper voice must be downloaded first. `install.sh piper <voice>` does this.

Each engine uses the speed in a different way, so the same value can sound a little different:

- `espeak-ng`: 170 words per minute times the speed.
- `piper`: `--length-scale` set to 1 divided by the speed. This changes the length of spoken sounds but not the pauses. In testing, `1.5` made a sentence about 1.36 times shorter.

## Manual setup

Use these steps if you want to do the install yourself, or if `install.sh` fails.

### 1. Install the base dependencies

```bash
sudo apt install espeak-ng jq alsa-utils
echo "hello from the terminal" | espeak-ng
```

You should hear "hello from the terminal". If you only use `espeak-ng`, go to step 3.

### 2. Optional: install Piper

> **Note:** do not use `sudo apt install piper`. The Ubuntu `piper` package is a different program that configures gaming mice.

1. Install the [Piper](https://github.com/OHF-Voice/piper1-gpl) command line tool:

   ```bash
   uv tool install piper-tts
   ```

   This puts `piper` in `~/.local/bin`.

2. Download a voice:

   ```bash
   uvx --from piper-tts python -m piper_tts.download_voices en_US-amy-medium --data-dir ~/.local/share/piper-voices
   ```

3. Make sure that Piper works:

   ```bash
   piper --data-dir ~/.local/share/piper-voices -m en_US-amy-medium -f /tmp/piper-test.wav -- 'Piper works.' && aplay /tmp/piper-test.wav
   ```

### 3. Install the files

```bash
mkdir -p ~/.claude/hooks ~/.claude/skills/read-aloud
install -m 755 speak-reply.sh ~/.claude/hooks/speak-reply.sh
install -m 644 skills/read-aloud/SKILL.md ~/.claude/skills/read-aloud/SKILL.md
```

To get updates from this directory automatically, use symlinks instead of `install`.

Test the speech part of the script. Set `SPEAK_ENGINE` to the engine that you want to use:

```bash
echo 'The hook works.' | SPEAK_ENGINE=piper ~/.claude/hooks/speak-reply.sh --speak
```

You should hear "The hook works." This mode runs in the foreground and shows errors.

### 4. Register the hooks

Add both hooks to `~/.claude/settings.json`. If the file does not exist, create it with this content. If it already has a `hooks` key, add the `Stop` and `UserPromptExpansion` entries to it.

Use the same variables at the start of both commands. This example uses Piper:

```json
{
  "hooks": {
    "Stop": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "SPEAK_ENGINE=piper PIPER_VOICE=en_US-amy-medium ~/.claude/hooks/speak-reply.sh"
          }
        ]
      }
    ],
    "UserPromptExpansion": [
      {
        "matcher": "^read-aloud$",
        "hooks": [
          {
            "type": "command",
            "command": "SPEAK_ENGINE=piper PIPER_VOICE=en_US-amy-medium ~/.claude/hooks/speak-reply.sh --command"
          }
        ]
      }
    ]
  }
}
```

Run `/hooks` in Claude Code to make sure that both hooks are there. If they are not there, restart Claude Code.

### 5. Try it

Type `/read-aloud` in Claude Code. You should see and hear "Read-aloud is on for this session.". Then ask something short, such as "say hi". You should hear the reply when Claude finishes.

## Uninstall

1. Delete the `Stop` and `UserPromptExpansion` entries whose command runs `~/.claude/hooks/speak-reply.sh` from `~/.claude/settings.json`.
2. Delete `~/.claude/hooks/speak-reply.sh`, `~/.claude/skills/read-aloud/`, and `~/.local/state/claude-read-aloud/`. If `XDG_RUNTIME_DIR` is not set in your session, also delete `~/.cache/claude-read-aloud/`. Otherwise, its runtime files are removed when you log out.
3. Optional: remove Piper. Run `uv tool uninstall piper-tts` and delete `~/.local/share/piper-voices/`.
4. Optional: delete `~/.claude/settings.json.bak` and `~/.claude/hooks/speak-reply.sh.bak`, if they exist. Older versions of the installer left timestamped backups, `settings.json.bak-<time>`, which can hold old tokens. Delete them too.

## Limits

- **Only the final text is spoken.** Text that Claude writes before a tool call in the same turn is not read.
- **One reading at a time.** A new reply from any session stops the reply that is being read.
- **The setting may not survive `/clear` or `--resume`.** The setting belongs to a session ID. If Claude Code gives the session a new ID, type `/read-aloud` again. This has not been confirmed for each case.
- **Code is skipped.** The script says "code block omitted" in place of each fenced code block, with `` ``` `` or `~~~` fences. A line such as `` ```js``` `` is inline code, not a fence, so the rest of the reply is still read.
- **Some symbols change.** The script removes `*` and `` ` ``, and the `>` and `#` marks at the start of a line. It reads `_` and `|` as spaces, so `snake_case` is read as "snake case".
- **Piper may send telemetry.** The ONNX Runtime library that Piper uses tried to connect to `mobile.events.data.microsoft.com` during testing.
- **Hooks run with your user permissions.** Put only scripts that you trust in `~/.claude/hooks`.

## Troubleshooting

- **You hear nothing after a reply:** type `/read-aloud status`. Speech is off until you turn it on in each session.
- **`/read-aloud` gets an answer from Claude instead of "Read-aloud is on/off for this session":** the `UserPromptExpansion` hook is not registered or not loaded. Run `/hooks` to check, and run `install.sh` again if it is missing.
- **Speech is on, but you hear nothing:** run the step 3 test (`--speak`) to see errors from the engine. If that is silent too, run the engine test from step 1 or 2.
- **`/read-aloud off`, `--off`, or `--stop` says that the reader lock is busy:** another read-aloud process held the lock for more than 5 seconds, so nothing changed. Run the command again. `--off` and `--stop` exit with code 1 in this case.
- **A command says that the runtime directory is not private:** `$XDG_RUNTIME_DIR/claude-read-aloud` (or `~/.cache/claude-read-aloud`) must be a directory that you own, with no group or other write permission. Run `chmod 700` on it, or delete it. Until then, no reply is read, but `/read-aloud off` and `--off` still turn speech off.
- **`/read-aloud on` says that the state directory is not writable:** `~/.local/state/claude-read-aloud/sessions` (or the same path under `$XDG_STATE_HOME`) must be writable by you.
- **`install.sh` says that `hooks` must be an object, or that `hooks.Stop` must be a list:** fix that part of `~/.claude/settings.json`, then run the script again. Claude Code expects the same shape.
- **`install.sh` says "no terminal for the wizard":** run it in a terminal, or add `-y` to use the default answers.
- **`install.sh` says that managed settings block user hooks:** ask your administrator. The hooks cannot run while `allowManagedHooksOnly` or `disableAllHooks` is set.
- **`install.sh` cannot download a Piper voice:** check the voice name and your network, then run the script again.
- **An unknown engine name:** the script prints `speak-reply: unknown SPEAK_ENGINE` and exits with code 1.

## Contributing

See [AGENTS.md](AGENTS.md) for the layout, tests, and conventions. Run `tests/install_test.sh` before you open a pull request.

## License

[Apache-2.0](LICENSE)

---

Co-authored with Claude
