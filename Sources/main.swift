import Foundation

#if os(macOS)
  import Darwin
  import AppKit

  let root = URL(
    fileURLWithPath: ProcessInfo.processInfo.environment["CODEX_HOME"]
      ?? Settings.home.appendingPathComponent(".codex").path)
  let mode = CommandLine.arguments.dropFirst().first ?? "--run"
  guard ["--run", "--status", "--check"].contains(mode) else {
    print("Usage: CodexPresence [--status | --check | --run]")
    exit(64)
  }
  signal(SIGPIPE, SIG_IGN)
  let settings = try Settings.load()
  let db = try CodexReader(root: root)
  var counter = TokenCounter()
  var tracker = AgentTracker()
  let cloud = CloudReader()
  var cloudStarts = try CloudStarts(
    path: Settings.directory.appendingPathComponent("cloud-starts.json"))
  var rpc: DiscordIPC?
  var previous: Data?
  var sentAt = 0
  if settings.showTokens != false { try counter.load() }

  func tick() throws {
    let now = Int(Date().timeIntervalSince1970)
    let applications = NSRunningApplication.runningApplications(
      withBundleIdentifier: "com.openai.codex"
    )
    let desktop = !applications.isEmpty
    let launch = applications.compactMap { $0.launchDate }.min().map {
      Int($0.timeIntervalSince1970)
    }
    if settings.showTokens != false && mode == "--run" {
      try counter.refresh(now: now, fetch: AccountUsage.read)
    }
    let total = counter.snapshot?.total ?? 0
    let usage = settings.showTokens == false ? "disabled" : counter.source
    var agents = try db.sessions(now: now, settings: settings, desktopLaunch: launch)
    let local = agents.count
    let children = agents.filter(\.child).count
    let keys =
      settings.cloud == true
      ? cloud.identifiers(now: now, wait: mode != "--run", localActive: !agents.isEmpty) : []
    if settings.cloud == true && mode == "--run" && cloud.pending { return }
    let report = keys.map { String($0.count) } ?? "unavailable"
    let dates = try cloudStarts.resolve(keys ?? [], now: now, save: mode == "--run")
    for date in dates {
      agents.append(
        Agent(model: "", effort: "", action: "Working in the cloud", start: date, updated: now))
    }
    let policy = settings.forDesktop(running: desktop, hasWork: !agents.isEmpty)
    let presence = tracker.update(agents, settings: policy, now: now, total: total)
    let packet = try JSONSerialization.data(
      withJSONObject: presence?.payload ?? [:], options: [.sortedKeys])
    if mode != "--run" {
      print(
        "desktop=\(desktop) active=\(agents.count) local=\(local) cloud=\(report) children=\(children) tokens=\(total) source=\(usage)"
      )
      print(String(decoding: packet, as: UTF8.self))
      if mode == "--check" {
        do {
          _ = try DiscordIPC.connect(appID: settings.appID)
          print("Discord READY")
        } catch {
          FileHandle.standardError.write(
            Data("Discord handshake failed. Open Discord and retry.\n".utf8))
          exit(69)
        }
      }
      return
    }
    if presence == nil && rpc == nil {
      if previous == nil {
        try Data("\(now) idle\n".utf8).write(
          to: Settings.directory.appendingPathComponent("status"), options: .atomic)
        previous = packet
      }
      return
    }
    let interval = settings.refreshInterval(active: !agents.isEmpty)
    guard previous != packet || now - sentAt >= interval else { return }
    if rpc == nil { rpc = try DiscordIPC.connect(appID: settings.appID) }
    try rpc?.set(presence)
    previous = packet
    sentAt = now
    let status =
      presence == nil
      ? "idle"
      : "desktop=\(desktop) active=\(agents.count) local=\(local) cloud=\(report) children=\(children) tokens=\(total) source=\(usage) "
        + (rpc?.acknowledged ?? "")
    try Data("\(now) \(status)\n".utf8).write(
      to: Settings.directory.appendingPathComponent("status"), options: .atomic)
    if presence == nil { rpc = nil }
  }

  if mode == "--run" {
    try FileManager.default.createDirectory(
      at: Settings.directory, withIntermediateDirectories: true)
    while true {
      do {
        // Let AppKit refresh its running-app cache between polls.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.001))
        try autoreleasepool { try tick() }
        Thread.sleep(forTimeInterval: 5)
      } catch {
        // Drop the transport and cached acknowledgement so a new Discord instance gets the full card.
        rpc = nil
        previous = nil
        let reason = (error as? RPCError).map { String(describing: $0) } ?? "local data unavailable"
        try Data("retrying: \(reason)\n".utf8).write(
          to: Settings.directory.appendingPathComponent("status"), options: .atomic)
        Thread.sleep(forTimeInterval: 10)
      }
    }
  } else {
    try tick()
  }
#endif
