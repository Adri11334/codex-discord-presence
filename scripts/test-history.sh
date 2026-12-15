#!/bin/bash
# Synthetic contributor checkout. No remote, account credentials, network or real user data.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
sandbox="$(mktemp -d)"
trap 'rm -rf -- "$sandbox"' EXIT
mkdir -p "$sandbox/scripts"
cp scripts/check-history.sh "$sandbox/scripts/"
cp .gitignore "$sandbox/"
cd "$sandbox"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
git init -q -b main
git config --local core.hooksPath /dev/null
git add .gitignore scripts/check-history.sh
git commit -qm "Initial synthetic checkout"
git switch -qc contribution
check() { bash scripts/check-history.sh "$@"; }
reject() {
    local expected="$1"
    shift
    if check "$@" >"$sandbox/result" 2>&1; then
        echo "Expected the private-content check to reject this fixture." >&2
        exit 1
    fi
    grep -F "$expected" "$sandbox/result" >/dev/null
    if grep -F 'fixture-marker' "$sandbox/result" >/dev/null; then
        echo "Diagnostic echoed fixture data." >&2
        exit 1
    fi
}

mkdir -p Tests/Fixtures
printf '%s\n' '{}' > Tests/Fixtures/example.jsonl
printf '%s\n' 'ordinary synthetic contribution' > example.txt
git add Tests/Fixtures/example.jsonl example.txt
check --staged
git commit -qm "Safe contribution"
check
for path in .env.local .codex/sessions/a.jsonl auth.json private-key status app.log \
    history.sqlite-wal local.db-shm baselines-v1.json cloud-starts.json account-usage-v2.json; do
    git check-ignore -q -- "$path"
    mkdir -p "$(dirname "$path")"
    printf '%s\n' '{}' > "$path"
    git add -f -- "$path"
    reject 'Unexpected local data' --staged
    git restore --staged -- "$path"
done

# Stage a non-secret pattern fixture, then replace only the working copy.
fixture="$(printf 'gh%s_%s' p fixture-marker-00000000000000000000)"
printf '%s\n' "$fixture" > example.txt
git add example.txt
printf '%s\n' 'fixed locally' > example.txt
reject 'Possible credential' --staged
git add example.txt
check --staged
git commit -qm 'Fixed the fixture'
check
git commit --allow-empty -qm "$fixture"
git commit --allow-empty -qm 'Later clean commit'
reject 'commit message'
echo "Synthetic staging and history checks passed."
