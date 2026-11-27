#!/bin/sh
# Builds Touchbar Antigravity, installs the Gemini Antigravity hooks, and (optionally) starts it at login.
#   ./install.sh            build + hooks + launch
#   ./install.sh --login    also start Touchbar Antigravity automatically when you log in
#   ./install.sh --uninstall
set -e
cd "$(dirname "$0")"
HOOK_DIR="$HOME/.gemini/antigravitybar"
HOOKS_JSON="$HOME/.gemini/config/hooks.json"
AGENT="$HOME/Library/LaunchAgents/com.touchbarantigravity.app.plist"

if [ "$1" = "--uninstall" ]; then
  if [ -f "$HOOKS_JSON" ]; then
    python3 - "$HOOKS_JSON" <<'PY'
import json, sys
p = sys.argv[1]
s = json.load(open(p))
s.pop("antigravitybar", None)
json.dump(s, open(p, "w"), indent=2)
PY
  fi
  launchctl unload "$AGENT" 2>/dev/null || true
  rm -f "$AGENT"; pkill -x TouchbarAntigravity || true
  rm -rf "$HOOK_DIR"
  echo "Touchbar Antigravity removed."
  exit 0
fi

./build.sh
mkdir -p "$HOOK_DIR" "$(dirname "$HOOKS_JSON")"
cp hooks/antigravitybar-hook.sh "$HOOK_DIR/antigravitybar-hook.sh"
chmod +x "$HOOK_DIR/antigravitybar-hook.sh"

[ -f "$HOOKS_JSON" ] && cp "$HOOKS_JSON" "$HOOKS_JSON.antigravitybar-backup"
python3 - "$HOOKS_JSON" <<'PY'
import json, os, sys
p = sys.argv[1]
s = json.load(open(p)) if os.path.exists(p) else {}
cmd = lambda st: "~/.gemini/antigravitybar/antigravitybar-hook.sh " + st
s["antigravitybar"] = {
    "SessionStart": [
        {"type": "command", "command": cmd("idle"), "timeout": 5}
    ],
    "PreInvocation": [
        {"type": "command", "command": cmd("working"), "timeout": 5}
    ],
    "PreToolUse": [
        {
            "matcher": "*",
            "hooks": [
                {"type": "command", "command": cmd("working"), "timeout": 5}
            ]
        }
    ],
    "PostToolUse": [
        {
            "matcher": "*",
            "hooks": [
                {"type": "command", "command": cmd("working"), "timeout": 5}
            ]
        }
    ],
    "Stop": [
        {"type": "command", "command": cmd("done"), "timeout": 5}
    ]
}
json.dump(s, open(p, "w"), indent=2)
print("Hooks installed in", p)
PY

if [ "$1" = "--login" ]; then
  mkdir -p "$HOME/Library/LaunchAgents"
  cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.touchbarantigravity.app</string>
  <key>ProgramArguments</key><array><string>$(pwd)/build/Touchbar Antigravity.app/Contents/MacOS/TouchbarAntigravity</string></array>
  <key>RunAtLoad</key><true/>
</dict></plist>
PLIST
  launchctl unload "$AGENT" 2>/dev/null || true
  launchctl load "$AGENT"
  echo "Touchbar Antigravity will start at login."
fi

pkill -x TouchbarAntigravity 2>/dev/null || true
sleep 0.5
open "build/Touchbar Antigravity.app"
echo "Touchbar Antigravity is running. Look at your Touch Bar."
