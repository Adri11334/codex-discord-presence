#if os(macOS)
  import Foundation

  /// Back off on an unchanged, unusable schema. A repaired database or WAL wakes it immediately.
  final class OptionalSources {
    struct Generation: Equatable {
      let file: DB.Stamp?
      let wal: DB.Stamp?
      init(_ url: URL) {
        file = DB.Stamp(url.path)
        wal = DB.Stamp(url.path + "-wal")
      }
    }

    struct Sample {
      let url: URL
      let initial: Generation
      var connection: DB?
      var version: String?
      var rows = [[String]]()
      var failed = false
      var truncated = false
      var deferred = false

      mutating func current() -> Bool {
        guard let connection else { return Generation(url) == initial }
        do {
          return try connection.within(0.15) { try connection.version() == version }
        } catch {
          rows.removeAll()
          failed = true
          self.connection = nil
          return false
        }
      }
    }

    private struct Pause {
      let initial: Generation
      let resume: TimeInterval
      let delay: TimeInterval
      let truncated: Bool
    }

    private var pauses: [URL: Pause] = [:]
    private let time: () -> TimeInterval

    init(time: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
      self.time = time
    }

    func select(_ url: URL, sql: String, values: [DB.Value], deadline: TimeInterval) -> Sample {
      let initial = Generation(url)
      var sample = Sample(url: url, initial: initial)
      guard initial.file != nil else {
        pauses[url] = nil
        return sample
      }
      let prior = pauses[url].flatMap { $0.initial == initial ? $0 : nil }
      if let prior, time() < prior.resume {
        sample.failed = true
        sample.deferred = true
        sample.truncated = prior.truncated
        return sample
      }
      do {
        let db = try DB(url, deadline: deadline)
        try db.within(0.15) {
          sample.version = try db.version()
          sample.rows = try db.query(sql, values)
        }
        sample.connection = db
        pauses[url] = nil
        return sample
      } catch DatabaseError.budget {
        sample.truncated = true
        sample.failed = true
      } catch {
        // This generation cannot provide trusted metadata. Retry it on a bounded schedule.
        sample.failed = true
      }
      let delay = min(60, (prior?.delay ?? 5) * 2)
      pauses[url] = Pause(
        initial: initial, resume: time() + delay, delay: delay, truncated: sample.truncated)
      return sample
    }
  }
#endif
