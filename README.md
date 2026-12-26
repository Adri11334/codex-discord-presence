# Codex Discord Presence

A macOS menu-free background service for Discord Desktop. It shows the current activity, a single total for active agents including subagents, the elapsed time of the longest-running active turn, and an optional lifetime token badge. A known model and effort can appear without revealing where the work runs. Project names, file paths, prompts, arbitrary model aliases and commands stay off the card.

| Main artwork | 10B Silver | 100B Black | 1T Blue |
| --- | --- | --- | --- |
| <img src="Assets/codex_square.png" width="88" alt="Codex"> | <img src="Assets/silver.png" width="48" alt="Silver"> | <img src="Assets/black.png" width="48" alt="Black"> | <img src="Assets/blue.png" width="48" alt="Blue"> |

## Install

Requires macOS 13+, a Swift 5.9+ toolchain, Discord Desktop with activity sharing enabled, and Codex with local thread history. Run this from the checkout after starting Codex at least once.

```sh
./install.sh
```

The installer builds locally, previews the card, and registers `local.codex-discord-presence` for the login session. It waits for the new process to complete a local cycle. If that check fails during an upgrade, it attempts to restore the previous executable and LaunchAgent. The service runs from `~/Library/Application Support/CodexDiscordPresence`. No system packages are installed.

**New installations start with account usage and cloud detection off.** Enable `showTokens` to share a rounded lifetime total in a public badge. The installer retains the previous default only for a recognized legacy service or an explicit migration marker. An unreadable or unrelated job definition stops the upgrade before the running service is touched. Set `showTokens` explicitly to choose. The badge and grouped cloud overview need the signed Codex CLI in `/Applications/ChatGPT.app`. You can close the terminal after installation.

Set `CODEX_HOME` when the history is outside `~/.codex`. An upgrade with this variable unset reuses the saved directory after validating it. Set `CODEX_HOME=""` to select the default again. Use the same directory for command-line diagnostics.

The default Discord application ID is public. No Discord bot token, OAuth setup or separate account is needed. Stop other Codex integrations first to prevent duplicate cards. The installer leaves them alone.

## What appears

