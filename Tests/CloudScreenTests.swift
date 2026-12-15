import Foundation
import XCTest

@testable import CodexPresence

final class CloudScreenTests: XCTestCase {
  private let first = "\u{1B}[3;5H☁️ A\u{1B}[4;3HWorking"
  private let second = "\u{1B}[8;5H☁️ B\u{1B}[9;3HWorking"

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
