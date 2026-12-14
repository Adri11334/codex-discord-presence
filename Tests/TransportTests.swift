#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
  import XCTest
  @testable import CodexPresence

  extension CLIProcess {
    static func testProgram(_ url: URL) -> Bool {
      ["/bin/sleep", "/bin/cat", "/bin/sh", "/usr/bin/env"].contains(url.path)
    }

    static func child<T>(
      url: URL, args: [String], root: URL, terminal: Bool,
      seconds: TimeInterval, didLaunch: (pid_t) -> Void = { _ in },
      body: (Int32, Deadline) throws -> T
    ) throws -> T {
      try launch(
        url: url, args: args, root: root, terminal: terminal, seconds: seconds,
        validate: testProgram, didLaunch: didLaunch
      ) { fd, _, deadline in try body(fd, deadline) }
    }
  }

  final class TransportTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    override func setUpWithError() throws { try PrivateFiles.prepare(root) }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func pair(_ test: (Int32, Int32) throws -> Void) throws {
      var pair: [Int32] = [-1, -1]
      guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw RPCError.unavailable }
      defer {
        close(pair[0])
        close(pair[1])
      }
      try Deadline.nonblocking(pair[0])
      try test(pair[0], pair[1])
    }
    func frame(_ text: String, op: UInt32 = 1) -> Data {
      let body = Data(text.utf8)
      var data = [op.littleEndian, UInt32(body.count).littleEndian].withUnsafeBytes { Data($0) }
      data.append(body)
      return data
    }
    func testAccountScopeSeparatesWorkspaceRootAndKey() throws {
      let key = SymmetricKey(size: .bits256)
      let a = Data(
        #"{"result":{"account":{"type":"chatgpt","workspaceName":"A"},"userId":"U"}}"#.utf8)
      let b = Data(
        #"{"result":{"account":{"type":"chatgpt","workspaceName":"B"},"userId":"U"}}"#.utf8)
      let original = try AccountUsage.scope(a, root: root, key: key)
      XCTAssertNotEqual(original, try AccountUsage.scope(b, root: root, key: key))
      XCTAssertNotEqual(
        original, try AccountUsage.scope(a, root: root.appendingPathComponent("two"), key: key))
      XCTAssertNotEqual(
        original, try AccountUsage.scope(a, root: root, key: SymmetricKey(size: .bits256)))
      let missing = Data(#"{"result":{"account":{"type":"chatgpt"}}}"#.utf8)
      XCTAssertThrowsError(try AccountUsage.scope(missing, root: root, key: key))
    }

    func testDelayedCheckCannotAuthorizeANewCard() throws {
      let monitor = AccountMonitor()
      var counter = TokenCounter(cache: root.appendingPathComponent("account"))
      try counter.refresh(now: 100, scope: "A") { 11_000_000_000 }
      let hidden = AccountUsage.Sample(counter: counter, scope: "A", checked: 1)
      XCTAssertEqual(monitor.accept(nil, elapsed: 1, now: 100, visible: false), 0)
      XCTAssertEqual(monitor.accept(nil, elapsed: 6, now: 105, visible: true), 0)
      let stale = monitor.accept(.success(hidden), elapsed: 11, now: 110, visible: true)
      XCTAssertEqual(stale, 0)
      XCTAssertNil(TokenCounter.badge(stale))
      let payload = Presence(
        details: "Thinking", model: "Codex", start: 100, tokens: stale, type: .watching
      ).payload
      let assets = try XCTUnwrap(payload["assets"] as? [String: String])
      XCTAssertNil(assets["small_text"])
      XCTAssertNil(assets["small_image"])
      let current = AccountUsage.Sample(counter: counter, scope: "A", checked: 11)
      XCTAssertEqual(
        monitor.accept(.success(current), elapsed: 16, now: 115, visible: true), 11_000_000_000)
      XCTAssertEqual(monitor.accept(nil, elapsed: 56, now: 155, visible: true), 0)
      let failed = monitor.accept(
        .failure(TokenCounter.Failure.timeout), elapsed: 61, now: 160, visible: true)
      XCTAssertEqual(failed, 0)
    }

    func testHandshakeValidatesBeforeSending() throws {
      try pair { client, peer in
        let rpc = DiscordIPC(owning: dup(client))
        let deadline = Deadline(seconds: 1)
        XCTAssertThrowsError(
          try rpc.handshake(appID: "123", deadline: deadline, validate: { _ in false }))
        XCTAssertFalse(try deadline.wait(peer, POLLIN, slice: 1))
        let ready = frame(#"{"cmd":"DISPATCH","evt":"READY","data":{}}"#)
        try deadline.write(ready, to: peer)
        try rpc.handshake(appID: "123", deadline: deadline, validate: { _ in true })
        XCTAssertTrue(try deadline.wait(peer, POLLIN))
      }
    }

    func testSilentOrIncompleteFirstClientDoesNotStarveSecond() throws {
      for partial in [true, false] {
        try pair { first, silent in
          try pair { second, responsive in
            let deadline = Deadline(seconds: 0.6)
            let ready = frame(#"{"cmd":"DISPATCH","evt":"READY","data":{}}"#)
            try deadline.write(ready, to: responsive)
            if partial { try deadline.write(ready.prefix(5), to: silent) }
            var attempts = [String]()
            let rpc = try DiscordIPC.negotiate(
              ["first", "second"], appID: "123", deadline: deadline, validate: { _ in true },
              open: { path, _ in
                attempts.append(path)
                return DiscordIPC(owning: dup(path == "first" ? first : second))
              })
            XCTAssertEqual(attempts, ["first", "second"])
            XCTAssertTrue(try deadline.wait(responsive, POLLIN))
            XCTAssertFalse(deadline.expired)
            withExtendedLifetime(rpc) {}
          }
        }
      }
    }

    func testRepeatedReconnectClosesEveryOwnedDescriptor() throws {
      for _ in 0..<100 {
        try pair { client, peer in
          let deadline = Deadline(seconds: 1)
          try deadline.write(frame(#"{"cmd":"DISPATCH","evt":"READY","data":{}}"#), to: peer)
          var accepted = false
          var closed = [Int32]()
          try autoreleasepool {
            _ = try DiscordIPC.negotiate(
              ["unknown", "trusted"], appID: "123", deadline: deadline,
              validate: { _ in
                defer { accepted = true }
                return accepted
              },
              open: { _, _ in
                let owned = dup(client)
                XCTAssertGreaterThanOrEqual(owned, 0)
                closed.append(owned)
                return DiscordIPC(owning: owned)
              })
          }
          XCTAssertEqual(closed.count, 2)
          for fd in closed {
            XCTAssertEqual(fcntl(fd, F_GETFD), -1)
            XCTAssertEqual(errno, EBADF)
          }
        }
      }
    }

    func testExplicitRefusalIsNotRetriedAcrossClients() throws {
      try pair { client, peer in
        let deadline = Deadline(seconds: 1)
        try deadline.write(frame(#"{"code":4000}"#, op: 2), to: peer)
        var opens = 0
        XCTAssertThrowsError(
          try DiscordIPC.negotiate(
            ["first", "second"], appID: "123", deadline: deadline, validate: { _ in true },
            open: { _, _ in
              opens += 1
              return DiscordIPC(owning: dup(client))
            })
        ) { error in
          guard case RPCError.rejected(4000) = error else { return XCTFail("Missing refusal") }
        }
        XCTAssertEqual(opens, 1)
      }
    }

    func testPingNonceAndMalformedReply() throws {
      try pair { client, peer in
        let rpc = DiscordIPC(owning: dup(client))
        let deadline = Deadline(seconds: 1)
        let stale = frame(#"{"cmd":"SET_ACTIVITY","nonce":"stale","data":null}"#)
        let ok = frame(#"{"cmd":"SET_ACTIVITY","nonce":"expected","data":{"type":3}}"#)
        try deadline.write(frame("ping", op: 3) + stale + ok, to: peer)
        let data = try rpc.receive(nonce: "expected", deadline: deadline)
        XCTAssertEqual(data["type"] as? Int, 3)
        XCTAssertTrue(try deadline.wait(peer, POLLIN))
        try deadline.write(frame(#"{"cmd":"DISPATCH","nonce":"expected","data":{}}"#), to: peer)
        XCTAssertThrowsError(try rpc.receive(nonce: "expected", deadline: deadline))
      }
    }

    func testFragmentTimeoutIsGlobal() throws {
      try pair { client, peer in
        let rpc = DiscordIPC(owning: dup(client))
        let start = Deadline.time
        let deadline = Deadline(seconds: 0.08)
        try deadline.write(Data(frame("incomplete").prefix(9)), to: peer)
        XCTAssertThrowsError(try rpc.receive(nonce: nil, deadline: deadline))
        XCTAssertLessThan(Deadline.time - start, 0.8)
      }
    }

    func testDiagnosticNeverEchoesFreeText() throws {
      let raw: [String: Any] = [
        "type": "unknown\nline", "assets": ["small_image": "unknown\nline"],
      ]
      let status = try DiscordIPC.summary(raw, requested: "Working")
      XCTAssertFalse(status.contains("unknown"))
      XCTAssertFalse(status.contains("\n"))
      XCTAssertTrue(status.contains("type=-"))
      XCTAssertTrue(status.contains("detailsConfirmed=false"))
      let valid: [String: Any] = [
        "type": 3, "timestamps": ["start": 1_700_000_000_000], "details": "Working",
      ]
      let confirmation = try DiscordIPC.summary(valid, requested: "Working")
      XCTAssertTrue(confirmation.contains("type=3"))
      XCTAssertTrue(confirmation.contains("start=1700000000"))
      XCTAssertThrowsError(try DiscordIPC.summary(valid, requested: "Other"))
    }

    func testCloudFinalOutputAfterEOF() throws {
      try pair { client, peer in
        let deadline = Deadline(seconds: 1)
        try deadline.write(Data("\u{1B}[3;5H☁️ A\u{1B}[4;3HWorking".utf8), to: peer)
        shutdown(peer, SHUT_WR)
        XCTAssertEqual(try CloudReader.screen(fd: client, deadline: deadline), ["A"])
      }
    }

    func testChildDeadlineAndRecovery() throws {
      let variables = CLIProcess.environment(root: root, terminal: false)
      XCTAssertEqual(Set(variables.keys), ["HOME", "CODEX_HOME", "LANG", "PATH", "TMPDIR"])
      XCTAssertEqual(variables["CODEX_HOME"], root.path)
      XCTAssertFalse(ClientTrust.validCLI(URL(fileURLWithPath: "/bin/cat")))
      var child: pid_t = -1
      let start = Deadline.time
      try CLIProcess.child(
        url: URL(fileURLWithPath: "/bin/sleep"), args: ["3"], root: root,
        terminal: false, seconds: 0.15,
        didLaunch: { pid in
          child = pid
          XCTAssertEqual(kill(pid, SIGSTOP), 0)
        },
        body: { fd, deadline in
          XCTAssertFalse(try deadline.wait(fd, POLLIN))
        })
      XCTAssertLessThan(Deadline.time - start, 1.5)
      XCTAssertGreaterThan(child, 0)
      XCTAssertEqual(waitpid(child, nil, WNOHANG), -1)
      XCTAssertEqual(errno, ECHILD)
      try CLIProcess.child(
        url: URL(fileURLWithPath: "/bin/cat"), args: [], root: root, terminal: false, seconds: 1
      ) { fd, deadline in
        try deadline.write(Data([65]), to: fd)
        XCTAssertTrue(try deadline.wait(fd, POLLIN))
        var byte: UInt8 = 0
        XCTAssertEqual(Darwin.read(fd, &byte, 1), 1)
        XCTAssertEqual(byte, 65)
      }
    }

    func testSwitchedAccountNeverCommitsUnconfirmedUsage() throws {
      let key = SymmetricKey(size: .bits256)
      let cache = root.appendingPathComponent("account")
      let counter = TokenCounter(cache: cache)
      for user in ["B", "A"] {
        try pair { client, peer in
          let deadline = Deadline(seconds: 1)
          let replies = [
            #"{"id":1,"result":{}}"#,
            #"{"id":3,"result":{"account":{"type":"chatgpt"},"userId":"A"}}"#,
            #"{"id":2,"result":{"summary":{"lifetimeTokens":11000000000}}}"#,
            #"{"id":4,"result":{"account":{"type":"chatgpt"},"userId":"\#(user)"}}"#,
          ]
          try deadline.write(Data((replies.joined(separator: "\n") + "\n").utf8), to: peer)
          var server = AccountUsage(fd: client, deadline: deadline)
          if user == "B" {
            XCTAssertThrowsError(
              try server.sample(
                root: root, key: key, counter: counter, elapsed: 100, preview: false))
            XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
          } else {
            let result = try server.sample(
              root: root, key: key, counter: counter, elapsed: 100, preview: false)
            XCTAssertEqual(result.counter.snapshot?.total, 11_000_000_000)
            XCTAssertEqual(result.scope.count, 64)
          }
        }
      }
    }
  }
#endif
