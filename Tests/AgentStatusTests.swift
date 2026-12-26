import Foundation
import XCTest

@testable import CodexPresence

final class AgentStatusTests: XCTestCase {
  private let root = Agent(
    model: "gpt-5.5", effort: "medium", action: "Researching", start: 10, updated: 30)
  private let child = Agent(
    model: "gpt-5.4", effort: "low", action: "Writing code", start: 12, updated: 31, child: true)
  private let cloud = Agent.cloud(start: 9, updated: 31)

  func testOrchestrationCountsAllVisibleWorkOnce() {
    var tracker = AgentTracker()
    func card(_ agents: [Agent]) -> Presence? {
      tracker.update(agents, settings: Settings(), now: 50, total: 0, resting: .ready)
    }
    XCTAssertEqual(card([cloud])?.details, "Working")
    XCTAssertEqual(card([cloud, cloud])?.details, "Orchestrating 2 agents")
    XCTAssertEqual(card([cloud, cloud])?.model, "Codex")
    XCTAssertEqual(card([cloud, cloud])?.payload["state"] as? String, "Codex")
    XCTAssertEqual(card([root, root])?.details, "Orchestrating 2 agents")
    XCTAssertEqual(card([root, child, child])?.details, "Orchestrating 3 agents")
    XCTAssertEqual(card([child, child])?.details, "Orchestrating 2 agents")
    XCTAssertEqual(card([root, root, child])?.details, "Orchestrating 3 agents")
    XCTAssertEqual(card([root, cloud])?.details, "Orchestrating 2 agents")
    let mixed = card([cloud, root, child, cloud, child])
    XCTAssertEqual(mixed?.details, "Orchestrating 5 agents")
    XCTAssertEqual(mixed?.start, 9)
    XCTAssertEqual(mixed?.model, root.label)
    XCTAssertEqual(mixed?.payload["state"] as? String, "GPT-5.5 · Medium")
    XCTAssertEqual(card([cloud, child])?.payload["state"] as? String, "GPT-5.4 · Low")
    XCTAssertEqual(card([cloud, child])?.details, "Orchestrating 2 agents")
    XCTAssertEqual(card([root])?.start, 10)
  }

  func testLocalAndCloudChildrenOnlyAppearInTheCombinedTotal() throws {
    var tracker = AgentTracker()
    let remoteChild = Agent.cloud(start: 11, updated: 31, child: true)
    let agents = [root, child, cloud, remoteChild]
    let card = try XCTUnwrap(tracker.update(agents, settings: Settings(), now: 50, total: 0))
    XCTAssertEqual(card.payload["details"] as? String, "Orchestrating 4 agents")
    XCTAssertEqual(card.payload["state"] as? String, "GPT-5.5 · Medium")
    let data = try JSONSerialization.data(withJSONObject: card.payload)
    XCTAssertFalse(String(decoding: data, as: UTF8.self).lowercased().contains("subagent"))
    let remote = tracker.update([cloud, remoteChild], settings: Settings(), now: 51, total: 0)
    XCTAssertEqual(remote?.payload["details"] as? String, "Orchestrating 2 agents")
    XCTAssertEqual(remote?.payload["state"] as? String, "Codex")
  }

  func testDiscordDetailsFollowTheActiveCountAcrossTransitions() {
    var tracker = AgentTracker()
    func details(_ agents: [Agent], at now: Int) -> String? {
      tracker.update(agents, settings: Settings(), now: now, total: 0, resting: .ready)?
        .payload["details"] as? String
    }
    XCTAssertNil(details([], at: 31))
    XCTAssertEqual(details([child], at: 32), "Writing code")
    XCTAssertEqual(details([root, child, cloud, cloud], at: 33), "Orchestrating 4 agents")
    XCTAssertEqual(details([cloud, cloud, child, root], at: 34), "Orchestrating 4 agents")
    XCTAssertEqual(details([cloud, cloud], at: 35), "Orchestrating 2 agents")
    XCTAssertEqual(details([cloud], at: 36), "Working")
    XCTAssertEqual(details([], at: 37), "Ready")
  }

