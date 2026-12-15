# Runtime behavior and maintenance

The daemon runs in the current login session. Installation is separate from building or fetching a revision. The installer uses a private staging directory, retains the previous binary and job definition until a fresh status arrives from the new PID, and attempts rollback on failure. A successful local read with Discord offline counts as a working local cycle. It checks the previous job and its disabled state before switching. If stopping the old job fails, it checks whether the job is still loaded before attempting to reload it. If rollback cannot finish, the installer reports the failure and leaves its private backup in the application support directory.

## Settings and migration

The optional version is the integer `1`. New installations default to local-only detection. The installer checks the prior launch label, executable and argument list. A valid saved badge marker is retained. An older installation can inherit the former badge default if it has the original background job settings, an executable and neither the marker nor the later `Umask` field. A modern file missing the marker defaults to off. A malformed plist or marker stops the upgrade before preview. An explicit `showTokens` always wins. Including `version` without `showTokens` opts out. Neither option enables cloud detection. Changes require a restart. A failed initialization retries with backoff, so fixing a malformed file does not require reinstalling.

- The settings file is capped at 16 KiB. Recognized keys are `version`, `activityType`, `applicationID`, `showTokens`, `cloud`, `priority`, `refreshSeconds`, `idleSeconds` and `staleSeconds`.
- Use up to 64 nonempty priority strings of at most 96 UTF-8 bytes each. A priority only affects ranking. The public model label is independently restricted to known identifiers and supported effort values.
- The active update interval defaults to 45 seconds. Changed cards can update earlier. With no explicit idle timeout the desktop application keeps the previous card and timer until quit. An idle timeout of zero clears at the next inactive poll. Waiting and other idle states use the 45-second heartbeat. Elapsed-time decisions use monotonic clocks.
- Set `CODEX_HOME` before installing if the history is elsewhere. The installer resolves relative paths against the invoking directory. With the variable unset an upgrade reuses a saved absolute directory if it is still accessible. A missing or ambiguous saved directory stops installation until you select a valid one. An explicitly empty `CODEX_HOME` resets to the default. The daemon passes the resolved root to the probes. The diagnostic shell must use the same root.

## Data flow

