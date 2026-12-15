#!/bin/bash
# Fail closed without echoing matched values, full paths or commit messages.
set -euo pipefail
cd "$(dirname "$0")/.."
patterns='-----BEGIN ([A-Z]+ )*PRIVATE KEY-----|(gh[pousr]_|github_pat_|sk-)[A-Za-z0-9_-]{20,}|(AKIA|ASIA)[A-Z0-9]{16}|xox[baprs]-[A-Za-z0-9-]{15,}|mfa\.[A-Za-z0-9_-]{30,}'
local_files='(^|/)(\.codex/.*|auth\.json|private-key|config\.json|\.env(\..*)?|status|account-usage-.*\.json|baselines-.*\.json|cloud-starts\.json|.*\.(db|sqlite)(-.*)?|.*\.log|.*\.jsonl)$'
fixture='^Tests/Fixtures/[^/]+\.jsonl$'

check_names() {
    local path
    while IFS= read -r -d '' path; do
        if [[ "$path" =~ $local_files && ! "$path" =~ $fixture ]]; then
            echo "Unexpected local data in version control." >&2
            exit 1
        fi
        if [[ "$path" =~ $patterns ]]; then
            echo "Possible credential in a tracked file name." >&2
            exit 1
        fi
    done
}

check_text() {
    if git grep -I -q -E -e "$patterns" "$1" --; then
        echo "Possible credential in a tracked file. Inspect privately." >&2
        exit 1
    else
        local code=$?
        [[ "$code" == 1 ]] || exit "$code"
    fi
}

if [[ "$#" = 1 && "$1" = --staged ]]; then
    unmerged="$(git ls-files --unmerged)"
    [[ -z "$unmerged" ]] || { echo "Resolve the index first." >&2; exit 1; }
    git ls-files --cached -z | check_names
    check_text --cached
    echo "Staged files checked for runtime files and common credential formats."
    exit 0
fi
if [[ "$#" != 0 ]]; then echo "Usage: bash scripts/check-history.sh [--staged]" >&2; exit 64; fi

commits="$(git rev-list HEAD)"
while IFS= read -r revision; do
    git ls-tree -r -z --name-only "$revision" | check_names
    check_text "$revision"
    message="$(git show -s --format=%B "$revision")"
    if [[ "$message" =~ $patterns ]]; then
        echo "Possible credential in a commit message." >&2
        exit 1
    fi
done <<< "$commits"
echo "Tracked history checked for runtime files and common credential formats."
