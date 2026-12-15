# Development

- Keep Codex SQLite connections read-only. Never emit raw titles, prompts, command lines or credentials to Discord, logs, tests or Git.
- Use synthetic fixtures. Run portable checks with Docker using the root Dockerfile and macOS checks with Swift Package Manager. LaunchAgent, native IPC, SQLite integration and CLI behavior require macOS.
- Run swift test, PRESENCE_ENDURANCE=1 swift test -c release, swift test --sanitize address --scratch-path .build/asan, swift build -c release, xcrun swift-format lint --strict Sources/*.swift Tests/*.swift Package.swift, bash -n for each shell script, and plutil -lint LaunchAgent.plist.
- After a release build, run bash scripts/test-preview.sh and bash scripts/test-install.sh. Use the two pinned Swift images in the checks workflow for portable tests. See docs/runtime.md for the commands. Test the synthetic checkout with bash scripts/test-history.sh. Run bash scripts/check-history.sh --staged before committing and bash scripts/check-history.sh before pushing.
- A real Discord test publishes an activity. Use --status or --check for non-publishing checks. Never install automatically during a test.
- Do not commit .build, machine-specific paths, logs, caches or local settings.
