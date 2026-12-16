import Foundation

public enum Tool: String, CaseIterable, Sendable {
  case observe, locate, decide, annotate, act, stop
}
public struct Arguments: Decodable, Sendable {
  public let command, target, goal: String?
  public let action: Action?
  public let live: Bool?
  public func actions() throws -> [Action] {
    if let command, action == nil { return try LocalCommands.plan(command) }
    if let action, command == nil { return [action] }
    throw Failure.invalid
  }
}
public struct ToolResult: Sendable {
  public let text: String, image: Data?
  public init(_ text: String, image: Data? = nil) {
    self.text = text
    self.image = image
  }
}
public enum MCP {
  static func schema(_ tool: Tool) -> [String: Any] {
    let description =
      switch tool {
      case .observe: "Capture JPEG and OCR labels"
      case .locate: "Find one exact target label"
      case .decide: "Check action against goal with the configured decision service"
      case .annotate: "Draw mark, arrow, draw or clear"
      case .act: "Preview local command or action. live requests user approval for input."
      case .stop: "Stop current task"
      }
    let fields: [String: String] =
      switch tool {
      case .observe, .stop: [:]
      case .locate: ["target": "string"]
      case .decide: ["goal": "string", "action": "object"]
      case .annotate: ["action": "object"]
      case .act: ["command": "string", "action": "object", "live": "boolean"]
      }
    return [
      "name": tool.rawValue, "description": description,
      "inputSchema": ["type": "object", "properties": fields.mapValues { ["type": $0] }],
    ]
  }
  @MainActor public static func respond(
    _ line: Data, run: (Tool, Arguments) async throws -> ToolResult
  ) async -> Data? {
    typealias Row = [String: Any]
    var reply: Row = ["jsonrpc": "2.0", "id": NSNull()]
    do {
      guard let obj = try JSONSerialization.jsonObject(with: line) as? Row,
        obj["jsonrpc"] as? String == "2.0", let method = obj["method"] as? String
      else { throw Failure.invalid }
      guard let id = obj["id"] else { return nil }
      reply["id"] = id
      let params = obj["params"] as? Row ?? [:]
      switch method {
      case "initialize":
        reply["result"] = [
          "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
          "capabilities": ["tools": Row()],
          "serverInfo": ["name": "skydive-mcp", "version": "1.0"],
        ]
      case "ping": reply["result"] = Row()
      case "tools/list": reply["result"] = ["tools": Tool.allCases.map(schema)]
      case "tools/call":
        guard let name = params["name"] as? String, let tool = Tool(rawValue: name) else {
          throw Failure.invalid
        }
        let data = try JSONSerialization.data(withJSONObject: params["arguments"] as? Row ?? [:])
        let result = try await run(tool, JSONDecoder().decode(Arguments.self, from: data))
        var content = [["type": "text", "text": result.text]]
        if let image = result.image {
          content.insert(
            ["type": "image", "mimeType": "image/jpeg", "data": image.base64EncodedString()], at: 0)
        }
        reply["result"] = ["content": content]
      default: reply["error"] = ["code": -32601, "message": "Unknown method"]
      }
    } catch { reply["error"] = ["code": -32602, "message": error.localizedDescription] }
    return try? JSONSerialization.data(withJSONObject: reply)
  }
}

public enum Socket {
  public static var path: String {
    URL.applicationSupportDirectory.appending(path: "SkydiveMac/mcp.sock").path
  }
  public static func verify(_ fd: Int32) throws {
    var uid: uid_t = 0
    var gid: gid_t = 0
    guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { throw Failure.blocked }
    var yes: Int32 = 1
    guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4) == 0 else { throw Failure.unavailable }
  }
  public static func open(server: Bool) throws -> Int32 {
    try open(server: server, path: path)
  }
  static func open(server: Bool, path: String) throws -> Int32 {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = path.utf8CString
    guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { throw Failure.invalid }
    withUnsafeMutableBytes(of: &addr.sun_path) {
      $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) })
    }
    let size = socklen_t(MemoryLayout.size(ofValue: addr))
    addr.sun_len = UInt8(size)
    if server {
      let dir = URL(filePath: path).deletingLastPathComponent()
      try FileManager.default.createDirectory(
        at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      guard chmod(dir.path, 0o700) == 0 else { throw Failure.blocked }
      unlink(path)
    }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw Failure.unavailable }
    do {
      let result = withUnsafePointer(to: &addr) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          server ? bind(fd, $0, size) : connect(fd, $0, size)
        }
      }
      guard result == 0 else { throw Failure.unavailable }
      if server {
        guard chmod(path, 0o600) == 0, listen(fd, 8) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0
        else { throw Failure.unavailable }
      } else {
        try verify(fd)
      }
      return fd
    } catch {
      close(fd)
      throw error
    }
  }
}
