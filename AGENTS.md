# Development

- Keep Codex SQLite connections read-only. Never emit raw titles, prompts, command lines or credentials to Discord, logs, tests or Git.
- Use synthetic fixtures. Run portable checks with Docker using the root Dockerfile and macOS checks with Swift Package Manager. LaunchAgent, native IPC, SQLite integration and CLI behavior require macOS.
- Run swift test, swift build -c release, xcrun swift-format lint --strict Sources/*.swift Tests/*.swift Package.swift, bash -n for each shell script, and plutil -lint LaunchAgent.plist.
- A real Discord test publishes an activity. Use --status or --check for non-publishing checks. Never install automatically during a test.
- Do not commit .build, machine-specific paths, logs, caches or local settings.
