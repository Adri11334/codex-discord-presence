import Foundation
import XCTest

@testable import CodexPresence

final class CloudScreenTests: XCTestCase {
  private let first = "\u{1B}[3;5H☁️ A\u{1B}[4;3HWorking"
  private let second = "\u{1B}[8;5H☁️ B\u{1B}[9;3HWorking"

  func testOverviewStatesAndDecoratedBranches() throws {
    let rows = ["Needs input", "Ready", "Inactive", "Error", "Working"].enumerated().map {
      "\u{1B}[\($0.offset * 3 + 1);7H☁️ R\($0.offset)"
        + "\u{1B}[\($0.offset * 3 + 2);3H\($0.element)\u{1B}[2m · Working\u{1B}[0m"
    }
    let overview = try XCTUnwrap(CloudPolicy.overview(Data(rows.joined().utf8)))
    XCTAssertEqual(
      overview, CloudActivity(working: ["R4"], waiting: 1, ready: 1, inactive: 1, errors: 1))
    for row in rows.dropLast() { XCTAssertEqual(CloudRows.visible(row), []) }
    let redraw = rows.joined() + "\u{1B}[14;3HNeeds \u{1B}[1minput"
    XCTAssertEqual(CloudRows.overview(redraw)?.waiting, 2)
    XCTAssertEqual(CloudRows.visible(redraw), [])
  }

  func testPartialAndOpeningDoNotCreateIdleOrExtendOldObservation() throws {
    let row = "\u{1B}[8;5H☁️ B\u{1B}[9;3H"
    for status in ["Opening…", "Opening… · work", "Needs inp", "Err", "Inac", "Other"] {
      let sample = try XCTUnwrap(CloudRows.overview(row + status))
      XCTAssertTrue(sample.partial)
      XCTAssertNil(sample.labels)
      var snapshot = CloudSnapshot()
      snapshot.accept(CloudActivity(working: ["A"]), now: 0)
      snapshot.accept(sample, now: 130)
      XCTAssertEqual(snapshot.current(now: 150), ["A"])
      XCTAssertNil(snapshot.current(now: 151))
      let positive = try XCTUnwrap(CloudRows.overview(first + row + status))
      XCTAssertTrue(positive.partial)
      XCTAssertEqual(positive.working, ["A"])
      snapshot.accept(positive, now: 160)
      XCTAssertEqual(snapshot.current(now: 161), ["A"])
      snapshot.accept(CloudActivity(waiting: 1), now: 165)
      XCTAssertEqual(snapshot.current(now: 165), [])
      XCTAssertEqual(snapshot.activity(now: 315)?.waiting, 1)
      XCTAssertNil(snapshot.activity(now: 316))
    }
  }

  func testArbitraryLabelAndBranchContentsCannotCreateCloudRows() {
    XCTAssertNil(CloudRows.visible("\u{1B}[3;5H● Local ☁️ X\u{1B}[4;3HWorking"))
    XCTAssertNil(CloudRows.visible("\u{1B}[3;9H☁️ X\u{1B}[4;3HWorking"))
    XCTAssertNil(CloudRows.visible("\u{1B}[3;9HNo cloud sessions"))
    XCTAssertEqual(CloudRows.visible(first + " · fix/☁️"), ["A"])
    let title = "\u{1B}[3;7H☁️\u{1B}[3;9H☁️ X\u{1B}[4;3HWorking"
    XCTAssertEqual(CloudRows.visible(title), ["☁️ X"])
    let row = "\u{1B}[3;5H● ☁️ X\u{1B}[4;3HWorking"
    XCTAssertEqual(CloudRows.visible(row), ["X"])
  }

  func testCloudStatusDetailsPreserveBothActiveRows() {
    let screen = first + " · work" + second
    XCTAssertEqual(CloudPolicy.labels(Data(screen.utf8)), ["A", "B"])
    let styled = first + "\u{1B}[2m · other\u{1B}[0m" + second
    XCTAssertEqual(CloudPolicy.labels(Data(styled.utf8)), ["A", "B"])
    XCTAssertEqual(CloudRows.visible(screen + "\u{1B}[4;3HReady · work"), ["B"])
    for state in ["Ready", "Waiting", "Done", "Failed", "Stopped"] {
      XCTAssertEqual(CloudRows.visible(first + "\u{1B}[4;3H" + state + " · Working"), [])
    }
  }

  func testLatePanelBordersAreSeparateFromLabelsAndStates() {
    func row(_ n: Int, _ name: String, _ state: String, styled: Bool) -> String {
      let padded = state.padding(toLength: 32, withPad: " ", startingAt: 0)
      let border = styled ? "\u{1B}[2m│" : "│"
      return "\u{1B}[\(n);7H☁️\u{1B}[\(n);9H \(name)\u{1B}[\(n);37H\(border)"
        + "\u{1B}[\(n + 1);3H\(padded)\u{1B}[\(n + 1);37H\(border)"
    }
    let active =
      row(6, "A", "Working · example", styled: true)
      + row(10, "B", "Working", styled: false)
    let idle = row(12, "C", "Ready", styled: false)
    XCTAssertEqual(CloudPolicy.labels(Data((active + idle).utf8)), ["A", "B"])
    XCTAssertEqual(CloudRows.visible(idle), [])
    XCTAssertEqual(CloudRows.visible(row(6, "A│B", "Working", styled: true)), ["A│B"])
    XCTAssertNil(CloudRows.visible(row(6, "A", "Work", styled: true)))
    XCTAssertNil(CloudRows.visible(first + "\u{1B}[4;37Hother"))
    XCTAssertNil(CloudRows.visible(first + "\u{1B}[4;3H│"))
  }

