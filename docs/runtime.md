# Runtime behavior and maintenance

The daemon runs in the current login session. Installation is separate from building or fetching a revision. The installer uses a private staging directory, retains the previous binary and job definition until a fresh status arrives from the new PID, and attempts rollback on failure. A successful local read with Discord offline counts as a working local cycle. It checks the previous job and its disabled state before switching. If stopping the old job fails, it checks whether the job is still loaded before attempting to reload it. If rollback cannot finish, the installer reports the failure and leaves its private backup in the application support directory.

## Settings and migration

The optional version is the integer `1`. New installations default to local-only detection. The installer checks the prior launch label, executable and argument list. A valid saved badge marker is retained. An older installation can inherit the former badge default if it has the original background job settings, an executable and neither the marker nor the later `Umask` field. A modern file missing the marker defaults to off. A malformed plist or marker stops the upgrade before preview. An explicit `showTokens` always wins. Including `version` without `showTokens` opts out. Neither option enables cloud detection. Changes require a restart. A failed initialization retries with backoff, so fixing a malformed file does not require reinstalling.

- The settings file is capped at 16 KiB. Recognized keys are `version`, `activityType`, `applicationID`, `showTokens`, `cloud`, `priority`, `refreshSeconds`, `idleSeconds` and `staleSeconds`.
- Use up to 64 nonempty priority strings of at most 96 UTF-8 bytes each. A priority only affects ranking. The public model label is independently restricted to known identifiers and supported effort values.
- The active update interval defaults to 45 seconds. Changed cards can update earlier. With no explicit idle timeout the desktop application keeps the previous card in the awaiting-input state until quit. An idle timeout of zero clears at the next inactive poll. Elapsed-time decisions use monotonic clocks.
- Set `CODEX_HOME` before installing if the history is elsewhere. The installer resolves relative paths against the invoking directory. With the variable unset an upgrade reuses a saved absolute directory if it is still accessible. A missing or ambiguous saved directory stops installation until you select a valid one. An explicitly empty `CODEX_HOME` resets to the default. The daemon passes the resolved root to the probes. The diagnostic shell must use the same root.

## Data flow

