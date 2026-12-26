# Runtime behavior and maintenance

The daemon runs in the current login session. Installation is separate from building or fetching a revision. The installer uses a private staging directory, retains the previous binary and job definition until a fresh status arrives from the new PID, and attempts rollback on failure. A successful local read with Discord offline counts as a working local cycle. It checks the previous job and its disabled state before switching. If stopping the old job fails, it checks whether the job is still loaded before attempting to reload it. If rollback cannot finish, the installer reports the failure and leaves its private backup in the application support directory.

## Settings and migration

The optional version is the integer `1`. New installations default to local-only detection. The installer checks the prior launch label, executable and argument list. A valid saved badge marker is retained. An older installation can inherit the former badge default if it has the original background job settings, an executable and neither the marker nor the later `Umask` field. A modern file missing the marker defaults to off. A malformed plist or marker stops the upgrade before preview. An explicit `showTokens` always wins. Including `version` without `showTokens` opts out. Neither option enables cloud detection. Changes require a restart. A failed initialization retries with backoff, so fixing a malformed file does not require reinstalling.

- The settings file is capped at 16 KiB. Recognized keys are `version`, `activityType`, `applicationID`, `showTokens`, `cloud`, `cloudDetails`, `priority`, `refreshSeconds`, `idleSeconds` and `staleSeconds`.
- `cloud` enables cloud activity detection. Direct reads require both `cloud` and `cloudDetails` to be `true`. `showTokens` independently enables account usage reads for the badge.
- Use up to 64 nonempty priority strings of at most 96 UTF-8 bytes each. A priority only affects ranking. The public model label is independently restricted to known identifiers and supported effort values.
- The active update interval defaults to 45 seconds. Changed cards can update earlier. With no explicit idle timeout the desktop application keeps the previous card and timer until quit. An idle timeout of zero clears at the next inactive poll. Waiting and other idle states use the 45-second heartbeat. Elapsed-time decisions use monotonic clocks.
- Set `CODEX_HOME` before installing if the history is elsewhere. The installer resolves relative paths against the invoking directory. With the variable unset an upgrade reuses a saved absolute directory if it is still accessible. A missing or ambiguous saved directory stops installation until you select a valid one. An explicitly empty `CODEX_HOME` resets to the default. The daemon passes the resolved root to the probes. The diagnostic shell must use the same root.

## Data flow

