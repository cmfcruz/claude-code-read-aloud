#!/usr/bin/env bash
# Tests install.sh and speak-reply.sh in a temporary HOME.
# A stub espeak-ng records what the hook would speak, so the test needs no audio device,
# no network, and no sudo. Requires jq and setsid.

set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

export HOME=$WORK/home XDG_RUNTIME_DIR=$WORK/run XDG_STATE_HOME=$WORK/state
unset CLAUDE_CONFIG_DIR
mkdir -p "$HOME/.claude" "$XDG_RUNTIME_DIR" "$WORK/bin"
SETTINGS=$HOME/.claude/settings.json
HOOK=$HOME/.claude/hooks/speak-reply.sh
SKILL=$HOME/.claude/skills/read-aloud/SKILL.md
SESSIONS_DIR=$XDG_STATE_HOME/claude-read-aloud/sessions
SPOKEN=$WORK/spoken
PLAYED=$WORK/played
RUN_DIR=$XDG_RUNTIME_DIR/claude-read-aloud

# Stub: records its arguments and stdin in SPOKEN, and appends each reading to PLAYED.
# STUB_SLEEP delays it, to test that a new reply stops it.
cat >"$WORK/bin/espeak-ng" <<EOF
#!/usr/bin/env bash
sleep "\${STUB_SLEEP:-0}"
text=\$(cat)
printf '%s\n' "\$text" >>"$PLAYED"
printf 'ARGS: %s\n%s\n' "\$*" "\$text" >"$SPOKEN"
EOF
chmod +x "$WORK/bin/espeak-ng"
printf '#!/usr/bin/env bash\nexit 0\n' >"$WORK/bin/aplay"
chmod +x "$WORK/bin/aplay"
export PATH=$WORK/bin:$PATH

FAILED=0
check() {
  local label=$1
  shift
  if "$@"; then
    echo "ok   - $label"
  else
    echo "FAIL - $label"
    FAILED=1
  fi
}

stop_commands() { jq -r '.hooks.Stop[] | objects | .hooks? // [] | .[] | objects | .command' "$SETTINGS"; }
expansion_hook() { jq -c '.hooks.UserPromptExpansion[]? | select(.matcher == "^read-aloud$") | .hooks? // [] | .[] | objects | .command' "$SETTINGS"; }
# shellcheck disable=SC2329 # called through check
has_backup() { [ -f "$SETTINGS.bak" ]; }
switches_on() { "$HOOK" --status | grep -o 'on: [0-9]*' | cut -d' ' -f2; }
reader_count() { jq '[.hooks.Stop[] | objects | .hooks? // [] | .[] | objects | select((.command // "") | test("speak-reply"))] | length' "$SETTINGS"; }

# Waits for the detached reader to write the spoken text
wait_spoken() {
  local _
  for _ in $(seq 50); do
    [ -s "$SPOKEN" ] && return 0
    sleep 0.1
  done
  return 1
}

# --- install.sh ---

cat >"$SETTINGS" <<'EOF'
{
  "permissions": { "allow": ["Bash(ls:*)"] },
  "hooks": { "Stop": [ { "hooks": [ { "type": "command", "command": "notify-send done" } ] } ] }
}
EOF

"$ROOT/install.sh" -y espeak-ng </dev/null >"$WORK/install1.log" 2>&1
check "install exits 0" [ $? -eq 0 ]
check "install registers the default espeak-ng hook with every setting" \
  grep -qxF "SPEAK_ENGINE=espeak-ng ESPEAK_VOICE='' SPEAK_SPEED=1 $HOOK" <(stop_commands)
check "install keeps other settings" \
  [ "$(jq -c '.permissions.allow' "$SETTINGS")" = '["Bash(ls:*)"]' ]
check "install keeps other Stop hooks" grep -qxF "notify-send done" <(stop_commands)
check "install copies the hook script" cmp -s "$ROOT/speak-reply.sh" "$HOOK"
check "install backs up the settings file" has_backup
check "install shows no error for the missing reader record" bash -c "! grep -q 'No such file' '$WORK/install1.log'"
check "install installs the /read-aloud skill" cmp -s "$ROOT/skills/read-aloud/SKILL.md" "$SKILL"
check "install registers the /read-aloud expansion hook" \
  [ "$(expansion_hook)" = "\"SPEAK_ENGINE=espeak-ng ESPEAK_VOICE='' SPEAK_SPEED=1 $HOOK --command\"" ]

