#!/usr/bin/env bash
# Reads Claude Code's last assistant reply aloud.
# Pick the speech engine with SPEAK_ENGINE: espeak-ng (default) or piper.
# SPEAK_SPEED is a speed multiplier from 0.5 to 3 (default: 1.5 for piper, 1 for others).
# Speech is off by default. /read-aloud turns it on or off for one Claude Code session.
# --command is the UserPromptExpansion hook for /read-aloud [on|off|status].
# --stop stops the current reading; --off turns speech off for every session; --status counts them.
# --check only validates SPEAK_ENGINE and SPEAK_SPEED; --default-speed prints the engine's default
# speed. install.sh uses both, so the hook is the only place that knows these rules.
# shellcheck disable=SC2119,SC2120,SC2329 # some functions run indirectly, through locked "$@"

ENGINE=${SPEAK_ENGINE:-espeak-ng}
# Piper speaks slowly at its normal speed, so it defaults to 1.5
if [ "$ENGINE" = piper ]; then DEFAULT_SPEED=1.5; else DEFAULT_SPEED=1; fi
SPEED=${SPEAK_SPEED:-$DEFAULT_SPEED}
ESPEAK_VOICE=${ESPEAK_VOICE:-}
PIPER_BIN=${PIPER_BIN:-$HOME/.local/bin/piper}
PIPER_DATA_DIR=${PIPER_DATA_DIR:-$HOME/.local/share/piper-voices}
PIPER_VOICE=${PIPER_VOICE:-en_US-lessac-medium}
# Private per-user directory for the reader record, its lock, and the audio of each reading
RUN_DIR=${XDG_RUNTIME_DIR:-$HOME/.cache}/claude-read-aloud
PIDFILE=$RUN_DIR/reader.pid
LOCKFILE=$RUN_DIR/reader.lock
SESSIONS_DIR=${XDG_STATE_HOME:-$HOME/.local/state}/claude-read-aloud/sessions

# Every mode checks the settings first, so a mistake shows up as an error, not as silence
case "$ENGINE" in
  espeak-ng | piper) ;;
  *) echo "speak-reply: unknown SPEAK_ENGINE '$ENGINE'" >&2; exit 1 ;;
esac
if ! [[ "$SPEED" =~ ^[0-9]+([.][0-9]+)?$ ]] || ! awk -v s="$SPEED" 'BEGIN { exit !(s >= 0.5 && s <= 3) }'; then
  echo "speak-reply: SPEAK_SPEED must be a number from 0.5 to 3, not '$SPEED'" >&2
  exit 1
fi
[ "${1:-}" = --check ] && exit 0
if [ "${1:-}" = --default-speed ]; then
  echo "$DEFAULT_SPEED"
  exit 0
fi

# Prints field N of /proc/PID/stat, counted from the field after the command name
stat_field() {
  [ -r "/proc/$1/stat" ] && sed 's/.*) //' "/proc/$1/stat" | cut -d' ' -f"$2"
}

# Prints the start time of a process, so that a reused PID does not match an old record
start_time() {
  stat_field "$1" 20
}

# Creates the runtime directory, and refuses one that another user owns or can write to
private_run_dir() {
  [ -d "$RUN_DIR" ] || [ -L "$RUN_DIR" ] || { mkdir -p "${RUN_DIR%/*}" && mkdir -m 700 "$RUN_DIR"; } 2>/dev/null
  [ ! -L "$RUN_DIR" ] && [ -d "$RUN_DIR" ] && [ -O "$RUN_DIR" ] \
    && [ -z "$(find "$RUN_DIR" -maxdepth 0 -perm /022)" ]
}

# Runs a command while it holds the reader lock. The lock covers the reader record.
# Returns 2 when the runtime directory is not private, 3 when the lock stays busy.
locked() {
  private_run_dir || return 2
  (flock -w 5 9 || exit 3; "$@") 9>"$LOCKFILE"
}

# Prints why locked failed, for its exit status
lock_problem() {
  case "$1" in
    2) echo "$RUN_DIR is not a private directory that belongs to you" ;;
    3) echo "the reader lock is busy. Try again" ;;
    *) echo "an unexpected error occurred" ;;
  esac
}

# Removes the reader record if it still describes this reader
clear_record() {
  local pid rest
  # A foreground reading, such as the install test, has no record
  [ -f "$PIDFILE" ] || return 0
  read -r pid rest 2>/dev/null <"$PIDFILE" && [ "$pid" = "$$" ] && rm -f "$PIDFILE"
}

