#!/bin/bash
# Non-publishing smoke test. Never read a real user's Codex history.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
bin="$(swift build -c release --show-bin-path)/CodexPresence"
[[ -x "$bin" ]]
sandbox="$(mktemp -d)"
trap 'rm -rf -- "$sandbox"' EXIT
config="$sandbox/.config/codex-discord-presence"
data="$sandbox/.codex"
mkdir -p "$config" "$data"
preview() {
    env -i HOME="$sandbox" CFFIXED_USER_HOME="$sandbox" CODEX_HOME="$data" PATH=/usr/bin:/bin "$bin" --status
}
sqlite3 -init /dev/null "$data/state_5.sqlite" <<'SQL'
CREATE TABLE threads(id TEXT PRIMARY KEY,model,reasoning_effort,updated_at,source,archived,created_at);
CREATE TABLE thread_spawn_edges(child_thread_id);
INSERT INTO threads VALUES ('00000000-0000-4000-8000-000000000001','gpt-999.999-sol','high',unixepoch(),'cli',0,unixepoch()-11);
SQL
sqlite3 -init /dev/null "$data/thread_history_1.sqlite" <<'SQL'
CREATE TABLE thread_turns(thread_id,turn_id,started_at,status,rollout_ordinal);
CREATE TABLE thread_items(thread_id,turn_id,rollout_ordinal,item_type,item_json);
INSERT INTO thread_turns VALUES ('00000000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002',unixepoch(),'inProgress',10);
INSERT INTO thread_items VALUES ('00000000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002',12,'commandExecution','{');
SQL
before="$(shasum -a 256 "$data"/*.sqlite)"
printf '%s' '{"activityType":"competing","cloud":false,"showTokens":false}' > "$config/config.json"
printf '%s' '{' > "$config/cloud-starts.json"
result="$(preview)"
[[ "$result" = *'active=1'* && "$result" = *'source=disabled'* ]]
[[ "$result" = *'"state":"Codex"'* && "$result" = *'"type":5'* ]]
[[ "$result" != *'small_text'* && "$result" != *'tokens='* ]]
printf '%s' '{"showToken":false}' > "$config/config.json"
if preview >/dev/null 2>&1; then exit 1; else [[ $? == 78 ]]; fi
[[ "$(shasum -a 256 "$data"/*.sqlite)" = "$before" ]]
[[ ! -e "$config/status" && ! -e "$config/private-key" ]]
echo "Private release preview verified."

# Run the real loop with no rows, no cloud, no account and no previous activity.
sqlite3 -init /dev/null "$data/state_5.sqlite" "UPDATE threads SET archived=1"
printf '%s' '{"cloud":false,"showTokens":false,"idleSeconds":0}' > "$config/config.json"
[[ "$(preview)" = *'active=0 '* ]]
env -i HOME="$sandbox" CFFIXED_USER_HOME="$sandbox" CODEX_HOME="$data" \
    PATH=/usr/bin:/bin "$bin" --run >"$sandbox/idle.log" 2>&1 &
service=$!
for (( tick=0; tick<100; tick++ )); do
    if [[ -f "$config/status" ]] && grep -q "pid=$service idle .*active=0 " "$config/status"; then
        break
    fi
    sleep 0.1
done
kill -TERM "$service"
wait "$service"
[[ "$tick" -lt 100 && ! -e "$config/private-key" ]]
echo "Idle service and orderly termination verified."

# An inherited allow can coexist with mode 0600. These files contain only synthetic settings.
acl_home="$sandbox/acl"
acl_config="$acl_home/.config/codex-discord-presence"
mkdir -p "$acl_config"
chmod +a "user:$(id -un) allow read,file_inherit" "$acl_config"
printf '%s' '{"cloud":false,"showTokens":false}' > "$acl_config/config.json"
acl_preview() {
    env -i HOME="$acl_home" CFFIXED_USER_HOME="$acl_home" CODEX_HOME="$data" \
        PATH=/usr/bin:/bin "$bin" --status >"$sandbox/acl-output" 2>"$sandbox/acl-error"
}
acl_preview
acl_home="$sandbox/acl-group"
acl_config="$acl_home/.config/codex-discord-presence"
mkdir -p "$acl_config"
chmod +a "group:staff allow read,file_inherit" "$acl_config"
printf '%s' '{"cloud":false,"showTokens":false}' > "$acl_config/config.json"
chmod 600 "$acl_config/config.json"
[[ "$(stat -f %Lp "$acl_config/config.json")" = 600 ]]
if acl_preview; then
    echo "Expected a private settings error for the inherited group permission."
    exit 1
else
    [[ $? = 78 && ! -s "$sandbox/acl-output" ]]
fi
echo "Inherited ACL checks passed."