"$ROOT/install.sh" -y espeak-ng en-us --speed 1.5 </dev/null >"$WORK/install2.log" 2>&1
check "a second install replaces the hook instead of adding one" [ "$(reader_count)" -eq 1 ]
check "install sets the voice and the speed" \
  grep -qxF "SPEAK_ENGINE=espeak-ng ESPEAK_VOICE=en-us SPEAK_SPEED=1.5 $HOOK" <(stop_commands)
check "the /read-aloud hook gets the same settings" \
  [ "$(expansion_hook)" = "\"SPEAK_ENGINE=espeak-ng ESPEAK_VOICE=en-us SPEAK_SPEED=1.5 $HOOK --command\"" ]
check "a second install keeps one /read-aloud expansion hook" [ "$(expansion_hook | wc -l)" -eq 1 ]

"$ROOT/install.sh" -y espeak-ng en-us </dev/null >"$WORK/install3.log" 2>&1
check "install keeps the registered speed when --speed is not given" \
  grep -q "SPEAK_SPEED=1.5" <(stop_commands)
check "install does not rewrite a hook that is already registered" \
  grep -q "already registered" "$WORK/install3.log"

jq '.hooks.UserPromptExpansion[0].matcher = "^other$"' "$SETTINGS" >"$WORK/s.json" && cat "$WORK/s.json" >"$SETTINGS"
"$ROOT/install.sh" -y espeak-ng en-us </dev/null >"$WORK/install3b.log" 2>&1
check "install repairs a changed /read-aloud matcher" \
  bash -c "! grep -qF 'The hooks are already registered.' '$WORK/install3b.log' && [ \"\$(jq -r '.hooks.UserPromptExpansion[0].matcher' '$SETTINGS')\" = '^read-aloud\$' ]"

"$ROOT/install.sh" -y espeak-ng --speed 5 </dev/null >"$WORK/install4.log" 2>&1
check "install rejects a speed above 3" [ $? -ne 0 ]
"$ROOT/install.sh" -y nope </dev/null >"$WORK/install5.log" 2>&1
check "install rejects an unknown engine" [ $? -ne 0 ]
"$ROOT/install.sh" -y kokoro </dev/null >"$WORK/install-kokoro.log" 2>&1
check "install no longer offers kokoro" [ $? -ne 0 ]
check "install keeps one settings backup, not one per run" \
  bash -c "[ -f '$SETTINGS.bak' ] && ! compgen -G '$SETTINGS.bak-*' >/dev/null"

# A hook from another tool with its own speak-reply.sh is not ours, and stays
jq '.hooks.Stop += [{"hooks": [{"type": "command", "command": "SPEAK_SPEED=3 /opt/other/speak-reply.sh"}]}]' \
  "$SETTINGS" >"$WORK/s.json" && cat "$WORK/s.json" >"$SETTINGS"
"$ROOT/install.sh" -y espeak-ng en-us </dev/null >"$WORK/install-other.log" 2>&1
check "install keeps another tool's speak-reply.sh hook" grep -qxF "SPEAK_SPEED=3 /opt/other/speak-reply.sh" <(stop_commands)
check "install does not take its speed from another tool's hook" bash -c "! grep -q 'SPEAK_SPEED=3 .*$HOOK' <(jq -r '.hooks.Stop[] | objects | .hooks? // [] | .[] | objects | .command' '$SETTINGS')"

# A handler that is a plain string is skipped, and a hooks list of the wrong type is explained
jq '.hooks.Stop += [{"hooks": ["echo hi"]}]' "$SETTINGS" >"$WORK/s.json" && cat "$WORK/s.json" >"$SETTINGS"
"$ROOT/install.sh" -y espeak-ng en-us --speed 1.1 </dev/null >"$WORK/install-string.log" 2>&1
check "install accepts a handler that is a plain string" [ $? -eq 0 ]
check "install keeps a handler that is a plain string" \
  [ "$(jq '[.hooks.Stop[] | select(.hooks == ["echo hi"])] | length' "$SETTINGS")" -eq 1 ]
