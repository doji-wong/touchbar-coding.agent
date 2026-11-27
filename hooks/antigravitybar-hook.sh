#!/bin/sh
# Touchbar Antigravity hook: records what each Gemini Antigravity session is doing.
# Usage (from ~/.gemini/config/hooks.json): antigravitybar-hook.sh idle|working|waiting|done|end
# Writes ~/.gemini/antigravitybar/sessions/<conversation_id> as: state since workStart updated tool
# Always outputs {} on stdout to satisfy the Antigravity hooks JSON contract without altering behavior.

state="$1"
dir="$HOME/.gemini/antigravitybar/sessions"
mkdir -p "$dir" 2>/dev/null

input=$(cat)
field() { printf '%s' "$input" | plutil -extract "$1" raw -o - - 2>/dev/null || true; }

sid=$(field conversationId)
case "$sid" in *"Could not extract"*) sid="" ;; esac
tool=$(field toolCall.name)
case "$tool" in *"Could not extract"*) tool="" ;; esac
tool=$(printf '%s' "$tool" | tr -cd 'A-Za-z0-9_.-')
event=$(field hookEventName)
case "$event" in *"Could not extract"*) event="" ;; esac
reason=$(field terminationReason)
case "$reason" in *"Could not extract"*) reason="" ;; esac

# Show "Needs you" when Antigravity pauses to ask the user a question.
if [ "$event" = "PreToolUse" ] && { [ "$tool" = "ask_question" ] || [ "$tool" = "notify_user" ]; }; then
  state="waiting"
fi
# Return to idle rather than celebrating if the user canceled the turn.
if [ "$event" = "Stop" ] && [ "$reason" = "USER_CANCELED" ]; then
  state="idle"
fi

[ -z "$sid" ] && sid=default
sid=$(printf '%s' "$sid" | tr -cd 'A-Za-z0-9_-')
f="$dir/$sid"

# Remember where this session's transcript lives (the app reads model + token usage from it).
meta="$HOME/.gemini/antigravitybar/meta"
transcript=$(field transcriptPath); case "$transcript" in *"Could not extract"*) transcript="" ;; esac
cwd=$(field cwd); case "$cwd" in *"Could not extract"*) cwd="" ;; esac
if [ -n "$transcript" ] && [ "$state" != "end" ]; then
  mkdir -p "$meta" 2>/dev/null
  # Lines 3-4: the app hosting this session (so tapping the bar can bring it forward).
  # Worked out once per session: bundle id the app passed down, and our ancestor pids.
  app=""; chain=""
  if [ -f "$meta/$sid" ]; then
    app=$(sed -n 3p "$meta/$sid"); chain=$(sed -n 4p "$meta/$sid")
  fi
  if [ -z "$chain" ]; then
    app=$(printf '%s' "${__CFBundleIdentifier:-}" | tr -cd 'A-Za-z0-9._-')
    p=$PPID; i=0
    while [ -n "$p" ] && [ "$p" -gt 1 ] 2>/dev/null && [ $i -lt 15 ]; do
      chain="$chain $p"
      p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
      i=$((i + 1))
    done
    chain=${chain# }
  fi
  printf '%s\n%s\n%s\n%s\n' "$transcript" "$cwd" "$app" "$chain" > "$meta/$sid"
fi

if [ "$state" = "end" ]; then
  rm -f "$f" "$HOME/.gemini/antigravitybar/meta/$sid"
  printf '{}\n'
  exit 0
fi

now=$(date +%s)
pstate=""; psince=$now; pwork=$now
if [ -f "$f" ]; then
  read -r pstate psince pwork _rest < "$f"
fi

since=$now; work=$now
case "$state" in
  working)
    if [ "$pstate" = "working" ] || [ "$pstate" = "waiting" ]; then work=$pwork; fi
    [ "$pstate" = "working" ] && since=$psince
    ;;
  waiting|done)
    if [ "$pstate" = "working" ] || [ "$pstate" = "waiting" ]; then work=$pwork; fi
    [ "$pstate" = "$state" ] && since=$psince
    ;;
esac

printf '%s %s %s %s %s\n' "$state" "$since" "$work" "$now" "$tool" > "$f.tmp" && mv -f "$f.tmp" "$f"
printf '{}\n'
exit 0
