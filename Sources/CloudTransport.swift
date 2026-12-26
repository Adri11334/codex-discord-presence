#if os(macOS)
  import Foundation

  final class CloudTransport: Sendable {
    enum Method: String {
      case listThreads = "ListThreads"
      case listTurns = "ListTurns"
      case readThread = "ReadThread"
      case listItems = "ListItems"
    }

    enum Failure: Error, Equatable {
      case invalidCredentials
      case timeout
      case connection
      case redirect
      case httpStatus(Int)
      case invalidContentType
      case invalidProtocol
      case invalidStatus
      case grpcStatus(Int)
      case tooLarge
      case invalidMessage
    }

    private static let endpoint =
      "https://codex-cloud-backend.chatgpt.com/oaiproto.codex_app_server_backend.ThreadService/"
    static let maxBytes = 4 * 1024 * 1024
    private static let prefixSize = 5
    private let access: String
    private let account: String
    private let session: URLSession

    init(access: String, account: String) throws {
      let tokenCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~+/=")
      let accountCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._")
      guard !access.isEmpty, access.unicodeScalars.allSatisfy(tokenCharacters.contains),
        !account.isEmpty, account.unicodeScalars.allSatisfy(accountCharacters.contains)
      else { throw Failure.invalidCredentials }
      self.access = access
      self.account = account
      session = URLSession(configuration: Self.configuration())
    }

    deinit { session.invalidateAndCancel() }

    static func configuration() -> URLSessionConfiguration {
      let configuration = URLSessionConfiguration.ephemeral
      configuration.httpShouldSetCookies = false
      configuration.httpCookieStorage = nil
      configuration.urlCache = nil
      configuration.urlCredentialStorage = nil
      configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
      configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
      return configuration
    }

    func request(_ method: Method, _ protobuf: Data, timeout: TimeInterval) throws -> URLRequest {
      guard timeout.isFinite, timeout > 0 else { throw Failure.timeout }
      var request = URLRequest(url: URL(string: Self.endpoint + method.rawValue)!)
      request.httpMethod = "POST"
      request.timeoutInterval = timeout
      request.httpShouldHandleCookies = false
      request.httpBody = try Self.frame(protobuf)
      request.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
      request.setValue(account, forHTTPHeaderField: "ChatGPT-Account-Id")
      request.setValue("application/grpc", forHTTPHeaderField: "Content-Type")
      request.setValue("trailers", forHTTPHeaderField: "TE")
      let milliseconds = Int(min(99_999_999, (timeout * 1000).rounded(.up)))
      request.setValue("\(milliseconds)m", forHTTPHeaderField: "grpc-timeout")
      return request
    }

    func call(_ method: Method, _ protobuf: Data, deadline: Deadline) throws -> Data {
      guard !deadline.expired else { throw Failure.timeout }
      let request = try request(method, protobuf, timeout: deadline.remaining)
      let receiver = Receiver()
      let task = session.dataTask(with: request)
      task.delegate = receiver
      guard !deadline.expired else {
        task.cancel()
        throw Failure.timeout
      }
      task.resume()
      defer { task.cancel() }
      return try receiver.wait(deadline)
    }

    static func frame(_ protobuf: Data) throws -> Data {
      guard protobuf.count <= maxBytes - prefixSize else { throw Failure.tooLarge }
      let length = UInt32(protobuf.count).bigEndian
      var frame = Data([0])
      withUnsafeBytes(of: length) { frame.append(contentsOf: $0) }
      frame.append(protobuf)
      return frame
    }

    struct Response {
      private var body = Data()
      private var framedLength: Int?

      mutating func append(_ chunk: Data) throws {
        guard chunk.count <= maxBytes - body.count else { throw Failure.tooLarge }
        body.append(chunk)
        if framedLength == nil, body.count >= prefixSize {
          guard body.first == 0 else { throw Failure.invalidMessage }
          let length = body.dropFirst().prefix(4).reduce(0) { ($0 << 8) | Int($1) }
          guard length <= maxBytes - prefixSize else { throw Failure.tooLarge }
          guard length > 0 else { throw Failure.invalidMessage }
          framedLength = prefixSize + length
        }
        if let framedLength, body.count > framedLength { throw Failure.invalidMessage }
      }

      func finish(_ response: HTTPURLResponse?, protocolName: String?) throws -> Data {
        guard protocolName == "h2" else { throw Failure.invalidProtocol }
        guard let response else { throw Failure.connection }
        try Self.validate(response)
        // URLSession does not expose HTTP/2 trailers. Require a complete, nonempty unary
        // reply after successful transport and reject any gRPC status Foundation exposes.
        guard let framedLength, body.count == framedLength else { throw Failure.invalidMessage }
        return Data(body.dropFirst(prefixSize))
      }

      static func validate(_ response: HTTPURLResponse) throws {
        guard response.statusCode == 200 else { throw Failure.httpStatus(response.statusCode) }
        let mediaType = response.value(forHTTPHeaderField: "Content-Type")?
          .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first?
          .trimmingCharacters(in: .whitespaces).lowercased()
        guard mediaType == "application/grpc" || mediaType == "application/grpc+proto" else {
          throw Failure.invalidContentType
        }
        if let status = response.value(forHTTPHeaderField: "grpc-status") {
          guard let code = Int(status), (0...16).contains(code), String(code) == status else {
            throw Failure.invalidStatus
          }
          guard code == 0 else { throw Failure.grpcStatus(code) }
        }
        if response.expectedContentLength > Int64(maxBytes) { throw Failure.tooLarge }
      }
    }

    // URLSession invokes delegate callbacks on its serial delegate queue. Only the
    // completed result crosses to the caller's thread, via the lock and semaphore.
    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
      private let completed = DispatchSemaphore(value: 0)
      private let resultLock = NSLock()
      private var result: Result<Data, Failure>?
      private var response = Response()
      private var failure: Failure?
      private var protocolName: String?

      func wait(_ deadline: Deadline) throws -> Data {
        while !deadline.expired {
          if completed.wait(timeout: .now() + min(max(0, deadline.remaining), 0.05)) == .success {
            guard !deadline.expired else { throw Failure.timeout }
            guard let result = resultLock.withLock({ result }) else { throw Failure.connection }
            return try result.get()
          }
        }
        throw Failure.timeout
      }

      func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
      ) {
        failure = .redirect
        completionHandler(nil)
      }

      func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler:
          @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
      ) {
        let trustedHost = challenge.protectionSpace.host == "codex-cloud-backend.chatgpt.com"
        if trustedHost
          && challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        {
          completionHandler(.performDefaultHandling, nil)
        } else {
          completionHandler(.cancelAuthenticationChallenge, nil)
        }
      }

      func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
      ) {
        do {
          if let failure { throw failure }
          guard let response = response as? HTTPURLResponse else { throw Failure.connection }
          try Response.validate(response)
          completionHandler(.allow)
        } catch {
          failure = (error as? Failure) ?? .connection
          completionHandler(.cancel)
        }
      }

      func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
          try response.append(data)
        } catch {
          failure = (error as? Failure) ?? .connection
          dataTask.cancel()
        }
      }

      func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
      ) {
        protocolName = metrics.transactionMetrics.last?.networkProtocolName
      }

      func urlSession(
        _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
      ) {
        let outcome = Result {
          if let failure { throw failure }
          if let error {
            throw (error as? URLError)?.code == .timedOut ? Failure.timeout : Failure.connection
          }
          return try response.finish(task.response as? HTTPURLResponse, protocolName: protocolName)
        }.mapError { ($0 as? Failure) ?? .connection }
        resultLock.withLock { result = outcome }
        completed.signal()
      }
    }
  }
#endif