cp "$SETTINGS" "$WORK/settings.good"
jq '.hooks.Stop = {}' "$WORK/settings.good" >"$SETTINGS"
"$ROOT/install.sh" -y espeak-ng en-us </dev/null >"$WORK/install-shape.log" 2>&1
check "install explains hooks of the wrong shape" grep -q "must be lists" "$WORK/install-shape.log"
cp "$WORK/settings.good" "$SETTINGS"

cp "$SETTINGS" "$WORK/settings.saved"
: >"$SETTINGS"
"$ROOT/install.sh" -y espeak-ng </dev/null >"$WORK/install6.log" 2>&1
check "install treats an empty settings file as no settings" [ $? -eq 0 ]
check "install registers both hooks in an empty settings file" \
  bash -c "[ \"\$(jq '[.hooks.Stop[], .hooks.UserPromptExpansion[]] | length' '$SETTINGS')\" -eq 2 ]"

echo '[]' >"$SETTINGS"
"$ROOT/install.sh" -y espeak-ng </dev/null >"$WORK/install7.log" 2>&1
check "install rejects settings that are not a JSON object" [ $? -ne 0 ]
check "install leaves rejected settings unchanged" [ "$(cat "$SETTINGS")" = "[]" ]
cp "$WORK/settings.saved" "$SETTINGS"

# --- Review fixes in install.sh ---

# Without a terminal, the wizard must stop instead of taking every default
cp "$SETTINGS" "$WORK/settings.before"
setsid -w "$ROOT/install.sh" espeak-ng </dev/null >"$WORK/install-notty.log" 2>&1
check "install without -y and without a terminal stops" [ $? -ne 0 ]
check "install says that it needs a terminal" grep -q "no terminal" "$WORK/install-notty.log"
check "install without a terminal changes nothing" cmp -s "$WORK/settings.before" "$SETTINGS"

# Entries without a read-aloud handler stay as they are, even unusual ones
jq '.hooks.Stop = [{"matcher": ""}] + .hooks.Stop | .hooks.UserPromptExpansion = [{"hooks": []}] + .hooks.UserPromptExpansion' \
  "$SETTINGS" >"$WORK/s.json" && cat "$WORK/s.json" >"$SETTINGS"
"$ROOT/install.sh" -y espeak-ng en-us --speed 1.2 </dev/null >"$WORK/install-odd.log" 2>&1
check "install accepts an entry without a hooks array" [ $? -eq 0 ]
check "install keeps an entry without a hooks array" \
  [ "$(jq '[.hooks.Stop[] | select(.matcher == "" and (has("hooks") | not))] | length' "$SETTINGS")" -eq 1 ]
check "install keeps an entry with an empty hooks array" \
  [ "$(jq '[.hooks.UserPromptExpansion[] | select(.hooks == [])] | length' "$SETTINGS")" -eq 1 ]

# The default speed comes from the read-aloud hook, not from another hook's SPEAK_SPEED
jq '.hooks.Stop = [{"hooks": [{"type": "command", "command": "SPEAK_SPEED=2 other-hook"}]}] + .hooks.Stop' \
  "$SETTINGS" >"$WORK/s.json" && cat "$WORK/s.json" >"$SETTINGS"
"$ROOT/install.sh" -y espeak-ng en-us </dev/null >"$WORK/install-speed.log" 2>&1
check "install keeps the read-aloud speed, not another hook's" grep -q "SPEAK_SPEED=1.2 " <(stop_commands)
check "install leaves another hook's command alone" grep -qxF "SPEAK_SPEED=2 other-hook" <(stop_commands)

