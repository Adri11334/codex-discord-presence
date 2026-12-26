#if os(macOS)
  import AppKit
  import CryptoKit
  import Foundation

  struct Preview {
    let card: Presence?
    let summary: String
    let partial: Bool
    let working: Bool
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
    private let daemonRead: (URL) throws -> DaemonStatus.Activity?
    private var daemonRetry = 0
    private var tracker = AgentTracker()
    private var recent: (agents: [Agent], elapsed: Int, desktop: Bool, launch: Int?)?
    private let cloud: CloudReader
    private let account: AccountMonitor
    private var starts: CloudStarts?
    private var key: SymmetricKey?
    private var keyRetry = 0
    private var storageRetry = 0
    private var degraded = Set<String>()

    init(
      root: URL, folder: URL, settings: Settings, account: AccountMonitor? = nil,
      cloud: CloudReader? = nil,
      daemonRead: @escaping (URL) throws -> DaemonStatus.Activity? = DaemonStatus.read
    ) throws {
      self.settings = settings
      self.root = root
      self.folder = folder
      self.account = account ?? AccountMonitor(folder: folder)
      self.cloud = cloud ?? CloudSession.reader(detailed: settings.cloudDetails == true)
      self.daemonRead = daemonRead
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
      recent = nil
      account.interrupt()
    }

    private func localStatus(elapsed: Int) -> DaemonStatus.Activity? {
      if elapsed >= daemonRetry {
        do {
          return try daemonRead(root)
        } catch {
          // Discard all flags and use the independent history until a fresh read succeeds.
          daemonRetry = elapsed + 60
        }
      }
      degraded.insert("local-status")
      return nil
    }

    func read(elapsed: Int, preview: Bool) throws -> Preview {
      var completed = false
      defer { if !completed && !preview { account.interrupt() } }
      degraded.removeAll()
      let now = Int(Date().timeIntervalSince1970)
      let applications = NSRunningApplication.runningApplications(
        withBundleIdentifier: "com.openai.codex")
      let desktop = !applications.isEmpty
      let launch = applications.compactMap { $0.launchDate }.min().map {
        Int($0.timeIntervalSince1970)
      }
      var agents: [Agent]
      var localFailure: String?
      let daemon = localStatus(elapsed: elapsed)
      do {
        agents = try db.sessions(
          now: now, settings: settings, desktopLaunch: launch, daemon: daemon ?? [:],
          livePolling: !preview, refreshTime: { Int(Date().timeIntervalSince1970) })
        if db.partial {
          agents.removeAll()
          localFailure = "local-budget"
        }
      } catch is DatabaseError where settings.cloud == true {
        // Poll the independent cloud source even while the local stores are locked or migrating.
        agents = []
        localFailure = "local-database"
      } catch {
        recent = nil
        throw error
      }
      let partial = localFailure != nil
      if let localFailure { degraded.insert(localFailure) }
      if !db.unavailable.isEmpty { degraded.insert("optional-db") }
      preparePrivacy(elapsed: elapsed, preview: preview)
      let unverified = agents.filter { $0.phase == .unverified }.count
      let waiting = agents.filter { $0.phase.waiting }
      let approvals = waiting.filter { $0.phase == .approval }
      let request = approvals.first ?? waiting.first
      agents.removeAll { $0.phase.waiting }
      // Only a short, inconclusive poll can reuse local work. Never renew the timestamp
      // from a held result, retain a badge, or include cloud agents in this snapshot.
      var held: Int?
      if !preview {
        if !partial {
          recent = agents.isEmpty ? nil : (agents, elapsed, desktop, launch)
        } else if localFailure == "local-budget", let prior = recent,
          prior.desktop == desktop, prior.launch == launch,
          daemon?.values.contains(where: { $0.waiting }) != true,
          elapsed >= prior.elapsed, elapsed - prior.elapsed <= 15
        {
          agents = prior.agents
          held = elapsed - prior.elapsed
        } else {
          recent = nil
        }
      }
      let local = agents.count
      let children = agents.filter(\.child).count
      var overview: CloudActivity? = settings.cloud == true ? nil : CloudActivity()
      if settings.cloud == true, let key {
        if preview {
          do { overview = try cloud.read(root, key) } catch {
            degraded.insert("cloud-offline")
          }
        } else {
          overview = cloud.poll(
            root: root, key: key, elapsed: elapsed, localActive: local > 0 || request != nil)
          if cloud.degraded && overview?.partial != true { degraded.insert("cloud-offline") }
        }
      }
      if overview?.partial == true { degraded.insert("cloud-partial") }
      let report = overview.map { String($0.count) } ?? "unavailable"
      if let turns = overview?.turns {
        agents += turns.map {
          Agent.cloud(
            start: $0.start, updated: $0.updated, child: $0.child,
            model: $0.model, effort: $0.effort)
        }
      } else {
        let dates = cloudDates(
          keys: overview?.working, now: now, elapsed: elapsed, preview: preview)
        agents += dates.map { Agent.cloud(start: $0, updated: now) }
      }
      let resting = RestingState(
        overview: overview,
        degraded: partial || degraded.contains("cloud-offline")
          || db.unavailable.contains("sqlite/codex.db"), local: request?.phase)
      let policy = settings.forDesktop(running: desktop, hasWork: !agents.isEmpty)
      let base =
        partial && agents.isEmpty && (preview || localFailure != "local-budget")
        ? nil
        : tracker.update(
          agents, settings: policy, now: now, total: 0, elapsed: elapsed, resting: resting,
          waitingAgent: request)
      var source = settings.showTokens == true ? "unavailable" : "disabled"
      var total = 0
      if !partial, settings.showTokens == true, let key {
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
      let lowerBound =
        overview == nil || overview?.partial == true || (partial && overview?.turns != nil)
        || (overview?.grouped == true && (overview?.count ?? 0) > 0)
      let card = base.map { current in
        let details =
          lowerBound && agents.count > 1
          ? "Orchestrating \(agents.count)+ agents" : current.details
        return Presence(
          details: details, model: current.model, start: current.start, tokens: total,
          type: current.type)
      }
      let health = degraded.isEmpty ? "" : " degraded=" + degraded.sorted().joined(separator: ",")
      let working = !agents.isEmpty
      let state = working ? "working" : resting.rawValue
      let flags =
        daemon == nil || partial || (waiting.isEmpty && unverified > 0)
        ? "localWaiting=unknown"
        : "localWaiting=\(waiting.count) localApprovals=\(approvals.count) localUnverified=\(unverified)"
      let localReport =
        partial && held == nil
        ? "local=unavailable roots=unavailable children=unavailable"
        : "local=\(local) roots=\(local - children) children=\(children)"
      let summary =
        (localFailure.map { "partial \($0) " } ?? "")
        + "desktop=\(desktop) active=\(agents.count) \(localReport) cloud=\(report) "
        + (held.map { "localHeldSeconds=\($0) " } ?? "")
        + (!preview && cloud.degraded ? "cloudFailure=\(cloud.failure) " : "")
        + "activity=\(state) \(flags) source=\(source)"
        + Self.cloudSummary(overview, enabled: settings.cloud == true) + health
      completed = !partial
      return Preview(card: card, summary: summary, partial: partial, working: working)
    }

    static func cloudSummary(_ sample: CloudActivity?, enabled: Bool) -> String {
      guard enabled else { return "" }
      guard let sample else { return " cloudChildren=unknown" }
      let count = sample.turns.map { String($0.filter(\.child).count) } ?? "unknown"
      let children = " cloudChildren=\(count)"
      return children + " cloudWaiting=\(sample.waiting) cloudErrors=\(sample.errors)"
        + " cloudReady=\(sample.ready) cloudInactive=\(sample.inactive)"
        + " cloudUnknown=\(sample.unknown + sample.incomplete)"
        + (sample.turns == nil ? " cloudView=groups" : " cloudView=turns")
        + (sample.issue.map { " cloudIssue=\($0)" } ?? "")
        + (sample.requests > 0 ? " cloudReads=\(sample.requests) cloudKB=\(sample.downloadKB)" : "")
    }
  }
#endif
