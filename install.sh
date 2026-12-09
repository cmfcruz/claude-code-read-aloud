#!/usr/bin/env bash
# Installs the Claude Code read-aloud hook.
# Usage: install.sh [-y] [--speed N] [espeak-ng|piper|kokoro] [voice]
# Missing arguments and other decisions are asked in a wizard. -y takes the default answers.

set -euo pipefail

SRC_DIR=$(cd "$(dirname "$0")" && pwd -P)
CLAUDE_DIR=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
HOOK=$CLAUDE_DIR/hooks/speak-reply.sh
SKILL=$CLAUDE_DIR/skills/read-aloud/SKILL.md
SETTINGS=$CLAUDE_DIR/settings.json
PIPER_DATA_DIR=$HOME/.local/share/piper-voices
KOKORO_DIR=$HOME/.local/share/kokoro
STAMP=$(date +%Y%m%d-%H%M%S)

ASSUME_YES=0
ENGINE=
VOICE=
SPEED=
HOOK_ENV=()
INSTALL_MODE=copy

usage() {
  cat <<EOF
Usage: $(basename "$0") [-y] [--speed N] [ENGINE] [VOICE]

ENGINE  espeak-ng, piper, or kokoro
VOICE   piper:     a voice name, such as en_US-amy-medium
                   (samples: https://rhasspy.github.io/piper-samples/)
        kokoro:    a voice name, such as af_heart
                   (list: https://huggingface.co/hexgrad/Kokoro-82M/blob/main/VOICES.md)
        espeak-ng: an espeak-ng voice, such as en-us+f3 (list: espeak-ng --voices)

--speed N  Speech speed multiplier, from 0.5 to 3. For example, 1.5 is 1.5 times
           faster. Default: the current hook speed, or 1.5 for piper and 1 for
           the other engines.
-y         Do not ask questions. Use the default answer for each one.

Example: $(basename "$0") piper en_US-amy-medium --speed 1.5
EOF
}

say() { printf '\n==> %s\n' "$*" >&2; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { printf 'install.sh: %s\n' "$*" >&2; exit 1; }

# --- Wizard helpers: prompts go to stderr, answers come from the terminal ---

# Answers always run in $(...), so this cannot stop the installer. Main checks the terminal first.
read_answer() {
  local reply
  IFS= read -r reply </dev/tty || reply=
  printf '%s' "$reply"
}

# ask_yn "Question" y|n  -> exit status 0 for yes
ask_yn() {
  local hint reply
  [ "$2" = y ] && hint="Y/n" || hint="y/N"
  if [ "$ASSUME_YES" = 1 ]; then
    printf '%s [%s] %s (default)\n' "$1" "$hint" "$2" >&2
    reply=$2
  else
    while :; do
      printf '%s [%s] ' "$1" "$hint" >&2
      reply=$(read_answer)
      reply=${reply:-$2}
      case "$reply" in [yYnN]*) break ;; esac
    done
  fi
  case "$reply" in [yY]*) return 0 ;; *) return 1 ;; esac
}

# ask_choice "Question" default option... -> prints the chosen option
ask_choice() {
  local q=$1 def=$2 i reply
  shift 2
  printf '%s\n' "$q" >&2
  i=1
  for opt in "$@"; do
    printf '  %d) %s%s\n' "$i" "$opt" "$([ "$opt" = "$def" ] && echo ' (default)')" >&2
    i=$((i + 1))
  done
  if [ "$ASSUME_YES" = 1 ]; then
    printf '%s\n' "$def"
    return
  fi
  while :; do
    printf 'Enter 1-%d: ' "$#" >&2
    reply=$(read_answer)
    [ -z "$reply" ] && { printf '%s\n' "$def"; return; }
    if [[ "$reply" =~ ^[0-9]+$ ]] && [ "$reply" -ge 1 ] && [ "$reply" -le "$#" ]; then
      printf '%s\n' "${!reply}"
      return
    fi
  done
}

# ask_text "Question" default -> prints the answer
ask_text() {
  local reply
  if [ "$ASSUME_YES" = 1 ]; then
    printf '%s [%s] (default)\n' "$1" "$2" >&2
    printf '%s\n' "$2"
    return
  fi
  printf '%s [%s] ' "$1" "$2" >&2
  reply=$(read_answer)
  printf '%s\n' "${reply:-$2}"
}

# --- Checks ---

