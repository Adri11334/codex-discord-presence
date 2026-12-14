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
      try CLIProcess.run(root: root, terminal: true, seconds: 20) { fd, errors, deadline in
        let labels = try screen(fd: fd, diagnostics: errors, deadline: deadline)
        return identifiers(labels, root: root, key: key)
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
      var channels = [fd] + [diagnostics].compactMap { $0 }
      var output = [Int32: Data]()
      var parsed = 0
      var size = 0
      let limit = 2_000_000
      var buffer = [UInt8](repeating: 0, count: 32768)
      let cursor = Data("\u{1B}[6n".utf8)
      func parse() -> [String]? {
        let main = output[fd] ?? Data()
        if let result = CloudPolicy.labels(main) { return result }
        // Some renderers use the second terminal. Never join output from different channels.
        guard main.range(of: Data("☁".utf8)) == nil, let diagnostics,
          let other = output[diagnostics], other.contains(27)
        else { return nil }
        return CloudPolicy.labels(other)
      }
      while !channels.isEmpty, size < limit {
        let ready = try deadline.readable(channels, slice: 350)
        if ready.isEmpty {
          if parsed != size, let result = parse() { return result }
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
          size += count
          if let bytes = output[channel], bytes.range(of: cursor, in: from..<bytes.count) != nil {
            try deadline.write(Data("\u{1b}[1;1R".utf8), to: fd)
          }
        }
      }
      guard size < limit, !deadline.expired, let result = parse() else {
        throw TokenCounter.Failure.invalidReply
      }
      return result
    }
  }
#endif
