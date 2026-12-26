#if os(macOS)
  import Darwin
  import Foundation
  import XCTest
  import os

  @testable import CodexPresence

  private final class TestConnection: ActivityConnection {
    let acknowledged = "detailsConfirmed=true"
    var disconnect = false
    var sends = [Bool]()
    func set(_ presence: Presence?, deadline: Deadline) throws {
      if disconnect { throw RPCError.disconnected }
      sends.append(presence != nil)
    }
  }

  extension ReaderRecoveryTests {
    @MainActor
    func testRealCycleSeparatesDiskFailureClientLossAndPartialRead() async throws {
      seed(state, "UPDATE threads SET updated_at=unixepoch()")
      let settings = Settings(showTokens: false, cloud: false, idleSeconds: 0)
      let runtime = try Runtime(root: root, folder: root, settings: settings)
      let channel = TestConnection()
      var attempts = 0
      var full = true
      var reports = 0
      var statuses = [String]()
      let status = StatusWriter(
        folder: root,
        save: { data, _ in
          if full { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) }
          statuses.append(String(decoding: data, as: UTF8.self))
        }, report: { _ in reports += 1 })
      let publication = Publication { _, _ in
        attempts += 1
        return channel
      }
      var cycle = ServiceCycle(folder: root, status: status, publication: publication) { _ in
        runtime
      }
      XCTAssertEqual(cycle.tick(elapsed: 0), 5)
      XCTAssertEqual(cycle.tick(elapsed: 5), 5)
      XCTAssertEqual(reports, 1)
      XCTAssertTrue(statuses.isEmpty)
      full = false
      XCTAssertEqual(cycle.tick(elapsed: 10), 5)
      XCTAssertTrue(try XCTUnwrap(statuses.last).contains("detailsConfirmed=true"))
      XCTAssertEqual(attempts, 1)
      XCTAssertEqual(channel.sends, [true])
      channel.disconnect = true
      XCTAssertEqual(cycle.tick(elapsed: 45), 5)
      XCTAssertTrue(try XCTUnwrap(statuses.last).contains("retrying discord-disconnected"))
      XCTAssertEqual(cycle.tick(elapsed: 50), 10)
      channel.disconnect = false
      XCTAssertEqual(cycle.tick(elapsed: 60), 5)
      XCTAssertEqual(attempts, 3)
      XCTAssertEqual(channel.sends, [true, true])
      runtime.db.cycleBudget = 0
      XCTAssertEqual(cycle.tick(elapsed: 65), 5)
      XCTAssertTrue(try XCTUnwrap(statuses.last).contains("partial local-budget"))
      XCTAssertTrue(try XCTUnwrap(statuses.last).contains("localHeldSeconds=5"))
      XCTAssertEqual(channel.sends, [true, true])
      runtime.db.cycleBudget = 2
      XCTAssertEqual(cycle.tick(elapsed: 70), 5)
      XCTAssertEqual(channel.sends.last, true)
      XCTAssertEqual(attempts, 3)
      runtime.db.cycleBudget = 0
      XCTAssertEqual(cycle.tick(elapsed: 86), 5)
      XCTAssertEqual(channel.sends.last, false)
      runtime.db.cycleBudget = 2
      XCTAssertEqual(cycle.tick(elapsed: 91), 5)
      XCTAssertEqual(channel.sends.last, true)
      XCTAssertEqual(attempts, 4)
      full = true
      XCTAssertEqual(cycle.tick(elapsed: 120), 5)
      XCTAssertEqual(reports, 1)
      XCTAssertEqual(cycle.tick(elapsed: 136), 5)
      XCTAssertEqual(reports, 2)
      XCTAssertEqual(attempts, 4)
      cycle.clear()
    }

    @MainActor
    func testInvalidConfigurationCannotReachClientBeforeRepair() async throws {
      seed(state, "UPDATE threads SET updated_at=unixepoch()")
      let file = root.appendingPathComponent("config.json")
      try PrivateFiles.save(Data(#"{"showToken":true}"#.utf8), to: file)
      let channel = TestConnection()
      var cycle = ServiceCycle(folder: root, publication: Publication { _, _ in channel }) { url in
        try Runtime(root: url, folder: url, settings: Settings.load(at: url))
      }
      XCTAssertEqual(cycle.tick(elapsed: 0), 60)
      XCTAssertTrue(channel.sends.isEmpty)
      try PrivateFiles.save(Data(#"{"showTokens":false,"cloud":false}"#.utf8), to: file)
      XCTAssertEqual(cycle.tick(elapsed: 60), 5)
      XCTAssertEqual(channel.sends, [true])
    }
  }

  extension ResilienceTests {
    func testFullDiskDoesNotTriggerRepeatUsageRequest() throws {
      let full = OSAllocatedUnfairLock(initialState: true)
      let path = directory.appendingPathComponent("counter")
      var counter = TokenCounter(cache: path) { bytes, url in
        if full.withLock({ $0 }) { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) }
        try PrivateFiles.save(bytes, to: url)
      }
      try counter.refresh(now: 10, scope: "A") { 11_000_000_000 }
      XCTAssertTrue(counter.pendingSave)
      XCTAssertNil(try PrivateFiles.read(path))
      XCTAssertEqual(counter.verifiedTotal(for: "A", now: 11), 11_000_000_000)
      full.withLock { $0 = false }
      try counter.refresh(now: 12, scope: "A") {
        XCTFail("The confirmed value should be reused")
        return 0
      }
      XCTAssertFalse(counter.pendingSave)
      XCTAssertNotNil(try PrivateFiles.read(path))
    }
  }

  extension TransportTests {
    func testStopInterruptsAWaitingChildAndRefusesNewProbes() throws {
      for terminal in [false, true] {
        let slots = ChildSlots(capacity: 1)
        var owned: pid_t = -1
        let started = Deadline.time
        XCTAssertThrowsError(
          try CLIProcess.launch(
            url: URL(fileURLWithPath: "/bin/sleep"), args: ["10"], root: root,
            terminal: terminal, seconds: 8, slots: slots, validate: CLIProcess.testProgram,
            didLaunch: { child in
              owned = child
              DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { slots.requestStop() }
            }
          ) { fd, errors, deadline in
            if terminal {
              _ = try CloudReader.screen(fd: fd, diagnostics: errors, deadline: deadline)
            } else {
              _ = try deadline.wait(fd, POLLIN)
            }
          })
        XCTAssertGreaterThan(owned, 0)
        XCTAssertLessThan(Deadline.time - started, 2)
        XCTAssertTrue(slots.stopping)
        XCTAssertFalse(slots.reserve())
        XCTAssertEqual(slots.active, 0)
        XCTAssertEqual(waitpid(owned, nil, WNOHANG), -1)
        XCTAssertEqual(errno, ECHILD)
      }
    }

    func testReservedSlotSurvivesUntilAsynchronousReap() throws {
      let slots = ChildSlots(capacity: 1)
      let ready = OSAllocatedUnfairLock(initialState: false)
      XCTAssertTrue(slots.reserve())
      slots.reapWhenReady { ready.withLock { $0 } }
      XCTAssertThrowsError(
        try CLIProcess.launch(
          url: root, args: [], root: root, terminal: false, seconds: 1, slots: slots,
          validate: { _ in
            XCTFail("No capacity for another child")
            return false
          }
        ) { _, _, _ in XCTFail("Unexpected launch") }
      ) { XCTAssertEqual($0 as? CLIProcess.Failure, .busy) }
      XCTAssertEqual(slots.active, 1)
      ready.withLock { $0 = true }
      let deadline = Deadline(seconds: 3)
      while !deadline.expired && slots.active > 0 { usleep(10000) }
      XCTAssertEqual(slots.active, 0)
      XCTAssertTrue(slots.reserve())
      slots.release()
    }

    func testValidationAndSpawnShareABudgetAndReleaseSlots() throws {
      let slots = ChildSlots(capacity: 1)
      let missing = root.appendingPathComponent("missing")
      XCTAssertFalse(ClientTrust.validCLI(missing))
      for step in 0...2 {
        XCTAssertThrowsError(
          try CLIProcess.launch(
            url: missing, args: [], root: root, terminal: true,
            seconds: step == 1 ? 0.02 : 2, slots: slots,
            validate: { _ in
              if step == 1 { usleep(50000) }
              return step != 0
            }
          ) { _, _, _ in XCTFail("Unexpected launch") }
        ) { error in
          switch step {
          case 0: XCTAssertEqual(error as? CLIProcess.Failure, .invalidBinary)
          case 1:
            guard case RPCError.timeout = error else { return XCTFail("Late validation") }
          default: XCTAssertEqual(error as? CLIProcess.Failure, .launch)
          }
        }
        XCTAssertEqual(slots.active, 0)
      }
    }

    func testActualChildReceivesOnlyExpectedEnvironment() throws {
      for terminal in [false, true] {
        let expected = CLIProcess.environment(root: root, terminal: terminal)
        try CLIProcess.launch(
          url: URL(fileURLWithPath: "/usr/bin/env"), args: [], root: root,
          terminal: terminal, seconds: 3, validate: CLIProcess.testProgram
        ) { fd, errors, deadline in
          XCTAssertEqual(errors != nil, terminal)
          var bytes = Data()
          var block = [UInt8](repeating: 0, count: 8192)
          while !deadline.expired, bytes.count < 8192 {
            let ready = try deadline.readable([fd], slice: 500)
            if ready.isEmpty { continue }
            let count = Darwin.read(fd, &block, block.count)
            guard count > 0 else { break }
            bytes.append(contentsOf: block.prefix(count))
          }
          let lines = String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline)
          var values = [String: String]()
          for line in lines {
            let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { return XCTFail("Unexpected environment format") }
            values[String(pair[0])] = String(pair[1])
          }
          // Keep the environment out of failure messages.
          XCTAssertTrue(values == expected)
        }
      }
    }

    func testIndependentTerminalChannelsAndFastExit() throws {
      let paint = #"printf '\033[3;5H☁️ A\033[4;3HWorking'"#
      let diagnostic = #"printf 'Working\nNo cloud agents\n'"#
      for command in ["\(diagnostic) >&2; \(paint)", "\(diagnostic); \(paint) >&2"] {
        let labels = try CLIProcess.launch(
          url: URL(fileURLWithPath: "/bin/sh"), args: ["-c", command], root: root,
          terminal: true, seconds: 3, validate: CLIProcess.testProgram
        ) { fd, errors, deadline in
          try CloudReader.screen(fd: fd, diagnostics: errors, deadline: deadline)
        }
        XCTAssertEqual(labels, ["A"])
      }
    }

    func testPartialPrimaryCannotJoinAnotherChannel() throws {
      try pair { client, peer in
        try pair { second, producer in
          let deadline = Deadline(seconds: 1)
          try deadline.write(Data("\u{1B}[3;5H☁️ A\u{1B}[4;3HWork".utf8), to: peer)
          try deadline.write(Data("ing\u{1B}[4;3HWorking".utf8), to: producer)
          shutdown(peer, SHUT_WR)
          shutdown(producer, SHUT_WR)
          XCTAssertThrowsError(
            try CloudReader.screen(fd: client, diagnostics: second, deadline: deadline))
        }
      }
    }

    func testWakeDuringPollCannotAcceptALateResponse() throws {
      try pair { client, peer in
        let simulated = OSAllocatedUnfairLock(initialState: 0)
        let deadline = Deadline(seconds: 4) {
          simulated.withLock { step in
            step += 1
            return step < 4 ? 1 : 3600
          }
        }
        try Deadline(seconds: 1).write(Data([65]), to: peer)
        XCTAssertThrowsError(try deadline.wait(client, POLLIN)) { error in
          guard case RPCError.timeout = error else { return XCTFail("Expected timeout") }
        }
        XCTAssertTrue(deadline.expired)
        XCTAssertTrue(deadline.slice(20).expired)
      }
    }
  }
#endif
