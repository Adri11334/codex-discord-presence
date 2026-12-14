#if os(macOS)
  import AppKit
  import CryptoKit
  import Foundation

  struct Preview {
    let card: Presence?
    let summary: String
    let partial: Bool
    var packet: Data {
      get throws {
        try JSONSerialization.data(withJSONObject: card?.payload ?? [:], options: [.sortedKeys])
      }
    }
  }

  @MainActor
  final class Runtime {
    let settings: Settings
    let root: URL
    let folder: URL
    let db: CodexReader
    private var tracker = AgentTracker()
    private let cloud = CloudReader()
    private let account: AccountMonitor
    private var starts: CloudStarts?
    private var key: SymmetricKey?
    private var keyRetry = 0
    private var storageRetry = 0
    private var degraded = Set<String>()

    init(root: URL, folder: URL, settings: Settings, account: AccountMonitor? = nil) throws {
      self.settings = settings
      self.root = root
      self.folder = folder
      self.account = account ?? AccountMonitor(folder: folder)
      db = try CodexReader(root: root)
    }

    private func preparePrivacy(elapsed: Int, preview: Bool) {
      guard settings.cloud == true || settings.showTokens == true else { return }
      if key == nil && elapsed >= keyRetry {
        do {
          key = try Fingerprint.key(folder: folder, create: !preview)
        } catch {
          if preview && settings.cloud == true {
            // An initial preview may count cloud rows before any private state exists.
            key = SymmetricKey(size: .bits256)
          } else {
            keyRetry = elapsed + 60
          }
        }
      }
      if key == nil { degraded.insert("private-storage") }
    }

    private func cloudDates(keys: [String]?, now: Int, elapsed: Int, preview: Bool) -> [Int] {
      guard settings.cloud == true else { return [] }
      if elapsed >= storageRetry {
        do {
          if starts == nil {
            starts = try CloudStarts(path: folder.appendingPathComponent("cloud-starts.json"))
          }
          if var existing = starts {
            let dates = try existing.resolve(keys, now: now, save: !preview)
            starts = existing
            return dates
          }
        } catch {
          storageRetry = elapsed + 60
          starts = nil
        }
      }
      // Missing optional storage must not suppress live agents.
      degraded.insert("cloud-cache")
      return (keys ?? []).map { _ in now }
    }

    func interrupt() {
      account.interrupt()
    }

    func read(elapsed: Int, preview: Bool) throws -> Preview {
      var completed = false
      defer { if !completed && !preview { interrupt() } }
      degraded.removeAll()
      let now = Int(Date().timeIntervalSince1970)
      let applications = NSRunningApplication.runningApplications(
        withBundleIdentifier: "com.openai.codex")
      let desktop = !applications.isEmpty
      let launch = applications.compactMap { $0.launchDate }.min().map {
        Int($0.timeIntervalSince1970)
      }
      var agents = try db.sessions(now: now, settings: settings, desktopLaunch: launch)
      if db.partial { return Preview(card: nil, summary: "partial local-budget", partial: true) }
      if !db.unavailable.isEmpty { degraded.insert("optional-db") }
      preparePrivacy(elapsed: elapsed, preview: preview)
      let local = agents.count
      let children = agents.filter(\.child).count
      var keys: [String]? = settings.cloud == true ? nil : []
      if settings.cloud == true, let key {
        if preview {
          do { keys = try CloudReader.sample(root: root, key: key) } catch {
            degraded.insert("cloud-offline")
          }
        } else {
          keys = cloud.identifiers(root: root, key: key, elapsed: elapsed, localActive: local > 0)
          if cloud.degraded { degraded.insert("cloud-offline") }
        }
      }
      let report = keys.map { String($0.count) } ?? "unavailable"
      let dates = cloudDates(keys: keys, now: now, elapsed: elapsed, preview: preview)
      for date in dates {
        agents.append(
          Agent(model: "", effort: "", action: "Working in the cloud", start: date, updated: now))
      }
      let policy = settings.forDesktop(running: desktop, hasWork: !agents.isEmpty)
      let base = tracker.update(agents, settings: policy, now: now, total: 0, elapsed: elapsed)
      var source = settings.showTokens == true ? "unavailable" : "disabled"
      var total = 0
      if settings.showTokens == true, let key {
        if preview {
          do {
            total = try AccountMonitor.preview(root: root, key: key, now: now)
            if total > 0 { source = "cached" }
          } catch { degraded.insert("account-offline") }
        } else {
          total = account.poll(
            root: root, key: key, elapsed: elapsed, now: now, visible: base != nil)
          source = account.source
          if account.cacheDegraded { degraded.insert("account-cache") }
        }
      }
      let card = base.map {
        Presence(
          details: $0.details, model: $0.model, start: $0.start, tokens: total, type: $0.type)
      }
      let health = degraded.isEmpty ? "" : " degraded=" + degraded.sorted().joined(separator: ",")
      let summary =
        "desktop=\(desktop) active=\(agents.count) local=\(local) cloud=\(report) "
        + "children=\(children) source=\(source)" + health
      completed = true
      return Preview(card: card, summary: summary, partial: false)
    }
  }
#endif