  func testOnlyVerifiedWaitingCanSelectAwaitingInput() {
    let states: [(CloudActivity?, Bool, String)] = [
      (nil, false, "Activity unavailable"),
      (CloudActivity(waiting: 1), true, "Activity unavailable"),
      (CloudActivity(unknown: 1), false, "Activity unavailable"),
      (CloudActivity(waiting: 1), false, "Awaiting input"),
      (CloudActivity(inactive: 1), false, "Inactive"),
      (CloudActivity(errors: 1), false, "Activity paused"),
      (CloudActivity(ready: 1), false, "Ready"),
      (CloudActivity(), false, "Ready"),
    ]
    for (sample, degraded, expected) in states {
      var tracker = AgentTracker()
      let state = RestingState(overview: sample, degraded: degraded)
      let settings = Settings(idleSeconds: 30)
      func card(_ agents: [Agent], now: Int) -> Presence? {
        tracker.update(agents, settings: settings, now: now, total: 0, resting: state)
      }
      XCTAssertNil(card([], now: 31))
      XCTAssertEqual(card([root], now: 32)?.details, "Researching")
      XCTAssertEqual(card([cloud, cloud], now: 33)?.details, "Orchestrating 2 agents")
      XCTAssertEqual(card([], now: 34)?.details, expected)
      XCTAssertEqual(card([], now: 35)?.start, 9)
      XCTAssertNil(card([], now: 64))
    }
  }
}

