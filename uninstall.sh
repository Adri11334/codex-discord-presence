#!/bin/bash
set -euo pipefail
if (( $# > 1 )) || [[ -n "${1:-}" && "$1" != "--purge-cache" ]]; then
    echo "Usage: ./uninstall.sh [--purge-cache]" >&2
    exit 64
fi
label=local.codex-discord-presence
service="gui/$(id -u)/$label"
folder="$HOME/Library/Application Support/CodexDiscordPresence"
settings="$HOME/.config/codex-discord-presence"
[[ ! -L "$folder" ]] || { echo "Unexpected application symlink."; exit 1; }
if launchctl print "$service" >/dev/null 2>&1; then
    launchctl bootout "$service"
fi
rm -f "$HOME/Library/LaunchAgents/$label.plist" "$folder/CodexPresence" "$folder/agent.plist"
if [[ "${1:-}" == "--purge-cache" ]]; then
    [[ ! -L "$settings" ]] || { echo "Unexpected settings symlink."; exit 1; }
    rm -f "$settings"/{account-usage-v1.json,account-usage-v2.json,baselines-v1.json,cloud-starts.json,private-key,status}
    echo "Service and caches removed. Configuration retained."
else
    echo "Service removed. Configuration and caches retained."
fi
