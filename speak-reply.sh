#!/usr/bin/env bash
# Reads Claude Code's last assistant reply aloud.
# Pick the speech engine with SPEAK_ENGINE: espeak-ng (default), piper, or kokoro.
# SPEAK_SPEED is a speed multiplier for all engines, such as 1.5 (default: 1.5 for piper, 1 for others).
# Speech is off by default. /read-aloud turns it on or off for one Claude Code session.
# --command is the UserPromptExpansion hook for /read-aloud [on|off|status].
# --stop stops the current reading; --off turns speech off for every session; --status counts them.

ENGINE=${SPEAK_ENGINE:-espeak-ng}
# Piper speaks slowly at its normal speed, so it defaults to 1.5
if [ "$ENGINE" = piper ]; then DEFAULT_SPEED=1.5; else DEFAULT_SPEED=1; fi
SPEED=${SPEAK_SPEED:-$DEFAULT_SPEED}
ESPEAK_VOICE=${ESPEAK_VOICE:-}
PIPER_BIN=${PIPER_BIN:-$HOME/.local/bin/piper}
PIPER_DATA_DIR=${PIPER_DATA_DIR:-$HOME/.local/share/piper-voices}
PIPER_VOICE=${PIPER_VOICE:-en_US-lessac-medium}
KOKORO_PYTHON=${KOKORO_PYTHON:-$HOME/.local/share/kokoro/bin/python}
KOKORO_VOICE=${KOKORO_VOICE:-af_heart}
RUN_DIR=${XDG_RUNTIME_DIR:-/tmp}
PIDFILE=$RUN_DIR/claude-speak-reply.pid
WAV=$RUN_DIR/claude-speak-reply.wav
SESSIONS_DIR=${XDG_STATE_HOME:-$HOME/.local/state}/claude-read-aloud/sessions

# Detached mode: speak stdin with the chosen engine
if [ "$1" = "--speak" ]; then
  case "$ENGINE" in
    espeak-ng)
      # 170 words per minute at speed 1
      espeak-ng -s "$(awk -v s="$SPEED" 'BEGIN { printf "%d", 170 * s }')" ${ESPEAK_VOICE:+-v "$ESPEAK_VOICE"}
      ;;
    piper)
      # Piper sets phoneme length, so a faster speed is a smaller length scale
      "$PIPER_BIN" --data-dir "$PIPER_DATA_DIR" -m "$PIPER_VOICE" -f "$WAV" \
        --length-scale "$(awk -v s="$SPEED" 'BEGIN { printf "%.3f", 1 / s }')" -- "$(cat)" && aplay -q "$WAV"
      ;;
    kokoro)
      # Offline: the model is already in the Hugging Face cache from setup
      HF_HUB_OFFLINE=1 "$KOKORO_PYTHON" -m kokoro --voice "$KOKORO_VOICE" --speed "$SPEED" -o "$WAV" && aplay -q "$WAV"
      ;;
  esac
  exit
fi

case "$ENGINE" in
  espeak-ng | piper | kokoro) ;;
  *) echo "speak-reply: unknown SPEAK_ENGINE '$ENGINE'" >&2; exit 1 ;;
esac
if ! [[ "$SPEED" =~ ^[0-9]+([.][0-9]+)?$ ]] || ! awk -v s="$SPEED" 'BEGIN { exit !(s > 0) }'; then
  echo "speak-reply: SPEAK_SPEED must be a number above 0, not '$SPEED'" >&2
  exit 1
fi

# Stops the current reading. With a session ID, only a reading that this session started.
stop_reading() {
  local pid owner
  [ -f "$PIDFILE" ] || return 0
  read -r pid owner <"$PIDFILE"
  [ -z "${1:-}" ] || [ "$1" = "$owner" ] || return 0
  kill -- -"$pid" 2>/dev/null
}

