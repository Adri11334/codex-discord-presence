#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
  import Network
  import os

  enum Fingerprint {
    static func key(folder: URL, create: Bool) throws -> SymmetricKey {
      let url = folder.appendingPathComponent("private-key")
      if let data = try PrivateFiles.read(url, maxBytes: 32), data.count == 32 {
        return SymmetricKey(data: data)
      }
      guard create else { throw PrivateFiles.Failure.unavailable }
      let key = SymmetricKey(size: .bits256)
      try PrivateFiles.save(key.withUnsafeBytes { Data($0) }, to: url)
      return key
    }

    static func digest(_ value: String, key: SymmetricKey) -> String {
      HMAC<SHA256>.authenticationCode(for: Data(value.utf8), using: key)
        .map { String(format: "%02x", $0) }.joined()
    }
  }

  /// A completed result is consumed on the caller's thread. No lock is held during I/O.
  final class Probe<T: Sendable>: Sendable {
    private struct State: Sendable {
      var busy = false
      var result: Result<T, Error>?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    @discardableResult
    func start(_ operation: @escaping @Sendable () throws -> T) -> Bool {
      let ready = state.withLock { state in
        guard !state.busy, state.result == nil else { return false }
        state.busy = true
        return true
      }
      guard ready else { return false }
      DispatchQueue.global(qos: .default).async { [self] in
        let result = Result { try operation() }
        state.withLock { state in
          state.result = result
          state.busy = false
        }
      }
      return true
    }
    func take() -> Result<T, Error>? {
      state.withLock { state in
        defer { state.result = nil }
        return state.result
      }
    }
  }

  final class CloudReader {
    typealias Reader = @Sendable (URL, SymmetricKey) throws -> CloudActivity
    let read: Reader
    init(read: @escaping Reader = { try sample(root: $0, key: $1) }) { self.read = read }
    private var last: Int?
    private var snapshot = CloudSnapshot()
    private let probe = Probe<CloudActivity>()
    private(set) var degraded = false
    private(set) var failure = "none"

    func poll(root: URL, key: SymmetricKey, elapsed: Int, localActive: Bool) -> CloudActivity? {
      if let result = probe.take() {
        switch result {
        case .success(let sample):
          snapshot.accept(sample, now: last ?? elapsed)
          degraded = sample.partial
          failure = sample.partial ? "partial" : "none"
        case .failure(let error):
          // Keep the original sample time. A partial redraw cannot extend the snapshot.
          degraded = true
          switch error {
          case RPCError.timeout: failure = "timeout"
          case CLIProcess.Failure.invalidBinary: failure = "binary"
          case CLIProcess.Failure.busy: failure = "busy"
          case CLIProcess.Failure.launch: failure = "launch"
          case TokenCounter.Failure.invalidReply: failure = "overview"
          default: failure = "transport"
          }
        }
      }
      let current = snapshot.activity(now: elapsed)
      let normal = CloudPolicy.interval(
        localActive: localActive || degraded || (current?.waiting ?? 0) > 0,
        remote: current?.working.count)
      let interval = current?.turns == nil ? normal : (current?.count == 0 ? 60 : 25)
      if last.map({ elapsed - $0 >= interval }) ?? true {
        if probe.start({ [read] in try read(root, key) }) { last = elapsed }
      }
      return current
    }

    static func sample(root: URL, key: SymmetricKey) throws -> CloudActivity {
      try CLIProcess.run(root: root, terminal: true, seconds: 40) { fd, errors, deadline in
        var result = try overview(fd: fd, diagnostics: errors, deadline: deadline)
        result.grouped = true
        result.working = identifiers(result.working, root: root, key: key)
        return result
      }
    }

    static func identifiers(_ labels: [String], root: URL, key: SymmetricKey) -> [String] {
      let context = root.standardizedFileURL.path
      return labels.map {
        $0.isEmpty
          ? "" : Fingerprint.digest("cloud\u{0}\(context.utf8.count):\(context)\($0)", key: key)
      }
    }

    static func screen(fd: Int32, diagnostics: Int32? = nil, deadline: Deadline) throws -> [String]
    {
      try overview(fd: fd, diagnostics: diagnostics, deadline: deadline).working
    }

    static func overview(fd: Int32, diagnostics: Int32?, deadline: Deadline) throws -> CloudActivity
    {
      var channels = [fd] + [diagnostics].compactMap { $0 }
      var output = [Int32: Data]()
      var parsed = 0
      var size = 0
      let limit = 2_000_000
      var buffer = [UInt8](repeating: 0, count: 32768)
      let cursor = Data("\u{1B}[6n".utf8)
      func parse() -> CloudActivity? {
        let main = output[fd] ?? Data()
        let primary = CloudPolicy.overview(main)
        // A rendered row outranks arbitrary glyphs in diagnostics. Never join the channels.
        if let primary, !primary.working.isEmpty || (!primary.partial && primary != CloudActivity())
        {
          return primary
        }
        guard let diagnostics, let other = output[diagnostics], other.contains(27),
          let secondary = CloudPolicy.overview(other)
        else { return primary }
        // An empty message cannot certify idle during an interrupted redraw.
        if primary?.partial == true, secondary.working.isEmpty { return primary }
        if secondary == CloudActivity(), main.contains(27), main.range(of: Data("☁".utf8)) != nil {
          return primary
        }
        return secondary
      }
      var pending: CloudActivity?
      while !channels.isEmpty, size < limit {
        let ready = try deadline.readable(channels, slice: 350)
        if ready.isEmpty {
          if parsed == size, let pending { return pending }
          if parsed != size, let result = parse() {
            if !result.partial { return result }
            // Give an incomplete redraw another quiet period before keeping confirmed rows.
            if !result.working.isEmpty { pending = result }
          }
          parsed = size
          continue
        }
        for channel in ready where size < limit {
          let count = Darwin.read(channel, &buffer, min(buffer.count, limit - size))
          if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
          guard count > 0 else {
            channels.removeAll { $0 == channel }
            continue
          }
          let from = max(0, (output[channel]?.count ?? 0) - cursor.count + 1)
          output[channel, default: Data()].append(contentsOf: buffer.prefix(count))
          pending = nil
          size += count
          if let bytes = output[channel], bytes.range(of: cursor, in: from..<bytes.count) != nil {
            try deadline.write(Data("\u{1b}[1;1R".utf8), to: fd)
          }
        }
      }
      guard size < limit, !deadline.expired, let result = parse(),
        !result.partial || !result.working.isEmpty
      else {
        throw TokenCounter.Failure.invalidReply
      }
      return result
    }
  }

  /// Read only from an already running Codex daemon. Never start, attach or resume a thread.
  struct LocalStatusSocket {
    private let connection: NWConnection
    private let deadline: Deadline
    private var remaining = 2_000_000
    private var messages = 32

    static func endpoint(root: URL) throws -> String? {
      let folder = root.appendingPathComponent("app-server-control")
      let path = folder.appendingPathComponent("app-server-control.sock").path
      var file = stat()
      guard lstat(path, &file) == 0 else {
        if errno == ENOENT { return nil }
        throw CLIProcess.Failure.channel
      }
      // Match Codex's verified_local_daemon_socket. A direct socket may be an SSH forward.
      guard file.st_mode & S_IFMT == S_IFLNK, file.st_uid == geteuid(),
        let parent = realpath(folder.path, nil)
      else { throw CLIProcess.Failure.channel }
      defer { free(parent) }
      guard let temporary = realpath("/tmp", nil) else { throw CLIProcess.Failure.channel }
      defer { free(temporary) }
      let directory = String(cString: temporary) + "/codex-daemon-\(geteuid())"
      let canonical = String(cString: parent) + "/app-server-control.sock"
      let digest = SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }
        .joined()
      let target = directory + "/" + digest
      let alias = try FileManager.default.destinationOfSymbolicLink(atPath: path)
      var owner = stat()
      guard alias.utf8.elementsEqual(target.utf8), target.utf8.count < 104,
        lstat(directory, &owner) == 0, owner.st_mode & S_IFMT == S_IFDIR,
        owner.st_uid == geteuid(), owner.st_mode & 0o777 == 0o700,
        lstat(target, &file) == 0, file.st_mode & S_IFMT == S_IFSOCK,
        file.st_uid == geteuid(), file.st_mode & 0o777 == 0o600
      else { throw CLIProcess.Failure.channel }
      return target
    }

    init(path: String, deadline: Deadline) {
      self.deadline = deadline
      let options = NWProtocolWebSocket.Options()
      options.autoReplyPing = true
      options.maximumMessageSize = remaining
      options.skipHandshake = true
      let parameters = NWParameters.tcp
      let upgrade = NWProtocolFramer.Definition(implementation: LocalUpgrade.self)
      parameters.defaultProtocolStack.applicationProtocols = [
        options, NWProtocolFramer.Options(definition: upgrade),
      ]
      connection = NWConnection(to: .unix(path: path), using: parameters)
    }

    private func wait(_ gate: DispatchSemaphore) throws {
      while !deadline.expired && !ChildSlots.shared.stopping {
        if gate.wait(timeout: .now() + 0.05) == .success && !deadline.expired { return }
      }
      throw RPCError.timeout
    }

    func start() throws {
      let gate = DispatchSemaphore(value: 0)
      connection.stateUpdateHandler = { state in
        switch state {
        case .ready, .waiting, .failed, .cancelled: gate.signal()
        default: break
        }
      }
      connection.start(queue: DispatchQueue.global(qos: .utility))
      try wait(gate)
      guard case .ready = connection.state else { throw CLIProcess.Failure.channel }
    }

    func cancel() { connection.cancel() }

    func send(_ message: [String: Any]) throws {
      guard !deadline.expired else { throw RPCError.timeout }
      let data = try JSONSerialization.data(withJSONObject: message)
      let context = NWConnection.ContentContext(
        identifier: "local-status", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
      connection.send(
        content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }

    mutating func request(_ id: Int, _ method: String, _ params: [String: Any]) throws -> Data {
      try send(["id": id, "method": method, "params": params])
      while remaining > 0 && messages > 0 {
        let response = OSAllocatedUnfairLock(initialState: Data?.none)
        let gate = DispatchSemaphore(value: 0)
        connection.receiveMessage { data, context, complete, error in
          let metadata =
            context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
            as? NWProtocolWebSocket.Metadata
          if error == nil, complete, metadata?.opcode == .text {
            response.withLock { $0 = data }
          }
          gate.signal()
        }
        try wait(gate)
        guard let data = response.withLock({ $0 }), data.count <= remaining else {
          throw CLIProcess.Failure.channel
        }
        remaining -= data.count
        messages -= 1
        let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard reply?["id"] as? Int == id, reply?["method"] == nil else { continue }
        guard reply?["result"] != nil, reply?["error"] == nil else {
          throw TokenCounter.Failure.invalidReply
        }
        return data
      }
      throw TokenCounter.Failure.invalidReply
    }
  }
#endif
