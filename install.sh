#!/bin/bash
set -euo pipefail
umask 077
[[ $(uname -s) = Darwin ]] || { echo "macOS is required."; exit 1; }
resolve_root() {
    local path="$1"
    if [[ "$path" = *[[:cntrl:]]* ]] ||
        ! CODEX_HOME="$(CDPATH= cd -P -- "$path" 2>/dev/null && pwd -P)"; then
        echo "Cannot confirm the Codex directory. Provide an existing CODEX_HOME." >&2
        exit 1
    fi
    export CODEX_HOME
}
inherit_root=0
if [[ -z "${CODEX_HOME+x}" ]]; then inherit_root=1; fi
if [[ -n "${CODEX_HOME:-}" ]]; then resolve_root "$CODEX_HOME"; else unset CODEX_HOME; fi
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
for target in "$binary" "$plist"; do
    [[ ! -e "$target" || ( -f "$target" && -O "$target" ) ]] ||
        { echo "Unexpected installation file."; exit 1; }
done

invalid_agent() {
    echo "Cannot verify the previous LaunchAgent. Installation left unchanged." >&2
    exit 1
}
value() { plutil -extract "$1" raw -expect "$2" -o - "$plist" 2>/dev/null; }
has_key() { plutil -type "$1" "$plist" >/dev/null 2>&1; }

legacy=0
if [[ -f "$plist" ]]; then
    plutil -lint "$plist" >/dev/null 2>&1 || invalid_agent
    [[ "$(value Label string)" = "$label" && "$(value Program string)" = "$binary" &&
        "$(value ProgramArguments array)" = 2 && "$(value ProgramArguments.0 string)" = CodexPresence &&
        "$(value ProgramArguments.1 string)" = --run ]] || invalid_agent
    if has_key EnvironmentVariables; then value EnvironmentVariables dictionary >/dev/null || invalid_agent; fi
    if has_key EnvironmentVariables.PRESENCE_LEGACY_BADGE; then
        legacy="$(value EnvironmentVariables.PRESENCE_LEGACY_BADGE string)" || invalid_agent
        [[ "$legacy" = 0 || "$legacy" = 1 ]] || invalid_agent
    elif [[ -x "$binary" ]] && ! has_key Umask; then
        # Only the complete original service format had no marker and no Umask.
        [[ "$(value RunAtLoad bool)" = true && "$(value KeepAlive bool)" = true &&
            "$(value ProcessType string)" = Background && "$(value ThrottleInterval integer)" = 20 ]] ||
            invalid_agent
        legacy=1
    fi
    if (( inherit_root )) && has_key EnvironmentVariables.CODEX_HOME; then
        prior_root="$(value EnvironmentVariables.CODEX_HOME string)" || invalid_agent
        [[ "$prior_root" = /* ]] || invalid_agent
        resolve_root "$prior_root"
    fi
fi
mkdir -p "$folder" "$HOME/Library/LaunchAgents"
chmod 700 "$folder"
stage="$(mktemp -d "$folder/.update.XXXXXXXX")"
active=0
disabled=0
changed=0
replacing=0
committed=0

restore() {
    local failed=0
    if launchctl print "$domain/$label" >/dev/null 2>&1; then
        # A failed bootout may have left the original service running.
        if (( !replacing )); then return 0; fi
        launchctl bootout "$domain/$label" || return 1
    fi
    if (( replacing )); then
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
    fi
    if (( active && !failed )); then
        if (( disabled )); then launchctl enable "$domain/$label" || failed=1; fi
        launchctl bootstrap "$domain" "$plist" || failed=1
        launchctl print "$domain/$label" >/dev/null 2>&1 || failed=1
    fi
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
export PRESENCE_LEGACY_BADGE="$legacy"
echo "The card may show the model, active agents, longest active turn and optional lifetime usage badge."
if (( legacy )); then echo "Keeping the previous badge default. Set showTokens to false to opt out."; fi
"$stage/new" --status
install -m 600 LaunchAgent.plist "$stage/new.plist"
plutil -insert Program -string "$binary" "$stage/new.plist"
plutil -insert EnvironmentVariables -dictionary "$stage/new.plist"
plutil -insert EnvironmentVariables.PRESENCE_LEGACY_BADGE -string "$legacy" "$stage/new.plist"
if [[ -n "${CODEX_HOME:-}" ]]; then
    plutil -insert EnvironmentVariables.CODEX_HOME -string "$CODEX_HOME" "$stage/new.plist"
fi
plutil -lint "$stage/new.plist" >/dev/null || { echo "Invalid new service configuration."; exit 1; }
if [[ -f "$binary" ]]; then install -m 700 "$binary" "$stage/previous"; fi
if [[ -f "$plist" ]]; then install -m 600 "$plist" "$stage/previous.plist"; fi
prior_state="$(launchctl print-disabled "$domain")" || { echo "Cannot check service settings."; exit 1; }
if [[ "$prior_state" = *"\"$label\" => disabled"* || "$prior_state" = *"\"$label\" => true"* ]]; then
    disabled=1
fi
if launchctl print "$domain/$label" >/dev/null 2>&1; then
    [[ -f "$stage/previous.plist" && -f "$stage/previous" ]] ||
        { echo "Cannot back up the loaded job."; exit 1; }
    active=1
    changed=1
    launchctl bootout "$domain/$label"
    if launchctl print "$domain/$label" >/dev/null 2>&1; then
        echo "Previous service still loaded."; exit 1
    fi
fi
changed=1
replacing=1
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