  func testUnknownStateCannotMaskWorkOrConfirmAnEmptyOverview() {
    let unknown = "\u{1B}[8;5H☁️ B\u{1B}[9;3H"
    for state in ["Paused", "WorkingElsewhere", "Not Working", "Working now", "Paused · Working"] {
      let row = unknown + state
      XCTAssertNil(CloudRows.visible(row))
      XCTAssertEqual(CloudRows.visible(first + row), ["A"])
      XCTAssertEqual(CloudRows.visible(row + first), ["A"])
      XCTAssertNil(CloudRows.visible(first + "\u{1B}[4;3HReady" + row))
    }
  }

  func testTruncatedStatesDoNotReplaceLastCompleteSnapshot() {
    for partial in ["", "Work", "Working ·", "Working ·  ", "Rea"] {
      let screen = first + "\u{1B}[8;5H☁️ B\u{1B}[9;3H" + partial
      XCTAssertNil(CloudPolicy.labels(Data(screen.utf8)))
    }
    XCTAssertNil(CloudRows.visible(first + " · "))
    XCTAssertNil(CloudRows.visible(first + " · work\u{1B}[2J"))
  }

  func testLocalReplacementCannotRenewCloudWork() {
    let local = "\u{1B}[3;5H● Local\u{1B}[4;3HWorking"
    XCTAssertNil(CloudRows.visible(local))
    XCTAssertNil(CloudRows.visible(first + local))
    XCTAssertEqual(CloudRows.visible(first + second + local), ["B"])
    let sample = CloudPolicy.labels(Data((first + local).utf8))
    var cache = CloudSnapshot()
    cache.record(["A"], now: 0)
    cache.record(sample, now: 140)
    XCTAssertNil(cache.current(now: 151))
  }

  func testReplacementOrClearingAtTheIconColumn() {
    let cloud = "\u{1B}[3;5H○\u{1B}[3;7H☁️\u{1B}[3;9HAlpha\u{1B}[4;3HWorking"
    XCTAssertEqual(CloudRows.visible(cloud), ["Alpha"])
    for erase in ["[3;7H  ", "[3;5H\u{1B}[K", "[3;7H\u{1B}[2K", "[3;4H● Local"] {
      XCTAssertNil(CloudRows.visible(cloud + "\u{1B}" + erase))
    }
    XCTAssertNil(CloudRows.visible(cloud + "\u{1B}[3;9HBeta"))
    XCTAssertEqual(CloudRows.visible(cloud + "\u{1B}[3;9HBeta\u{1B}[4;3HWorking"), ["Beta"])
    XCTAssertNil(CloudRows.visible(cloud + "\u{1B}[4;3H"))
    XCTAssertNil(CloudRows.visible(cloud + "\u{1B}[4;3H\u{1B}[2K"))
  }

  func testPositionedFragmentsAndStyles() {
    let label = "\u{1B}[3;7H☁️\u{1B}[3;9HAl\u{1B}[3;11Hpha"
    XCTAssertEqual(CloudRows.visible(label + "\u{1B}[4;3HWork\u{1B}[4;7Hing"), ["Alpha"])
    XCTAssertEqual(CloudRows.visible(label + "\u{1B}[4;3HWork\u{1B}[2ming"), ["Alpha"])
    XCTAssertNil(CloudRows.visible(first + "\u{1B}[4;3HWork"))
    XCTAssertNil(CloudRows.visible(first + "\u{1B}[4;3HWork\u{1B}[4;9Hing"))
    XCTAssertNil(CloudRows.visible(first + "\u{1B}[4;3H\u{1B}[2m"))
    XCTAssertEqual(CloudRows.visible(first + "\u{1B}[4;3HReady"), [])
  }

  func testPartialControlSequenceOrUTF8DoesNotRenewAnOldFrame() {
    for suffix in ["\u{1B}", "\u{1B}[", "\u{1B}[3;", "\u{1B}[3;5"] {
      XCTAssertNil(CloudPolicy.labels(Data((first + suffix).utf8)))
    }
    XCTAssertNil(CloudPolicy.labels(Data(first.utf8) + Data([0xE2])))
    XCTAssertNil(CloudPolicy.labels(Data((first + "\u{1B}[2J").utf8)))
    XCTAssertEqual(CloudPolicy.labels(Data((first + "\u{1B}[2JNo cloud agents").utf8)), [])
  }