- The default activity is Watching. Discord chooses the translated heading and the order relative to other cards. Refreshing cannot pin a card.
- With two or more active agents, Discord shows “Orchestrating N agents”. The total includes each verified active subagent once, including nested descendants. The second line shows the model and effort when known. A single agent keeps its activity label. “Orchestrating N+ agents” means the count is a lower bound, as with grouped cloud results or an incomplete direct sample.
- Every five seconds the reader checks recent, non-archived local threads and the current desktop roster. It follows active local threads to their descendants, including quiet children whose own turn is still running. A thread counts once. An open link, a repeated notification or an internal permission review never establishes a running child on its own.
- When a local read is interrupted by concurrent updates or exceeds its budget, Discord can show the last verified local work for up to 15 seconds. The usage badge disappears during the interruption. A successful read updates the count immediately. During longer interruptions, an existing card can show “Activity unavailable” until its idle timeout.
- The timer uses the earliest start among the active turns the service can see. Local work uses the current turn's indexed or journal start when available. The [grouped cloud overview](#cloud-support-experimental) uses an approximate first-observed time. The timer can move forward when the longest-running turn ends. After all work stops, the last timer stays visible while Desktop is open unless you set an idle timeout. Quitting the app clears an idle card. A service starting without work stays hidden.
- Work takes priority over an outstanding request on another thread. Only a confirmed request can show “Awaiting input” or “Awaiting approval”. Otherwise the idle card can show “Ready”, “Inactive”, “Activity paused” for an error, or “Activity unavailable” for an uncertain reading.
- A badge appears at 10 billion tokens when enabled. Its tooltip is visible to anyone who can see your activity. The bundled app server reads [account usage](https://learn.chatgpt.com/docs/app-server) independently of both cloud settings. The total becomes due for renewal 30 seconds before its six-hour expiry. The service schedules visible identity checks every 25 seconds, and proof expires after 45 seconds. A new or interrupted card requires fresh identity confirmation. Only `summary.lifetimeTokens` determines the badge and tooltip, which is rounded to two decimals without promoting the badge to a higher tier. The total may lag usage. This badge is unofficial.
- Model selection uses an ordered model preference, then actual effort, then recency. A model and effort come from the same thread. In a mixed group, the model comes from a local agent. Only known model identifiers and supported efforts can appear. The activity card uses the same labels for local and cloud work.

## Optional settings

Create `~/.config/codex-discord-presence/config.json`. Unknown keys, nulls and invalid values suspend publication. Restart after editing. This example enables the usage badge, the grouped cloud overview and faster Discord updates.

```json
{
  "version": 1,
  "activityType": "watching",
  "showTokens": true,
  "cloud": true,
  "cloudDetails": false,
  "staleSeconds": 300,
  "refreshSeconds": 10,
  "priority": ["gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-sol", "gpt-6-astra"]
}
```

Supported types are watching, listening, playing and competing. Refresh defaults to 45 seconds for unchanged cards and is bounded to 10–60 seconds while active. Omit idleSeconds to follow the desktop app. Set it to a fixed number of seconds to override this behavior, or 0 to clear on the first idle poll. Set showTokens to false to hide the badge and skip account usage reads. An optional applicationID string selects your own Discord app with image keys codex_square, silver, black and blue. Use whole seconds in 0–86,400. The effective active refresh is clamped to 10–60 seconds and the local recent-thread window has a 30-second minimum. The application ID must be a positive decimal string. See [runtime details](docs/runtime.md) for all limits and upgrade behavior.

```sh
launchctl kickstart -k "gui/$(id -u)/local.codex-discord-presence"
```

### Cloud support (experimental)

Cloud activity is off by default. Set `cloud` to `true` to enable it. The grouped overview uses the signed-in CLI bundled with `/Applications/ChatGPT.app` to read visible English rows through `codex agents --cloud`. The command contacts OpenAI. Sampling runs about once per minute during work, a pending request or recovery, and every three minutes while idle.

Set **both** `cloud` and `cloudDetails` to `true` to opt in to direct reads. The service reads the Codex access token and account ID from the selected root's existing sign-in file and uses them in memory only for the official Codex backend. Direct reads can verify individual active turns, their start times and nested subagents. Cloud item responses may contain conversation content in memory. The service interprets only the metadata needed to track activity and keeps credentials and raw responses out of its logs, its files and Discord. See [direct cloud reads](docs/runtime.md#direct-cloud-reads) for the exact data and polling limits.

If the direct read yields no reliable result, the service falls back to the grouped CLI overview. Each visible “Working” group counts once and can include hidden descendants. The group may show “Needs input” even if another member is still working. CLI counts and timers are approximate. Direct counts can also lag or be incomplete because the service samples periodically and uses bounded reads. If local history is temporarily unavailable, verified cloud work can stay visible without a token badge.

The grouped overview is processed in memory. A private `cloud-starts.json` stores up to 512 keyed fingerprints and timestamps for timer continuity. Renaming or reusing a truncated label can change the timer. Ambiguous active rows use the observation time. The bundled CLI can maintain its own logs.

## Diagnostics and removal

```sh
bin="$HOME/Library/Application Support/CodexDiscordPresence/CodexPresence"
"$bin" --status  # Print a fresh, sanitized preview without publishing
"$bin" --check   # Also test the local Discord handshake
cat ~/.config/codex-discord-presence/status
launchctl print "gui/$(id -u)/local.codex-discord-presence"
./uninstall.sh
```

On macOS, the service refuses extended access grants to other users or groups on its private directory and files. If setup fails, check the permissions and inherited access lists on the configuration directory before retrying.

The private status file includes a heartbeat, process ID, activity state, coarse account source and last Discord acknowledgement or retry category. `roots` and `children` split the local count. `cloudView=turns` reports direct results and `cloudView=groups` reports the CLI overview. `cloudChildren=unknown` means a cloud subagent count is unavailable. `localWaiting=unknown` means local waiting flags could not be verified. See [runtime diagnostics](docs/runtime.md#reading-diagnostics) for examples and limits.

If an existing private local Codex daemon is available, the reader queries its loaded-thread metadata for active flags. It does not start a daemon or resume threads. Desktop can use a separate process whose live flags are unavailable. The extension then follows the local turn history and does not infer a blocking question from message text.

`detailsConfirmed=true` means the local Discord client echoed the requested activity text. An omitted echo is unconfirmed. Neither proves what another viewer sees. Routine diagnostics omit the exact lifetime total. Keep raw system diagnostics private.

`--status` and `--check` do not publish or fetch a new lifetime total. They can check the current identity for an existing cache and sample the cloud view if enabled. A preview has no previous idle state. `./uninstall.sh` retains settings and caches. `./uninstall.sh --purge-cache` also removes the known usage and cloud caches, private fingerprint key and status. Both preserve `config.json`. No project telemetry is collected.

## Development

Run `swift test` and `swift build -c release` on macOS. Check staged changes with `bash scripts/check-history.sh --staged` and committed history with `bash scripts/check-history.sh` before pushing. Run `docker build --progress plain .` for portable tests. The reader targets `state_5.sqlite`, `thread_history_1.sqlite`, optional `goals_1.sqlite` and optional `sqlite/codex.db`. These internal schemas can change. See [runtime and verification](docs/runtime.md), [security reporting](SECURITY.md) and [Discord RPC](https://docs.discord.com/developers/topics/rpc#set-activity).

Independent project. Codex and OpenAI marks belong to their owners. The square icon references the Codex artwork distributed by [agent-presence](https://github.com/jx-grxf/agent-presence). The metallic badges use the OpenAI mark and are unofficial. Check redistribution rights and choose a code license before publication.
