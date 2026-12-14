#if os(macOS)
  import Darwin
  import Foundation

  struct Deadline {
    let end: TimeInterval
    static var time: TimeInterval { ProcessInfo.processInfo.systemUptime }
    init(seconds: TimeInterval) { end = Self.time + seconds }
    var remaining: TimeInterval { end - Self.time }
    var expired: Bool { remaining <= 0 }

    func wait(_ fd: Int32, _ events: Int32, slice: Int32 = 30_000) throws -> Bool {
      while !expired {
        var p = pollfd(fd: fd, events: Int16(events), revents: 0)
        let ms = min(slice, Int32(max(1, remaining * 1000)))
        let result = poll(&p, 1, ms)
        if result < 0 && errno == EINTR { continue }
        guard result >= 0 else { throw RPCError.disconnected }
        if result == 0 { return false }
        if p.revents & Int16(events) != 0 { return true }
        throw RPCError.disconnected
      }
      throw RPCError.timeout
    }

    static func nonblocking(_ fd: Int32) throws {
      let flags = fcntl(fd, F_GETFL)
      guard flags != -1, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
        fcntl(fd, F_SETFD, FD_CLOEXEC) == 0
      else { throw RPCError.disconnected }
    }

    func write(_ data: Data, to fd: Int32) throws {
      try data.withUnsafeBytes { bytes in
        var position = 0
        while position < bytes.count {
          guard try wait(fd, POLLOUT) else { throw RPCError.timeout }
          let count = Darwin.write(fd, bytes.baseAddress! + position, bytes.count - position)
          if count < 0 && (errno == EAGAIN || errno == EINTR) { continue }
          guard count > 0 else { throw RPCError.disconnected }
          position += count
        }
      }
    }
  }
#endif