#if os(macOS)
  import CryptoKit

  extension ReaderRecoveryTests {
    @MainActor
    func testDamagedMandatoryDatabaseDoesNotHideVerifiedCloudWork() async throws {
      seed(history, "ALTER TABLE thread_turns RENAME COLUMN status TO unrelated")
      let runtime = try Runtime(
        root: root, folder: root, settings: Settings(showTokens: false, cloud: true),
        cloud: CloudReader { _, _ in CloudActivity(working: ["synthetic-a", "synthetic-b"]) })
      seed(state, "UPDATE threads SET updated_at=unixepoch()")
      let cloud = try runtime.read(elapsed: 0, preview: true)
      XCTAssertTrue(cloud.partial)
      XCTAssertTrue(cloud.summary.contains("local=unavailable"))
      XCTAssertEqual(cloud.card?.details, "Orchestrating 2 agents")
      XCTAssertEqual(cloud.card?.tokens, 0)
      let local = try Runtime(root: root, folder: root, settings: Settings(cloud: false))
      XCTAssertThrowsError(try local.read(elapsed: 0, preview: true))
      seed(history, "ALTER TABLE thread_turns RENAME COLUMN unrelated TO status")
      let recovered = try runtime.read(elapsed: 5, preview: true)
      XCTAssertFalse(recovered.partial)
      XCTAssertEqual(recovered.card?.details, "Orchestrating 3 agents")
    }

    @MainActor
    func testUnusableGoalsDoNotMaskACloudRequestOrLeakAPreviousLocalModel() async throws {
      seed(goals, "CREATE TABLE previous(x)")
      seed(state, "UPDATE threads SET updated_at=unixepoch(),model='gpt-5.5'")
      let runtime = try Runtime(
        root: root, folder: root,
        settings: Settings(showTokens: false, cloud: true, idleSeconds: 30),
        cloud: CloudReader { _, _ in CloudActivity(waiting: 1) })
      XCTAssertEqual(try runtime.read(elapsed: 0, preview: true).card?.model, "GPT-5.5")
      seed(history, "UPDATE thread_turns SET status='completed'")
      let waiting = try runtime.read(elapsed: 5, preview: true)
      XCTAssertFalse(waiting.working)
      XCTAssertEqual(waiting.card?.details, "Awaiting input")
      XCTAssertEqual(waiting.card?.model, "Codex")
      XCTAssertEqual(waiting.card?.payload["state"] as? String, "Codex")
      XCTAssertTrue(waiting.summary.contains("optional-db"))
    }

    @MainActor
    func testMixedPreviewAndPartialLocalReadRetainOnlyProvenWork() async throws {
      seed(state, "UPDATE threads SET updated_at=unixepoch()")
      let settings = Settings(showTokens: false, cloud: true)
      let runtime = try Runtime(
        root: root, folder: root, settings: settings,
        cloud: CloudReader { _, _ in
          CloudActivity(working: ["synthetic-a", "synthetic-b"], waiting: 1, errors: 2)
        })
      let mixed = try runtime.read(elapsed: 0, preview: true)
      XCTAssertEqual(mixed.card?.details, "Orchestrating 3 agents")
      XCTAssertTrue(mixed.summary.contains("active=3 "))
      XCTAssertTrue(mixed.working)
      XCTAssertFalse(mixed.partial)
      XCTAssertTrue(mixed.summary.contains("local=1 roots=1 children=0 cloud=2"))
      XCTAssertTrue(mixed.summary.contains("cloudChildren=unknown cloudWaiting=1 cloudErrors=2"))
      XCTAssertFalse(mixed.summary.contains("synthetic"))
      XCTAssertFalse(try String(decoding: mixed.packet, as: UTF8.self).contains("synthetic"))

      runtime.db.cycleBudget = 0
      let cloud = try runtime.read(elapsed: 5, preview: true)
      XCTAssertTrue(cloud.partial)
      XCTAssertTrue(cloud.working)
      XCTAssertTrue(cloud.summary.contains("local=unavailable"))
      XCTAssertEqual(cloud.card?.details, "Orchestrating 2 agents")
      XCTAssertEqual(cloud.card?.model, "Codex")
      XCTAssertEqual(cloud.card?.payload["state"] as? String, "Codex")
      XCTAssertEqual(cloud.card?.tokens, 0)
    }

    @MainActor
    func testCloudOptOutNeverStartsProbeOrReportsACloudChildEstimate() async throws {
      seed(state, "UPDATE threads SET updated_at=unixepoch()")
      let runtime = try Runtime(
        root: root, folder: root, settings: Settings(showTokens: false, cloud: false),
        cloud: CloudReader { _, _ in
          XCTFail("Cloud probe invoked during opt-out")
          throw TokenCounter.Failure.unavailable
        })
      let local = try runtime.read(elapsed: 0, preview: true)
      XCTAssertTrue(local.working)
      XCTAssertEqual(local.card?.details, "Thinking")
      XCTAssertFalse(local.summary.contains("cloudChildren"))
      XCTAssertFalse(local.summary.contains("cloud-offline"))
      XCTAssertEqual(try runtime.read(elapsed: 5, preview: false).card?.details, "Thinking")
    }

    @MainActor
    func testUnavailableCloudAfterWorkIsNeverPresentedAsWaiting() async throws {
      seed(state, "UPDATE threads SET updated_at=unixepoch()")
      let runtime = try Runtime(
        root: root, folder: root,
        settings: Settings(showTokens: false, cloud: true, idleSeconds: 30),
        cloud: CloudReader { _, _ in throw TokenCounter.Failure.timeout })
      let active = try runtime.read(elapsed: 0, preview: true)
      XCTAssertTrue(active.working)
      XCTAssertEqual(active.card?.details, "Thinking")
      seed(history, "UPDATE thread_turns SET status='completed'")
      let unknown = try runtime.read(elapsed: 5, preview: true)
      XCTAssertFalse(unknown.working)
      XCTAssertEqual(unknown.card?.details, "Activity unavailable")
      XCTAssertTrue(unknown.summary.contains("activity=unavailable"))
      XCTAssertTrue(unknown.summary.contains("cloud=unavailable"))
      XCTAssertNil(try runtime.read(elapsed: 31, preview: true).card)
    }
  }
#endif