# Fake piper-tts: a Python package that Piper's launcher can import, with a voice downloader
mkdir -p "$WORK/py/piper_tts"
: >"$WORK/py/piper_tts/__init__.py"
cat >"$WORK/py/piper_tts/download_voices.py" <<'EOF'
import argparse, pathlib
parser = argparse.ArgumentParser()
parser.add_argument("voice")
parser.add_argument("--data-dir", default=".")
args = parser.parse_args()
data = pathlib.Path(args.data_dir)
data.mkdir(parents=True, exist_ok=True)
for suffix in (".onnx", ".onnx.json"):
    (data / (args.voice + suffix)).write_text("fake")
# Simulates a settings change while a slow engine install runs
import json, os
edit = os.environ.get("EDIT_SETTINGS_DURING_INSTALL")
if edit:
    settings = json.loads(pathlib.Path(edit).read_text())
    settings["addedDuringInstall"] = True
    pathlib.Path(edit).write_text(json.dumps(settings))
EOF
export PYTHONPATH=$WORK/py
mkdir -p "$HOME/.local/bin"
printf '#!/usr/bin/env python3\nimport sys\nsys.stdin.read()\n' >"$HOME/.local/bin/piper"
chmod +x "$HOME/.local/bin/piper"

EDIT_SETTINGS_DURING_INSTALL=$SETTINGS "$ROOT/install.sh" -y piper en_US-test-medium \
  </dev/null >"$WORK/install-piper.log" 2>&1
check "install accepts a piper with an env shebang" [ $? -eq 0 ]
check "install downloads the piper voice" [ -f "$HOME/.local/share/piper-voices/en_US-test-medium.onnx" ]
check "install keeps a settings change made during the engine install" \
  [ "$(jq '.addedDuringInstall' "$SETTINGS")" = true ]
check "install does not carry espeak-ng's speed over to piper" grep -q "SPEAK_SPEED=1.5 " <(stop_commands)
check "install writes every piper setting into the hook" \
  grep -qF "PIPER_VOICE=en_US-test-medium PIPER_BIN=$HOME/.local/bin/piper PIPER_DATA_DIR=$HOME/.local/share/piper-voices SPEAK_SPEED=1.5 " <(stop_commands)

"$ROOT/install.sh" -y espeak-ng en-us </dev/null >"$WORK/install-from-piper.log" 2>&1
check "install does not carry piper's speed over to espeak-ng" grep -q "SPEAK_SPEED=1 " <(stop_commands)

# A piper that is not a script, such as the C++ binary, is skipped without shell errors
mv "$HOME/.local/bin/piper" "$WORK/piper-env"
printf '\177ELF fake binary\n' >"$HOME/.local/bin/piper"
chmod +x "$HOME/.local/bin/piper"
mkdir -p "$WORK/envbin"
mv "$WORK/piper-env" "$WORK/envbin/piper"
PATH=$WORK/envbin:$PATH "$ROOT/install.sh" -y piper en_US-test-medium </dev/null >"$WORK/install-elf.log" 2>&1
check "install skips a piper binary that is not a script" [ $? -eq 0 ]
check "install prints no shell error for a piper binary" bash -c "! grep -q 'unbound variable' '$WORK/install-elf.log'"
rm -f "$HOME/.local/bin/piper"

# A launcher that starts with #!/bin/sh, with its python next to it, as in a virtual environment
rm -f "$HOME/.local/bin/piper"
mkdir -p "$WORK/venv/bin"
ln -s "$(command -v python3)" "$WORK/venv/bin/python"
# shellcheck disable=SC2016 # the launcher expands $0 itself
printf '#!/bin/sh\nexec "$(dirname "$0")/python" -c "import sys; sys.stdin.read()"\n' >"$WORK/venv/bin/piper"
chmod +x "$WORK/venv/bin/piper"
PATH=$WORK/venv/bin:$PATH "$ROOT/install.sh" -y piper en_US-test-medium </dev/null >"$WORK/install-trampoline.log" 2>&1
check "install accepts a piper launcher that starts with #!/bin/sh" [ $? -eq 0 ]
check "install sets PIPER_BIN for a piper outside ~/.local/bin" grep -q "PIPER_BIN=$WORK/venv/bin/piper " <(stop_commands)
unset PYTHONPATH

