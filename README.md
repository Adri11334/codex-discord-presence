# Codex Discord Presence

A macOS menu-free background service for Discord Desktop. It shows a generic activity, a model and effort when known, a thread age timer, and an optional lifetime token badge. Project names, file paths, prompts, arbitrary model aliases and commands stay off the card.

| Main artwork | 10B Silver | 100B Black | 1T Blue |
| --- | --- | --- | --- |
| <img src="Assets/codex_square.png" width="88" alt="Codex"> | <img src="Assets/silver.png" width="48" alt="Silver"> | <img src="Assets/black.png" width="48" alt="Black"> | <img src="Assets/blue.png" width="48" alt="Blue"> |

## Install

Requires macOS 13+, a Swift 5.9+ toolchain, Discord Desktop with activity sharing enabled, and Codex with local thread history. Run this from the checkout after starting Codex at least once.

```sh
./install.sh
```

The installer builds locally, previews the card, and registers `local.codex-discord-presence` for the login session. It waits for the new process to complete a local cycle. If that check fails during an upgrade, it attempts to restore the previous executable and LaunchAgent. The service runs from `~/Library/Application Support/CodexDiscordPresence`. No system packages are installed.

**New installations start with account usage and cloud detection off.** Enable `showTokens` to share a rounded lifetime total in a public badge. The installer retains the previous default only for a recognized legacy service or an explicit migration marker. An unreadable or unrelated job definition stops the upgrade before the running service is touched. Set `showTokens` explicitly to choose. The probes need the signed Codex CLI in `/Applications/ChatGPT.app`. You can close the terminal after installation.

Set `CODEX_HOME` when the history is outside `~/.codex`. An upgrade with this variable unset reuses the saved directory after validating it. Set `CODEX_HOME=""` to select the default again. Use the same directory for command-line diagnostics.

The default Discord application ID is public. No Discord bot token, OAuth setup or separate account is needed. Stop other Codex integrations first to prevent duplicate cards. The installer leaves them alone.

## What appears

- The default activity is Watching. Discord chooses the translated heading and the order relative to other cards. Refreshing cannot pin a card.
- A single agent shows a category inferred from the latest item. Multiple agents show “Orchestrating N agents”. Local child threads count individually when active. Only the newest turn in each non-archived thread qualifies. At roughly five-second intervals the reader checks recent threads and, when available, the current desktop session’s active roster in sqlite/codex.db. This keeps quiet desktop work eligible beyond staleSeconds. A thread counts once across the local sources. Newer lifecycle events in local JSONL files override a lagging turn index. The reader scans a bounded tail in memory (256 KiB for indexed running turns, up to 16 MiB otherwise), then follows appended records. A total byte, time or candidate limit suppresses an incomplete local count. No session text is saved by the reader. A long silent job outside the roster or a lifecycle record beyond the scan limit can still be missed.
- The timer shows the age of the oldest currently active thread, including pauses. It recalculates when the set of active threads changes and retains the last start while awaiting input. Local threads use their creation timestamp, falling back to turn start when unavailable. After work stops, “Awaiting input” stays visible while Codex Desktop is running, even if its window is closed. Quit the app to clear the card when no work is detected. Active CLI and cloud work can keep the card visible. A service starting without work stays hidden.
- A badge appears at 10 billion tokens when enabled. Its tooltip is visible to anyone who can see your activity. The daemon asks the bundled app server for [account usage](https://learn.chatgpt.com/docs/app-server) at startup and every six hours after a success. This contacts OpenAI independently of the cloud setting. Only `summary.lifetimeTokens` determines the badge and tooltip. The display is rounded to two decimals without promoting the badge to a higher tier. Local identity checks occur more frequently while the card is visible. A new or interrupted card requires fresh identity confirmation. Verification runs roughly every 40 seconds on a visible card. A change between checks can remain visible until the next check or update. The total may lag usage. This badge is unofficial.
- Local selection uses an ordered model preference, then actual effort, then recency. A model and its effort always come from the same thread. The priority list controls selection. Unknown aliases are hidden. Only known model identifiers can be displayed. In a mixed group, the model comes from a local agent.

## Optional settings

Create `~/.config/codex-discord-presence/config.json`. Unknown keys, nulls and invalid values suspend publication. Restart after editing. This example explicitly enables the two optional integrations and faster refresh.

```json
{
  "version": 1,
  "activityType": "watching",
  "showTokens": true,
  "cloud": true,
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

Cloud defaults to off. Enabling it launches the signed-in CLI bundled with /Applications/ChatGPT.app once per minute during work, or every three minutes with no detected work, to read the visible English agent overview using `codex agents --cloud`. That command contacts OpenAI. Only cloud rows marked Working are added. The overview is processed in memory. A local cloud-starts.json file stores HMAC fingerprints scoped to this installation and Codex directory of visible labels and timestamps for up to 512 entries. Titles and fingerprints are never sent to Discord. The CLI may maintain its own logs. No custom API key or credential parsing is used.

The command samples only the rows visible in its terminal. Hidden children, off-screen sessions, remote models, exact creation dates and cloud usage are unavailable in this overview. The daemon keeps the first observation across short restarts. Long absences or a change to the fingerprint key reset that time. Renaming a thread or reusing its truncated label may reset or misattribute its timestamp. Ambiguous active rows use the observation time. A cloud-only card displays Codex Cloud. Repeated screen updates are reconciled by row and column. An incomplete status row or failed probe keeps the previous active snapshot for up to 150 seconds from its original sample. After that only local agents count until the next successful probe. A complete overview with zero Working rows clears the cloud count immediately. The cloud probe has a 20-second budget including child cleanup. Local work can display while the first cloud probe is pending. A new remote-only session can take up to three minutes plus probe time to appear after an idle period.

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

The private status file includes a heartbeat, process ID, local and cloud counts when available, a coarse account source, and the last Discord acknowledgement or a retry category. `detailsConfirmed=true` means the client echoed the requested activity text. An omitted echo is unconfirmed. Neither proves what another viewer sees. The exact lifetime total is omitted from routine diagnostics. Do not share raw system diagnostics publicly.

`--status` and `--check` do not publish or fetch a new lifetime total. They can check the current identity for an existing cache and sample the cloud view if enabled. A preview has no previous idle state. `./uninstall.sh` retains settings and caches. `./uninstall.sh --purge-cache` also removes the known usage and cloud caches, private fingerprint key and status. Both preserve `config.json`. No project telemetry is collected.

## Development

Run `swift test` and `swift build -c release` on macOS. Check staged changes with `bash scripts/check-history.sh --staged` and committed history with `bash scripts/check-history.sh` before pushing. Run `docker build --progress plain .` for portable tests. The reader targets `state_5.sqlite`, `thread_history_1.sqlite`, optional `goals_1.sqlite` and optional `sqlite/codex.db`. These internal schemas can change. See [runtime and verification](docs/runtime.md), [security reporting](SECURITY.md) and [Discord RPC](https://docs.discord.com/developers/topics/rpc#set-activity).

Independent project. Codex and OpenAI marks belong to their owners. The square icon references the Codex artwork distributed by [agent-presence](https://github.com/jx-grxf/agent-presence). The metallic badges use the OpenAI mark and are unofficial. Check redistribution rights and choose a code license before publication.
