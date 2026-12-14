#if os(macOS)
  import Foundation

  protocol ActivityConnection: AnyObject {
    var acknowledged: String { get }
    func set(_ presence: Presence?, deadline: Deadline) throws
  }

  extension DiscordIPC: ActivityConnection {}

  struct Publication {
    private let connect: (String, Deadline) throws -> any ActivityConnection
    private var rpc: (any ActivityConnection)?
    private var previous: Data?
    private var sentAt = 0
    private var acknowledgedAt: Int?
    init(
      connect: @escaping (String, Deadline) throws -> any ActivityConnection = {
        try DiscordIPC.connect(appID: $0, deadline: $1)
      }
    ) { self.connect = connect }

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
        if rpc == nil { rpc = try connect(settings.appID, deadline) }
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
    private let save: (Data, URL) throws -> Void
    private let report: (String) -> Void
    private var previous = ""
    private var last = -60
    private var storageError = false
    private var warning = false
    init(
      folder: URL, save: @escaping (Data, URL) throws -> Void = PrivateFiles.save,
      report: @escaping (String) -> Void = notice
    ) {
      self.folder = folder
      self.save = save
      self.report = report
    }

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
        try save(
          Data("\(now) pid=\(getpid()) \(summary)\(suffix)\n".utf8),
          folder.appendingPathComponent("status"))
        previous = summary
        last = elapsed
        storageError = false
      } catch {
        if !storageError { report("Status unavailable. Check storage and directory permissions.") }
        storageError = true
        // Retry on the next cycle without losing the live Discord connection.
      }
    }
  }

  @MainActor
  struct ServiceCycle {
    let folder: URL
    private let status: StatusWriter
    private let create: @MainActor (URL) throws -> Runtime
    private var runtime: Runtime?
    private var publication: Publication
    private var retry = 5

    init(
      folder: URL, status: StatusWriter? = nil, publication: Publication = Publication(),
      create: @escaping @MainActor (URL) throws -> Runtime = { try load($0) }
    ) {
      self.folder = folder
      self.status = status ?? StatusWriter(folder: folder)
      self.publication = publication
      self.create = create
    }

    mutating func clear() {
      runtime?.interrupt()
      publication.clear()
    }

    mutating func tick(elapsed: Int) -> Int {
      do {
        if runtime == nil {
          try PrivateFiles.prepare(folder)
          status.secureExistingFiles()
          runtime = try create(folder)
        }
        guard let runtime else { throw DatabaseError.unavailable }
        let preview = try runtime.read(elapsed: elapsed, preview: false)
        guard !ChildSlots.shared.stopping else { return 0 }
        let summary = try publication.send(preview, settings: runtime.settings, elapsed: elapsed)
        status.update(summary, elapsed: elapsed)
        retry = 5
        return retry
      } catch {
        clear()
        status.update("retrying \(reason(error))", elapsed: elapsed)
        if error is Settings.Invalid || error is DecodingError { return 60 }
        let delay = retry
        retry = min(60, retry * 2)
        return delay
      }
    }
  }
#endif