  func testInterleavedDiagnosticLinesDoNotBecomeLabelsOrActivity() {
    let stream = "Working\r\n\u{1B}[3;5H☁️ A\r\nnote\r\n\u{1B}[4;3HWorking\r\nnote\r\n"
    XCTAssertEqual(CloudPolicy.labels(Data(stream.utf8)), ["A"])
    XCTAssertNil(CloudPolicy.labels(Data("diagnostic: No cloud sessions".utf8)))
    XCTAssertNil(CloudRows.visible("\u{1B}[999;1H☁️ A\u{1B}[1000;3HWorking"))
    XCTAssertNil(CloudRows.visible("\u{1B}[3;999H☁️ A\u{1B}[4;3HWorking"))
  }
}

#if os(macOS)
  import CryptoKit

  extension TransportTests {
    private func cloudScreens(_ primary: String, _ secondary: String) throws -> CloudActivity {
      var result: CloudActivity?
      try pair { client, peer in
        try pair { second, producer in
          let deadline = Deadline(seconds: 2)
          try deadline.write(Data(primary.utf8), to: peer)
          try deadline.write(Data(secondary.utf8), to: producer)
          shutdown(peer, SHUT_WR)
          shutdown(producer, SHUT_WR)
          result = try CloudReader.overview(fd: client, diagnostics: second, deadline: deadline)
        }
      }
      return try XCTUnwrap(result)
    }

    func testEmptyPrimaryDiagnosticCannotOverridePositionedWorkingRows() throws {
      let active = "\u{1B}[3;5H☁️ A\u{1B}[4;3HWorking"
      XCTAssertEqual(try cloudScreens("No cloud agents\n", active), CloudActivity(working: ["A"]))
    }

    func testUnpositionedGlyphCannotHideASecondTerminal() throws {
      let rows = "\u{1B}[3;5H☁️ A\u{1B}[4;3HWorking\u{1B}[8;5H☁️ B\u{1B}[9;3HWorking"
      for main in [
        "note ☁️\n", "\u{1B}[3;9H☁️ title", "\u{1B}[3;5H● Local ☁️ X\u{1B}[4;3HWorking",
        "No cloud sessions\n\u{1B}[7;24Hbranch/☁️", rows + "\u{1B}[2J",
      ] {
        XCTAssertEqual(try cloudScreens(main, rows), CloudActivity(working: ["A", "B"]))
      }
    }

    func testIndependentCloudScreensCannotMergeOrEraseConfirmedRows() throws {
      let first = "\u{1B}[3;5H☁️ A\u{1B}[4;3H"
      let second = "\u{1B}[8;5H☁️ B\u{1B}[9;3HWorking"
      let empty = "\u{1B}[2mNo cloud agents\u{1B}[0m"
      XCTAssertEqual(try cloudScreens("note ☁️\n", empty), CloudActivity())
      XCTAssertEqual(try cloudScreens("note ☁️\n", first + "Needs input"), CloudActivity(waiting: 1))
      XCTAssertEqual(try cloudScreens(first + "Working", second), CloudActivity(working: ["A"]))
      XCTAssertEqual(try cloudScreens(first + "Needs input", second), CloudActivity(waiting: 1))
      XCTAssertEqual(try cloudScreens(first + "Ready", second), CloudActivity(ready: 1))
      XCTAssertEqual(try cloudScreens(first + "Work", second), CloudActivity(working: ["B"]))
      XCTAssertThrowsError(try cloudScreens(first + "Work", first + "Ready"))
      XCTAssertThrowsError(try cloudScreens(first + "Work", empty))
      XCTAssertThrowsError(try cloudScreens(first + "Working\u{1B}[", empty))
    }

    func testCloudTransportKeepsOnlyConfirmedRowsWhenOtherStatusIsOpening() throws {
      try pair { client, peer in
        let rows = "\u{1B}[3;5H☁️ A\u{1B}[4;3HWorking\u{1B}[8;5H☁️ B\u{1B}[9;3HOpening…"
        let deadline = Deadline(seconds: 2)
        try deadline.write(Data(rows.utf8), to: peer)
        shutdown(peer, SHUT_WR)
        let sample = try CloudReader.overview(fd: client, diagnostics: nil, deadline: deadline)
        XCTAssertEqual(sample, CloudActivity(working: ["A"], incomplete: 1))
      }
    }

    func testCloudDatesDoNotFollowTheSameLabelAcrossRoots() throws {
      let key = SymmetricKey(size: .bits256)
      let a = CloudReader.identifiers(["A", ""], root: root, key: key)
      let b = CloudReader.identifiers(["A"], root: root.appendingPathComponent("two"), key: key)
      XCTAssertNotEqual(a.first, b.first)
      XCTAssertEqual(a.last, "")
      XCTAssertEqual(a.first?.utf8.count, 64)
      var starts = try CloudStarts(path: root.appendingPathComponent("cloud"))
      XCTAssertEqual(try starts.resolve(a, now: 1, save: true), [1, 1])
      XCTAssertEqual(try starts.resolve(b, now: 2, save: true), [2])
      XCTAssertEqual(try starts.resolve(a, now: 3, save: false), [1, 3])
    }
  }
#endif
