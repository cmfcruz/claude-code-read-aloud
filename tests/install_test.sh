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

# Stub: records its arguments and stdin. STUB_SLEEP delays it, to test that a new reply stops it.
cat >"$WORK/bin/espeak-ng" <<EOF
#!/usr/bin/env bash
sleep "\${STUB_SLEEP:-0}"
{ printf 'ARGS: %s\n' "\$*"; cat; } >"$SPOKEN"
EOF
chmod +x "$WORK/bin/espeak-ng"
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

stop_commands() { jq -r '.hooks.Stop[].hooks[].command' "$SETTINGS"; }
expansion_hook() { jq -c '.hooks.UserPromptExpansion[]? | select(.matcher == "^read-aloud$") | .hooks[].command' "$SETTINGS"; }
# shellcheck disable=SC2329 # called through check
has_backup() { compgen -G "$SETTINGS.bak-*" >/dev/null; }
reader_count() { jq '[.hooks.Stop[].hooks[] | select(.command | test("speak-reply"))] | length' "$SETTINGS"; }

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
check "install registers the default espeak-ng hook" \
  grep -qxF "SPEAK_ENGINE=espeak-ng $HOOK" <(stop_commands)
check "install keeps other settings" \
  [ "$(jq -c '.permissions.allow' "$SETTINGS")" = '["Bash(ls:*)"]' ]
check "install keeps other Stop hooks" grep -qxF "notify-send done" <(stop_commands)
check "install copies the hook script" cmp -s "$ROOT/speak-reply.sh" "$HOOK"
check "install backs up the settings file" has_backup
check "install installs the /read-aloud skill" cmp -s "$ROOT/skills/read-aloud/SKILL.md" "$SKILL"
check "install registers the /read-aloud expansion hook" \
  [ "$(expansion_hook)" = "\"SPEAK_ENGINE=espeak-ng $HOOK --command\"" ]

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

"$ROOT/install.sh" -y espeak-ng --speed 5 </dev/null >"$WORK/install4.log" 2>&1
check "install rejects a speed above 3" [ $? -ne 0 ]
"$ROOT/install.sh" -y nope </dev/null >"$WORK/install5.log" 2>&1
check "install rejects an unknown engine" [ $? -ne 0 ]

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
SPEAK_SPEED=1.5 speak '{"last_assistant_message":"Fast."}'
wait_spoken
check "hook converts speed 1.5 to 255 words per minute" grep -q "^ARGS: -s 255" "$SPOKEN"

# Stub piper: records its arguments, so the test can check the length scale
cat >"$WORK/bin/piper" <<EOF
#!/usr/bin/env bash
printf 'ARGS: %s\n' "\$*" >"$SPOKEN"
EOF
chmod +x "$WORK/bin/piper"
piper_speak() {
  PIPER_BIN=$WORK/bin/piper SPEAK_ENGINE=piper "$HOOK" <<<'{"session_id":"session-a","last_assistant_message":"Piper."}'
}

rm -f "$SPOKEN"
piper_speak
wait_spoken
check "piper defaults to speed 1.5 (length scale 0.667)" grep -q -- "--length-scale 0.667 " "$SPOKEN"

rm -f "$SPOKEN"
SPEAK_SPEED=1 piper_speak
wait_spoken
check "piper uses SPEAK_SPEED when it is set" grep -q -- "--length-scale 1.000 " "$SPOKEN"

rm -f "$SPOKEN"
speak '{"last_assistant_message":"Loop.","stop_hook_active":true}'
sleep 0.5
check "hook stays silent when a stop hook already continued the turn" [ ! -e "$SPOKEN" ]

rm -f "$SPOKEN"
STUB_SLEEP=3 speak '{"last_assistant_message":"First reply."}'
sleep 0.5
speak '{"last_assistant_message":"Second reply."}'
wait_spoken
sleep 3
check "a new reply stops the previous reading" bash -c "grep -q 'Second reply' '$SPOKEN' && ! grep -q 'First reply' '$SPOKEN'"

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

check "/read-aloud rejects a session ID that is not safe in a path" \
  [ "$(read_aloud_as '../../escape' on)" = "Read-aloud cannot use the ID of this session." ]
check "an unsafe session ID creates no file" [ ! -e "$XDG_STATE_HOME/escape" ]

touch -d '40 days ago' "$SESSIONS_DIR/old-session"
read_aloud_as session-c on >/dev/null
check "turning speech on forgets sessions older than 30 days" [ ! -e "$SESSIONS_DIR/old-session" ]
sleep 0.5

# --- Shell commands ---

turn_on
check "--status counts the sessions with speech on" [ "$("$HOOK" --status)" = "Read-aloud is on for 2 session(s)." ]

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
check "--off turns speech off for every session" [ "$("$HOOK" --status)" = "Read-aloud is on for 0 session(s)." ]

OTHER=$(jq -n '{command_name: "deploy", command_args: ""}' | "$HOOK" --command)
check "the expansion hook ignores other commands" [ -z "$OTHER" ]

SPEAK_SPEED=fast speak '{"last_assistant_message":"x"}' 2>/dev/null
check "hook rejects a speed that is not a number" [ $? -ne 0 ]

exit "$FAILED"