# Speaks TEXT for SESSION in the background, after it stops the previous reading.
# setsid makes the speaker a process group leader, so its PID is the group ID.
start_reading() {
  stop_reading
  printf '%s\n' "$2" | setsid "$0" --speak >/dev/null 2>&1 &
  echo "$! $1" >"$PIDFILE"
}

# Prints the switch file of a session. Fails on an ID that is not safe in a file path.
session_file() {
  [[ "${1:-}" =~ ^[A-Za-z0-9-]+$ ]] || return 1
  echo "$SESSIONS_DIR/$1"
}

# Turns speech on or off for one session, or switches it (toggle). Prints the state.
set_session() {
  local session=$1 want=$2 file
  if ! file=$(session_file "$session"); then
    echo "Read-aloud cannot use the ID of this session."
    return 1
  fi
  if [ "$want" = toggle ]; then
    if [ -e "$file" ]; then want=off; else want=on; fi
  fi
  case "$want" in
    on)
      mkdir -p "$SESSIONS_DIR" && touch "$file" || return 1
      # Forget sessions that have not spoken for 30 days
      find "$SESSIONS_DIR" -type f -mtime +30 -delete 2>/dev/null
      ;;
    off)
      rm -f "$file"
      stop_reading "$session"
      ;;
    status) ;;
    *)
      echo "Usage: /read-aloud [on|off|status]. With no argument, it turns read-aloud on or off for this session."
      return 1
      ;;
  esac
  if [ -e "$file" ]; then echo "Read-aloud is on for this session."; else echo "Read-aloud is off for this session."; fi
}

case "$1" in
  --stop)
    stop_reading
    exit 0
    ;;
  --off)
    find "$SESSIONS_DIR" -type f -delete 2>/dev/null
    stop_reading
    echo "Read-aloud is off for all sessions."
    exit 0
    ;;
  --status)
    echo "Read-aloud is on for $(find "$SESSIONS_DIR" -type f 2>/dev/null | wc -l) session(s)."
    exit 0
    ;;
  --command)
    # /read-aloud: change the switch here, then block the expansion so no model turn runs
    INPUT=$(cat)
    [ "$(jq -r '.command_name // empty' <<<"$INPUT")" = read-aloud ] || exit 0
    SESSION=$(jq -r '.session_id // empty' <<<"$INPUT")
    ARGS=$(jq -r '.command_args // ""' <<<"$INPUT" | tr -d '[:space:]')
    WANT=${ARGS:-toggle}
    # Speak the confirmation only when the command turned speech on
    if MESSAGE=$(set_session "$SESSION" "$WANT") && [ "$WANT" != status ] \
      && FILE=$(session_file "$SESSION") && [ -e "$FILE" ]; then
      start_reading "$SESSION" "$MESSAGE"
    fi
    jq -n --arg reason "$MESSAGE" '{decision: "block", reason: $reason}'
    exit 0
    ;;
esac

INPUT=$(cat)

# Speech is off unless this session turned it on
SESSION=$(jq -r '.session_id // empty' <<<"$INPUT")
if ! FILE=$(session_file "$SESSION") || [ ! -e "$FILE" ]; then
  exit 0
fi
# Keep an active session from looking stale to the 30-day cleanup
touch "$FILE"

# Loop guard: don't re-speak if a stop hook already continued the turn
[ "$(jq -r '.stop_hook_active // false' <<<"$INPUT")" = "true" ] && exit 0

TEXT=$(jq -r '.last_assistant_message // empty' <<<"$INPUT")
[ -n "$TEXT" ] || exit 0

# Replace fenced code blocks, then strip links and markdown symbols
CLEAN=$(awk '/^[[:space:]]*```/ { if (!f) print "code block omitted."; f=!f; next } !f' <<<"$TEXT" \
  | sed -E 's/\[([^]]*)\]\([^)]*\)/\1/g; s/[*_#`>|]//g')

# Detach so Claude Code isn't blocked while it speaks
start_reading "$SESSION" "$CLEAN"

exit 0
