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

The installer builds locally, previews the outgoing fields, copies the executable under ~/Library/Application Support/CodexDiscordPresence and registers local.codex-discord-presence for your login session. You can close the terminal. The token badge requires the signed-in Codex CLI bundled with /Applications/ChatGPT.app and an account that supports account usage. The installation preview uses the existing cache, so on first launch the badge appears only after the service retrieves the account total. The installer does not install system packages.

The default Discord application ID is public. No Discord bot token, OAuth setup or separate account is needed. Stop other Codex integrations first to prevent duplicate cards. The installer leaves them alone.

## What appears

- The default activity is Watching. Discord chooses the translated heading and the order relative to other cards. Refreshing cannot pin a card.
- A single agent shows a category inferred from the latest item. Multiple agents show “Orchestrating N agents”. Local child threads count individually when active. Only the newest turn in each non-archived thread qualifies. Every five seconds the reader checks recent threads and, when available, the current desktop session’s active roster in sqlite/codex.db. This keeps quiet desktop work eligible beyond staleSeconds. A thread counts once across sources. Newer lifecycle events in local JSONL files override a lagging turn index. The reader scans a bounded tail in memory (256 KiB for indexed running turns, up to 16 MiB otherwise), then follows appended records. No session text is saved by the reader. A long silent job outside the roster or a lifecycle record beyond the scan limit can still be missed.
- The timer shows the age of the oldest currently active thread, including pauses. It recalculates when the set of active threads changes and retains the last start while awaiting input. Local threads use their creation timestamp, falling back to turn start when unavailable. After work stops, “Awaiting input” stays visible while Codex Desktop is running, even if its window is closed. Quit the app to clear the card when no work is detected. Active CLI and cloud work can keep the card visible. A service starting without work stays hidden.
- A badge appears at 10 billion tokens. Its tooltip is public to viewers who can see your activity. With token display enabled (default), the daemon reads [account/usage/read](https://learn.chatgpt.com/docs/app-server) through the bundled app server at startup and every six hours thereafter. This contacts OpenAI independently of the cloud agent setting. Only summary.lifetimeTokens determines the badge and tooltip. The service never adds daily buckets, local thread counters or cache hits. The displayed value is rounded to two decimals without rounding up to a higher badge tier. The account total may lag recent activity. This badge is unofficial.
- Local selection uses an ordered model preference, then actual effort, then recency. A model and its effort always come from the same thread. The priority list is a preference, not a benchmark. Unknown aliases are hidden.

## Optional settings

Create ~/.config/codex-discord-presence/config.json. Omit any keys to use their defaults. Example with cloud detection and faster refresh enabled:

```json
{
  "activityType": "watching",
  "showTokens": true,
  "cloud": true,
  "staleSeconds": 300,
  "refreshSeconds": 10,
  "priority": ["gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-sol", "gpt-6-astra"]
}
```

Supported types are watching, listening, playing and competing. Refresh defaults to 45 seconds for unchanged cards and is bounded to 10–60 seconds while active. Omit idleSeconds to follow the desktop app. Set it to a fixed number of seconds to override this behavior, or 0 to clear on the first idle poll. Set showTokens to false to hide the badge and skip account usage reads. An optional applicationID string selects your own Discord app with image keys codex_square, silver, black and blue. Restart after editing.

```sh
launchctl kickstart -k "gui/$(id -u)/local.codex-discord-presence"
```

### Cloud support (experimental)

Cloud defaults to off. Enabling it launches the signed-in CLI bundled with /Applications/ChatGPT.app once per minute during work, or every three minutes with no detected work, to read the visible English agent overview using `codex agents --cloud`. That command contacts OpenAI. Only cloud rows marked Working are added. The overview is processed in memory. A local cloud-starts.json file stores SHA-256 fingerprints of visible labels and timestamps. Titles and fingerprints are never sent to Discord. The CLI may maintain its own logs. No custom API key or credential parsing is used.

The overview is sampled, not a complete cloud API. Hidden children, off-screen sessions, remote models, exact creation dates and cloud usage are unavailable in this overview. The daemon remembers the first active observation across restarts unless a known creation date is already cached. Renaming a thread or reusing its truncated label may reset or misattribute its timestamp. Ambiguous active rows use the observation time. A cloud-only card displays Codex Cloud. Repeated screen updates are reconciled by row. An incomplete status row or failed probe keeps the previous active snapshot for up to 150 seconds from its original sample. After that only local agents count until the next successful probe. A complete overview with zero Working rows clears the cloud count immediately. A probe can take up to 20 seconds. A new remote-only session can take up to three minutes plus probe time to appear after an idle period.

## Diagnostics and removal

```sh
bin="$HOME/Library/Application Support/CodexDiscordPresence/CodexPresence"
"$bin" --status  # Print a fresh, sanitized preview without publishing
"$bin" --check   # Also test the local Discord handshake
cat ~/.config/codex-discord-presence/status
launchctl print "gui/$(id -u)/local.codex-discord-presence"
./uninstall.sh
```

The status file records the last acknowledged activity, including the start time in Unix seconds when returned by Discord, idle state or retry reason. In an active status, active is the sum of local and cloud. The children field is the subset of local agents identified as subagents. detailsConfirmed=true means the Discord client echoed the exact requested activity text, including the count when shown. An omitted echo is unconfirmed. A conflicting echo triggers a reconnect and retry. This does not verify how other viewers see the card. The preview reads the saved account total without triggering another usage request. It does not know the running service's idle grace period. The token source in the service status is account after a successful read, cached after a failed refresh with a saved value, unavailable before any valid response, or disabled. A missing total hides the badge. The last verified value survives restarts and is reused if the account service is unavailable. The cache is per macOS user, so switching ChatGPT accounts while offline can leave the previous total visible until a successful refresh. Uninstall removes the LaunchAgent and executable and retains configuration and local caches. The account-usage-v1.json file in ~/.config/codex-discord-presence contains only the total and its retrieval time. The old baselines-v1.json file, if present, is unused. No project telemetry is collected.

## Development

Run `swift test` and `swift build -c release` on macOS. Docker can run portable tests with `docker build -t codex-presence-test .`. The current reader targets state_5.sqlite, thread_history_1.sqlite and optional goals_1.sqlite. These internal schemas can change. Inspect [Discord RPC](https://docs.discord.com/developers/topics/rpc#set-activity) when changing the transport.

Independent project. Codex and OpenAI marks belong to their owners. The square icon references the Codex artwork distributed by [agent-presence](https://github.com/jx-grxf/agent-presence). The metallic badges use the OpenAI mark and are unofficial. Check redistribution rights and choose a code license before publication.