check_hook_policy() {
  local f
  for f in /etc/claude-code/managed-settings.json /etc/claude-code/managed-settings.d/*.json; do
    [ -r "$f" ] || continue
    if jq -e '.allowManagedHooksOnly == true or .disableAllHooks == true' "$f" >/dev/null 2>&1; then
      warn "$f blocks user hooks (allowManagedHooksOnly or disableAllHooks). The hook will not run."
    fi
  done
  if [ -r "$SETTINGS" ] && jq -e '.disableAllHooks == true' "$SETTINGS" >/dev/null 2>&1; then
    warn "$SETTINGS sets disableAllHooks. The hook will not run until you remove that setting."
  fi
}

# Installs missing apt packages. Arguments are command:package pairs.
need_commands() {
  local pair cmd pkg missing=()
  for pair in "$@"; do
    cmd=${pair%%:*} pkg=${pair#*:}
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$pkg")
  done
  [ ${#missing[@]} -eq 0 ] && return
  say "Missing packages: ${missing[*]}"
  ask_yn "Install them with 'sudo apt-get install ${missing[*]}'?" y \
    || die "these packages are required: ${missing[*]}"
  # Fresh systems may have no package lists yet. With -y, apt must not ask either.
  sudo apt-get update
  if [ "$ASSUME_YES" = 1 ]; then
    sudo apt-get install -y "${missing[@]}"
  else
    sudo apt-get install "${missing[@]}"
  fi
}

find_uv() {
  command -v uv 2>/dev/null && return
  [ -x "$HOME/.local/bin/uv" ] && echo "$HOME/.local/bin/uv" && return
  return 1
}

ensure_uv() {
  UV=$(find_uv) && return
  say "uv is not installed. It is needed to install $ENGINE."
  echo "The official installer downloads and runs a script from https://astral.sh/uv/install.sh." >&2
  ask_yn "Install uv with the official installer?" n \
    || die "install uv (https://docs.astral.sh/uv/getting-started/installation/), then run this script again."
  curl -LsSf https://astral.sh/uv/install.sh | sh
  UV=$(find_uv) || die "uv is still not found after the install."
}

# Prints the Python interpreter of a piper-tts command, if the command is piper-tts.
# This also rejects the unrelated 'piper' apt package (a gaming mouse tool).
# It tries the shebang interpreter (also '#!/usr/bin/env python3'), then the python next to
# the script, which covers virtual environments whose launcher starts with '#!/bin/sh'.
piper_python() {
  local bin=$1 script line py
  local -a words
  [ -x "$bin" ] || return 1
  script=$(readlink -f "$bin")
  line=$(head -1 "$script")
  case "$line" in '#!'*) read -r -a words <<<"${line#\#!}" ;; *) words=() ;; esac
  local interpreter=${words[0]:-} argument=${words[1]:-}
  for py in \
    "$interpreter" \
    "$([ "${interpreter##*/}" = env ] && command -v "$argument" 2>/dev/null || true)" \
    "${script%/*}/python"; do
    if [ -n "$py" ] && [ -x "$py" ] && "$py" -c 'import piper_tts' 2>/dev/null; then
      echo "$py"
      return 0
    fi
  done
  return 1
}

