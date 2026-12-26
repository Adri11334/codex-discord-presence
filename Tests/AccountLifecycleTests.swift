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
      XCTAssertTrue(interrupted.summary.contains("localHeldSeconds=5"))
      try assertNoBadge(interrupted)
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
    func testCloudOnlyBadgeSurvivesAProbeThatTakesMultipleTicks() async throws {
      let total = 11_000_000_000
      let refreshStarted = DispatchSemaphore(value: 0)
      let finishRefresh = DispatchSemaphore(value: 0)
      let monitor = AccountMonitor(folder: root) { _, _, previous, time in
        let scope = time == 0 ? "A" : "B"
        if time > 0 {
          refreshStarted.signal()
          guard finishRefresh.wait(timeout: .now() + 3) == .success else {
            throw TokenCounter.Failure.timeout
          }
        }
        var next = previous
        try next.refresh(now: Int(Date().timeIntervalSince1970), elapsed: time, scope: scope) {
          time == 0 ? total : 110_000_000_000
        }
        return AccountUsage.Sample(counter: next, scope: scope, checked: time)
      }
      defer { finishRefresh.signal() }
      let runtime = try Runtime(
        root: root, folder: root, settings: Settings(showTokens: true, cloud: true),
        account: monitor,
        cloud: CloudReader { _, _ in CloudActivity(working: ["synthetic-cloud"]) },
        daemonRead: { _ in nil })
      try expectBadge("silver", on: runtime, elapsed: 0)
      for time in [25, 30, 35] {
        let tick = try runtime.read(elapsed: time, preview: false)
        XCTAssertTrue(tick.summary.contains("local=0 roots=0 children=0 cloud=1"))
        XCTAssertEqual(tick.card?.tokens, total)
      }
      XCTAssertEqual(refreshStarted.wait(timeout: .now() + 1), .success)
      finishRefresh.signal()
      try expectBadge("black", on: runtime, elapsed: 40)
      XCTAssertEqual(try runtime.read(elapsed: 45, preview: false).card?.tokens, 110_000_000_000)
    }

    func testHiddenProbeFailureDoesNotDelayNewVisibleIdentityCheck() throws {
      let key = SymmetricKey(size: .bits256)
      let total = 11_000_000_000
      let monitor = AccountMonitor(folder: root) { _, _, previous, time in
        guard time != 0 else { throw TokenCounter.Failure.timeout }
        var next = previous
        try next.refresh(now: 100, elapsed: time, scope: "A") { total }
        return AccountUsage.Sample(counter: next, scope: "A", checked: time)
      }
      XCTAssertEqual(monitor.poll(root: root, key: key, elapsed: 0, now: 100, visible: false), 0)
      XCTAssertEqual(monitor.poll(root: root, key: key, elapsed: 5, now: 105, visible: true), 0)
      let deadline = Deadline(seconds: 3)
      var badge = 0
      while badge == 0 && !deadline.expired {
        badge = monitor.poll(root: root, key: key, elapsed: 5, now: 105, visible: true)
        if badge == 0 { Thread.sleep(forTimeInterval: 0.005) }
      }
      XCTAssertEqual(badge, total)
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
    func testUsageRenewsBeforeCacheExpiryWithoutExtendingFreshnessOrShorteningRetry() throws {
      let key = SymmetricKey(size: .bits256)
      let start = 100
      let renewal = start + TokenCounter.lifetimeSeconds - 30
      func sample(
        _ counter: TokenCounter, at time: Int, usageReply: String
      ) throws -> AccountUsage.Sample {
        var result: AccountUsage.Sample?
        try pair { client, peer in
          let deadline = Deadline(seconds: 1)
          let replies = [
            #"{"id":1,"result":{}}"#,
            #"{"id":3,"result":{"account":{"type":"chatgpt"},"userId":"A"}}"#,
            usageReply,
            #"{"id":4,"result":{"account":{"type":"chatgpt"},"userId":"A"}}"#,
          ]
          try deadline.write(Data((replies.joined(separator: "\n") + "\n").utf8), to: peer)
          var server = AccountUsage(fd: client, deadline: deadline)
          result = try server.sample(
            root: root, key: key, counter: counter, elapsed: time, preview: false)
        }
        return try XCTUnwrap(result)
      }
      let counter = TokenCounter(cache: root.appendingPathComponent("account"))
      let first = try sample(
        counter, at: start,
        usageReply: #"{"id":2,"result":{"summary":{"lifetimeTokens":11000000000}}}"#)
      let fetchedAt = try XCTUnwrap(first.counter.snapshot?.fetchedAt)
      let expiresAt = fetchedAt + TokenCounter.lifetimeSeconds
      XCTAssertFalse(first.counter.due(at: renewal - 1))
      XCTAssertTrue(first.counter.due(at: renewal))
      XCTAssertNil(first.counter.verifiedTotal(for: first.scope, now: expiresAt))
      let failed = try sample(
        first.counter, at: renewal, usageReply: #"{"id":2,"error":{"code":-32603}}"#)
      XCTAssertEqual(failed.counter.snapshot, first.counter.snapshot)
      XCTAssertFalse(failed.counter.due(at: renewal + 59))
      XCTAssertTrue(failed.counter.due(at: renewal + 60))
      let fresh = try sample(
        first.counter, at: renewal,
        usageReply: #"{"id":2,"result":{"summary":{"lifetimeTokens":110000000000}}}"#)
      XCTAssertEqual(fresh.counter.snapshot?.total, 110_000_000_000)
      XCTAssertFalse(fresh.counter.due(at: renewal + TokenCounter.lifetimeSeconds - 31))
    }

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
