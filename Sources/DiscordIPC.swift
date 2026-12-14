#if os(macOS)
  import Darwin
  import Foundation

  enum RPCError: Error {
    case unavailable, disconnected, invalidFrame, untrusted
    case rejected(Int)
    case timeout, activityMismatch
  }

  final class DiscordIPC {
    private let fd: Int32
    private(set) var acknowledged = ""
    deinit { close(fd) }
    init(owning fd: Int32) { self.fd = fd }

    static func connect(appID: String, deadline: Deadline = Deadline(seconds: 4)) throws
      -> DiscordIPC
    {
      let vars = ProcessInfo.processInfo.environment
      let paths =
        [NSTemporaryDirectory()]
        + ["XDG_RUNTIME_DIR", "TMPDIR", "TMP", "TEMP"].compactMap { vars[$0] } + ["/tmp"]
      var tried = Set<String>()
      var candidates = [String]()
      for dir in paths where dir.hasPrefix("/") {
        for number in 0..<10 {
          guard !deadline.expired else { throw RPCError.timeout }
          let path = URL(fileURLWithPath: dir).appendingPathComponent("discord-ipc-\(number)").path
          var info = stat()
          guard tried.insert(path).inserted, lstat(path, &info) == 0,
            info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFSOCK
          else { continue }
          candidates.append(path)
        }
      }
      return try negotiate(
        candidates, appID: appID, deadline: deadline, validate: ClientTrust.discord, open: open)
    }

    static func negotiate(
      _ candidates: [String], appID: String, deadline: Deadline,
      validate: (Int32) -> Bool, open: (String, Deadline) throws -> DiscordIPC
    ) throws -> DiscordIPC {
      var last = RPCError.unavailable
      for (index, path) in candidates.enumerated() {
        guard !deadline.expired else { throw RPCError.timeout }
        // A silent socket must leave time for a later client within the same overall deadline.
        let remaining = candidates.count - index
        let share = remaining == 1 ? deadline : deadline.slice(min(1, deadline.remaining / 2))
        do {
          let client = try open(path, share)
          try client.handshake(appID: appID, deadline: share, validate: validate)
          return client
        } catch RPCError.rejected(let code) {
          throw RPCError.rejected(code)
        } catch let error as RPCError {
          last = error
        }
      }
      throw last
    }

    private static func open(_ path: String, deadline: Deadline) throws -> DiscordIPC {
      var addr = sockaddr_un()
      addr.sun_family = sa_family_t(AF_UNIX)
      let bytes = Array(path.utf8) + [0]
      guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
        throw RPCError.unavailable
      }
      withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
      let size = socklen_t(MemoryLayout<sockaddr_un>.size)
      addr.sun_len = UInt8(size)
      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      guard fd >= 0 else { throw RPCError.unavailable }
      let client = DiscordIPC(owning: fd)
      try Deadline.nonblocking(fd)
      var one: Int32 = 1
      guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4) == 0 else {
        throw RPCError.disconnected
      }
      let result = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, size) }
      }
      if result != 0 {
        guard errno == EINPROGRESS || errno == EAGAIN else { throw RPCError.unavailable }
        guard try deadline.wait(fd, POLLOUT) else { throw RPCError.timeout }
        var error: Int32 = 0
        var length: socklen_t = 4
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else {
          throw RPCError.unavailable
        }
      }
      return client
    }

    func handshake(appID: String, deadline: Deadline, validate: (Int32) -> Bool) throws {
      guard validate(fd) else { throw RPCError.untrusted }
      let request: [String: Any] = ["v": 1, "client_id": appID]
      try writeFrame(0, JSONSerialization.data(withJSONObject: request), deadline: deadline)
      _ = try receive(nonce: nil, deadline: deadline)
    }

    private func writeFrame(_ opcode: UInt32, _ payload: Data, deadline: Deadline) throws {
      guard payload.count <= 1_048_576 else { throw RPCError.invalidFrame }
      var packet = [opcode.littleEndian, UInt32(payload.count).littleEndian].withUnsafeBytes {
        Data($0)
      }
      packet.append(payload)
      try deadline.write(packet, to: fd)
    }

    private func read(_ size: Int, deadline: Deadline) throws -> Data {
      guard size <= 1_048_576 else { throw RPCError.invalidFrame }
      var data = Data(count: size)
      try data.withUnsafeMutableBytes { raw in
        var offset = 0
        while offset < size {
          guard try deadline.wait(fd, POLLIN) else { throw RPCError.timeout }
          let count = Darwin.read(fd, raw.baseAddress! + offset, size - offset)
          if count < 0 && (errno == EAGAIN || errno == EINTR) { continue }
          guard count > 0 else { throw RPCError.disconnected }
          offset += count
        }
      }
      return data
    }

    func receive(nonce: String?, deadline: Deadline) throws -> [String: Any] {
      for _ in 0..<16 {
        let header = try read(8, deadline: deadline)
        let op = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        let length = header.withUnsafeBytes {
          $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian
        }
        let body = try read(Int(length), deadline: deadline)
        if op == 3 {
          try writeFrame(4, body, deadline: deadline)
          continue
        }
        if op == 4 { continue }
        guard op == 1 || op == 2,
          let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { throw RPCError.invalidFrame }
        let event = obj["evt"] as? String
        let command = obj["cmd"] as? String
        let data = obj["data"] as? [String: Any]
        if op == 2 || event == "ERROR" {
          throw RPCError.rejected(data?["code"] as? Int ?? obj["code"] as? Int ?? -1)
        }
        if let nonce {
          guard obj["nonce"] as? String == nonce else { continue }
          guard command == "SET_ACTIVITY", obj["evt"] == nil || obj["evt"] is NSNull,
            data != nil || obj["data"] is NSNull
          else { throw RPCError.invalidFrame }
          return data ?? [:]
        } else if event == "READY", command == "DISPATCH", data != nil {
          return [:]
        }
      }
      throw RPCError.timeout
    }

    static func verifyDetails(_ requested: String, echoed: String?) throws -> Bool {
      guard let echoed else { return false }
      guard requested == echoed else { throw RPCError.activityMismatch }
      return true
    }

    static func summary(_ data: [String: Any], requested: String?) throws -> String {
      let assets = data["assets"] as? [String: Any]
      let keys = ["large_image", "small_image"].map { key in
        guard let value = assets?[key] as? String, let id = UInt64(value) else { return "-" }
        return String(id)
      }
      let timestamps = data["timestamps"] as? [String: Any]
      let raw = max(0, (timestamps?["start"] as? NSNumber)?.int64Value ?? 0)
      let start = raw > 10_000_000_000 ? raw / 1000 : raw
      let confirmed =
        try requested.map { try verifyDetails($0, echoed: data["details"] as? String) } ?? false
      var type = "-"
      if let value = data["type"] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
        let code = Int(value.stringValue), [0, 2, 3, 5].contains(code)
      {
        type = String(code)
      }
      return "detailsConfirmed=\(confirmed) start=\(start) type=\(type) assets=\(keys)"
    }

    func set(_ presence: Presence?, deadline: Deadline = Deadline(seconds: 4)) throws {
      let nonce = UUID().uuidString
      let activity: Any = presence.map { $0.payload as Any } ?? NSNull()
      let args: [String: Any] = ["pid": Int(getpid()), "activity": activity]
      let request: [String: Any] = ["cmd": "SET_ACTIVITY", "args": args, "nonce": nonce]
      try writeFrame(1, JSONSerialization.data(withJSONObject: request), deadline: deadline)
      let data = try receive(nonce: nonce, deadline: deadline)
      acknowledged = try Self.summary(data, requested: presence?.details)
    }
  }
#endif
