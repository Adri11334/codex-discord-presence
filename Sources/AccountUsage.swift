#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation

  struct AccountUsage {
    let fd: Int32
    let deadline: Deadline
    private var buffer = Data()
    private var received = 0

    init(fd: Int32, deadline: Deadline) {
      self.fd = fd
      self.deadline = deadline
    }

    mutating func request(_ id: Int, _ method: String, _ params: [String: Any]) throws -> Data {
      try send(["id": id, "method": method, "params": params])
      var bytes = [UInt8](repeating: 0, count: 32768)
      while !deadline.expired {
        while let end = buffer.firstIndex(of: 10) {
          let line = Data(buffer[..<end])
          buffer.removeSubrange(...end)
          let object = try JSONSerialization.jsonObject(with: line) as? [String: Any]
          guard object?["id"] as? Int == id else { continue }
          if let error = object?["error"] as? [String: Any],
            let code = error["code"] as? Int, [-32601, -32602].contains(code)
          {
            // Replaying the same unavailable method or parameters cannot repair the protocol.
            throw TokenCounter.Failure.unsupported
          }
          guard object?["result"] != nil, object?["error"] == nil else {
            throw TokenCounter.Failure.invalidReply
          }
          return line
        }
        guard received < 2_000_000, try deadline.wait(fd, POLLIN) else {
          throw TokenCounter.Failure.timeout
        }
        let n = Darwin.read(fd, &bytes, min(bytes.count, 2_000_000 - received))
        if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
        guard n > 0 else { throw TokenCounter.Failure.unavailable }
        received += n
        buffer.append(contentsOf: bytes.prefix(n))
      }
      throw TokenCounter.Failure.timeout
    }

    func send(_ object: [String: Any]) throws {
      var data = try JSONSerialization.data(withJSONObject: object)
      data.append(10)
      try deadline.write(data, to: fd)
    }

    static func scope(_ data: Data, root: URL, key: SymmetricKey) throws -> String {
      struct Reply: Decodable {
        struct Identity: Decodable {
          struct Account: Decodable {
            let type: String
            let workspaceName: String?
          }
          struct Routing: Decodable { let chatgptAccountId: String }
          let userId: String?
          let account: Account?
          let workspaceRouting: Routing?
        }
        let result: Identity
      }
      let identity = try JSONDecoder().decode(Reply.self, from: data).result
      guard identity.account?.type == "chatgpt", let user = identity.userId, !user.isEmpty else {
        throw TokenCounter.Failure.unavailable
      }
      let input = [
        "account", root.standardizedFileURL.path, user,
        identity.workspaceRouting?.chatgptAccountId ?? "", identity.account?.workspaceName ?? "",
      ]
      return Fingerprint.digest(input.map { "\($0.utf8.count):\($0)" }.joined(), key: key)
    }

    struct Sample: Sendable {
      var counter: TokenCounter
      let scope: String
      let checked: Int
    }

    static func read(
      root: URL, key: SymmetricKey, counter: TokenCounter, elapsed: Int,
      preview: Bool = false
    ) throws -> Sample {
      try CLIProcess.run(root: root, terminal: false, seconds: 12) { fd, _, deadline in
        var client = AccountUsage(fd: fd, deadline: deadline)
        return try client.sample(
          root: root, key: key, counter: counter, elapsed: elapsed, preview: preview)
      }
    }

    mutating func sample(
      root: URL, key: SymmetricKey, counter: TokenCounter, elapsed: Int,
      preview: Bool
    ) throws -> Sample {
      let info = ["name": "codex_presence", "title": "Codex Presence", "version": "0.2.0"]
      _ = try request(1, "initialize", ["clientInfo": info])
      try send(["method": "initialized"])
      let data = try request(3, "account/read", ["refreshToken": false])
      let scope = try Self.scope(data, root: root, key: key)
      var next = counter
      if !preview {
        if next.needsInitialLoad {
          do { try next.load() } catch {
            // An inaccessible cache must not prevent a new, account-verified reading.
            next.discard()
          }
        }
        try next.refresh(
          now: Int(Date().timeIntervalSince1970), elapsed: elapsed, scope: scope, refreshLead: 30,
          confirm: {
            let after = try request(4, "account/read", ["refreshToken": false])
            guard try Self.scope(after, root: root, key: key) == scope else {
              throw TokenCounter.Failure.unavailable
            }
          },
          fetch: {
            let usage = try request(2, "account/usage/read", [:])
            return try TokenCounter.lifetime(usage)
          })
      }
      return Sample(counter: next, scope: scope, checked: elapsed)
    }
  }

  final class AccountMonitor {
    typealias Reader =
      @Sendable (URL, SymmetricKey, TokenCounter, Int) throws -> AccountUsage.Sample
    private static let proofLifetime = 45
    // Leave time for the 12-second probe and the next five-second service tick.
    private static let visibleInterval = 25
    private let read: Reader
    private let probe = Probe<AccountUsage.Sample>()
    private var counter: TokenCounter
    private var last: AccountUsage.Sample?
    private var next = 0
    private var visibleSince: Int?
    private var probeVisible = false
    var cacheDegraded: Bool { counter.pendingSave }
    private var retry = 60
    private(set) var source = "unavailable"

    init(
      folder: URL = Settings.directory,
      read: @escaping Reader = {
        try AccountUsage.read(root: $0, key: $1, counter: $2, elapsed: $3)
      }
    ) {
      self.read = read
      counter = TokenCounter(cache: folder.appendingPathComponent("account-usage-v2.json"))
    }

    func interrupt() {
      visibleSince = nil
      probeVisible = false
      if last != nil {
        last = nil
        next = 0
      }
      source = "unavailable"
    }

    func poll(root: URL, key: SymmetricKey, elapsed: Int, now: Int, visible: Bool) -> Int {
      if visible && visibleSince == nil { interrupt() }
      if !visible { probeVisible = false }
      var result = probe.take()
      if visible, !probeVisible, let previous = result {
        // Keep the usage schedule, but let neither proof nor failures cross an interruption.
        if case .success(let sample) = previous { counter = sample.counter }
        result = nil
        next = elapsed
      }
      let total = accept(result, elapsed: elapsed, now: now, visible: visible)
      let identityDue = elapsed >= next && (visible || last == nil)
      let usageDue = last != nil && counter.due(at: elapsed)
      if identityDue || usageDue {
        let candidate = counter
        if probe.start({ [read] in try read(root, key, candidate, elapsed) }) {
          probeVisible = visible
        }
      }
      return total
    }

    func accept(
      _ result: Result<AccountUsage.Sample, Error>?, elapsed: Int, now: Int, visible: Bool
    ) -> Int {
      if let result {
        switch result {
        case .success(let sample):
          counter = sample.counter
          last = sample
          retry = 60
          next = sample.checked + (visible ? Self.visibleInterval : 60)
        case .failure(TokenCounter.Failure.unsupported):
          last = nil
          next = .max
        case .failure:
          last = nil
          next = elapsed + retry
          retry = min(900, retry * 2)
        }
      }
      visibleSince = visible ? (visibleSince ?? elapsed) : nil
      // Check the probe's start time even when its reply arrives after the card reappears.
      if let visibleSince, let last, last.checked < visibleSince {
        self.last = nil
        next = elapsed
      }
      guard visible, let last, elapsed >= last.checked, elapsed - last.checked < Self.proofLifetime,
        let total = counter.verifiedTotal(for: last.scope, now: now)
      else {
        source = next == .max || counter.source == "unsupported" ? "unsupported" : "unavailable"
        return 0
      }
      source = counter.source
      return total
    }

    static func preview(root: URL, key: SymmetricKey, now: Int) throws -> Int {
      var counter = TokenCounter()
      try counter.load()
      guard counter.snapshot != nil else { return 0 }
      let sample = try AccountUsage.read(
        root: root, key: key, counter: counter, elapsed: 0, preview: true)
      return counter.verifiedTotal(for: sample.scope, now: now) ?? 0
    }
  }
#endif
