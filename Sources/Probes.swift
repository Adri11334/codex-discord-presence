#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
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
      DispatchQueue.global(qos: .utility).async { [self] in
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
    private var last: Int?
    private var snapshot = CloudSnapshot()
    private let probe = Probe<[String]>()
    private(set) var degraded = false

    func identifiers(root: URL, key: SymmetricKey, elapsed: Int, localActive: Bool) -> [String]? {
      if let result = probe.take() {
        switch result {
        case .success(let labels):
          snapshot.record(labels, now: last ?? elapsed)
          degraded = false
        case .failure:
          // Keep the original sample time. A partial redraw cannot extend the snapshot.
          degraded = true
        }
      }
      let current = snapshot.current(now: elapsed)
      let interval = CloudPolicy.interval(localActive: localActive, remote: current?.count)
      if last.map({ elapsed - $0 >= interval }) ?? true {
        if probe.start({ try Self.sample(root: root, key: key) }) { last = elapsed }
      }
      return current
    }

    static func sample(root: URL, key: SymmetricKey) throws -> [String] {
      try CLIProcess.run(root: root, terminal: true, seconds: 20) { fd, deadline in
        identifiers(try screen(fd: fd, deadline: deadline), root: root, key: key)
      }
    }

    static func identifiers(_ labels: [String], root: URL, key: SymmetricKey) -> [String] {
      let context = root.standardizedFileURL.path
      return labels.map {
        $0.isEmpty
          ? "" : Fingerprint.digest("cloud\u{0}\(context.utf8.count):\(context)\($0)", key: key)
      }
    }

    static func screen(fd: Int32, deadline: Deadline) throws -> [String] {
      var screen = Data()
      var parsed = 0
      var buffer = [UInt8](repeating: 0, count: 32768)
      let cursor = Data("\u{1B}[6n".utf8)
      while !deadline.expired, screen.count < 2_000_000 {
        let ready: Bool
        do {
          ready = try deadline.wait(fd, POLLIN, slice: 350)
        } catch RPCError.disconnected {
          break  // Drain the final frame below even if the CLI has already exited.
        }
        if !ready {
          if parsed != screen.count, let result = CloudPolicy.labels(screen) { return result }
          parsed = screen.count
          continue
        }
        let count = Darwin.read(fd, &buffer, min(buffer.count, 2_000_000 - screen.count))
        if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
        guard count > 0 else { break }
        let from = max(0, screen.count - cursor.count + 1)
        screen.append(contentsOf: buffer.prefix(count))
        if screen.range(of: cursor, in: from..<screen.count) != nil {
          try deadline.write(Data("\u{1b}[1;1R".utf8), to: fd)
        }
      }
      guard screen.count < 2_000_000, let result = CloudPolicy.labels(screen) else {
        throw TokenCounter.Failure.invalidReply
      }
      return result
    }
  }
#endif
