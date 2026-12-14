import Foundation

#if os(macOS)
  import Darwin

  @MainActor
  func load(_ folder: URL) throws -> Runtime {
    let root = URL(
      fileURLWithPath: ProcessInfo.processInfo.environment["CODEX_HOME"]
        ?? Settings.home.appendingPathComponent(".codex").path, isDirectory: true
    ).standardizedFileURL
    let legacy = Settings.inheritedBadge()
    let settings = try Settings.load(at: folder, legacy: legacy)
    return try Runtime(root: root, folder: folder, settings: settings)
  }

  func notice(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
  }

  func reason(_ error: Error) -> String {
    if let rpc = error as? RPCError { return "discord-\(rpc)" }
    if let invalid = error as? Settings.Invalid { return "config-\(invalid.rawValue)" }
    if error is DecodingError { return "config-format" }
    if error is DatabaseError { return "local-database" }
    return "settings-or-storage"
  }

  @MainActor
  func serve(folder: URL) -> Never {
    let epoch = ContinuousClock.now
    let status = StatusWriter(folder: folder)
    var runtime: Runtime?
    var publication = Publication()
    var retry = 5
    while true {
      RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.001))
      let elapsed = Int(epoch.duration(to: .now).components.seconds)
      var delay = 5
      autoreleasepool {
        do {
          if runtime == nil {
            try PrivateFiles.prepare(folder)
            status.secureExistingFiles()
            runtime = try load(folder)
          }
          guard let runtime else { return }
          let preview = try runtime.read(elapsed: elapsed, preview: false)
          let summary = try publication.send(preview, settings: runtime.settings, elapsed: elapsed)
          status.update(summary, elapsed: elapsed)
          retry = 5
        } catch {
          runtime?.interrupt()
          let code = reason(error)
          if error is RPCError {
            publication = Publication()
          } else {
            // Clear stale activity on local failures, independently of status I/O.
            publication.clear()
          }
          status.update("retrying \(code)", elapsed: elapsed)
          delay = retry
          retry = min(60, retry * 2)
        }
      }
      Thread.sleep(forTimeInterval: TimeInterval(delay))
    }
  }

  MainActor.assumeIsolated {
    let mode = CommandLine.arguments.dropFirst().first ?? "--run"
    guard ["--run", "--status", "--check"].contains(mode) else {
      print("Usage: CodexPresence [--status | --check | --run]")
      exit(64)
    }
    signal(SIGPIPE, SIG_IGN)
    let folder = Settings.directory
    if mode == "--run" {
      umask(0o077)
      serve(folder: folder)
    }
    do {
      let runtime = try load(folder)
      let preview = try runtime.read(elapsed: 0, preview: true)
      print(preview.summary)
      print(String(decoding: try preview.packet, as: UTF8.self))
      if preview.partial { exit(75) }
      if mode == "--check" {
        _ = try DiscordIPC.connect(appID: runtime.settings.appID)
        print("Discord READY")
      }
    } catch {
      notice("Codex Presence unavailable (\(reason(error))). Check local settings and data.")
      exit(error is RPCError ? 69 : 78)
    }
  }
#endif
