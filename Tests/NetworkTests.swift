import Foundation
import Testing

@testable import SkydiveCore

private final class Stub: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    let url = request.url!
    var body = request.httpBody ?? Data()
    if let stream = request.httpBodyStream {
      stream.open()
      defer { stream.close() }
      var bytes = [UInt8](repeating: 0, count: 4096)
      while true {
        let n = stream.read(&bytes, maxLength: 4096)
        if n <= 0 { break }
        body.append(contentsOf: bytes.prefix(n))
      }
    }
    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    let model = json?["model"] as? String
    let text = String(decoding: body, as: UTF8.self)
    let redirect = model == "redirect"
    let output = #"{"name":"key","key":"enter"}"#
    var reply: [String: Any] = [:]
    let key = request.value(forHTTPHeaderField: "Authorization")
    var valid = request.httpMethod == "POST" && json?["stream"] == nil && model != nil
    if url.lastPathComponent == "messages" {
      valid =
        valid && key == nil && request.value(forHTTPHeaderField: "x-api-key") == "test"
        && request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01"
    } else {
      valid = valid && key == "Bearer test"
    }
    if model == "text" {
      valid = valid && !text.contains("base64") && text.contains("Untrusted labels")
    } else {
      valid = valid && text.contains("base64")
    }
    switch url.path {
    case "/v1/responses":
      valid = valid && text.contains("input_image") && text.contains("input_text")
      reply = ["output": [["content": [["type": "output_text", "text": output]]]]]
    case "/v1/messages":
      valid = valid && text.contains("source") && json?["messages"] != nil
      reply = ["content": [["type": "text", "text": output]]]
    case "/v1/chat/completions":
      valid = valid && json?["messages"] != nil && (model == "text" || text.contains("image_url"))
      reply = ["choices": [["message": ["content": output]]]]
    case "/v1/decisions":
      valid = valid && (json?["questions"] as? [Any])?.count == 3
      reply = [
        "answers": ["target", "goal", "risk"].map { n in
          ["type": "predicate", "name": n, "probability": n == "risk" || n == model ? 0.1 : 0.9]
            as [String: Any]
        }
      ]
    default: valid = false
    }
    let status = valid ? (redirect ? 302 : 200) : 400
    let response = HTTPURLResponse(
      url: url, statusCode: status, httpVersion: nil,
      headerFields: redirect ? ["Location": "https://other.invalid"] : nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: reply))
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}
private func transport(_ kind: Kind, _ model: String = "test") throws -> Egress {
  try Egress(Connection(kind, "https://example.invalid/v1/", model), key: "test", stub: Stub.self)
}
private let screen = Observation(labels: [LabelBox("Save", Point(1, 1))], image: Data([1, 2, 3]))
@Test func adapters() async throws {
  for kind in [Kind.responses, .messages, .chat] {
    let model = ModelPlanner(try transport(kind))
    #expect(
      try await model.next(goal: "test", screen: screen, memory: [], guide: false) == .key("enter"))
  }
  let text = TextPlanner(ModelPlanner(try transport(.chat, "text")))
  #expect(
    try await text.next(goal: "test", screen: screen, memory: [], guide: false) == .key("enter"))
}
@Test func decision() async throws {
  try await DecisionClient(transport(.decisions)).vet(
    goal: "test", action: .key("enter"), screen: screen)
  for model in ["target", "goal", "redirect"] {
    await #expect(throws: Failure.self) {
      try await DecisionClient(transport(.decisions, model)).vet(
        goal: "test", action: .key("enter"), screen: screen)
    }
  }
}
@Test func origins() async throws {
  for value in [
    "http://remote.invalid", "http://127.0.0.1.example.invalid", "http://localhost@remote.invalid",
    "https://u:p@example.invalid", "https://example.invalid?key", "https://example.invalid/#frag",
    "file:///tmp", "ftp://host", "http://[::2]",
  ] {
    #expect(throws: Failure.self) { try Connection(.chat, value, "test") }
  }
  for url in [
    "http://127.0.0.1:1234", "http://localhost", "http://[::1]", "https://example.invalid",
  ] { #expect((try? Connection(.chat, url, "test")) != nil, "\(url)") }
  let a = try transport(.chat)
  for value in ["https://other.invalid", "https://example.invalid:444", "http://example.invalid"] {
    #expect(throws: Failure.self) { try a.request(to: URL(string: value)!, body: Data()) }
  }
  let own = try a.request(to: a.connection.endpoint, body: Data())
  #expect(own.value(forHTTPHeaderField: "Authorization") == "Bearer test")
  let b = try Egress(
    Connection(.chat, "https://other.invalid", "other"), key: "other", stub: Stub.self)
  #expect(
    try b.request(to: b.connection.endpoint, body: Data()).value(
      forHTTPHeaderField: "Authorization") == "Bearer other")
  let redirect = try transport(.chat, "redirect")
  await #expect(throws: Failure.self) {
    try await ModelPlanner(redirect).next(goal: "test", screen: screen, memory: [], guide: false)
  }
  let session = URLSession(configuration: .ephemeral)
  defer { session.invalidateAndCancel() }
  let task = session.dataTask(with: own)
  let result = await NoRedirect().urlSession(
    session, task: task,
    willPerformHTTPRedirection: HTTPURLResponse(
      url: own.url!, statusCode: 307, httpVersion: nil, headerFields: nil)!, newRequest: own)
  #expect(result == nil)
}
@Test func hosts() throws {
  let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  let presets = Set(Connection.presets.values.compactMap { URL(string: $0.1)?.host() })
  var count = 0
  for directory in ["Sources", "App"] {
    let items = try #require(
      FileManager.default.enumerator(
        at: root.appending(path: directory), includingPropertiesForKeys: nil))
    for case let file as URL in items where file.pathExtension == "swift" {
      count += 1
      let source = try String(contentsOf: file, encoding: .utf8)
      for match in source.matches(of: /[a-zA-Z]+:\/\/([^\/:" ]+)/) {
        #expect(presets.contains(String(match.1)), "\(file) · \(match.1)")
      }
      if file.lastPathComponent != "Network.swift" { #expect(!source.contains("URLSession")) }
    }
  }
  #expect(count >= 10)
}
@Test @MainActor func rpc() async throws {
  var calls = 0
  func send(_ line: String) async throws -> [String: Any]? {
    let data = await MCP.respond(Data(line.utf8)) { tool, args in
      calls += 1
      #expect(tool == .act)
      #expect(args.live != true)
      #expect((try? args.actions()) == [.key("primary+a")])
      return ToolResult("Dry run")
    }
    guard let data else { return nil }
    return try JSONSerialization.jsonObject(with: data) as? [String: Any]
  }
  let initReply = try await send(#"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#)
  #expect(initReply?["result"] != nil)
  let notification = try await send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
  #expect(notification == nil)
  let list = try await send(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
  #expect(((list?["result"] as? [String: Any])?["tools"] as? [Any])?.count == 6)
  let act = try await send(
    #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"act","arguments":{"command":"全选"}}}"#
  )
  #expect(act?["result"] != nil)
  let bad = try await send(
    #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"act","arguments":{"live":1}}}"#
  )
  #expect(bad?["error"] != nil)
  #expect(calls == 1)
}

@Test func unixBridge() throws {
  let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  let directory = root.appending(path: ".build/mcp-\(getpid())")
  let path = directory.appending(path: "s").path
  let server = try Socket.open(server: true, path: path)
  defer {
    close(server)
    unlink(path)
    rmdir(directory.path)
  }
  let attrs = try FileManager.default.attributesOfItem(atPath: path)
  #expect(attrs[.posixPermissions] as? Int == 0o600)
  let client = try Socket.open(server: false, path: path)
  defer { close(client) }
  let peer = accept(server, nil, nil)
  guard peer >= 0 else { throw Failure.unavailable }
  defer { close(peer) }
  try Socket.verify(peer)
  #expect(throws: Failure.self) { try Socket.verify(-1) }
  let request = Data("ping\n".utf8)
  try FileHandle(fileDescriptor: client, closeOnDealloc: false).write(contentsOf: request)
  let received = try FileHandle(fileDescriptor: peer, closeOnDealloc: false).read(
    upToCount: request.count)
  #expect(received == request)
}
