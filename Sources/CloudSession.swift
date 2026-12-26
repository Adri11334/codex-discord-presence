#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
  import os

  /// Explicit opt-in only. Never copy account data into status, a child environment or the cache.
  final class CloudSession: Sendable {
    private struct Login: Decodable {
      struct Tokens: Decodable {
        let accessToken: String
        let accountID: String
        enum CodingKeys: String, CodingKey {
          case accessToken = "access_token"
          case accountID = "account_id"
        }
      }
      let authMode: String?
      let tokens: Tokens
      enum CodingKeys: String, CodingKey {
        case authMode = "auth_mode"
        case tokens
      }
    }

    private struct State: Sendable {
      var scope = ""
      var visits = [UUID: CloudThreads.Visit]()
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    private static func login(_ root: URL) throws -> Login.Tokens {
      let file = root.appendingPathComponent("auth.json")
      let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
      guard fd >= 0 else { throw CloudWire.Failure.identity }
      defer { close(fd) }
      var info = stat()
      guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
        info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0,
        (1...65536).contains(info.st_size)
      else { throw CloudWire.Failure.identity }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
      guard let data = try handle.read(upToCount: 65537), data.count == info.st_size,
        let login = try? JSONDecoder().decode(Login.self, from: data),
        login.authMode == nil || login.authMode == "chatgpt",
        (32...16384).contains(login.tokens.accessToken.utf8.count),
        (1...128).contains(login.tokens.accountID.utf8.count)
      else { throw CloudWire.Failure.identity }
      return login.tokens
    }

    static func category(_ error: Error) -> String {
      switch error {
      case CloudWire.Failure.identity: return "identity"
      case CloudWire.Failure.budget: return "budget"
      case CloudWire.Failure.malformed: return "schema"
      case CloudWire.Failure.unavailable: return "partial"
      case CloudTransport.Failure.timeout: return "timeout"
      case CloudTransport.Failure.tooLarge: return "size"
      case CloudTransport.Failure.grpcStatus: return "grpc"
      case CloudTransport.Failure.httpStatus: return "http"
      case CloudTransport.Failure.invalidProtocol: return "protocol"
      case CloudTransport.Failure.invalidMessage: return "envelope"
      default: return "transport"
      }
    }

    func read(_ root: URL, _ key: SymmetricKey) throws -> CloudActivity {
      let deadline = Deadline(seconds: 20).reserving(0) { ChildSlots.shared.stopping }
      let credentials = try Self.login(root)
      let scope = Fingerprint.digest(
        "turns\u{0}" + root.path + "\u{0}" + credentials.accountID, key: key)
      let previous = state.withLock { $0.scope == scope ? $0.visits : [:] }
      let transport = try CloudTransport(
        access: credentials.accessToken, account: credentials.accountID)
      var source = CloudThreads(now: Int(Date().timeIntervalSince1970), previous: previous) {
        try transport.call($0, $1, deadline: deadline)
      }
      let sample = try source.sample()
      guard try Self.login(root).accountID == credentials.accountID else {
        throw CloudWire.Failure.identity
      }
      let saved = State(scope: scope, visits: source.visits)
      state.withLock { $0 = saved }
      return sample
    }

    static func reader(detailed: Bool) -> CloudReader {
      guard detailed else { return CloudReader() }
      let session = CloudSession()
      return CloudReader { root, key in
        do {
          return try session.read(root, key)
        } catch {
          // No confirmed direct result. Keep the existing signed CLI as a lower bound.
          guard !ChildSlots.shared.stopping else { throw error }
          var groups = try CloudReader.sample(root: root, key: key)
          groups.issue = category(error)
          return groups
        }
      }
    }
  }
#endif
