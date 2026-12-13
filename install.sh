#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")"
[[ $(uname -s) = Darwin ]] || { echo "macOS is required."; exit 1; }
label=local.codex-discord-presence
domain="gui/$(id -u)"
folder="$HOME/Library/Application Support/CodexDiscordPresence"
plist="$HOME/Library/LaunchAgents/$label.plist"
swift build -c release
bin="$(swift build -c release --show-bin-path)/CodexPresence"
"$bin" --status
mkdir -p "$folder" "$HOME/Library/LaunchAgents"
cp LaunchAgent.plist "$folder/agent.plist"
plutil -insert Program -string "$folder/CodexPresence" "$folder/agent.plist"
if [[ -n "${CODEX_HOME:-}" ]]; then
    plutil -insert EnvironmentVariables -dictionary "$folder/agent.plist"
    plutil -insert EnvironmentVariables.CODEX_HOME -string "$CODEX_HOME" "$folder/agent.plist"
fi
plutil -lint "$folder/agent.plist"
if launchctl print "$domain/$label" >/dev/null 2>&1; then
    launchctl bootout "$domain/$label"
fi
install -m 700 "$bin" "$folder/CodexPresence"
install -m 600 "$folder/agent.plist" "$plist"
launchctl enable "$domain/$label"
launchctl bootstrap "$domain" "$plist"
sleep 2
launchctl print "$domain/$label" | grep -q "state = running" || { echo "Service failed to start."; exit 1; }
launchctl print "$domain/$label" | grep -E 'state =|pid ='
