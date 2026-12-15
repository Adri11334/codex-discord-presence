# Security policy

Security fixes target the latest revision of `main`. Older checkouts and forks are not maintained separately.

## Reporting

Send a private report to the maintainer using [GitHub private vulnerability reporting](https://github.com/Adri11334/codex-discord-presence/security/advisories/new). If you cannot access the form, request a private contact from the maintainer without disclosing details in a public issue. Never post account identifiers, local paths, private commands, session logs, databases, keys or unredacted diagnostics.

Include a commit ID, macOS and Swift versions, the expected behavior and a minimal case using only invented data. State whether account usage and cloud detection were enabled. Keep private details out of public pull requests.

## Trust boundaries

The service reads local Codex state and can display a limited set of fields on Discord. Run it as your login user. Do not use shared or untrusted configuration directories. Treat the optional cloud and account probes as separate integrations. See the [runtime notes](docs/runtime.md) for what they process and retain.

Run `bash scripts/check-history.sh --staged` before committing and `bash scripts/check-history.sh` before pushing. The first command checks the Git index. The second checks the ancestry of `HEAD`, including commit messages. Review the diff and binary assets separately. These checks cover known file names and common credential patterns. They do not install local hooks. Neither a passing check nor a signed client guarantees that every privacy risk is absent. If credentials were disclosed, revoke them with the issuer before discussing the incident.
