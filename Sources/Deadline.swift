#if os(macOS)
  import Darwin
  import Foundation

  struct Deadline {
    private static let epoch = ContinuousClock.now
    private let clock: @Sendable () -> TimeInterval
    private var stop: (@Sendable () -> Bool)?
    let end: TimeInterval
    static var time: TimeInterval {
      let parts = epoch.duration(to: .now).components
      return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    init(seconds: TimeInterval, clock: @escaping @Sendable () -> TimeInterval = { Self.time }) {
      self.clock = clock
      end = clock() + seconds
    }

    private init(end: TimeInterval, clock: @escaping @Sendable () -> TimeInterval) {
      self.clock = clock
      self.end = end
    }

    func reserving(_ seconds: TimeInterval, until stop: @escaping @Sendable () -> Bool) -> Self {
      var limited = Self(end: end - max(0, seconds), clock: clock)
      limited.stop = stop
      return limited
    }

    func slice(_ seconds: TimeInterval) -> Self {
      var limited = Self(end: min(end, clock() + seconds), clock: clock)
      limited.stop = stop
      return limited
    }

    var remaining: TimeInterval { end - clock() }
    var expired: Bool { remaining <= 0 || stop?() == true }

    func wait(_ fd: Int32, _ events: Int32, slice: Int32 = 30_000) throws -> Bool {
      let until = stop == nil ? self : self.slice(Double(slice) / 1000)
      while !expired {
        var p = pollfd(fd: fd, events: Int16(events), revents: 0)
        let ms = Int32(min(stop == nil ? Double(slice) : 100, max(1, until.remaining * 1000)))
        let result = poll(&p, 1, ms)
        if result < 0 && errno == EINTR { continue }
        guard result >= 0 else { throw RPCError.disconnected }
        if result == 0 {
          if stop != nil && !until.expired { continue }
          return false
        }
        guard !expired else { throw RPCError.timeout }
        if p.revents & Int16(events) != 0 { return true }
        throw RPCError.disconnected
      }
      throw RPCError.timeout
    }

    func readable(_ channels: [Int32], slice: Int32) throws -> [Int32] {
      while !expired {
        var descriptors = channels.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        let ms = Int32(min(Double(slice), max(1, remaining * 1000)))
        let count = poll(&descriptors, nfds_t(channels.count), ms)
        if count < 0 && errno == EINTR { continue }
        guard count >= 0 else { throw RPCError.disconnected }
        guard !expired else { throw RPCError.timeout }
        return descriptors.filter { $0.revents != 0 }.map(\.fd)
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