# A symlinked settings file stays a symlink, keeps its mode, and gets no leftover temp file
mv "$SETTINGS" "$WORK/real-settings.json"
ln -s "$WORK/real-settings.json" "$SETTINGS"
chmod 640 "$WORK/real-settings.json"
"$ROOT/install.sh" -y espeak-ng en-us --speed 1.5 </dev/null >"$WORK/install-reset.log" 2>&1
check "install goes back to espeak-ng for the hook tests" [ $? -eq 0 ]
check "install keeps a symlinked settings file a symlink" [ -L "$SETTINGS" ]
check "install writes through the symlink" grep -q "speak-reply" "$WORK/real-settings.json"
check "install keeps the mode of the settings file" [ "$(stat -c %a "$WORK/real-settings.json")" = 640 ]
check "install leaves no temporary settings file" bash -c "! compgen -G '$WORK/.settings.json.*' >/dev/null"

# --- speak-reply.sh ---

# Runs the Stop hook for SESSION with the hook JSON
speak_as() { jq -c --arg s "$1" '. + {session_id: $s}' <<<"$2" | SPEAK_ENGINE=espeak-ng "$HOOK"; }
speak() { speak_as session-a "$1"; }

# Runs the /read-aloud hook for SESSION with ARGS and prints the reason it shows the user
read_aloud_as() {
  jq -n --arg s "$1" --arg args "$2" \
    '{hook_event_name: "UserPromptExpansion", session_id: $s, command_name: "read-aloud", command_args: $args}' \
    | SPEAK_ENGINE=espeak-ng "$HOOK" --command | jq -r 'select(.decision == "block") | .reason'
}
read_aloud() { read_aloud_as session-a "$1"; }

# Turns speech on for session-a and waits for its spoken confirmation to finish
turn_on() {
  rm -f "$SPOKEN"
  read_aloud on >/dev/null
  wait_spoken
  rm -f "$SPOKEN"
}

rm -f "$SPOKEN"
speak '{"last_assistant_message":"Should stay silent."}'
sleep 0.5
check "the hook stays silent until the session turns speech on" [ ! -e "$SPOKEN" ]

check "/read-aloud with no argument turns speech on for the session" \
  [ "$(read_aloud "")" = "Read-aloud is on for this session." ]
wait_spoken
check "/read-aloud on speaks a confirmation" grep -qxF "Read-aloud is on for this session." "$SPOKEN"
check "/read-aloud status reports the state" [ "$(read_aloud " status ")" = "Read-aloud is on for this session." ]
rm -f "$SPOKEN"
check "/read-aloud blocks an unknown argument with usage" grep -q "^Usage: /read-aloud" <(read_aloud "loud")
check "/read-aloud accepts arguments in any case" [ "$(read_aloud "STATUS")" = "Read-aloud is on for this session." ]
sleep 0.5
check "/read-aloud does not speak the usage message" [ ! -e "$SPOKEN" ]

rm -f "$SPOKEN"
# shellcheck disable=SC2016 # literal markdown backticks
speak '{"last_assistant_message":"Run this:\n```bash\nrm -rf build\n```\nSee [the docs](https://example.com) for **more**."}'
wait_spoken
check "hook replaces code blocks" grep -qxF "code block omitted." "$SPOKEN"
check "hook does not speak code" bash -c "! grep -q 'rm -rf' '$SPOKEN'"
check "hook keeps link text and drops the URL and markdown" grep -qxF "See the docs for more." "$SPOKEN"

rm -f "$SPOKEN"
# shellcheck disable=SC2016 # literal markdown backticks
speak '{"last_assistant_message":"Set stop_hook_active when a > b.\n> Quoted.\n~~~\ntilde code\n~~~\n````md\n```bash\nrm -rf x\n```\n````\nAfter the fences."}'
wait_spoken
check "hook reads snake_case with spaces and keeps > inside a line" grep -qxF "Set stop hook active when a > b." "$SPOKEN"
check "hook drops a quote marker at the start of a line" grep -qxF "Quoted." "$SPOKEN"
check "hook does not read code in a tilde fence" bash -c "! grep -q 'tilde code' '$SPOKEN'"
check "hook keeps a shorter fence inside a longer one as code" \
  bash -c "! grep -q 'rm -rf' '$SPOKEN' && grep -qxF 'After the fences.' '$SPOKEN'"