# Detached mode: speak stdin with the chosen engine
if [ "${1:-}" = --speak ]; then
  WAV=''
  # Remove the audio and the record on exit, also when a new reply or --stop ends this reading
  trap 'rm -f "$WAV"; locked clear_record' EXIT
  trap 'exit 143' TERM INT HUP
  # install.sh calls this mode directly, before any reply has created the runtime directory
  if ! private_run_dir; then
    echo "speak-reply: $(lock_problem 2)" >&2
    exit 1
  fi
  case "$ENGINE" in
    espeak-ng)
      # 170 words per minute at speed 1
      espeak-ng -s "$(awk -v s="$SPEED" 'BEGIN { printf "%d", 170 * s }')" ${ESPEAK_VOICE:+-v "$ESPEAK_VOICE"} || exit 1
      ;;
    piper)
      WAV=$(mktemp "$RUN_DIR/reading-XXXXXX.wav") || exit 1
      # Piper sets phoneme length, so a faster speed is a smaller length scale.
      # The text goes in on stdin: an argument is visible to other users and has a size limit.
      # The model is a full path: Piper would look for a bare voice name in the working
      # directory, which is the user's project, before it looks in the data directory.
      "$PIPER_BIN" --data-dir "$PIPER_DATA_DIR" -m "$PIPER_DATA_DIR/$PIPER_VOICE.onnx" -f "$WAV" \
        --length-scale "$(awk -v s="$SPEED" 'BEGIN { printf "%.3f", 1 / s }')" || exit 1
      ;;
  esac
  # Piper writes a WAV file first; play it
  [ -z "$WAV" ] || aplay -q "$WAV"
  exit
fi

# Stops the current reading. With a session ID, only a reading that this session started.
# Call it through locked.
stop_reading() {
  local pid started owner
  [ -f "$PIDFILE" ] || return 0
  read -r pid started owner <"$PIDFILE"
  [ -z "${1:-}" ] || [ "$1" = "$owner" ] || return 0
  # Signal only the reader that wrote the record, not a later process that reuses its PID
  [ -n "$pid" ] && [ "$(start_time "$pid")" = "$started" ] || return 0
  # A reader that ended on its own in the meantime is not an error
  kill -- -"$pid" 2>/dev/null || true
}

# Stops the previous reading and starts one for SESSION, TEXT, and the session's switch FILE.
# Call it through locked.
# setsid makes the reader a process group leader, so its PID is the group ID. The reader gets
# the text as a here-string, not from a pipe: a writer in a pipeline would inherit the lock and
# could block on a long reply until the reader, which takes the lock when it exits, gives up.
# 9>&- keeps the reader itself from holding the lock while it speaks.
launch_reader() {
  local pid started
  # Check the switch again under the lock: /read-aloud off may have run since the first check.
  # touch -c only updates the time, so it cannot bring back a switch that off removed.
  [ -e "$3" ] || return 0
  touch -c "$3"
  stop_reading
  setsid "$0" --speak <<<"$2" 9>&- >/dev/null 2>&1 &
  pid=$!
  # Hold the lock until the reader leads its own group. Before that, a stop for the next reply
  # would find no group to signal, and both replies would play.
  for _ in $(seq 50); do
    [ "$(stat_field "$pid" 3)" = "$pid" ] && break
    sleep 0.02
  done
  # 0 never matches: a reader that already ended must not be signalled later
  started=$(start_time "$pid") || started=0
  echo "$pid ${started:-0} $1" >"$PIDFILE"
}

# Speaks TEXT for SESSION in the background, if the switch FILE still exists
start_reading() {
  locked launch_reader "$1" "$2" "$3"
}

# Prints the switch file of a session. Fails on an ID that is not safe in a file path.
session_file() {
  [[ "${1:-}" =~ ^[A-Za-z0-9-]+$ ]] || return 1
  echo "$SESSIONS_DIR/$1"
}

# Turns speech on or off for one session, or switches it (toggle). Prints the state.
set_session() {
  local session=$1 want=$2 file status
  if ! file=$(session_file "$session"); then
    echo "Read-aloud cannot use the ID of this session."
    return 1
  fi
  if [ "$want" = toggle ]; then
    if [ -e "$file" ]; then want=off; else want=on; fi
  fi
  case "$want" in
    on)
      if ! { mkdir -p "$SESSIONS_DIR" && touch "$file"; } 2>/dev/null; then
        echo "Read-aloud could not turn on for this session, because $SESSIONS_DIR is not writable."
        return 1
      fi
      # Forget sessions that have not spoken for 30 days
      find "$SESSIONS_DIR" -type f -mtime +30 -delete 2>/dev/null
      ;;
    off)
      # Remove the switch first. A Stop hook checks it again under the lock before it starts
      # a reader, so no reading can start after this; then stop the one that may be playing.
      if ! rm -f "$file" 2>/dev/null; then
        echo "Read-aloud could not turn off for this session, because $SESSIONS_DIR is not writable."
        return 1
      fi
      locked stop_reading "$session"
      status=$?
      if [ "$status" -ne 0 ]; then
        echo "Read-aloud is off for this session, but the reply that is being read could not be stopped, because $(lock_problem "$status")."
        return 0
      fi
      ;;
    status) ;;
    *)
      echo "Usage: /read-aloud [on|off|status]. With no argument, it turns read-aloud on or off for this session."
      return 1
      ;;
  esac
  if [ -e "$file" ]; then echo "Read-aloud is on for this session."; else echo "Read-aloud is off for this session."; fi
}

