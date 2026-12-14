#if os(macOS)
  import Darwin
  import Foundation

  /// Spawn with fixed stdio and no inherited descriptors. Only the owner calls waitpid.
  enum CLIProcess {
    enum Failure: Error { case invalidBinary, launch, channel }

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
      body: (Int32, Deadline) throws -> T
    ) throws -> T {
      let url = ClientTrust.cli
      guard ClientTrust.validCLI(url) else { throw Failure.invalidBinary }
      return try child(
        url: url, args: terminal ? ["agents", "--cloud"] : ["app-server"],
        root: root, terminal: terminal, seconds: seconds, body: body)
    }

    static func child<T>(
      url: URL, args: [String], root: URL, terminal: Bool,
      seconds: TimeInterval, didLaunch: (pid_t) -> Void = { _ in },
      body: (Int32, Deadline) throws -> T
    ) throws -> T {
      let deadline = Deadline(seconds: seconds)
      var parent: Int32 = -1
      var child: Int32 = -1
      if terminal {
        var size = winsize(ws_row: 120, ws_col: 200, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&parent, &child, nil, nil, &size) == 0 else { throw Failure.channel }
      } else {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw Failure.channel }
        parent = pair[0]
        child = pair[1]
      }
      var pid: pid_t = -1
      defer {
        close(parent)
        if child >= 0 { close(child) }
        if pid > 0 { finish(pid) }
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
      let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP)
      guard posix_spawnattr_setflags(&attributes, flags) == 0,
        posix_spawnattr_setpgroup(&attributes, 0) == 0,
        posix_spawn_file_actions_adddup2(&actions, child, STDIN_FILENO) == 0,
        posix_spawn_file_actions_adddup2(&actions, child, STDOUT_FILENO) == 0
      else { throw Failure.launch }
      let err =
        terminal
        ? posix_spawn_file_actions_adddup2(&actions, child, STDERR_FILENO)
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
      guard !deadline.expired, argv.dropLast().allSatisfy({ $0 != nil }),
        envp.dropLast().allSatisfy({ $0 != nil }),
        posix_spawn(&launched, url.path, &actions, &attributes, &argv, &envp) == 0
      else { throw Failure.launch }
      pid = launched
      close(child)
      child = -1
      didLaunch(pid)
      return try body(parent, deadline)
    }

    private static func finish(_ pid: pid_t) {
      // The child's PID cannot be reused until it has been reaped. Stop if ownership is lost.
      for signal in [SIGTERM, SIGKILL] {
        var status: Int32 = 0
        var result: pid_t
        repeat { result = waitpid(pid, &status, WNOHANG) } while result == -1 && errno == EINTR
        guard result == 0 else { return }
        guard kill(pid, signal) == 0 || errno == ESRCH else { return }
        let end = Deadline(seconds: 0.25)
        while !end.expired {
          let result = waitpid(pid, &status, WNOHANG)
          if result == pid || (result < 0 && errno == ECHILD) { return }
          usleep(10_000)
        }
      }
      DispatchQueue.global(qos: .utility).async {
        while waitpid(pid, nil, 0) == -1 && errno == EINTR {}
      }
    }
  }
#endif
