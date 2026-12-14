#if os(macOS)
  import CryptoKit
  import Foundation
  import XCTest
  import os
  @testable import CodexPresence

  extension ReaderRecoveryTests {
    @MainActor
    private func liveReader(_ calls: OSAllocatedUnfairLock<Int>) throws -> Runtime {
      seed(state, "UPDATE threads SET updated_at=unixepoch()")
      let monitor = AccountMonitor(folder: root) { _, _, previous, time in
        let count = calls.withLock { n in
          n += 1
          return n
        }
        let scope = count == 1 ? "A" : "B"
        var next = previous
        try next.refresh(now: Int(Date().timeIntervalSince1970), elapsed: time, scope: scope) {
          count == 1 ? 11_000_000_000 : 110_000_000_000
        }
        return AccountUsage.Sample(counter: next, scope: scope, checked: time)
      }
      return try Runtime(
        root: root, folder: root, settings: Settings(showTokens: true, cloud: false),
        account: monitor)
    }

    @MainActor
    private func expectBadge(_ badge: String, on runtime: Runtime, elapsed: Int) throws {
      let limit = Deadline(seconds: 3)
      while !limit.expired {
        let card = try runtime.read(elapsed: elapsed, preview: false).card
        if let assets = card?.payload["assets"] as? [String: String], assets["small_image"] == badge
        {
          XCTAssertNotNil(assets["small_text"])
          return
        }
        Thread.sleep(forTimeInterval: 0.005)
      }
      XCTFail("No confirmed badge after the new account check")
    }

    private func assertNoBadge(_ preview: CodexPresence.Preview) throws {
      let assets = try XCTUnwrap(preview.card?.payload["assets"] as? [String: String])
      XCTAssertNil(assets["small_text"])
      XCTAssertNil(assets["small_image"])
    }

    @MainActor
    func testCardFollowingPartialReadRequiresNewIdentity() async throws {
      let calls = OSAllocatedUnfairLock(initialState: 0)
      let runtime = try liveReader(calls)
      try assertNoBadge(runtime.read(elapsed: 0, preview: false))
      try expectBadge("silver", on: runtime, elapsed: 1)
      runtime.db.cycleBudget = 0
      let interrupted = try runtime.read(elapsed: 6, preview: false)
      XCTAssertTrue(interrupted.partial)
      XCTAssertNil(interrupted.card)
      XCTAssertEqual(calls.withLock { $0 }, 1)
      runtime.db.cycleBudget = 2
      try assertNoBadge(runtime.read(elapsed: 11, preview: false))
      try expectBadge("black", on: runtime, elapsed: 16)
      XCTAssertEqual(calls.withLock { $0 }, 2)
    }

    @MainActor
    func testCardFollowingDatabaseErrorRequiresNewIdentity() async throws {
      let runtime = try liveReader(OSAllocatedUnfairLock(initialState: 0))
      try assertNoBadge(runtime.read(elapsed: 0, preview: false))
      try expectBadge("silver", on: runtime, elapsed: 1)
      runtime.db.afterSelection = { throw DatabaseError.unavailable }
      XCTAssertThrowsError(try runtime.read(elapsed: 6, preview: false))
      runtime.db.afterSelection = nil
      try assertNoBadge(runtime.read(elapsed: 11, preview: false))
      try expectBadge("black", on: runtime, elapsed: 16)
    }

    @MainActor
    func testInterruptedProbeCannotAuthorizeNextCardEvenInSameSecond() async throws {
      let calls = OSAllocatedUnfairLock(initialState: 0)
      let runtime = try liveReader(calls)
      try assertNoBadge(runtime.read(elapsed: 0, preview: false))
      runtime.interrupt()
      try assertNoBadge(runtime.read(elapsed: 0, preview: false))
      try expectBadge("black", on: runtime, elapsed: 0)
      XCTAssertEqual(calls.withLock { $0 }, 2)
    }

    @MainActor
    func testRevalidationAfterSleepHidesOutdatedProof() async throws {
      let calls = OSAllocatedUnfairLock(initialState: 0)
      let runtime = try liveReader(calls)
      try assertNoBadge(runtime.read(elapsed: 0, preview: false))
      try expectBadge("silver", on: runtime, elapsed: 1)
      try assertNoBadge(runtime.read(elapsed: 5000, preview: false))
      try expectBadge("black", on: runtime, elapsed: 5001)
      XCTAssertEqual(calls.withLock { $0 }, 2)
    }

    @MainActor
    func testOptOutMakesNoAccountCalls() async throws {
      seed(state, "UPDATE threads SET updated_at=unixepoch()")
      let monitor = AccountMonitor(folder: root) { _, _, _, _ in
        XCTFail("Disabled account probe was started")
        throw TokenCounter.Failure.unavailable
      }
      let runtime = try Runtime(
        root: root, folder: root, settings: Settings(showTokens: false, cloud: false),
        account: monitor)
      try assertNoBadge(runtime.read(elapsed: 0, preview: false))
      try assertNoBadge(runtime.read(elapsed: 21601, preview: false))
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: root.appendingPathComponent("private-key").path))
    }
  }

  extension TransportTests {
    func testRPCMethodAndParameterErrorsAreNotRetriedLikeTimeouts() throws {
      for code in [-32601, -32602, -32603] {
        try pair { client, peer in
          let deadline = Deadline(seconds: 1)
          let error = #"{"id":2,"error":{"code":\#(code),"message":"unavailable"}}"#
          try deadline.write(Data((error + "\n").utf8), to: peer)
          var server = AccountUsage(fd: client, deadline: deadline)
          XCTAssertThrowsError(try server.request(2, "account/usage/read", [:])) {
            XCTAssertEqual(
              $0 as? TokenCounter.Failure, code == -32603 ? .invalidReply : .unsupported)
          }
        }
      }
    }
  }
#endif