# Reads fields from the hook JSON on stdin with one jq call: read_fields VAR FILTER [VAR FILTER]...
# Each filter must give a string. NUL separates the fields, so a field may hold newlines.
read_fields() {
  local fields=("$@") filter='' input value i
  for ((i = 0; i < ${#fields[@]}; i += 2)); do
    printf -v "${fields[i]}" '%s' ''
    filter+="${filter:+, }(${fields[i + 1]}), \"\\u0000\""
  done
  input=$(cat)
  i=0
  while IFS= read -r -d '' value; do
    printf -v "${fields[i]}" '%s' "$value"
    i=$((i + 2))
  done < <(jq -j "$filter" <<<"$input")
}

case "${1:-}" in
  --stop)
    locked stop_reading
    status=$?
    if [ "$status" -ne 0 ]; then
      echo "speak-reply: could not stop the reading, because $(lock_problem "$status")." >&2
      exit 1
    fi
    exit 0
    ;;
  --off)
    # Remove the switches first, as for /read-aloud off, then stop the reading under the lock
    if [ -d "$SESSIONS_DIR" ] && ! find "$SESSIONS_DIR" -type f -delete; then
      echo "speak-reply: could not remove the switches in $SESSIONS_DIR." >&2
      exit 1
    fi
    locked stop_reading
    status=$?
    if [ "$status" -ne 0 ]; then
      echo "speak-reply: read-aloud is off for all sessions, but the reply that is being read could not be stopped, because $(lock_problem "$status")." >&2
      exit 1
    fi
    echo "Read-aloud is off for all sessions."
    exit 0
    ;;
  --status)
    # A switch stays until /read-aloud off, --off, or 30 days without speech, so it can outlive
    # its session; say so instead of claiming that many sessions are running
    echo "Read-aloud switches that are on: $(find "$SESSIONS_DIR" -type f 2>/dev/null | wc -l). A switch can belong to a session that has ended; --off clears them all."
    exit 0
    ;;
  --command)
    # /read-aloud: change the switch here, then block the expansion so no model turn runs
    read_fields COMMAND_NAME '.command_name // ""' SESSION '.session_id // ""' ARGS '.command_args // ""'
    [ "$COMMAND_NAME" = read-aloud ] || exit 0
    ARGS=$(tr -d '[:space:]' <<<"$ARGS" | tr '[:upper:]' '[:lower:]')
    WANT=${ARGS:-toggle}
    # Speak the confirmation only when the command turned speech on
    # shellcheck disable=SC2153 # read_fields assigns SESSION
    if MESSAGE=$(set_session "$SESSION" "$WANT") && [ "$WANT" != status ] \
      && FILE=$(session_file "$SESSION") && [ -e "$FILE" ]; then
      start_reading "$SESSION" "$MESSAGE" "$FILE"
    fi
    jq -n --arg reason "$MESSAGE" '{decision: "block", reason: $reason}'
    exit 0
    ;;
esac

# No stop_hook_active check: this hook never blocks, so it cannot cause a loop. When another
# Stop hook makes Claude continue, the next Stop has the final reply, which must be read.
read_fields SESSION '.session_id // ""' TEXT '.last_assistant_message // ""'

# Speech is off unless this session turned it on. start_reading checks again under the lock.
if ! FILE=$(session_file "$SESSION") || [ ! -e "$FILE" ]; then
  exit 0
fi

[ -n "$TEXT" ] || exit 0

# Replace fenced code blocks. A fence is 3 or more backticks or tildes; only the same character,
# at least as many times and alone on its line, closes it, so a ``` line inside ```` stays code.
# A backtick opener with another backtick later on the line, such as ```js```, is inline code,
# not a fence (as in CommonMark); treating it as one would silence the rest of the reply.
CLEAN=$(awk '
  match($0, /^[[:space:]]*(```+|~~~+)/) {
    mark = substr($0, RSTART, RLENGTH)
    rest = substr($0, RSTART + RLENGTH)
    sub(/^[[:space:]]*/, "", mark)
    if (fence == "" && substr(mark, 1, 1) == "`" && rest ~ /`/) { print; next }
    if (fence == "") { fence = mark; print "code block omitted."; next }
    if (substr(mark, 1, 1) == substr(fence, 1, 1) && length(mark) >= length(fence) \
        && $0 ~ /^[[:space:]]*[`~]+[[:space:]]*$/) { fence = ""; next }
  }
  fence == "" { print }
' <<<"$TEXT" \
  | sed -E 's/^[[:space:]]*(>[[:space:]]?)+//; s/^#{1,6}[[:space:]]+//; s/\[([^]]*)\]\([^)]*\)/\1/g; s/[*`]//g; s/[_|]/ /g')
# Above: drop quote markers and heading marks at line start, keep link text, drop emphasis and
# code marks, and read snake_case and table cells with spaces. A > or # inside a line stays.

# Detach so Claude Code isn't blocked while it speaks. Speaking also keeps the switch from
# looking stale to the 30-day cleanup.
start_reading "$SESSION" "$CLEAN" "$FILE"

exit 0
