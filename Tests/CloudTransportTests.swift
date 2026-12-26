#if os(macOS)
  import Foundation
  import XCTest
  @testable import CodexPresence

  final class CloudTransportTests: XCTestCase {
    private func http(
      status: Int = 200, mime: String = "application/grpc", grpcStatus: String? = nil,
      length: Int? = nil
    ) throws -> HTTPURLResponse {
      var headers = ["Content-Type": mime]
      if let grpcStatus { headers["grpc-status"] = grpcStatus }
      if let length { headers["Content-Length"] = String(length) }
      return try XCTUnwrap(
        HTTPURLResponse(
          url: XCTUnwrap(URL(string: "https://example.invalid")), statusCode: status,
          httpVersion: "HTTP/2", headerFields: headers))
    }

    private func rejects<T>(
      _ reason: CloudTransport.Failure, _ operation: @autoclosure () throws -> T,
      file: StaticString = #filePath, line: UInt = #line
    ) {
      XCTAssertThrowsError(try operation(), file: file, line: line) { error in
        XCTAssertEqual(error as? CloudTransport.Failure, reason, file: file, line: line)
      }
    }

    func testRequestUsesOnlyFixedReadMethodsAndInMemoryConfiguration() throws {
      let transport = try CloudTransport(access: "synthetic-token", account: "test-account")
      let methods: [CloudTransport.Method] = [.listThreads, .listTurns, .readThread, .listItems]
      for (method, name) in zip(methods, ["ListThreads", "ListTurns", "ReadThread", "ListItems"]) {
        let request = try transport.request(method, Data([42]), timeout: 0.12)
        XCTAssertEqual(
          request.url?.absoluteString,
          "https://codex-cloud-backend.chatgpt.com/oaiproto.codex_app_server_backend.ThreadService/"
            + name)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "ChatGPT-Account-Id"), "test-account")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/grpc")
        XCTAssertEqual(request.value(forHTTPHeaderField: "TE"), "trailers")
        XCTAssertEqual(request.value(forHTTPHeaderField: "grpc-timeout"), "120m")
        XCTAssertEqual(request.httpBody, Data([0, 0, 0, 0, 1, 42]))
        XCTAssertFalse(request.httpShouldHandleCookies)
      }
      let configuration = CloudTransport.configuration()
      XCTAssertFalse(configuration.httpShouldSetCookies)
      XCTAssertNil(configuration.httpCookieStorage)
      XCTAssertNil(configuration.urlCache)
      XCTAssertNil(configuration.urlCredentialStorage)
      XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
    }

    func testRejectsInvalidCredentialsAndExpiredDeadlineBeforeNetworking() throws {
      rejects(.invalidCredentials, try CloudTransport(access: "bad\r\nheader", account: "test"))
      rejects(.invalidCredentials, try CloudTransport(access: "synthetic", account: "bad\0header"))
      rejects(.invalidCredentials, try CloudTransport(access: "", account: "test"))
      rejects(.invalidCredentials, try CloudTransport(access: "synthetic", account: ""))
      let transport = try CloudTransport(access: "synthetic", account: "test")
      rejects(.timeout, try transport.call(.listThreads, Data(), deadline: Deadline(seconds: 0)))
      let stopped = Deadline(seconds: 100).reserving(0) { true }
      rejects(.timeout, try transport.call(.listThreads, Data(), deadline: stopped))
    }

    func testFragmentedUnaryReplyWithUnexposedStatus() throws {
      let payload = Data(repeating: 42, count: 260)
      let frame = try CloudTransport.frame(payload)
      XCTAssertEqual(frame.prefix(5), Data([0, 0, 0, 1, 4]))
      var reply = CloudTransport.Response()
      for chunk in [frame.prefix(2), frame.dropFirst(2).prefix(3), frame.dropFirst(5)] {
        try reply.append(chunk)
      }
      XCTAssertEqual(try reply.finish(http(), protocolName: "h2"), payload)
      let response = try http(mime: "Application/GRPC+proto; charset=utf-8", grpcStatus: "0")
      XCTAssertEqual(try reply.finish(response, protocolName: "h2"), payload)
    }

    func testRejectsMalformedFramesAndOversizedChunks() throws {
      let valid = try CloudTransport.frame(Data([42]))
      for bytes in [Data([1, 0, 0, 0, 1, 42]), Data([0, 0, 0, 0, 0]), valid + valid] {
        var reply = CloudTransport.Response()
        rejects(.invalidMessage, try reply.append(bytes))
      }
      var truncated = CloudTransport.Response()
      try truncated.append(valid.dropLast())
      rejects(.invalidMessage, try truncated.finish(http(), protocolName: "h2"))
      var oversized = CloudTransport.Response()
      rejects(.tooLarge, try oversized.append(Data([0, 0, 64, 0, 0])))
      let chunk = Data(repeating: 0, count: CloudTransport.maxBytes + 1)
      rejects(.tooLarge, try CloudTransport.frame(chunk))
      rejects(.tooLarge, try oversized.append(chunk))
    }

    func testRejectsInvalidHTTPAndExposedGRPCStatus() throws {
      var reply = CloudTransport.Response()
      try reply.append(CloudTransport.frame(Data([42])))
      rejects(.httpStatus(302), try reply.finish(http(status: 302), protocolName: "h2"))
      rejects(
        .invalidContentType,
        try reply.finish(http(mime: "application/grpc-web"), protocolName: "h2"))
      rejects(.grpcStatus(16), try reply.finish(http(grpcStatus: "16"), protocolName: "h2"))
      rejects(.invalidStatus, try reply.finish(http(grpcStatus: "0, 16"), protocolName: "h2"))
      rejects(
        .tooLarge, try reply.finish(http(length: CloudTransport.maxBytes + 1), protocolName: "h2"))
      rejects(.invalidProtocol, try reply.finish(http(), protocolName: "http/1.1"))
      rejects(.invalidProtocol, try reply.finish(http(), protocolName: nil))
    }

    private let threadID = UUID(uuidString: "10000000-0000-4000-8000-000000000001")!
    private let turnID = UUID(uuidString: "10000000-0000-4000-8000-000000000002")!
    private let childID = UUID(uuidString: "10000000-0000-4000-8000-000000000003")!

    private func protobufVarint(_ value: UInt64) -> Data {
      var pending = value
      var bytes = Data()
      while pending >= 128 {
        bytes.append(UInt8(pending & 127) | 128)
        pending >>= 7
      }
      bytes.append(UInt8(pending))
      return bytes
    }

    private func protobufNumber(_ tag: UInt64, _ value: UInt64) -> Data {
      protobufVarint(tag << 3) + protobufVarint(value)
    }

    private func protobufBytes(_ tag: UInt64, _ bytes: Data) -> Data {
      protobufVarint(tag << 3 | 2) + protobufVarint(UInt64(bytes.count)) + bytes
    }

    private func protobufID(_ tag: UInt64, _ id: UUID) -> Data {
      protobufBytes(tag, Data(id.uuidString.lowercased().utf8))
    }

    private func protobufPage(_ rows: [Data], cursor: Data? = nil) -> Data {
      let entries = rows.reduce(into: Data()) { $0.append(protobufBytes(1, $1)) }
      return protobufBytes(1, entries) + (cursor.map { protobufBytes(2, $0) } ?? Data())
    }

    func testCloudWireRejectsTruncationAndInvalidFieldKeys() {
      let malformed: [[UInt8]] = [
        [0x80],  // Truncated field key.
        [0x08, 0x80],  // Truncated varint value.
        [0x0a, 0x02, 0x01],  // Truncated length-delimited value.
        [0x09, 0x00, 0x00, 0x00],  // Truncated fixed64.
        [0x0d, 0x00, 0x00, 0x00],  // Truncated fixed32.
        [0x00, 0x00],  // Field number zero.
        [0x0e],  // Unknown wire type.
        [0x08] + Array(repeating: 0x80, count: 10),
      ]
      for bytes in malformed {
        XCTAssertThrowsError(try CloudWire.Fields(Data(bytes)), "fixture: \(bytes)")
      }

      let row = protobufNumber(1, 42)
      XCTAssertThrowsError(try CloudWire.Page(protobufPage([row]).dropLast()))
      XCTAssertThrowsError(try CloudWire.Page(protobufNumber(1, 42)))
      XCTAssertThrowsError(try CloudWire.Page(protobufPage(Array(repeating: row, count: 101))))
      XCTAssertThrowsError(
        try CloudWire.Page(protobufPage([row], cursor: Data(repeating: 0, count: 4097))))
    }

    func testCloudWireSkipsUnknownFieldsAndKeepsCursorOpaque() throws {
      let row = protobufID(14, threadID)
      let cursor = Data([0xff, 0x00, 0x80])
      let unknown =
        protobufBytes(120, Data([0xff]))
        + protobufVarint(121 << 3 | 1) + Data(repeating: 0, count: 8)
        + protobufNumber(122, 1024)
        + protobufVarint(123 << 3 | 5) + Data(repeating: 0, count: 4)
      let page = try CloudWire.Page(protobufPage([row], cursor: cursor) + unknown)
      XCTAssertEqual(page.rows, [row])
      XCTAssertEqual(page.next, cursor)
      XCTAssertNil(try CloudWire.Page(protobufPage([row], cursor: Data())).next)
    }

    func testCloudWireValidatesThreadStatusAndFlags() throws {
      let updated: UInt64 = 1_700_000_123
      let identity = protobufID(14, threadID) + protobufID(19, childID)
      let fields = identity + protobufNumber(32, updated) + protobufBytes(30, Data([0xff]))
      func decode(_ status: Data) throws -> CloudWire.Thread {
        try CloudWire.Thread(fields + protobufBytes(29, status))
      }
      let working = try decode(protobufBytes(4, protobufBytes(1, Data())))
      XCTAssertEqual(working.id, threadID)
      XCTAssertEqual(working.parent, childID)
      XCTAssertEqual(working.updated, Int(updated))
      XCTAssertEqual(working.phase, .working)
      XCTAssertEqual(try decode(protobufBytes(1, Data())).phase, .inactive)
      XCTAssertEqual(try decode(protobufBytes(2, Data())).phase, .idle)
      XCTAssertEqual(try decode(protobufBytes(3, Data())).phase, .error)

      func active(_ flags: Data) -> Data { protobufBytes(4, protobufBytes(1, flags)) }
      XCTAssertEqual(try decode(active(protobufNumber(1, 2))).phase, .waiting)
      XCTAssertEqual(
        try decode(active(protobufNumber(1, 1) + protobufNumber(1, 2))).phase, .waiting)
      XCTAssertThrowsError(try decode(active(protobufBytes(1, Data([128])))))
      XCTAssertThrowsError(try decode(protobufNumber(2, 0)))
      XCTAssertEqual(try decode(active(protobufBytes(1, Data([1, 2])))).phase, .waiting)
      XCTAssertEqual(try decode(active(protobufBytes(1, Data([1, 63])))).phase, .unknown)
      XCTAssertThrowsError(try decode(Data()))
      XCTAssertThrowsError(try decode(protobufBytes(1, Data()) + protobufBytes(2, Data())))
      XCTAssertThrowsError(try decode(protobufNumber(4, 1)))
      XCTAssertThrowsError(try decode(active(protobufNumber(1, 1) + protobufBytes(1, Data([2])))))
    }

    func testCloudWireValidatesTurnStatusAndStartDate() throws {
      let now: UInt64 = 1_700_000_000
      func row(status: UInt64, start: UInt64) -> Data {
        protobufID(4, turnID) + protobufNumber(7, start) + protobufNumber(8, status)
      }
      func decode(_ rows: [Data]) throws -> CloudWire.Turn? {
        try CloudWire.Turn(protobufPage(rows), now: Int(now))
      }
      let running = try XCTUnwrap(decode([row(status: 4, start: now - 60)]))
      XCTAssertEqual(running.id, turnID)
      XCTAssertEqual(running.start, Int(now) - 60)
      XCTAssertEqual(try decode([row(status: 4, start: now + 5)])?.start, Int(now) + 5)
      for status in UInt64(1)...3 {
        XCTAssertNil(try decode([row(status: status, start: now)]))
      }
      XCTAssertThrowsError(try decode([row(status: 4, start: now + 6)]))
      XCTAssertThrowsError(try decode([row(status: 4, start: 0)]))
      XCTAssertThrowsError(try decode([row(status: 5, start: now)]))
      XCTAssertThrowsError(try decode([row(status: 4, start: now) + protobufNumber(7, now)]))
      XCTAssertThrowsError(try decode([row(status: 4, start: now) + protobufNumber(1, 1)]))
      XCTAssertThrowsError(try decode([]))
      XCTAssertThrowsError(try decode([row(status: 4, start: now), row(status: 4, start: now)]))
    }

    func testCloudWireValidatesChildIDsAndEventTimes() throws {
      let time: UInt64 = 1_700_000_000
      func event(_ item: Data, turn: UUID? = nil, withTime: Bool = false) -> Data {
        protobufID(1, turn ?? turnID) + protobufBytes(2, item)
          + (withTime ? protobufNumber(3, time) : Data())
      }
      func signal(_ child: Data, kind: UInt64) -> Data {
        protobufBytes(12, child + protobufNumber(4, kind))
      }
      let child = protobufID(2, childID)
      for kind in UInt64(1)...4 {
        let data = event(signal(child, kind: kind) + protobufNumber(20, time - 1), withTime: true)
        let decoded = try CloudWire.Event(data, turn: turnID)
        XCTAssertEqual(decoded.children, [childID])
        XCTAssertEqual(decoded.time, Int(time))
        XCTAssertEqual(decoded.terminal, kind >= 3)
      }
      let receivers = protobufID(1, childID) + protobufID(1, threadID)
      let item = protobufBytes(11, protobufBytes(6, receivers)) + protobufNumber(20, time)
      let received = try CloudWire.Event(event(item), turn: turnID)
      XCTAssertEqual(received.children, [childID, threadID])
      XCTAssertEqual(received.time, Int(time))
      XCTAssertFalse(received.terminal)

      let invalidID = Data("invalid-id".utf8)
      for item in [
        signal(protobufBytes(2, invalidID), kind: 1),
        signal(child, kind: 5),
        protobufBytes(11, protobufBytes(6, protobufBytes(1, invalidID))),
      ] {
        XCTAssertThrowsError(try CloudWire.Event(event(item), turn: turnID))
      }
      XCTAssertThrowsError(
        try CloudWire.Event(event(signal(child, kind: 1), turn: threadID), turn: turnID))
    }
  }
#endif