The service opens Codex databases read-only. Statements use bound values and are reused within a cycle. An unusable optional source is retried after 10, 20, 40 and then 60 seconds. A change to its database file or WAL permits an earlier retry. Each connection is checked against its own [SQLite data version](https://www.sqlite.org/pragma.html#pragma_data_version) and file identity. The reader retries a changed snapshot once within the same overall budget. If the second snapshot is unstable, mandatory changes suppress the count. Unconfirmed optional metadata is dropped. A truncated desktop roster suppresses the count, including during backoff. Independent stores cannot provide one atomic point in time. A journal entry can supersede an older indexed turn. Missing turn IDs produce a neutral category. Command classification returns only predefined categories from SQLite.

The reader prioritizes live desktop IDs and limits local selection to 1,024 candidates. It checks numeric Unix seconds and milliseconds in separate indexed ranges and ranks results by normalized seconds. A value of at least 100 billion is treated as milliseconds. Future seconds are excluded. The desktop roster uses milliseconds within the current launch period. Queries for more than eight threads batch up to 128 IDs or thread and turn pairs when a leading thread index is absent. Oversized display metadata is replaced with neutral values. No indexes are created in Codex databases. It has a two-second local query budget, a 100 ms lock wait per busy handler and a 32 MiB journal budget per poll. Operating system calls can still exceed these budgets. A partial result is flagged and the incomplete count is not published. Journal cursors track file identity, length and metadata. The reader processes complete JSON lines and skips unchanged incomplete tails. It checks keyed samples of the prior end and last recognized event before following a growing file. Rewrites outside the sampled bytes may escape detection. A partial line is revisited only when a delimiter arrives. A line outside the scan window is skipped through its next delimiter. The cursor holds fixed-size fingerprints and structured event fields with a validated turn identifier. It never writes to the source journals.

The official Discord client or its signed renderer is checked before the handshake. Stable, PTB and Canary identifiers are allowlisted under Discord's signing team. An unofficial client or a changed signing identity may fail closed. Transport reads, writes and pings share a four-second deadline for an update. A stalled candidate leaves time for another verified client within that deadline. An explicit application rejection ends the attempt. The service uses a fresh connection after a transport error. A status write failure causes a single warning per outage and a retry on the next cycle. It preserves healthy connections. Local diagnostics distinguish heartbeat time from acknowledgement time.

### Child processes and shutdown

The account and cloud probes use separate workers and a restricted environment. The 12-second account budget and 20-second cloud budget include binary validation, launch and child cleanup. A slow system call can overrun a budget. A late validation cannot authorize a new launch. The service allows four simultaneous reservations including children awaiting collection. It rechecks exit status without blocking a worker. `SIGTERM` and `SIGINT` stop new probes, interrupt waits, close the Discord connection and allow up to a second for pending workers to drain after the current cycle.

### Optional account usage

The account probe runs separately from activity selection. It requests `account/read` with proactive refresh disabled and derives a keyed scope from the Codex root, user ID and workspace when present. A new total is accepted only after another matching identity check. The app server reads account usage every six hours after success. Failed reads use increasingly spaced retries, from one to fifteen minutes, subject to polling. During display the daemon checks identity roughly every 40 seconds. A previously confirmed badge can therefore remain visible until the next check or update. Proof expires after 45 seconds. A new visible session requires a fresh check after a card disappears, a partial read, a failed cycle or a transport error. A result from before that interruption cannot authorize the next card. No identity means no badge.

A JSON-RPC method or parameter incompatibility suspends the affected request. An unsupported usage call can resume under another account scope or after restart. An incompatible initialization or identity call requires restart. A failed disk write preserves the confirmed total in memory until a later save attempt.

The private `account-usage-v2.json` contains a total, retrieval date and keyed scope. A matching, unexpired cache can be used if the account is verified and the usage service is temporarily unavailable. The six-hour limit also applies to the preview. Neither a missing identity nor a failed identity check permits a cached badge. A previous v1 total is ignored. The service never parses credential files. The bundled CLI may maintain its own state.

### Optional cloud view

The cloud command is sampled at most once per minute while active and once every three minutes while idle. The CLI overview covers only visible terminal rows. Only recognized complete rows are counted. The previous positive snapshot can survive a failed probe for up to 150 seconds from its original sample. Confirmed zero clears the count. The first probe does not delay a local card. The two terminal streams share a 2 MB cap. Standard output and standard error use separate pseudo-terminals. The parser can use an independent display on the second channel. It never stitches a row across streams or logs terminal contents. It tracks cursor columns, line replacements and incomplete redraws.

`cloud-starts.json` keeps up to 512 keyed fingerprints, first dates and recent observation times. Fingerprints include the Codex root. Previously saved cloud start times may reset once on upgrade. Successful samples drop entries unseen for over five minutes. With no sample, entries expire after 24 hours. Old unsalted fingerprints are ignored. Labels remain in memory only. Reused, ambiguous or truncated labels can still approximate start times.

Private state lives under `~/.config/codex-discord-presence`. The service requests mode 0700 on the directory and 0600 for private files, including its local fingerprint key. Extended ACL grants to other principals prevent access to private state. Owner grants and deny entries are preserved. The service checks the open descriptor and leaves inherited policies unchanged. Diagnostics contain coarse retry categories. Protect the login account and review parent directory ACLs on shared machines.

## Reproducing the checks

On macOS, with a current Swift 6 toolchain for the strict diagnostics, run the following from the checkout.

```sh
swift test
PRESENCE_ENDURANCE=1 swift test -c release
swift test --sanitize address --scratch-path .build/asan
swift build -c release
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx13.0" -warnings-as-errors -typecheck Sources/*.swift
swiftc -swift-version 6 -warnings-as-errors -typecheck Sources/*.swift
xcrun swift-format lint --strict Sources/*.swift Tests/*.swift Package.swift
for script in *.sh scripts/*.sh; do bash -n "$script" || exit 1; done
plutil -lint LaunchAgent.plist
bash scripts/test-preview.sh
bash scripts/test-install.sh
bash scripts/test-history.sh
bash scripts/check-history.sh --staged
bash scripts/check-history.sh
docker build --progress plain .
docker build --progress plain --build-arg SWIFT_IMAGE=swift:5.9.2@sha256:006635153a77dfc9d096dfc954b362d9017f1560d74c357100b50429bf5174c7 .
```

The installer test replaces Swift and launchctl with local doubles in an isolated HOME. The preview smoke test uses synthetic databases, disabled integrations and a private empty service cycle. It checks clean termination and inherited access lists. The long release test runs 10,000 local reader cycles. None of these checks needs an existing account or a real activity. The staging check examines indexed content. The history check covers the current committed ancestry. The synthetic contribution includes expected rejections without contacting a remote. The deployment-target check uses the installed compiler. It cannot certify behavior on an older operating system.

The Docker build compiles all portable tests first. On ARM Linux the XCTest runner sometimes stalled between cases, including in an empty control package with trivial assertions. The test step isolates each case using SwiftPM's parallel mode with one worker on a single allowed CPU. It fails on timeout after two minutes. No test filter is applied. The Linux suite does not exercise Apple frameworks, macOS SQLite integration, the LaunchAgent or native Discord IPC. To update the Docker image, inspect the official Swift multi-platform manifest, review the new digest and rebuild the portable tests.
