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
echo preview >> "$HOME/mock.calls"
[[ "${TEST_CASE:-}" != preview ]] || exit 1
[[ "${CODEX_HOME:-}" == "${EXPECTED_ROOT:-}" ]] || exit 11
[[ "${PRESENCE_LEGACY_BADGE:-}" == "${EXPECTED_BADGE:-0}" ]] || exit 12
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
echo "$1" >> "$HOME/mock.calls"
case "$1" in
    print)
        [[ -f "$state" ]] || exit 1
        printf 'state = running\npid = 12345\n'
        ;;
    print-disabled)
        [[ "${TEST_CASE:-}" != disabled-query ]] || exit 1
        if [[ -f "$HOME/mock.disabled" ]]; then
            echo '"local.codex-discord-presence" => disabled'
        fi
        ;;
    bootout)
        [[ "${TEST_CASE:-}" != before-stop ]] || exit 1
        rm -f "$state"
        [[ "${TEST_CASE:-}" != after-stop ]] || exit 1
        ;;
    enable) rm -f "$HOME/mock.disabled" ;;
    disable) touch "$HOME/mock.disabled" ;;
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
export EXPECTED_ROOT="$(cd "$CODEX_HOME" && pwd -P)" EXPECTED_BADGE=0
bash install.sh
[[ -x "$binary" && -f "$HOME/mock.running" ]]
[[ "$(plutil -extract ProcessType raw -o - "$plist")" = Standard ]]
[[ "$(plutil -extract EnvironmentVariables.PRESENCE_LEGACY_BADGE raw -o - "$plist")" = 0 ]]
[[ "$(stat -f %Lp "$plist")" = 600 && "$(stat -f %Lp "$binary")" = 700 ]]
printf '\n# prior build\n' >> "$binary"

preserved() {
    local scenario="$1" previous
    previous="$(shasum -a 256 "$binary" "$plist")"
    : > "$HOME/mock.calls"
    if TEST_CASE="$scenario" bash install.sh >"$sandbox/test.log" 2>&1; then
        echo "Expected failure in $scenario"; exit 1
    fi
    [[ "$(shasum -a 256 "$binary" "$plist")" = "$previous" && -f "$HOME/mock.running" ]]
    case "$scenario" in
        before-stop)
            [[ "$(grep -c '^bootout' "$HOME/mock.calls")" = 1 ]]
            ! grep -q '^bootstrap' "$HOME/mock.calls" || exit 1 ;;
        after-stop) [[ "$(grep -c '^bootstrap' "$HOME/mock.calls")" = 1 ]] ;;
        copy|stale|bootstrap) grep -q '^bootout' "$HOME/mock.calls" ;;
        corrupt|invalid-marker|unknown-service|wrong-root|missing-root)
            [[ ! -s "$HOME/mock.calls" ]] ;;
        *) ! grep -Eq '^(bootout|bootstrap|enable|disable)' "$HOME/mock.calls" || exit 1 ;;
    esac
    echo "$scenario preserved previous service"
}
cp "$plist" "$sandbox/original.plist"
printf 'not a plist' > "$plist"
preserved corrupt
cp "$sandbox/original.plist" "$plist"
plutil -replace EnvironmentVariables.PRESENCE_LEGACY_BADGE -integer 1 "$plist"
preserved invalid-marker
cp "$sandbox/original.plist" "$plist"
plutil -replace Label -string "unrelated" "$plist"
preserved unknown-service
cp "$sandbox/original.plist" "$plist"
# A modern file with a missing marker must never imply consent.
plutil -remove EnvironmentVariables.PRESENCE_LEGACY_BADGE "$plist"
bash install.sh
[[ "$(plutil -extract EnvironmentVariables.PRESENCE_LEGACY_BADGE raw -o - "$plist")" = 0 ]]

mkdir "$HOME/alternative root"
export EXPECTED_ROOT="$(cd "$HOME/alternative root" && pwd -P)"
CODEX_HOME="$HOME/alternative root/../alternative root" bash install.sh
unset CODEX_HOME
bash install.sh
[[ "$(plutil -extract EnvironmentVariables.CODEX_HOME raw -o - "$plist")" = "$EXPECTED_ROOT" ]]
plutil -replace EnvironmentVariables.CODEX_HOME -string "relative" "$plist"
preserved wrong-root
plutil -replace EnvironmentVariables.CODEX_HOME -string "$HOME/nonexistent" "$plist"
preserved missing-root
export CODEX_HOME="$HOME/.codex"
export EXPECTED_ROOT="$(cd "$CODEX_HOME" && pwd -P)"
bash install.sh
[[ "$(plutil -extract EnvironmentVariables.CODEX_HOME raw -o - "$plist")" = "$EXPECTED_ROOT" ]]

# Match the unversioned installer, before either Umask or the badge marker existed.
plutil -remove EnvironmentVariables.PRESENCE_LEGACY_BADGE "$plist"
plutil -remove Umask "$plist"
preserved unknown-service
plutil -replace ProcessType -string Background "$plist"
export EXPECTED_BADGE=1
for scenario in preview disabled-query before-stop after-stop copy bootstrap stale; do
    preserved "$scenario"
done
touch "$HOME/mock.disabled"
preserved stale
[[ -f "$HOME/mock.disabled" ]]
bash install.sh
[[ "$(plutil -extract EnvironmentVariables.PRESENCE_LEGACY_BADGE raw -o - "$plist")" = 1 ]]
[[ ! -e "$HOME/mock.disabled" ]]
unset CODEX_HOME
EXPECTED_ROOT="" CODEX_HOME="" bash install.sh
if plutil -type EnvironmentVariables.CODEX_HOME "$plist" >/dev/null 2>&1; then exit 1; fi
plutil -remove EnvironmentVariables "$plist"
plutil -remove Umask "$plist"
plutil -replace ProcessType -string Background "$plist"
EXPECTED_ROOT="" bash install.sh
[[ "$(plutil -extract EnvironmentVariables.PRESENCE_LEGACY_BADGE raw -o - "$plist")" = 1 ]]
touch "$cfg/other-file"
bash uninstall.sh
bash uninstall.sh
[[ ! -e "$binary" && ! -e "$plist" && ! -e "$HOME/mock.running" && -f "$cfg/status" ]]
bash uninstall.sh --purge-cache
[[ -f "$cfg/config.json" && -f "$cfg/other-file" && ! -e "$cfg/status" ]]
echo "Installer checks passed"
