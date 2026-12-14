# Runtime behavior and maintenance

The daemon runs in the current login session. Installation is separate from building or fetching a revision. The installer uses a private staging directory, retains the previous binary and job definition until a fresh status arrives from the new PID, and attempts rollback on failure. A successful local read with Discord offline counts as a working local cycle. If rollback cannot finish, the installer reports the failure and leaves its private backup in the application support directory.

## Settings and migration

The optional version is the integer `1`. New installations default to local-only detection. For an existing installation with a binary and an old LaunchAgent, the installer records the former default for the badge in the new plist. An explicit `showTokens` always wins. Including `version` without `showTokens` opts out. Neither option enables cloud detection. Changes require a restart. A failed initialization retries with backoff, so fixing a malformed file does not require reinstalling.

- The settings file is capped at 16 KiB. Recognized keys are `version`, `activityType`, `applicationID`, `showTokens`, `cloud`, `priority`, `refreshSeconds`, `idleSeconds` and `staleSeconds`.
- Use up to 64 nonempty priority strings of at most 96 UTF-8 bytes each. A priority only affects ranking. The public model label is independently restricted to known identifiers and supported effort values.
- The active update interval defaults to 45 seconds. Changed cards can update earlier. With no explicit idle timeout the desktop application keeps the previous card in the awaiting-input state until quit. An idle timeout of zero clears at the next inactive poll. Elapsed-time decisions use monotonic clocks.
- Set `CODEX_HOME` before installing if the history is elsewhere. The installer resolves relative paths against the invoking directory. The daemon passes that root to the probes. The diagnostic shell must use the same root.

## Data flow

The service opens Codex databases read-only. Statements use bound values and are reused within a cycle. Optional schema errors disable only the affected input and are retried. The reader samples data versions before and after the projections and retries a changed snapshot once. Independent stores cannot provide one atomic point in time. A journal entry can supersede an older indexed turn. Missing turn IDs produce a neutral category. Command classification returns only predefined categories from SQLite.

The reader prioritizes live desktop IDs, pages recent candidates, and limits local selection to 1,024 candidates. It has a two-second local query budget, a 100 ms lock wait per busy handler and a 32 MiB journal budget per poll. These limit work rather than guaranteeing a hard wall-clock deadline on OS I/O. A partial result is flagged and the incomplete count is not published. Journal cursors track file identity, length and metadata. The reader processes complete JSON lines and skips unchanged incomplete tails. It never writes to the source journals.

The official Discord client or its signed renderer is checked before the handshake. Stable, PTB and Canary identifiers are allowlisted under Discord's signing team. An unofficial client or a changed signing identity may fail closed. Transport reads, writes and pings share a four-second deadline for an update. The service uses a fresh connection after a transport error. Local diagnostics distinguish heartbeat time from acknowledgement time.

### Optional account usage

The account probe runs separately from activity selection. It requests `account/read` with proactive refresh disabled and derives a keyed scope from the Codex root, user ID and workspace when present. A new total is accepted only after another matching identity check. The app server reads account usage every six hours after success. Failed reads use increasingly spaced retries, from one to fifteen minutes, subject to polling. During display the daemon checks identity roughly every 40 seconds. A previously confirmed badge can therefore remain visible until the next check or update. Proof expires after 45 seconds. A new visible session requires a fresh check. No identity means no badge.

The private `account-usage-v2.json` contains a total, retrieval date and keyed scope. A matching, unexpired cache can be used if the account is verified and the usage service is temporarily unavailable. The six-hour limit also applies to the preview. Neither a missing identity nor a failed identity check permits a cached badge. A previous v1 total is ignored. The service never parses credential files. The bundled CLI may maintain its own state.

### Optional cloud view

The cloud command is sampled at most once per minute while active and once every three minutes while idle. The current CLI exposes an overview rather than a complete list of all remote work. Only recognized complete rows are counted. The previous positive snapshot can survive a failed probe for up to 150 seconds from its original sample. Confirmed zero clears the count. The first probe does not delay a local card. The terminal stream is capped at 2 MB. Stderr shares the terminal for compatibility with the interactive renderer and is never logged.

`cloud-starts.json` keeps up to 512 keyed fingerprints, first dates and recent observation times. Successful samples drop entries unseen for over five minutes. With no sample, entries expire after 24 hours. Old unsalted fingerprints are ignored. Labels remain in memory only. Reused, ambiguous or truncated labels can still approximate start times.

Private state lives under `~/.config/codex-discord-presence`. The service requests mode 0700 on the directory and 0600 for private files, including its local fingerprint key. Diagnostics contain coarse retry categories. Protect the login account and review parent directory ACLs on shared machines.

## Reproducing the checks

On macOS, with a current Swift 6 toolchain for the strict diagnostics, run the following from the checkout.

```sh
swift test
swift test -c release
swift test --sanitize address
swift build -c release
swiftc -swift-version 6 -warnings-as-errors -typecheck Sources/*.swift
xcrun swift-format lint --strict Sources/*.swift Tests/*.swift Package.swift
for script in *.sh scripts/*.sh; do bash -n "$script" || exit 1; done
plutil -lint LaunchAgent.plist
bash scripts/test-preview.sh
bash scripts/test-install.sh
bash scripts/check-history.sh
docker build --progress plain .
```

The installer test replaces Swift and launchctl with local doubles in an isolated HOME. The preview smoke test uses synthetic databases and disabled integrations. None of these checks needs an existing account or a real activity. The history check covers the current committed ancestry. Review staged changes separately.

The Docker build compiles all portable tests first. On ARM Linux the XCTest runner sometimes stalled between cases, including in an empty control package with trivial assertions. The test step isolates each case using SwiftPM's parallel mode with one worker on a single allowed CPU. It fails on timeout after two minutes. No test filter is applied. The Linux suite does not exercise Apple frameworks, macOS SQLite integration, the LaunchAgent or native Discord IPC. To update the Docker image, inspect the official Swift multi-platform manifest, review the new digest and rebuild the portable tests.