rm -f "$SPOKEN"
# shellcheck disable=SC2016 # literal markdown backticks
speak '{"last_assistant_message":"```js```\nThe rest is read."}'
wait_spoken
check "hook reads past a one-line code span that starts like a fence" grep -qxF "The rest is read." "$SPOKEN"

# The registered command sets every value, so Claude Code's environment cannot change them
rm -f "$SPOKEN"
STOP_CMD=$(jq -r '.hooks.Stop[] | objects | .hooks? // [] | .[] | objects | .command // "" | select(test("speak-reply"))' "$SETTINGS")
SPEAK_SPEED=2 ESPEAK_VOICE=xx bash -c "$STOP_CMD" <<<'{"session_id":"session-a","last_assistant_message":"Env."}'
wait_spoken
check "an exported SPEAK_SPEED does not change the registered speed" grep -q "^ARGS: -s 255 -v en-us$" "$SPOKEN"

rm -f "$SPOKEN"
SPEAK_SPEED=1.5 speak '{"last_assistant_message":"Fast."}'
wait_spoken
check "hook converts speed 1.5 to 255 words per minute" grep -q "^ARGS: -s 255" "$SPOKEN"

# Stub piper: records its arguments and stdin. STUB_SLEEP delays it, like the espeak-ng stub.
cat >"$WORK/bin/piper" <<EOF
#!/usr/bin/env bash
sleep "\${STUB_SLEEP:-0}"
{ printf 'ARGS: %s\n' "\$*"; cat; } >"$SPOKEN"
EOF
chmod +x "$WORK/bin/piper"
piper_speak() {
  PIPER_BIN=$WORK/bin/piper SPEAK_ENGINE=piper "$HOOK" <<<'{"session_id":"session-a","last_assistant_message":"Piper."}'
}

rm -f "$SPOKEN"
piper_speak
wait_spoken
check "piper defaults to speed 1.5 (length scale 0.667)" grep -q -- "--length-scale 0.667$" "$SPOKEN"
check "piper gets the reply on stdin, not as an argument" \
  bash -c "grep -qxF 'Piper.' '$SPOKEN' && ! grep -q '^ARGS:.*Piper' '$SPOKEN'"

rm -f "$SPOKEN"
SPEAK_SPEED=1 piper_speak
wait_spoken
check "piper uses SPEAK_SPEED when it is set" grep -q -- "--length-scale 1.000$" "$SPOKEN"
check "piper gets the full path of the voice model" grep -qF -- "-m $HOME/.local/share/piper-voices/en_US-lessac-medium.onnx " "$SPOKEN"
sleep 0.5
check "a finished reading leaves no audio file" bash -c "! compgen -G '$RUN_DIR/*.wav' >/dev/null"

# A reply longer than the 128 KiB limit for one command-line argument
rm -f "$SPOKEN"
LONG=$(printf 'word %.0s' $(seq 30000))
printf '%s' "$LONG" | jq -Rs '{session_id: "session-a", last_assistant_message: .}' \
  | PIPER_BIN=$WORK/bin/piper SPEAK_ENGINE=piper "$HOOK"
wait_spoken
sleep 0.5
check "piper gets a reply longer than the argument size limit" [ "$(grep -o word "$SPOKEN" | wc -l)" -eq 30000 ]

rm -f "$SPOKEN"
STUB_SLEEP=3 PIPER_BIN=$WORK/bin/piper SPEAK_ENGINE=piper "$HOOK" <<<'{"session_id":"session-a","last_assistant_message":"Slow."}'
sleep 0.5
"$HOOK" --stop
sleep 0.5
check "a stopped reading leaves no audio file" bash -c "! compgen -G '$RUN_DIR/*.wav' >/dev/null"
check "a stopped reading removes its record" [ ! -e "$RUN_DIR/reader.pid" ]

