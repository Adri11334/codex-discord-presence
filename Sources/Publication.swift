#if os(macOS)
  import Foundation

  struct Publication {
    private var rpc: DiscordIPC?
    private var previous: Data?
    private var sentAt = 0
    private var acknowledgedAt: Int?
    mutating func clear() {
      rpc = nil
      previous = nil
      acknowledgedAt = nil
    }
    mutating func send(_ preview: Preview, settings: Settings, elapsed: Int) throws -> String {
      let packet = try preview.packet
      let active = preview.card.map { $0.details != "Awaiting input" } ?? false
      let interval = settings.refreshInterval(active: active)
      if preview.card == nil && rpc == nil {
        return "idle " + preview.summary
      }
      if previous != packet || elapsed - sentAt >= interval {
        let deadline = Deadline(seconds: 4)
        if rpc == nil { rpc = try DiscordIPC.connect(appID: settings.appID, deadline: deadline) }
        try rpc?.set(preview.card, deadline: deadline)
        previous = packet
        sentAt = elapsed
        acknowledgedAt = Int(Date().timeIntervalSince1970)
        if preview.card == nil { rpc = nil }
      }
      let ack = rpc?.acknowledged ?? ""
      let state = preview.card == nil ? "idle " : ""
      return state + preview.summary + " acknowledgedAt=\(acknowledgedAt ?? 0) " + ack
    }
  }

  final class StatusWriter {
    private let folder: URL
    private var previous = ""
    private var last = -60
    private var storageError = false
    private var warning = false
    init(folder: URL) { self.folder = folder }

    func secureExistingFiles() {
      warning = false
      for name in [
        "config.json", "status", "private-key", "account-usage-v1.json",
        "account-usage-v2.json", "baselines-v1.json", "cloud-starts.json",
      ] {
        do { try PrivateFiles.restrict(folder.appendingPathComponent(name)) } catch {
          warning = true
        }
      }
    }

    func update(_ summary: String, elapsed: Int) {
      guard previous != summary || elapsed - last >= 45 || storageError else { return }
      let now = Int(Date().timeIntervalSince1970)
      do {
        let suffix = warning ? " permissions=check" : ""
        try PrivateFiles.save(
          Data("\(now) pid=\(getpid()) \(summary)\(suffix)\n".utf8),
          to: folder.appendingPathComponent("status"))
        previous = summary
        last = elapsed
        storageError = false
      } catch {
        if !storageError { notice("Status unavailable. Check storage and directory permissions.") }
        storageError = true
        // Retry on the next cycle without losing the live Discord connection.
      }
    }
  }
#endif