# Reads settings.json into SETTINGS_JSON. A missing or empty file counts as no settings.
# Anything else must be one JSON object.
load_settings() {
  SETTINGS_JSON='{}'
  [ -f "$SETTINGS" ] || return 0
  SETTINGS_JSON=$(jq -s 'if length == 0 then {}
    elif length == 1 and (.[0] | type) == "object" then .[0]
    else error("not one JSON object") end' "$SETTINGS" 2>/dev/null) \
    || die "$SETTINGS is not a JSON object. Fix it, then run this script again."
}

# Prints the SPEAK_SPEED of the registered read-aloud Stop hook, but only when that hook uses
# ENGINE. A speed chosen for another engine does not carry over, because the engines differ.
registered_speed() {
  local cmd engine=espeak-ng
  cmd=$(jq -r '[.hooks.Stop[]?.hooks[]? | .command // "" | select(test("speak-reply\\.sh"))][0] // empty' \
    <<<"$SETTINGS_JSON")
  [[ "$cmd" =~ (^|[[:space:]])SPEAK_ENGINE=([^[:space:]]+) ]] && engine=${BASH_REMATCH[2]}
  [ "$engine" = "$1" ] || return 0
  if [[ "$cmd" =~ (^|[[:space:]])SPEAK_SPEED=([0-9.]+) ]]; then
    echo "${BASH_REMATCH[2]}"
  fi
}

# --- Engines ---

install_espeak_ng() {
  need_commands espeak-ng:espeak-ng
  if [ -n "$VOICE" ]; then
    espeak-ng -v "$VOICE" -w /dev/null "test" 2>/dev/null \
      || die "espeak-ng does not know the voice '$VOICE'. List voices with: espeak-ng --voices"
  fi
  # Written even when empty, so an ESPEAK_VOICE in Claude Code's environment cannot override it
  HOOK_ENV+=("ESPEAK_VOICE=$VOICE")
}

install_piper() {
  local bin='' py='' candidate
  need_commands aplay:alsa-utils

  say "Looking for Piper"
  for candidate in "$HOME/.local/bin/piper" "$(command -v piper 2>/dev/null || true)"; do
    if [ -n "$candidate" ] && py=$(piper_python "$candidate"); then
      bin=$candidate
      break
    fi
  done

  if [ -z "$bin" ]; then
    echo "Piper is not installed." >&2
    ensure_uv
    ask_yn "Install Piper with 'uv tool install piper-tts'?" y || die "Piper is required for the piper engine."
    "$UV" tool install piper-tts
    bin=$("$UV" tool dir --bin)/piper
    py=$(piper_python "$bin") || die "Piper was installed, but $bin does not work."
  fi
  echo "Using $bin" >&2

  if [ -f "$PIPER_DATA_DIR/$VOICE.onnx" ] && [ -f "$PIPER_DATA_DIR/$VOICE.onnx.json" ]; then
    say "Voice $VOICE is already in $PIPER_DATA_DIR"
  else
    say "Downloading voice $VOICE to $PIPER_DATA_DIR"
    mkdir -p "$PIPER_DATA_DIR"
    "$py" -m piper_tts.download_voices "$VOICE" --data-dir "$PIPER_DATA_DIR" \
      && [ -f "$PIPER_DATA_DIR/$VOICE.onnx" ] \
      || die "could not download '$VOICE'. Check the voice name (list: $py -m piper_tts.download_voices) and your network, then run this script again."
  fi

  HOOK_ENV+=("PIPER_VOICE=$VOICE" "PIPER_BIN=$bin" "PIPER_DATA_DIR=$PIPER_DATA_DIR")
}

install_kokoro() {
  local py=$KOKORO_DIR/bin/python wav
  need_commands espeak-ng:espeak-ng aplay:alsa-utils

  if [ -x "$py" ] && "$py" -c 'import kokoro' 2>/dev/null; then
    say "Kokoro is already installed in $KOKORO_DIR"
  else
    echo "Kokoro is not installed. It needs about 1.6 GB of disk space, and it waits about 15 seconds or more before each reply." >&2
    ask_yn "Install Kokoro in $KOKORO_DIR?" y || die "Kokoro is required for the kokoro engine."
    ensure_uv
    "$UV" venv --seed --python 3.12 "$KOKORO_DIR"
    if command -v nvidia-smi >/dev/null 2>&1 \
      && ask_yn "An NVIDIA GPU was found. Install the GPU build of PyTorch (several GB larger)?" n; then
      :
    else
      "$UV" pip install --python "$py" torch --index-url https://download.pytorch.org/whl/cpu
    fi
    "$UV" pip install --python "$py" 'kokoro>=0.9.4' soundfile
  fi

  # The first run downloads the model, the voice, and a spaCy language model.
  # The hook runs Kokoro offline, so this download must happen now.
  say "Downloading the Kokoro model and voice $VOICE (the first time takes a few minutes)"
  wav=$(mktemp --suffix=.wav)
  if ! echo "Kokoro is ready." | "$py" -m kokoro --voice "$VOICE" -o "$wav" >/dev/null; then
    rm -f "$wav"
    die "Kokoro could not use the voice '$VOICE'. See https://huggingface.co/hexgrad/Kokoro-82M/blob/main/VOICES.md"
  fi
  rm -f "$wav"

  HOOK_ENV+=("KOKORO_VOICE=$VOICE" "KOKORO_PYTHON=$py")
}

# --- Hook ---

# Copies or symlinks SRC to DEST, as INSTALL_MODE says. MODE is the file mode for a copy.
place_file() {
  local src=$1 dest=$2 mode=$3
  mkdir -p "$(dirname "$dest")"
  if [ "$INSTALL_MODE" = symlink ]; then
    if [ "$(readlink -f "$dest" 2>/dev/null)" = "$src" ]; then
      echo "$dest is already a symlink to this directory." >&2
      return
    fi
  elif [ -f "$dest" ] && [ ! -L "$dest" ] && cmp -s "$src" "$dest"; then
    echo "$dest is already up to date." >&2
    return
  fi

  if [ -e "$dest" ] || [ -L "$dest" ]; then
    if [ -f "$dest" ] && [ ! -L "$dest" ]; then
      ask_yn "$dest exists and is different. Replace it? (A backup is kept.)" y || die "stopped. $dest was not changed."
      cp -p "$dest" "$dest.bak-$STAMP"
      echo "Backup: $dest.bak-$STAMP" >&2
    fi
    rm -f "$dest"
  fi

  if [ "$INSTALL_MODE" = symlink ]; then
    ln -s "$src" "$dest"
  else
    install -m "$mode" "$src" "$dest"
  fi
}

install_files() {
  local def=copy
  [ -L "$HOOK" ] && def=symlink

  say "Installing the hook script to $HOOK"
  INSTALL_MODE=$(ask_choice "Install the files as copies, or as symlinks to $SRC_DIR (they then follow changes in this directory)?" \
    "$def" copy symlink)
  place_file "$SRC_DIR/speak-reply.sh" "$HOOK" 755

  # Speech is off by default, so /read-aloud is the only way to turn it on
  say "Installing the /read-aloud command to $SKILL"
  place_file "$SRC_DIR/skills/read-aloud/SKILL.md" "$SKILL" 644
}

register_hook() {
  local env='' var stop_cmd expand_cmd current wanted settings target tmp
  for var in "${HOOK_ENV[@]}"; do
    env+="${var%%=*}=$(printf '%q' "${var#*=}") "
  done
  stop_cmd=$env$(printf '%q' "$HOOK")
  expand_cmd="$stop_cmd --command"
  # One line per handler: event, matcher, and command, so a changed matcher also counts
  wanted=$(jq -rn --arg stop "$stop_cmd" --arg expand "$expand_cmd" \
    '"Stop: \($stop)", "UserPromptExpansion ^read-aloud$: \($expand)"' | sort)

  say "Registering the hooks in $SETTINGS"
  mkdir -p "$CLAUDE_DIR"
  # Read the file again: an engine install can take minutes, and the file may have changed
  load_settings
  settings=$SETTINGS_JSON

  current=$(jq -r '(.hooks // {}) | to_entries[]
    | select(.key == "Stop" or .key == "UserPromptExpansion") | .key as $event
    | .value[]? | (if (.matcher // "") != "" then " \(.matcher)" else "" end) as $matcher
    | .hooks[]? | select((.command // "") | test("speak-reply\\.sh"))
    | "\($event)\($matcher): \(.command)"' <<<"$settings" | sort)
  if [ "$current" = "$wanted" ]; then
    echo "The hooks are already registered." >&2
    return
  fi
  if [ -n "$current" ]; then
    printf 'Read-aloud hooks are already registered:\n%s\n' "$current" | sed 's/^/  /' >&2
    printf 'New hooks:\n%s\n' "$wanted" | sed 's/^/  /' >&2
    ask_yn "Replace them?" y || { echo "The existing hooks were kept." >&2; return; }
  fi

  # Write a new file next to the real one, then rename it over the real one, so Claude Code never
  # reads a half-written file. Follow a symlink first, so a symlinked settings.json stays one.
  target=$(readlink -f "$SETTINGS")
  tmp=$(mktemp "${target%/*}/.settings.json.XXXXXX")
  # Global, because the EXIT trap runs after this function's locals are gone
  SETTINGS_TMP=$tmp
  trap 'rm -f "$SETTINGS_TMP"' EXIT
  # Remove only the read-aloud handlers, then add the new ones. Other hooks stay.
  jq --arg stop "$stop_cmd" --arg expand "$expand_cmd" '
    def is_reader: (.command // "") | test("speak-reply\\.sh");
    # Change only entries that hold a read-aloud handler; keep every other entry as it is
    def without_reader:
      [ (. // [])[]
        | if (.hooks | type) == "array" and any(.hooks[]; is_reader)
          then .hooks |= map(select(is_reader | not)) | select(.hooks | length > 0)
          else . end ];
    .hooks //= {}
    | .hooks.Stop = ((.hooks.Stop | without_reader) + [ { hooks: [ { type: "command", command: $stop } ] } ])
    | .hooks.UserPromptExpansion = ((.hooks.UserPromptExpansion | without_reader)
        + [ { matcher: "^read-aloud$", hooks: [ { type: "command", command: $expand } ] } ])
    ' <<<"$settings" >"$tmp"

  # Report success only if the new settings hold both hooks
  if ! jq -e --arg stop "$stop_cmd" --arg expand "$expand_cmd" '
    ([.hooks.Stop[].hooks[]?.command] | index($stop) != null)
    and ([.hooks.UserPromptExpansion[] | select(.matcher == "^read-aloud$") | .hooks[]?.command]
      | index($expand) != null)' "$tmp" >/dev/null; then
    rm -f "$tmp"
    die "the new settings do not contain both hooks. $SETTINGS was not changed."
  fi

  if [ -f "$target" ]; then
    cp -p "$target" "$SETTINGS.bak-$STAMP"
    echo "Backup: $SETTINGS.bak-$STAMP" >&2
    chmod --reference="$target" "$tmp"
  else
    # The file can hold secrets, such as tokens in env, so a new one is private
    chmod 600 "$tmp"
  fi
  mv -f "$tmp" "$target"
  trap - EXIT
  printf 'Registered:\n%s\n' "$wanted" | sed 's/^/  /' >&2
}

test_hook() {
  ask_yn "Play a test sentence now?" y || return 0
  if printf 'The read aloud hook is ready.\n' | env "${HOOK_ENV[@]}" "$HOOK" --speak; then
    echo "If you did not hear the sentence, check your audio output." >&2
  else
    warn "the test failed. See the troubleshooting section in $SRC_DIR/README.md."
  fi
}

# --- Main ---

while [ $# -gt 0 ]; do
  case "$1" in
    -y | --yes) ASSUME_YES=1 ;;
    --speed) [ $# -ge 2 ] || { usage >&2; exit 2; }; SPEED=$2; shift ;;
    --speed=*) SPEED=${1#--speed=} ;;
    -h | --help) usage; exit 0 ;;
    -*) usage >&2; exit 2 ;;
    *)
      if [ -z "$ENGINE" ]; then ENGINE=$1
      elif [ -z "$VOICE" ]; then VOICE=$1
      else usage >&2; exit 2
      fi
      ;;
  esac
  shift
done

# Every question reads the terminal inside $(...), where a failure cannot stop this script.
# So check here, once, that the terminal can be opened (-r on /dev/tty is not enough).
if [ "$ASSUME_YES" != 1 ] && ! { : </dev/tty; } 2>/dev/null; then
  die "no terminal for the wizard. Run with -y to use the default answers."
fi

need_commands jq:jq setsid:util-linux
load_settings

[ -n "$ENGINE" ] || ENGINE=$(ask_choice "Which speech engine do you want to use?" piper espeak-ng piper kokoro)
case "$ENGINE" in
  espeak-ng) DEFAULT_VOICE='' ;;
  piper) DEFAULT_VOICE=en_US-lessac-medium ;;
  kokoro) DEFAULT_VOICE=af_heart ;;
  *) usage >&2; die "unknown engine '$ENGINE'" ;;
esac
if [ -z "$VOICE" ] && [ -n "$DEFAULT_VOICE" ]; then
  VOICE=$(ask_text "Which $ENGINE voice?" "$DEFAULT_VOICE")
fi
# The hook knows each engine's default speed; the installer does not keep its own copy
ENGINE_SPEED=$(SPEAK_ENGINE=$ENGINE SPEAK_SPEED='' "$SRC_DIR/speak-reply.sh" --default-speed)
if [ -z "$SPEED" ]; then
  # Default to the speed of the read-aloud hook that is already registered for this engine
  DEFAULT_SPEED=$(registered_speed "$ENGINE")
  SPEED=$(ask_text "Speech speed (1 is normal, 1.5 is 1.5 times faster)?" "${DEFAULT_SPEED:-$ENGINE_SPEED}")
fi
# The hook's own check, so the installer and the hook accept the same values
if ! PROBLEM=$(SPEAK_ENGINE=$ENGINE SPEAK_SPEED=$SPEED "$SRC_DIR/speak-reply.sh" --check 2>&1); then
  die "${PROBLEM#speak-reply: }"
fi

check_hook_policy

case "$ENGINE" in
  espeak-ng) install_espeak_ng ;;
  piper) install_piper ;;
  kokoro) install_kokoro ;;
esac
# Write every setting, even a default: Claude Code passes its own environment to hooks, so an
# exported SPEAK_SPEED or PIPER_DATA_DIR would otherwise change what the hook does
HOOK_ENV=("SPEAK_ENGINE=$ENGINE" "${HOOK_ENV[@]}" "SPEAK_SPEED=$SPEED")

install_files
register_hook
test_hook

say "Done"
echo "Speech is off by default. Type /read-aloud in a Claude Code session to turn it on for that session." >&2
echo "Run /hooks in Claude Code to confirm that the hooks are loaded." >&2
