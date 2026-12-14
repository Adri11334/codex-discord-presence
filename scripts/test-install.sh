#!/bin/bash
# Exercise the installer only in a disposable HOME with synthetic launchctl and Swift.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
sandbox="$(mktemp -d)"
trap 'rm -rf -- "$sandbox"' EXIT
export HOME="$sandbox/home" CODEX_HOME="$sandbox/home/.codex"
export PATH="$sandbox/bin:/usr/bin:/bin:/usr/sbin:/sbin"
cfg="$HOME/.config/codex-discord-presence"
mkdir -p "$sandbox/bin" "$CODEX_HOME" "$cfg"
printf '%s' '{}' > "$cfg/config.json"
cat > "$sandbox/bin/swift" <<'STUB'
#!/bin/bash
if [[ "$*" == *--show-bin-path* ]]; then echo "$HOME"; fi
exit 0
STUB
cat > "$HOME/CodexPresence" <<'STUB'
#!/bin/bash
[[ "$1" == "--status" ]] || exit 1
[[ "${TEST_CASE:-}" != preview ]] || exit 1
echo "Synthetic preview"
STUB
cat > "$sandbox/bin/install" <<'STUB'
#!/bin/bash
if [[ "${TEST_CASE:-}" = copy && "$3" = */new && "$4" = */CodexPresence ]]; then exit 1; fi
exec /usr/bin/install "$@"
STUB
cat > "$sandbox/bin/launchctl" <<'STUB'
#!/bin/bash
set -euo pipefail
state="$HOME/mock.running"
case "$1" in
    print)
        [[ -f "$state" ]] || exit 1
        printf 'state = running\npid = 12345\n'
        ;;
    print-disabled) exit 0 ;;
    bootout) rm -f "$state" ;;
    enable|disable) exit 0 ;;
    bootstrap)
        [[ ! -f "$state" ]] || exit 1
        if [[ "${TEST_CASE:-}" = bootstrap && ! -e "$HOME/rejected" ]]; then
            touch "$HOME/rejected"
            exit 1
        fi
        touch "$state"
        pid=12345
        if [[ "${TEST_CASE:-}" = stale ]]; then pid=111; fi
        printf '%s pid=%s idle active=0\n' "$(date +%s)" "$pid" > "$HOME/.config/codex-discord-presence/status"
        ;;
    *) exit 1 ;;
esac
STUB
printf '#!/bin/bash\nexit 0\n' > "$sandbox/bin/sleep"
chmod 700 "$sandbox/bin/"* "$HOME/CodexPresence"
for name in launchctl swift install sleep; do
    [[ "$(command -v "$name")" == "$sandbox/bin/$name" ]]
done
plist="$HOME/Library/LaunchAgents/local.codex-discord-presence.plist"
binary="$HOME/Library/Application Support/CodexDiscordPresence/CodexPresence"
bash install.sh
[[ -x "$binary" && -f "$HOME/mock.running" ]]
[[ "$(plutil -extract EnvironmentVariables.PRESENCE_LEGACY_BADGE raw -o - "$plist")" = 0 ]]
[[ "$(stat -f %Lp "$plist")" = 600 && "$(stat -f %Lp "$binary")" = 700 ]]
printf '\n# prior build\n' >> "$binary"
plutil -remove EnvironmentVariables.PRESENCE_LEGACY_BADGE "$plist"
previous="$(shasum -a 256 "$binary" "$plist")"
for scenario in preview copy bootstrap stale; do
    if TEST_CASE="$scenario" bash install.sh >"$sandbox/test.log" 2>&1; then
        echo "Expected failure in $scenario"; exit 1
    fi
    [[ "$(shasum -a 256 "$binary" "$plist")" = "$previous" && -f "$HOME/mock.running" ]]
    echo "$scenario preserved previous service"
done
bash install.sh
[[ "$(plutil -extract EnvironmentVariables.PRESENCE_LEGACY_BADGE raw -o - "$plist")" = 1 ]]
touch "$cfg/other-file"
bash uninstall.sh
bash uninstall.sh
[[ ! -e "$binary" && ! -e "$plist" && ! -e "$HOME/mock.running" && -f "$cfg/status" ]]
bash uninstall.sh --purge-cache
[[ -f "$cfg/config.json" && -f "$cfg/other-file" && ! -e "$cfg/status" ]]
echo "Installer checks passed"
