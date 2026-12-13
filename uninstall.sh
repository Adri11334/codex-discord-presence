#!/bin/bash
set -euo pipefail
label=local.codex-discord-presence
service="gui/$(id -u)/$label"
if launchctl print "$service" >/dev/null 2>&1; then
    launchctl bootout "$service"
fi
folder="$HOME/Library/Application Support/CodexDiscordPresence"
rm -f "$HOME/Library/LaunchAgents/$label.plist" "$folder/CodexPresence" "$folder/agent.plist"
echo "Service removed. Settings and token cache retained in ~/.config/codex-discord-presence."