rm -f "$SPOKEN"
speak '{"last_assistant_message":"Final answer.","stop_hook_active":true}'
wait_spoken
check "hook reads the final reply after another Stop hook continued the turn" grep -qxF "Final answer." "$SPOKEN"

rm -f "$SPOKEN"
STUB_SLEEP=3 speak '{"last_assistant_message":"First reply."}'
sleep 0.5
speak '{"last_assistant_message":"Second reply."}'
wait_spoken
sleep 3
check "a new reply stops the previous reading" bash -c "grep -q 'Second reply' '$SPOKEN' && ! grep -q 'First reply' '$SPOKEN'"
check "a finished reading removes its record" [ ! -e "$RUN_DIR/reader.pid" ]
check "the runtime directory is private" [ "$(stat -c %a "$RUN_DIR")" = 700 ]

# Two replies that end at the same time: only one may play
rm -f "$PLAYED"
STUB_SLEEP=2 speak '{"last_assistant_message":"Reply one."}' &
STUB_SLEEP=2 speak_as session-a '{"last_assistant_message":"Reply two."}' &
wait
sleep 3
check "two replies at the same time play only one" [ "$(wc -l <"$PLAYED")" -eq 1 ]

# A stale record must not signal a process group that reuses the PID
setsid sleep 30 &
UNRELATED=$!
sleep 0.2
echo "$UNRELATED 1 session-a" >"$RUN_DIR/reader.pid"
"$HOOK" --stop
sleep 0.2
check "a stale record does not stop an unrelated process group" kill -0 "$UNRELATED"
kill -- -"$UNRELATED" 2>/dev/null
rm -f "$RUN_DIR/reader.pid"

# --- Per-session switch ---

rm -f "$SPOKEN"
speak_as session-b '{"last_assistant_message":"Other session."}'
sleep 0.5
check "a session that did not turn speech on stays silent" [ ! -e "$SPOKEN" ]

rm -f "$SPOKEN"
STUB_SLEEP=3 speak '{"last_assistant_message":"Long reply."}'
sleep 0.5
read_aloud_as session-b off >/dev/null
sleep 3
check "/read-aloud off in another session does not stop this reading" grep -q "Long reply" "$SPOKEN"

rm -f "$SPOKEN"
STUB_SLEEP=3 speak '{"last_assistant_message":"Long reply."}'
sleep 0.5
check "/read-aloud off turns speech off for the session" [ "$(read_aloud off)" = "Read-aloud is off for this session." ]
sleep 3
check "/read-aloud off stops the reading of the session" [ ! -e "$SPOKEN" ]
speak '{"last_assistant_message":"Should stay silent."}'
sleep 0.5
check "the hook stays silent after /read-aloud off" [ ! -e "$SPOKEN" ]

# A Stop hook that passed its first check must not speak if the switch is removed before it
# starts the reader. Hold the reader lock so the hook waits between the two checks.
turn_on
exec 7>"$RUN_DIR/reader.lock"
flock 7
speak '{"last_assistant_message":"Late reply."}' &
LATE=$!
sleep 0.5
rm -f "$SESSIONS_DIR/session-a"
exec 7>&-
wait "$LATE"
sleep 0.5
check "a reply does not start after the switch is removed" [ ! -e "$SPOKEN" ]
check "a late reply does not bring back a removed switch" [ ! -e "$SESSIONS_DIR/session-a" ]

check "/read-aloud rejects a session ID that is not safe in a path" \
  [ "$(read_aloud_as '../../escape' on)" = "Read-aloud cannot use the ID of this session." ]
check "an unsafe session ID creates no file" [ ! -e "$XDG_STATE_HOME/escape" ]

touch -d '40 days ago' "$SESSIONS_DIR/old-session"
read_aloud_as session-c on >/dev/null
check "turning speech on forgets sessions older than 30 days" [ ! -e "$SESSIONS_DIR/old-session" ]
sleep 0.5

# --- Shell commands ---

turn_on
check "--status counts the switches that are on" [ "$(switches_on)" = 2 ]
check "--status says that a switch can outlive its session" grep -q "session that has ended" <("$HOOK" --status)

