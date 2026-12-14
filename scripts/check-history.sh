#!/bin/bash
# Fail closed without echoing matched values, full paths or commit messages.
set -euo pipefail
cd "$(dirname "$0")/.."
patterns='-----BEGIN ([A-Z]+ )*PRIVATE KEY-----|(gh[pousr]_|github_pat_|sk-)[A-Za-z0-9_-]{20,}|(AKIA|ASIA)[A-Z0-9]{16}|xox[baprs]-[A-Za-z0-9-]{15,}|mfa\.[A-Za-z0-9_-]{30,}'
local_files='(^|/)(auth\.json|private-key|config\.json|\.env(\..*)?|status|account-usage-.*\.json|cloud-starts\.json|.*\.(db|sqlite)(-.*)?|.*\.log|.*\.jsonl)$'
scan() {
    local commit="$1"
    if git grep -I -q -E -e "$patterns" "$commit" --; then
        echo "Possible credential in a tracked file. Inspect privately." >&2
        exit 1
    else
        local code=$?
        [[ "$code" == 1 ]] || exit "$code"
    fi
    if git show -s --format=%B "$commit" | grep -E -e "$patterns" >/dev/null; then
        echo "Possible credential in a commit message." >&2
        exit 1
    fi
    if git ls-tree -r --name-only "$commit" | grep -Ev '^Tests/Fixtures/[^/]+\.jsonl$' |
            grep -E "$local_files" >/dev/null; then
        echo "Unexpected local data in version control." >&2
        exit 1
    fi
}
commits="$(git rev-list HEAD)"
while IFS= read -r revision; do scan "$revision"; done <<< "$commits"
echo "Tracked history checked for runtime files and common credential formats."