The service opens Codex databases read-only. Statements use bound values and are reused within a cycle. An unusable optional source is retried after 10, 20, 40 and then 60 seconds. A change to its database file or WAL permits an earlier retry. Each connection is checked against its own [SQLite data version](https://www.sqlite.org/pragma.html#pragma_data_version) and file identity. The reader retries a changed snapshot once within the same overall budget. If the second snapshot is unstable, mandatory changes suppress the count. Unconfirmed optional metadata is dropped. A truncated desktop roster suppresses the count, including during backoff. Independent stores cannot provide one atomic point in time. A journal entry can supersede an older indexed turn. Missing turn IDs produce a neutral category. Command classification returns only predefined categories from SQLite.

The reader prioritizes live desktop IDs and limits local selection to 1,024 candidates. It checks numeric Unix seconds and milliseconds in separate indexed ranges and ranks results by normalized seconds. A value of at least 100 billion is treated as milliseconds. Future seconds are excluded. The desktop roster uses milliseconds within the current launch period. Queries for more than eight threads batch up to 128 IDs or thread and turn pairs when a leading thread index is absent. Oversized display metadata is replaced with neutral values. No indexes are created in Codex databases.

The local query budget is two seconds with a 100 ms lock wait per busy handler and a 32 MiB journal budget per poll. Operating system calls can exceed those budgets. A partial result suppresses the local count. If cloud detection is enabled, a confirmed cloud count can still be displayed on its own. The service interrupts account verification on every incomplete local cycle. A preview prints the partial summary and exits with status 75. A missing or unreadable mandatory database without cloud support retains the local retry behavior.

Journal cursors track file identity, length and metadata. The reader scans up to 256 KiB for an indexed running turn and up to 16 MiB otherwise. It processes complete JSON lines and skips unchanged incomplete tails. It checks keyed samples of the prior end and last recognized event before following a growing file. Rewrites outside the sampled bytes may escape detection. A partial line is revisited only when a delimiter arrives. A line outside the scan window is skipped through its next delimiter. The cursor holds fixed-size fingerprints and structured event fields with a validated turn identifier. It never writes to the source journals.

### Local sessions and subagents

The reader considers only the latest turn per thread. An indexed `inProgress` turn can be superseded by a later start, completion, failure or interruption in its journal. Recent turns and the current desktop roster are the starting points. When the schema supports it, a recursive query follows open spawn links from active threads. It deduplicates IDs before recursion, including cycles. Quiet descendants need their own indexed running turn that started within the active ancestor's turn. A recently finished intermediate thread can still lead to an active grandchild. Closed links and archived children do not count. A stale standalone job with no live source or a missing relationship can still be missed.

A structured spawn source or a spawn link identifies a child. Internal helpers such as guardian reviews and context compaction are excluded. The reader scopes [child lifecycle events](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/app-server-protocol/src/protocol/v2/item.rs#L1354-L1386) to verified parent and child pairs. A current parent start or running report can bridge a recent gap before a child's first turn is indexed. An interaction alone cannot start a child. A terminal report after its recorded start can suppress a lagging turn, even across a new parent turn. A later child start supersedes that report. A timestamp with second precision cannot order two events within the same second. An unindexed journal start has no comparable time, so that start takes precedence. Older schemas without item timestamps rely on the child's own lifecycle.

### Local waiting flags

Codex CLI 0.177.4 can expose [active flags](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/app-server-protocol/src/protocol/v2/thread.rs#L1847-L1868) through a shared local daemon. The service checks the [verified daemon socket](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/app-server-transport/src/transport/unix_socket.rs#L323-L368) under the selected Codex root. The advertised alias must match the expected hashed destination in the current user's private directory. The directory must have mode 0700 and the socket 0600. A direct socket, arbitrary alias or forwarded endpoint is rejected. Apple's Network framework handles WebSocket messages over the Unix socket. The opening handshake follows [RFC 6455](https://datatracker.ietf.org/doc/html/rfc6455#section-4.1).

No daemon is started. The existing daemon receives initialization, `thread/loaded/list` and an indexed `thread/list` limited to IDs it returned, with current-account filtering and no turn content. Results are used only for matching local threads. Up to 100 loaded IDs, 32 response messages and 2 MB of response data fit within a 0.6-second deadline. Incomplete pages, timeouts and invalid replies discard the flags and schedule a retry after one minute. Metadata is never stored by the reader. A separate Desktop process may expose no shared socket. Idle, unloaded or failed threads in another process cannot override ongoing local work.

`waitingOnApproval` takes precedence over `waitingOnUserInput` on a waiting thread. A waiting thread is excluded from the working count. A running sibling, child or cloud session still takes priority for the card. Asynchronous questions in history and a parent waiting for another agent do not establish that a person needs to act.

The official Discord client or its signed renderer is checked before the handshake. Stable, PTB and Canary identifiers are allowlisted under Discord's signing team. An unofficial client or a changed signing identity may fail closed. Transport reads, writes and pings share a four-second deadline for an update. A stalled candidate leaves time for another verified client within that deadline. An explicit application rejection ends the attempt. The service uses a fresh connection after a transport error. A status write failure causes a single warning per outage and a retry on the next cycle. It preserves healthy connections. Local diagnostics distinguish heartbeat time from acknowledgement time.

### Child processes and shutdown

The account and cloud probes use separate workers and a restricted environment. The 12-second account budget and 20-second cloud budget include binary validation, launch and child cleanup. A slow system call can overrun a budget. A late validation cannot authorize a new launch. The service allows four simultaneous reservations including children awaiting collection. It rechecks exit status without blocking a worker. `SIGTERM` and `SIGINT` stop new probes, interrupt waits, close the Discord connection and allow up to a second for pending workers to drain after the current cycle.

### Optional account usage

The account probe runs separately from activity selection. It requests `account/read` with proactive refresh disabled and derives a keyed scope from the Codex root, user ID and workspace when present. A new total is accepted only after another matching identity check. The app server reads account usage every six hours after success. Failed reads use increasingly spaced retries, from one to fifteen minutes, subject to polling. During display the daemon checks identity roughly every 40 seconds. A previously confirmed badge can therefore remain visible until the next check or update. Proof expires after 45 seconds. A new visible session requires a fresh check after a card disappears, a partial read, a failed cycle or a transport error. A result from before that interruption cannot authorize the next card. No identity means no badge.

A JSON-RPC method or parameter incompatibility suspends the affected request. An unsupported usage call can resume under another account scope or after restart. An incompatible initialization or identity call requires restart. A failed disk write preserves the confirmed total in memory until a later save attempt.

The private `account-usage-v2.json` contains a total, retrieval date and keyed scope. A matching, unexpired cache can be used if the account is verified and the usage service is temporarily unavailable. The six-hour limit also applies to the preview. Neither a missing identity nor a failed identity check permits a cached badge. A previous v1 total is ignored. The service never parses credential files. The bundled CLI may maintain its own state.

### Optional cloud view

The cloud command runs at most once per minute during activity, pending input or recovery and once every three minutes while idle. The CLI overview covers only visible terminal rows. The [grouping logic](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/tui/src/app/agents_overview.rs#L1662-L1673) can combine a parent and several children into a single row. A request can mask other activity within that group. The [visible statuses](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/tui/src/app/agents_overview_view.rs#L625-L637) are interpreted before any branch suffix.

| Visible state | Interpretation |
| --- | --- |
| Working | One working cloud session |
| Needs input | A pending request, with no distinction between approval and other input |
| Ready | Idle |
| Inactive, Stopped, Done, Waiting | No confirmed work or human request |
| Error, Failed | Error, shown as “Activity paused” after work |
| Opening…, incomplete or unfamiliar | Cannot establish an idle overview |

The parser uses only list icons in the expected columns and reconciles row replacements and cursor moves. A title, branch suffix or extra panel cannot supply a status. Two separate pseudo-terminals share a 2 MB cap. A positioned display on the second terminal can take precedence over a plain empty diagnostic. The parser never joins rows across streams or logs terminal contents.

A partial sample can replace the count with its confirmed working rows. Without any confirmed work, a partial or failed probe can retain the previous positive count for at most 150 seconds from its original sample. A confirmed zero clears work immediately. Cached requests expire within 150 seconds, other inactive samples within 210 seconds. A failed probe cannot establish an idle or waiting state. If no work remains visible, an uncertain source can show “Activity unavailable” during the idle period. A delay or error alone never creates a new card.

### Reading diagnostics

Discord shows “Orchestrating N agents” when `active` is at least two. The total includes each working local thread once and each visible working cloud group once. For example, `active=5 local=3 roots=1 children=2 cloud=2 activity=working` produces “Orchestrating 5 agents”. The three local threads already include both children. A verified waiting thread contributes zero. If local data is unavailable, the count can still include confirmed cloud work.

`cloudChildren=unknown` means the number of hidden cloud children is unavailable. The CLI cannot supply an exact combined agent count. `cloudWaiting`, `cloudErrors`, `cloudReady`, `cloudInactive` and `cloudUnknown` count visible rows in the retained sample. `localWaiting` counts verified local requests, including `localApprovals`. An unknown value means the live flags were unavailable or coverage was incomplete. A positive count can be a lower bound when `localUnverified` is nonzero. The breakdown stays in the local diagnostics.

A cold preview has no previous card. The service can retain “Ready”, “Inactive”, “Activity paused”, “Activity unavailable”, “Awaiting approval” or “Awaiting input” only after observed work and subject to the idle setting. The previous model and timer remain available during that interval. A verified waiting source can change the model shown for the request.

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