STUB_SLEEP=3 speak '{"last_assistant_message":"Long reply."}'
sleep 0.5
"$HOOK" --stop
sleep 3
check "--stop stops the reading in progress" [ ! -e "$SPOKEN" ]
check "--stop keeps speech on" [ "$(read_aloud status)" = "Read-aloud is on for this session." ]

STUB_SLEEP=3 speak '{"last_assistant_message":"Long reply."}'
sleep 0.5
"$HOOK" --off >/dev/null
sleep 3
check "--off stops the reading in progress" [ ! -e "$SPOKEN" ]
check "--off turns speech off for every session" [ "$(switches_on)" = 0 ]

# Commands that cannot take the reader lock must fail and leave the state as it is.
# The lock times out after 5 seconds, so all three run during one hold.
read_aloud on >/dev/null
sleep 0.5
exec 7>"$RUN_DIR/reader.lock"
flock 7
"$HOOK" --off >"$WORK/off.out" 2>&1 &
OFF=$!
"$HOOK" --stop >"$WORK/stop.out" 2>&1 &
STOP=$!
read_aloud off >"$WORK/session-off.out" &
SESSION_OFF=$!
wait "$OFF"
OFF_STATUS=$?
wait "$STOP"
STOP_STATUS=$?
wait "$SESSION_OFF"
exec 7>&-
check "--off fails when the reader lock is busy" [ "$OFF_STATUS" -ne 0 ]
check "--off says that the reading could not be stopped" grep -q "could not be stopped, because the reader lock is busy" "$WORK/off.out"
check "--off does not claim full success when the lock is busy" bash -c "! grep -qx 'Read-aloud is off for all sessions.' '$WORK/off.out'"
check "--stop fails when the reader lock is busy" [ "$STOP_STATUS" -ne 0 ]
check "/read-aloud off reports a busy lock" grep -q "could not be stopped, because the reader lock is busy" "$WORK/session-off.out"
check "a busy lock still turns speech off" [ ! -e "$SESSIONS_DIR/session-a" ]
"$HOOK" --off >/dev/null
check "--off succeeds when the lock is free" [ "$(switches_on)" = 0 ]

OTHER=$(jq -n '{command_name: "deploy", command_args: ""}' | "$HOOK" --command)
check "the expansion hook ignores other commands" [ -z "$OTHER" ]

SPEAK_SPEED=fast speak '{"last_assistant_message":"x"}' 2>/dev/null
check "hook rejects a speed that is not a number" [ $? -ne 0 ]
SPEAK_SPEED=10 speak '{"last_assistant_message":"x"}' 2>/dev/null
check "hook rejects a speed above 3, like the installer" [ $? -ne 0 ]
OUT=$(echo hi | SPEAK_ENGINE=pipr "$HOOK" --speak 2>&1)
check "--speak rejects an unknown engine with an error" bash -c "[ $? -ne 0 ] && grep -q 'unknown SPEAK_ENGINE' <<<'$OUT'"
echo hi | SPEAK_SPEED=0 SPEAK_ENGINE=espeak-ng "$HOOK" --speak 2>/dev/null
check "--speak rejects speed 0" [ $? -ne 0 ]

# A runtime directory that is not private: off still turns speech off, and stop says why
turn_on
chmod 770 "$RUN_DIR"
check "/read-aloud off works when the runtime directory is not private" \
  grep -q "^Read-aloud is off for this session, but .* not a private directory" <(read_aloud off)
check "/read-aloud off removes the switch when the runtime directory is not private" [ ! -e "$SESSIONS_DIR/session-a" ]
OUT=$("$HOOK" --stop 2>&1)
check "--stop names the unsafe runtime directory" bash -c "[ $? -ne 0 ] && grep -q 'not a private directory' <<<'$OUT'"
chmod 700 "$RUN_DIR"

# A state directory that is not writable: /read-aloud on says why instead of showing nothing
chmod 555 "$SESSIONS_DIR"
check "/read-aloud on explains a state directory that is not writable" \
  grep -q "could not turn on for this session, because .* is not writable" <(read_aloud_as session-z on)
chmod 755 "$SESSIONS_DIR"

exit "$FAILED"
