#if os(macOS)
  import Foundation
  import Darwin

  enum RPCError: Error {
    case unavailable, disconnected, invalidFrame
    case rejected(Int)
    case timeout, activityMismatch
  }

  final class DiscordIPC {
    private let fd: Int32
    private(set) var acknowledged = ""
    deinit { close(fd) }

    static func connect(appID: String) throws -> DiscordIPC {
      let vars = ProcessInfo.processInfo.environment
      let paths =
        ["XDG_RUNTIME_DIR", "TMPDIR", "TMP", "TEMP"].compactMap { vars[$0] }
        + [NSTemporaryDirectory(), "/tmp"]
      for dir in paths {
        for i in 0..<10 {
          let path = URL(fileURLWithPath: dir).appendingPathComponent("discord-ipc-\(i)").path
          var info = stat()
          guard lstat(path, &info) == 0, info.st_uid == getuid(),
            info.st_mode & S_IFMT == S_IFSOCK
          else { continue }
          if let client = DiscordIPC(path: path) {
            try client.send(0, object: ["v": 1, "client_id": appID])
            _ = try client.receive(nonce: nil)
            return client
          }
        }
      }
      throw RPCError.unavailable
    }

    private init?(path: String) {
      var addr = sockaddr_un()
      addr.sun_family = sa_family_t(AF_UNIX)
      let bytes = Array(path.utf8) + [UInt8(0)]
      guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
      withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
      let size = socklen_t(MemoryLayout<sockaddr_un>.size)
      addr.sun_len = UInt8(size)
      let socketFD = socket(AF_UNIX, SOCK_STREAM, 0)
      guard socketFD >= 0 else { return nil }
      fd = socketFD
      var timeout = timeval(tv_sec: 4, tv_usec: 0)
      var one: Int32 = 1
      setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
      for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
        setsockopt(fd, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size))
      }
      let result = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(socketFD, $0, size) }
      }
      if result != 0 { return nil }
    }

    private func send(_ opcode: UInt32, object: [String: Any]) throws {
      try writeFrame(opcode, try JSONSerialization.data(withJSONObject: object))
    }
    private func writeFrame(_ opcode: UInt32, _ payload: Data) throws {
      var packet = [opcode.littleEndian, UInt32(payload.count).littleEndian].withUnsafeBytes {
        Data($0)
      }
      packet.append(payload)
      try packet.withUnsafeBytes { buffer in
        var sent = 0
        while sent < buffer.count {
          let n = Darwin.write(fd, buffer.baseAddress! + sent, buffer.count - sent)
          guard n > 0 else { throw RPCError.disconnected }
          sent += n
        }
      }
    }

    private func read(_ size: Int) throws -> Data {
      guard size <= 1_048_576 else { throw RPCError.invalidFrame }
      var data = Data(count: size)
      try data.withUnsafeMutableBytes { raw in
        var offset = 0
        while offset < size {
          let n = Darwin.read(fd, raw.baseAddress! + offset, size - offset)
          guard n > 0 else { throw RPCError.disconnected }
          offset += n
        }
      }
      return data
    }

    private func receive(nonce: String?) throws -> [String: Any] {
      for _ in 0..<16 {
        let header = try read(8)
        let op = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        let size = header.withUnsafeBytes {
          $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian
        }
        let body = try read(Int(size))
        if op == 3 {
          try writeFrame(4, body)
          continue
        }
        if op == 4 { continue }
        guard let obj = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
          throw RPCError.invalidFrame
        }
        let event = obj["evt"] as? String
        let data = obj["data"] as? [String: Any] ?? [:]
        if op == 2 || event == "ERROR" {
          throw RPCError.rejected(data["code"] as? Int ?? obj["code"] as? Int ?? -1)
        }
        if let nonce {
          if obj["nonce"] as? String == nonce { return data }
        } else if event == "READY" {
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

    func set(_ presence: Presence?) throws {
      let nonce = UUID().uuidString
      let activity: Any = presence.map { $0.payload as Any } ?? NSNull()
      let args: [String: Any] = ["pid": Int(getpid()), "activity": activity]
      try send(1, object: ["cmd": "SET_ACTIVITY", "args": args, "nonce": nonce])
      let data = try receive(nonce: nonce)
      let assets = data["assets"] as? [String: Any]
      let keys = ["large_image", "small_image"].map { key in
        let value = assets?[key] as? String ?? "-"
        return UInt64(value) == nil ? "-" : value
      }
      let timestamps = data["timestamps"] as? [String: Any]
      let raw = (timestamps?["start"] as? NSNumber)?.int64Value ?? 0
      let start = raw > 10_000_000_000 ? raw / 1000 : raw
      let confirmed =
        try presence.map {
          try Self.verifyDetails($0.details, echoed: data["details"] as? String)
        } ?? false
      acknowledged =
        "detailsConfirmed=\(confirmed) start=\(start) type=\(data["type"] ?? "-") assets=\(keys)"
    }
  }
#endif