The service opens Codex databases read-only. Statements use bound values and are reused within a cycle. An unusable optional source is retried after 10, 20, 40 and then 60 seconds. A change to its database file or WAL permits an earlier retry. Each connection is checked against its own [SQLite data version](https://www.sqlite.org/pragma.html#pragma_data_version) and file identity. Preview retries a changed snapshot once. Live polling retries mandatory changes up to five times within the same two-second deadline and journal budget. If the stores remain unstable, the reader reports a partial sample. Unconfirmed optional metadata is dropped. A truncated desktop roster suppresses the count, including during backoff. Independent stores cannot provide one atomic point in time. A journal entry can supersede an older indexed turn. Missing turn IDs produce a neutral category. Command classification returns only predefined categories from SQLite.

The reader prioritizes live desktop IDs and limits local selection to 1,024 candidates. It checks numeric Unix seconds and milliseconds in separate indexed ranges and ranks results by normalized seconds. A value of at least 100 billion is treated as milliseconds. Future seconds are excluded. The desktop roster uses milliseconds within the current launch period. Queries for more than eight threads batch up to 128 IDs or thread and turn pairs when a leading thread index is absent. Oversized display metadata is replaced with neutral values. No indexes are created in Codex databases.

The LaunchAgent runs with the standard macOS scheduling policy. The local query budget is two seconds with a 100 ms lock wait per busy handler and a 32 MiB journal budget per poll. Operating system calls can exceed those budgets.

If concurrent writes prevent a consistent read or the reader hits its budget, the running service can reuse the last complete local work sample for up to 15 seconds from that sample. The status includes `partial local-budget` and `localHeldSeconds`. Repeated failures do not extend the window. A confirmed stop, a change of desktop launch or a verified local waiting request cancels reuse. Cloud work is counted independently. After 15 seconds, only confirmed cloud work contributes to the count. During a longer local read interruption, a previously visible card can show “Activity unavailable” under the usual idle policy. A cold start cannot create this card. The service interrupts account verification and drops the usage badge on every incomplete local cycle. A preview omits unavailable local work, prints the partial summary and exits with status 75. A missing or unreadable mandatory database without cloud support retains the local retry behavior.

Journal cursors track file identity, length and metadata. The reader scans up to 256 KiB for an indexed running turn and up to 16 MiB otherwise. It processes complete JSON lines and skips unchanged incomplete tails. It checks keyed samples of the prior end and last recognized event before following a growing file. Rewrites outside the sampled bytes may escape detection. A partial line is revisited only when a delimiter arrives. A line outside the scan window is skipped through its next delimiter. The cursor holds fixed-size fingerprints and structured event fields with a validated turn identifier. It never writes to the source journals.

### Local sessions and subagents

The reader considers only the latest turn per thread. An indexed `inProgress` turn can be superseded by a later start, completion, failure or interruption in its journal. Recent turns and the current desktop roster are the starting points. When the schema supports it, a recursive query follows open spawn links from active threads. It deduplicates IDs before recursion, including cycles. Quiet descendants need their own indexed running turn that started within the active ancestor's turn. A recently finished intermediate thread can still lead to an active grandchild. Closed links and archived children do not count. A stale standalone job with no live source or a missing relationship can still be missed.

A structured spawn source or a spawn link identifies a child. Internal helpers such as guardian reviews and context compaction are excluded. The reader scopes [child lifecycle events](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/app-server-protocol/src/protocol/v2/item.rs#L1354-L1386) to verified parent and child pairs. A current parent start or running report can bridge a recent gap before a child's first turn is indexed. An interaction alone cannot start a child. A terminal report after its recorded start can suppress a lagging turn, even across a new parent turn. A later child start supersedes that report. A timestamp with second precision cannot order two events within the same second. An unindexed journal start has no comparable time, so that start takes precedence. Older schemas without item timestamps rely on the child's own lifecycle.

The presence timer takes the earliest start among all included active turns. The local reader prefers a matching indexed start or a validated journal start. If both are missing, it can reuse the observed start of the same turn, use a recent roster timestamp for a roster-only turn, or start at the current observation. A new turn in the same thread gets its own timer. A verified direct cloud turn supplies its start from the backend. A grouped cloud row supplies an approximate start based on observation.

### Local waiting flags

Codex CLI 0.177.4 can expose [active flags](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/app-server-protocol/src/protocol/v2/thread.rs#L1847-L1868) through a shared local daemon. The service checks the [verified daemon socket](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/app-server-transport/src/transport/unix_socket.rs#L323-L368) under the selected Codex root. The advertised alias must match the expected hashed destination in the current user's private directory. The directory must have mode 0700 and the socket 0600. A direct socket, arbitrary alias or forwarded endpoint is rejected. Apple's Network framework handles WebSocket messages over the Unix socket. The opening handshake follows [RFC 6455](https://datatracker.ietf.org/doc/html/rfc6455#section-4.1).

No daemon is started. The existing daemon receives initialization, `thread/loaded/list` and an indexed `thread/list` limited to IDs it returned, with current-account filtering and no turn content. Results are used only for matching local threads. Up to 100 loaded IDs, 32 response messages and 2 MB of response data fit within a 0.6-second deadline. Incomplete pages, timeouts and invalid replies discard the flags and schedule a retry after one minute. Metadata is never stored by the reader. A separate Desktop process may expose no shared socket. Idle, unloaded or failed threads in another process cannot override ongoing local work.

`waitingOnApproval` takes precedence over `waitingOnUserInput` on a waiting thread. A waiting thread is excluded from the working count. A running sibling, child or cloud session still takes priority for the card. Asynchronous questions in history and a parent waiting for another agent do not establish that a person needs to act.

The official Discord client or its signed renderer is checked before the handshake. Stable, PTB and Canary identifiers are allowlisted under Discord's signing team. An unofficial client or a changed signing identity may fail closed. Transport reads, writes and pings share a four-second deadline for an update. A stalled candidate leaves time for another verified client within that deadline. An explicit application rejection ends the attempt. The service uses a fresh connection after a transport error. A status write failure causes a single warning per outage and a retry on the next cycle. It preserves healthy connections. Local diagnostics distinguish heartbeat time from acknowledgement time.

### Child processes and shutdown

The account and cloud probes use separate workers. Child processes run with a restricted environment. The local `cloudFailure` field distinguishes timeouts, an incomplete overview, and launch or transport failures. The 12-second account budget and 40-second cloud CLI budget include binary validation, launch and child cleanup. The direct cloud probe has a separate time budget. A slow system call can overrun a budget. A late validation cannot authorize a new launch. The service allows four simultaneous reservations including children awaiting collection. It rechecks exit status without blocking a worker. `SIGTERM` and `SIGINT` stop new probes, interrupt waits, close the Discord connection and allow up to a second for pending workers to drain after the current cycle.

### Optional account usage

The account probe runs separately from activity selection. It requests `account/read` with proactive refresh disabled and derives a keyed scope from the Codex root, user ID and workspace when present. A new total is accepted only after another matching identity check. After a successful usage read, the next renewal becomes due 30 seconds before the six-hour expiration. Failed reads use increasingly spaced retries, from one to fifteen minutes, subject to polling. While a card is visible the daemon schedules a new identity check 25 seconds after the last probe started, ahead of the 45-second proof deadline. A change between checks can remain visible until the next check or update. A new visible session requires fresh proof after a card disappears, a partial read, a failed cycle or a transport error. An interrupted probe cannot authorize or delay the next visible check.

A JSON-RPC method or parameter incompatibility suspends the affected request. An unsupported usage call can resume under another account scope or after restart. An incompatible initialization or identity call requires restart. A failed disk write preserves the confirmed total in memory until a later save attempt.

The private `account-usage-v2.json` contains a total, retrieval date and keyed scope. A matching, unexpired cache can be used if the account is verified and the usage service is temporarily unavailable. The six-hour limit also applies to the preview. A missing or failed identity check hides the badge. A previous v1 total is ignored. The usage probe obtains identity through the bundled app server, which may maintain its own state.

### Direct cloud reads

Direct reads require explicit `cloud: true` and `cloudDetails: true` settings. They use the existing ChatGPT sign-in in `auth.json` under the selected Codex root. The file is opened read-only and must be a private regular file owned by the current user, with no symbolic or hard links accepted. The service holds the access token and account ID in memory and sends them only to `codex-cloud-backend.chatgpt.com` over HTTPS. The session is ephemeral and disables redirects, cookies, response caching and credential storage. The direct probe rechecks the account ID before accepting a result. The usage badge has its own identity checks and cache.

The reader makes read-only `ListThreads`, `ListTurns`, `ReadThread` and `ListItems` requests. It uses identifiers, relationships, lifecycle statuses, timestamps, and allowlisted model and effort values. `ListTurns` requests the newest turn without its items. `ListItems` responses can still contain prompts, messages, tool data and other item bodies in memory. Only the metadata needed to identify and track descendants is interpreted. Content fields remain opaque. Raw identifiers, credentials, response bodies and pagination cursors stay out of service logs, files, subprocess environments and Discord. The local status reports counts and coarse failures.

A discovered descendant contributes only after its relationship and current working turn are verified. The walk follows verified nested relationships and deduplicates threads. Waiting, finished and archived work does not enter the active count. The reader keeps per-turn discovery metadata and cursors in memory and can continue through very long turns on later probes. Incomplete coverage can leave the count as a lower bound while verified work is available. If a probe cannot establish reliable direct results, it tries the grouped CLI overview.

With a direct sample the worker schedules probes about every 25 seconds during verified work and every 60 seconds at rest. Direct snapshots expire after 75 seconds from the start of the probe that produced them. Each direct probe has a 20-second deadline, with a limit of 64 requests, a 24 MiB combined response payload budget and a 4 MiB limit per framed response. A CLI fallback has its own budget. The direct reader relies on an existing access token. Backend compatibility, sign-in state, pagination limits, concurrent changes and timeouts can all delay or limit coverage. The service samples activity periodically.

### Grouped cloud overview

The CLI overview is used with `cloud: true` alone and as a fallback when a direct read fails. Grouped polling runs about once per minute during activity, pending input or recovery and once every three minutes while idle. The overview covers only visible terminal rows. The [grouping logic](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/tui/src/app/agents_overview.rs#L1662-L1673) can combine a parent and several children into a single row. A request can mask other activity within that group. The [visible statuses](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/tui/src/app/agents_overview_view.rs#L625-L637) are interpreted before any branch suffix.

| Visible state | Interpretation |
| --- | --- |
| Working | One visible working group |
| Needs input | A pending request, with no distinction between approval and other input |
| Ready | Idle |
| Inactive, Stopped, Done, Waiting | No confirmed work or human request |
| Error, Failed | Error, shown as “Activity paused” after work |
| Opening…, incomplete or unfamiliar | Cannot establish an idle overview |

The parser uses only list icons in the expected columns and reconciles row replacements and cursor moves. A title, branch suffix or extra panel cannot supply a status. Two separate pseudo-terminals share a 2 MB cap. A positioned display on the second terminal can take precedence over a plain empty diagnostic. The parser never joins rows across streams or logs terminal contents.

A partial sample can replace the count with its confirmed working rows. Without any confirmed work, a partial or failed probe can retain the previous positive count for at most 150 seconds from its original sample. A confirmed zero clears work immediately. Cached requests expire within 150 seconds, other inactive samples within 210 seconds. A failed probe cannot establish an idle or waiting state. If no work remains visible, an uncertain source can show “Activity unavailable” during the idle period. A delay or error alone never creates a new card.

### Reading diagnostics

Discord shows “Orchestrating N agents” when `active` is at least two. Each verified active subagent, including nested descendants, contributes once to this single total. Only local diagnostics show the breakdown. The second line shows the model and effort when known, or “Codex” when the model is unknown. A `+` indicates a lower bound during incomplete coverage or grouped cloud activity. For example, `active=5 local=3 roots=1 children=2 cloud=2 cloudView=groups` produces “Orchestrating 5+ agents”. A verified waiting thread contributes zero. If local data is unavailable, the count can still include confirmed cloud work.

`cloudView=turns` reports direct results, and `cloudView=groups` reports a CLI overview. `cloudChildren` counts verified working descendants in a direct sample. It is `unknown` with grouped results or when the cloud sample is unavailable. `cloudWaiting`, `cloudErrors`, `cloudReady`, `cloudInactive` and `cloudUnknown` summarize the retained sample and any incomplete coverage. `cloudIssue`, `cloudReads` and `cloudKB` report a coarse issue category, request count and response payload size when available. `localWaiting` counts verified local requests, including `localApprovals`. An unknown value means the live flags were unavailable or coverage was incomplete. A positive count can be a lower bound when `localUnverified` is nonzero. The breakdown stays in the local diagnostics.

A cold preview has no previous card. The service can retain “Ready”, “Inactive”, “Activity paused”, “Activity unavailable”, “Awaiting approval” or “Awaiting input” only after observed work and subject to the idle setting. The previous model and timer remain available during that interval. A verified waiting source can change the model shown for the request.

`cloud-starts.json` keeps up to 512 keyed fingerprints, first dates and recent observation times. Fingerprints include the Codex root. A working group that returns after a gap in sampling can recover its timer for up to 24 hours. If a sample omitted the group, the limit is five minutes from its last sighting. Timer entries alone never count as work. Old unsalted fingerprints are ignored. Labels remain in memory only. Reused, ambiguous or truncated labels can still approximate start times.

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
