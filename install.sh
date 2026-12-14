#!/bin/bash
set -euo pipefail
umask 077
[[ $(uname -s) = Darwin ]] || { echo "macOS is required."; exit 1; }
if [[ -n "${CODEX_HOME:-}" ]]; then
    CODEX_HOME="$(cd -- "$CODEX_HOME" && pwd -P)"
    export CODEX_HOME
fi
cd "$(dirname "$0")"
label=local.codex-discord-presence
domain="gui/$(id -u)"
folder="$HOME/Library/Application Support/CodexDiscordPresence"
plist="$HOME/Library/LaunchAgents/$label.plist"
binary="$folder/CodexPresence"
status="$HOME/.config/codex-discord-presence/status"
for target in "$folder" "$binary" "$plist"; do
    [[ ! -L "$target" ]] || { echo "Unexpected symlink in installation."; exit 1; }
done
mkdir -p "$folder" "$HOME/Library/LaunchAgents"
chmod 700 "$folder"
stage="$(mktemp -d "$folder/.update.XXXXXXXX")"
active=0
disabled=0
changed=0
committed=0

restore() {
    local failed=0
    if launchctl print "$domain/$label" >/dev/null 2>&1; then
        launchctl bootout "$domain/$label" || return 1
    fi
    if [[ -f "$stage/previous" ]]; then
        install -m 700 "$stage/previous" "$binary" || failed=1
    else
        rm -f "$binary" || failed=1
    fi
    if [[ -f "$stage/previous.plist" ]]; then
        install -m 600 "$stage/previous.plist" "$plist" || failed=1
    else
        rm -f "$plist" || failed=1
    fi
    if (( active && !failed )); then launchctl bootstrap "$domain" "$plist" || failed=1; fi
    if (( disabled )); then launchctl disable "$domain/$label" || failed=1; fi
    return "$failed"
}

finish() {
    local result=$?
    trap - EXIT INT TERM
    if (( changed && !committed )); then
        if ! restore; then
            echo "Rollback incomplete. Private backup retained in the application support directory." >&2
            exit 1
        fi
        echo "Installation failed. Previous service state restored." >&2
        result=1
    fi
    rm -f "$stage/previous" "$stage/previous.plist" "$stage/new" "$stage/new.plist"
    rmdir "$stage"
    exit "$result"
}
trap finish EXIT
trap 'exit 1' INT TERM
swift build -c release
bin="$(swift build -c release --show-bin-path)/CodexPresence"
install -m 700 "$bin" "$stage/new"
# Existing, unversioned installations used an enabled badge. Fresh installs require opt-in.
legacy=0
if [[ -x "$binary" && -f "$plist" ]]; then
    if saved="$(plutil -extract EnvironmentVariables.PRESENCE_LEGACY_BADGE raw -o - "$plist" 2>/dev/null)"; then
        if [[ "$saved" = 1 ]]; then legacy=1; fi
    else
        legacy=1
    fi
fi
export PRESENCE_LEGACY_BADGE="$legacy"
echo "The card may show the model, activity, thread age and optional lifetime usage badge."
if (( legacy )); then echo "Keeping the previous badge default. Set showTokens to false to opt out."; fi
"$stage/new" --status
install -m 600 LaunchAgent.plist "$stage/new.plist"
plutil -insert Program -string "$binary" "$stage/new.plist"
plutil -insert EnvironmentVariables -dictionary "$stage/new.plist"
plutil -insert EnvironmentVariables.PRESENCE_LEGACY_BADGE -string "$legacy" "$stage/new.plist"
if [[ -n "${CODEX_HOME:-}" ]]; then
    plutil -insert EnvironmentVariables.CODEX_HOME -string "$CODEX_HOME" "$stage/new.plist"
fi
plutil -lint "$stage/new.plist"
if [[ -f "$binary" ]]; then install -m 700 "$binary" "$stage/previous"; fi
if [[ -f "$plist" ]]; then install -m 600 "$plist" "$stage/previous.plist"; fi
if launchctl print-disabled "$domain" | grep -F "\"$label\" => disabled" >/dev/null; then disabled=1; fi
if launchctl print "$domain/$label" >/dev/null 2>&1; then
    [[ -f "$stage/previous.plist" ]] || { echo "Cannot back up the loaded job."; exit 1; }
    active=1
    launchctl bootout "$domain/$label"
fi
changed=1
install -m 700 "$stage/new" "$binary"
install -m 600 "$stage/new.plist" "$plist"
launchctl enable "$domain/$label"
start="$(date +%s)"
launchctl bootstrap "$domain" "$plist"
for (( i=0; i<25; i++ )); do
    if info="$(launchctl print "$domain/$label" 2>/dev/null)" && [[ -f "$status" && ! -L "$status" ]]; then
        pid="$(awk '$1=="pid" && $2=="=" {print $3; exit}' <<< "$info")"
        if [[ "$pid" =~ ^[0-9]+$ && "$info" = *"state = running"* ]] &&
            awk -v since="$start" -v pid="$pid" '
              $1 >= since && $2 == "pid=" pid && !/partial/ &&
              ($3 == "idle" || $3 ~ /^desktop=/ || ($3 == "retrying" && $4 ~ /^discord-/)) {ok=1}
              END {exit !ok}' "$status"; then
            committed=1
            echo "Service running. First local cycle confirmed."
            exit 0
        fi
    fi
    sleep 1
done
echo "No fresh local status from the new service." >&2
exit 1
