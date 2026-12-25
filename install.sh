#!/bin/bash
# Agent Huddle installer (macOS). Safe to run again: it updates an existing install in place.
#   ./install.sh
# What it does:
#   1. builds the widget from source (app/main.swift) and copies it to ~/Applications
#   2. copies the hook (hook/main.swift) to ~/.agent-huddle/
#   3. adds the hooks to ~/.claude/settings.json (your other settings stay as they are; a backup is saved)
#   4. starts the widget now and at every login (launchd)
#   5. legt die kleine Claude-Code-Erweiterung für die Planlimits nach ~/.claude/skills/agent-huddle-limits
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
LABEL="com.agenthuddle.widget"
STATE="$HOME/.agent-huddle"
APP="$HOME/Applications/Agent Huddle.app"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

say()  { printf '\033[1m%s\033[0m\n' "$*"; }
fail() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

[[ "$(uname)" == "Darwin" ]] || fail "Agent Huddle is macOS only."
command -v swiftc >/dev/null || fail "Swift isn't installed. Run: xcode-select --install   then run ./install.sh again."
NODE="$(command -v node || true)"
[[ -n "$NODE" ]] || fail "Node.js isn't installed (Claude Code's hooks run it). Get it from https://nodejs.org, then run ./install.sh again."
[[ "$("$NODE" -p 'process.versions.node.split(".")[0]')" -ge 18 ]] || fail "Node.js 18 or newer is needed (you have $("$NODE" -v))."

say "1/5 Building the widget…"
BUILD_LOG="$(mktemp)"
if ! "$HERE/build.sh" >"$BUILD_LOG" 2>&1; then
  grep -E "error" "$BUILD_LOG" >&2 || cat "$BUILD_LOG" >&2
  fail "the build failed (full log: $BUILD_LOG)"
fi
rm -f "$BUILD_LOG"

say "2/5 Installing to ~/Applications…"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
pkill -f "Agent Huddle.app/Contents/MacOS/AgentHuddle" 2>/dev/null || true
mkdir -p "$HOME/Applications"
rm -rf "$APP"
ditto "$HERE/Agent Huddle.app" "$APP"
mkdir -p "$STATE/commands"
rm -f "$STATE/server.json"  # sonst hält ein alter Stand den Start weiter unten für erledigt
chmod 700 "$STATE"
cp "$APP/Contents/MacOS/hook" "$STATE/hook.neu"
mv -f "$STATE/hook.neu" "$STATE/hook"

say "3/5 Adding hooks to ~/.claude/settings.json…"
"$NODE" "$HERE/hooks.mjs" add

say "4/5 Starting the widget (and at every login)…"
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>$APP/Contents/MacOS/AgentHuddle</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardErrorPath</key><string>$STATE/launchd.err</string>
</dict>
</plist>
PLIST
launchctl bootstrap "gui/$(id -u)" "$PLIST"
for _ in $(seq 1 30); do
  [[ -f "$STATE/server.json" ]] && pgrep -f "$APP/Contents/MacOS/AgentHuddle" >/dev/null && break
  sleep 0.5
done
pgrep -f "$APP/Contents/MacOS/AgentHuddle" >/dev/null || echo "  (still starting: macOS sometimes needs a few seconds the first time)"

say "5/5 Limit-Anzeige…"
MOD="$HOME/.claude/skills/agent-huddle-limits"
mkdir -p "$MOD/hooks" "$MOD/.claude-plugin"
cp "$HERE/limit-mod/.claude-plugin/plugin.json" "$MOD/.claude-plugin/plugin.json"
cp "$HERE/limit-mod/hooks/hooks.json" "$MOD/hooks/hooks.json"
sed "s|__STATE__|$STATE|g" "$HERE/limit-mod/hooks/register.js" > "$MOD/hooks/register.js"

echo
say "Fertig. Agent Huddle läuft."
echo "Entfernen: ./uninstall.sh"
