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

> **Known limitation — agent count and live status**
>
> Discord can show fewer active agents than Codex Desktop. The service periodically checks the [cloud overview](#cloud-support-experimental) and counts each visible working group once. It cannot track individual cloud subagents starting or finishing in real time. If Desktop uses a separate local server, the service may also miss requests for input or approval. In [diagnostics](#diagnostics-and-removal), `cloudChildren=unknown` and `localWaiting=unknown` mean the service could not verify those counts. Either count could be greater than zero.

- The default activity is Watching. Discord chooses the translated heading and the order relative to other cards. Refreshing cannot pin a card.
- With two or more active agents, Discord shows “Orchestrating N agents”. One local session, two local subagents and two working cloud sessions show “Orchestrating 5 agents”. Each visible cloud group counts once, even if it contains hidden subagents. A single agent keeps its activity label.
- Every five seconds the reader checks recent, non-archived local threads and the current desktop roster. It follows active local threads to their descendants, including quiet children whose own turn is still running. A thread counts once. An open link, a repeated notification or an internal permission review never establishes a running child on its own.
- The timer tracks the oldest current thread, including pauses. Local threads use their creation time, falling back to turn start. After work stops, the last timer stays visible while Desktop is open unless you set an idle timeout. Quitting the app clears an idle card. A service starting without work stays hidden.
- Work takes priority over an outstanding request on another thread. Only a confirmed request can show “Awaiting input” or “Awaiting approval”. Otherwise the idle card can show “Ready”, “Inactive”, “Activity paused” for an error, or “Activity unavailable” for an uncertain reading.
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

Cloud defaults to off. Enabling it launches the signed-in CLI bundled with /Applications/ChatGPT.app to read the visible English overview using `codex agents --cloud`. That command contacts OpenAI. Sampling runs once per minute during work, a pending request or recovery, and every three minutes while idle. The first cloud probe runs alongside local detection. New remote-only work may take up to three minutes plus probe time to appear after an idle period.

Each visible “Working” group counts as one cloud session. The overview [groups descendants under the root](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/tui/src/app/agents_overview.rs#L725-L788) and can put “Needs input” ahead of work within the same group. It supplies neither an individual cloud child count nor separate approval and input flags. Off-screen sessions, remote models and exact cloud creation times are unavailable. A cloud-only card displays Codex Cloud.

A complete overview without working sessions clears the cloud count. A partial redraw can still show confirmed work. A failed sample can retain a previous positive result for up to 150 seconds from its original observation. The CLI has a 20-second budget. If the local history is temporarily unavailable, verified cloud work can stay visible without a token badge.

The overview is processed in memory. A private `cloud-starts.json` stores up to 512 keyed fingerprints and timestamps for timer continuity. Renaming or reusing a truncated label can change the timer. Ambiguous active rows use the observation time. No titles or fingerprints go to Discord. The CLI can maintain its own logs. The service does not parse credentials.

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

The private status file includes a heartbeat, process ID, activity state, coarse account source and last Discord acknowledgement or retry category. `roots` and `children` split the local count. `cloud` counts visible working groups. `cloudChildren=unknown` means the CLI cannot enumerate their children. `localWaiting=unknown` means local waiting flags could not be verified. See [runtime diagnostics](docs/runtime.md) for examples and limits.

If an existing private local Codex daemon is available, the reader queries its loaded-thread metadata for active flags. It does not start a daemon or resume threads. Desktop can use a separate process whose live flags are unavailable. The extension then follows the local turn history and does not infer a blocking question from message text.

`detailsConfirmed=true` means the local Discord client echoed the requested activity text. An omitted echo is unconfirmed. Neither proves what another viewer sees. Routine diagnostics omit the exact lifetime total. Keep raw system diagnostics private.

`--status` and `--check` do not publish or fetch a new lifetime total. They can check the current identity for an existing cache and sample the cloud view if enabled. A preview has no previous idle state. `./uninstall.sh` retains settings and caches. `./uninstall.sh --purge-cache` also removes the known usage and cloud caches, private fingerprint key and status. Both preserve `config.json`. No project telemetry is collected.

## Development

Run `swift test` and `swift build -c release` on macOS. Check staged changes with `bash scripts/check-history.sh --staged` and committed history with `bash scripts/check-history.sh` before pushing. Run `docker build --progress plain .` for portable tests. The reader targets `state_5.sqlite`, `thread_history_1.sqlite`, optional `goals_1.sqlite` and optional `sqlite/codex.db`. These internal schemas can change. See [runtime and verification](docs/runtime.md), [security reporting](SECURITY.md) and [Discord RPC](https://docs.discord.com/developers/topics/rpc#set-activity).

Independent project. Codex and OpenAI marks belong to their owners. The square icon references the Codex artwork distributed by [agent-presence](https://github.com/jx-grxf/agent-presence). The metallic badges use the OpenAI mark and are unofficial. Check redistribution rights and choose a code license before publication.
