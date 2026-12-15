#if os(macOS)
  import Darwin
  import Foundation
  import CryptoKit
  import Network
  import os

  /// A child keeps its slot until waitpid has confirmed that it is gone.
  final class ChildSlots: Sendable {
    static let shared = ChildSlots(capacity: 4)
    private struct State: Sendable {
      var count = 0
      var stopping = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let capacity: Int
    init(capacity: Int) { self.capacity = capacity }
    var active: Int { state.withLock { $0.count } }
    var stopping: Bool { state.withLock { $0.stopping } }
    func requestStop() { state.withLock { $0.stopping = true } }

    func reserve() -> Bool {
      state.withLock { current in
        guard !current.stopping, current.count < capacity else { return false }
        current.count += 1
        return true
      }
    }

    func release() { state.withLock { $0.count -= 1 } }

    func reapWhenReady(_ finished: @escaping @Sendable () -> Bool) {
      if finished() {
        release()
      } else {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) { [self] in
          reapWhenReady(finished)
        }
      }
    }
  }

  /// Spawn with fixed stdio and no inherited descriptors. Only the owner calls waitpid.
  enum CLIProcess {
    enum Failure: Error { case invalidBinary, launch, channel, busy }

    static func environment(root: URL, terminal: Bool) -> [String: String] {
      var env = [
        "HOME": Settings.home.path, "CODEX_HOME": root.path,
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8",
      ]
      if terminal { env["TERM"] = "xterm-256color" }
      return env
    }

    static func run<T>(
      root: URL, terminal: Bool, seconds: TimeInterval,
      body: (Int32, Int32?, Deadline) throws -> T
    ) throws -> T {
      try launch(
        url: ClientTrust.cli, args: terminal ? ["agents", "--cloud"] : ["app-server"],
        root: root, terminal: terminal, seconds: seconds, validate: ClientTrust.validCLI, body: body
      )
    }

    static func launch<T>(
      url: URL, args: [String], root: URL, terminal: Bool, seconds: TimeInterval,
      slots: ChildSlots = .shared, validate: (URL) -> Bool, didLaunch: (pid_t) -> Void = { _ in },
      body: (Int32, Int32?, Deadline) throws -> T
    ) throws -> T {
      let deadline = Deadline(seconds: seconds)
      let reading = deadline.reserving(min(0.25, seconds / 4)) { slots.stopping }
      guard slots.reserve() else { throw Failure.busy }
      var pid: pid_t = -1
      defer {
        if pid > 0 { finish(pid, deadline: deadline, slots: slots) } else { slots.release() }
      }
      guard validate(url) else { throw Failure.invalidBinary }
      guard !reading.expired else { throw RPCError.timeout }
      var parent: Int32 = -1
      var child: Int32 = -1
      var errors: Int32 = -1
      var diagnostics: Int32 = -1
      defer {
        for descriptor in [parent, child, errors, diagnostics] where descriptor >= 0 {
          close(descriptor)
        }
      }
      if terminal {
        var size = winsize(ws_row: 120, ws_col: 200, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&parent, &child, nil, nil, &size) == 0,
          openpty(&errors, &diagnostics, nil, nil, &size) == 0
        else { throw Failure.channel }
        try Deadline.nonblocking(errors)
      } else {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw Failure.channel }
        parent = pair[0]
        child = pair[1]
      }
      try Deadline.nonblocking(parent)
      if !terminal {
        var one: Int32 = 1
        guard setsockopt(parent, SOL_SOCKET, SO_NOSIGPIPE, &one, 4) == 0 else {
          throw Failure.channel
        }
      }
      var actions: posix_spawn_file_actions_t?
      var attributes: posix_spawnattr_t?
      guard posix_spawn_file_actions_init(&actions) == 0 else { throw Failure.launch }
      defer { posix_spawn_file_actions_destroy(&actions) }
      guard posix_spawnattr_init(&attributes) == 0 else { throw Failure.launch }
      defer { posix_spawnattr_destroy(&attributes) }
      var defaults = sigset_t()
      sigemptyset(&defaults)
      sigaddset(&defaults, SIGTERM)
      sigaddset(&defaults, SIGINT)
      let flags = Int16(
        POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF)
      guard posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
        posix_spawnattr_setflags(&attributes, flags) == 0,
        posix_spawnattr_setpgroup(&attributes, 0) == 0,
        posix_spawn_file_actions_adddup2(&actions, child, STDIN_FILENO) == 0,
        posix_spawn_file_actions_adddup2(&actions, child, STDOUT_FILENO) == 0
      else { throw Failure.launch }
      let err =
        terminal
        ? posix_spawn_file_actions_adddup2(&actions, diagnostics, STDERR_FILENO)
        : posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
      guard err == 0 else { throw Failure.launch }
      // Never pick up the current repository as the CLI's working directory.
      let directory = Settings.home.path
      #if compiler(>=6.2)
        if #available(macOS 26, *) {
          guard posix_spawn_file_actions_addchdir(&actions, directory) == 0 else {
            throw Failure.launch
          }
        } else {
          guard posix_spawn_file_actions_addchdir_np(&actions, directory) == 0 else {
            throw Failure.launch
          }
        }
      #else
        guard posix_spawn_file_actions_addchdir_np(&actions, directory) == 0 else {
          throw Failure.launch
        }
      #endif
      let environment = environment(root: root, terminal: terminal).map { $0.key + "=" + $0.value }
      var argv = ([url.path] + args).map { strdup($0) } + [nil]
      var envp = environment.map { strdup($0) } + [nil]
      defer {
        for p in argv { free(p) }
        for p in envp { free(p) }
      }
      var launched: pid_t = 0
      guard !reading.expired, argv.dropLast().allSatisfy({ $0 != nil }),
        envp.dropLast().allSatisfy({ $0 != nil }),
        posix_spawn(&launched, url.path, &actions, &attributes, &argv, &envp) == 0
      else { throw Failure.launch }
      pid = launched
      close(child)
      child = -1
      if diagnostics >= 0 {
        close(diagnostics)
        diagnostics = -1
      }
      didLaunch(pid)
      guard !reading.expired else { throw RPCError.timeout }
      let result = try body(parent, terminal ? errors : nil, reading)
      guard !deadline.expired, !slots.stopping else { throw RPCError.timeout }
      return result
    }

    private enum ChildState { case running, collected, uncertain }

    private static func state(of pid: pid_t) -> ChildState {
      var result: pid_t
      repeat { result = waitpid(pid, nil, WNOHANG) } while result == -1 && errno == EINTR
      if result == pid || (result == -1 && errno == ECHILD) { return .collected }
      return result == 0 ? .running : .uncertain
    }

    private static func finish(_ pid: pid_t, deadline: Deadline, slots: ChildSlots) {
      // Only signal a child we still own. Never block a worker waiting for termination.
      for signal in [SIGTERM, SIGKILL] {
        let current = state(of: pid)
        if current == .collected { return slots.release() }
        guard current == .running else { break }
        guard kill(pid, signal) == 0 || errno == ESRCH else { break }
        let end = deadline.slice(signal == SIGTERM ? min(0.1, deadline.remaining / 2) : 0.12)
        while !end.expired {
          if state(of: pid) == .collected { return slots.release() }
          usleep(2_000)
        }
      }
      slots.reapWhenReady { state(of: pid) == .collected }
    }
  }

  // The bundled app server uses WebSocket over a private Unix socket. Network's usual HTTP
  // upgrade needs a URL endpoint. Supply only the local upgrade and let Network frame messages.
  final class LocalUpgrade: NWProtocolFramerImplementation {
    static let label = "Codex local status"
    private let nonce = SymmetricKey(size: .bits128).withUnsafeBytes {
      Data($0).base64EncodedString()
    }
    init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
      let get =
        "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        + "Sec-WebSocket-Key: \(nonce)\r\nSec-WebSocket-Version: 13\r\n\r\n"
      framer.writeOutput(data: Data(get.utf8))
      return .willMarkReady
    }

    static func accepts(_ response: String, nonce: String) -> Bool {
      let lines = response.components(separatedBy: "\r\n")
      guard lines.first == "HTTP/1.1 101 Switching Protocols" else { return false }
      let challenge = nonce + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
      // RFC 6455 specifies SHA-1 for this protocol constant. It does not authenticate the peer.
      let answer = Data(Insecure.SHA1.hash(data: Data(challenge.utf8))).base64EncodedString()
      var fields = [String: String]()
      for row in lines.dropFirst() where !row.isEmpty {
        guard let colon = row.firstIndex(of: ":") else { return false }
        let name = row[..<colon].lowercased()
        guard fields[name] == nil else { return false }
        fields[name] = row[row.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      }
      return fields["upgrade"]?.lowercased() == "websocket"
        && fields["connection"]?.lowercased() == "upgrade"
        && fields["sec-websocket-accept"] == answer
        && fields["sec-websocket-extensions"] == nil && fields["sec-websocket-protocol"] == nil
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
      var valid: Bool?
      var required = 1
      _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 8192) { buffer, complete in
        guard let buffer else {
          valid = false
          return 0
        }
        let bytes = Data(buffer)
        guard let end = bytes.range(of: Data([13, 10, 13, 10]))?.upperBound else {
          if complete || buffer.count == 8192 { valid = false }
          required = buffer.count + 1
          return 0
        }
        valid = Self.accepts(String(decoding: bytes[..<end], as: UTF8.self), nonce: nonce)
        return end
      }
      guard let valid else { return required }
      guard valid else {
        framer.markFailed(error: .posix(.EPROTO))
        return 0
      }
      framer.passThroughInput()
      framer.passThroughOutput()
      framer.markReady()
      return 0
    }

    func handleOutput(
      framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int,
      isComplete: Bool
    ) {
      framer.markFailed(error: .posix(.EPROTO))
    }
    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
  }
#endif
