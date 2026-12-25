#!/bin/bash
# Removes everything install.sh added: the widget, its login item, its hooks and the limits extension.
# Your other Claude Code settings are left as they are.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
LABEL="com.agenthuddle.widget"
STATE="$HOME/.agent-huddle"
APP="$HOME/Applications/Agent Huddle.app"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
pkill -f "Agent Huddle.app/Contents/MacOS/AgentHuddle" 2>/dev/null
rm -f "$PLIST"
rm -rf "$APP"
echo "removed the widget and its login item"

if command -v node >/dev/null; then
  node "$HERE/hooks.mjs" remove
else
  echo "Node.js not found: remove the entries that run .agent-huddle/hook.js from ~/.claude/settings.json by hand"
fi

rm -rf "$HOME/.claude/skills/agent-huddle-limits"
defaults delete "$LABEL" 2>/dev/null   # the widget's saved window position

rm -rf "$STATE"
echo "Agent Huddle is uninstalled."
