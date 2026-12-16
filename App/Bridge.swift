import Foundation
import SkydiveCore

@MainActor final class Bridge {
  unowned let ui: Controller
  private var listener: DispatchSourceRead?
  private var clients = [Int32: FileHandle]()
  init(_ ui: Controller) { self.ui = ui }
  func set(_ enabled: Bool) throws {
    listener?.cancel()
    listener = nil
    for file in clients.values { shutdown(file.fileDescriptor, SHUT_RDWR) }
    clients.removeAll()
    ui.clients = 0
    guard enabled else {
      unlink(Socket.path)
      return
    }
    let fd = try Socket.open(server: true)
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
    source.setCancelHandler { close(fd) }
    source.setEventHandler { [weak self] in self?.acceptClient(fd) }
    listener = source
    source.resume()
  }
  private func acceptClient(_ fd: Int32) {
    let peer = accept(fd, nil, nil)
    guard peer >= 0 else { return }
    guard clients.count < 8, (try? Socket.verify(peer)) != nil else {
      close(peer)
      return
    }
    _ = fcntl(peer, F_SETFL, 0)
    let file = FileHandle(fileDescriptor: peer, closeOnDealloc: true)
    clients[peer] = file
    ui.clients = clients.count
    ui.show()
    Task {
      defer {
        clients[peer] = nil
        ui.clients = clients.count
        try? file.close()
      }
      do {
        var data = Data()
        for try await byte in file.bytes {
          guard clients[peer] === file, data.count < 65536 else { return }
          if byte != 10 {
            data.append(byte)
            continue
          }
          if var response = await MCP.respond(data, run: self.call), clients[peer] === file {
            response.append(10)
            let output = response
            try await Task.detached { try file.write(contentsOf: output) }.value
          }
          data.removeAll(keepingCapacity: true)
        }
      } catch { ui.note(error.localizedDescription) }
    }
  }
  private func call(_ tool: Tool, _ args: Arguments) async throws -> ToolResult {
    switch tool {
    case .stop:
      ui.stop()
      return .init("Stopped")
    case .act:
      let list = try args.actions()
      if args.live == true {
        try await ui.submit(
          args.command ?? "MCP " + list.map(\.summary).joined(separator: ", "), explicit: list)
        return .init("Submitted for review")
      }
      return .init("Dry run\n" + list.map(\.summary).joined(separator: "\n"))
    case .annotate:
      guard let a = args.action else { throw Failure.invalid }
      switch a {
      case .mark, .arrow, .draw, .clear: ui.annotate(a)
      default: throw Failure.invalid
      }
      return .init("Annotated")
    default:
      ui.observed()
      let shot = try await Capture.read(ui.region, ocr: true)
      guard listener != nil else { throw Failure.blocked }
      switch tool {
      case .observe:
        return .init(
          String(decoding: try JSONEncoder().encode(shot.labels), as: UTF8.self), image: shot.jpeg)
      case .locate:
        guard let target = args.target else { throw Failure.invalid }
        return .init(try Action.locate(.mark, target).resolved(shot.labels).summary)
      case .decide:
        guard let goal = args.goal, let a = args.action, let d = try ui.decision() else {
          throw Failure.invalid
        }
        try await d.vet(
          goal: goal, action: a,
          screen: .init(labels: shot.labels, image: ui.config.textOnly ? nil : shot.jpeg))
        return .init("No veto. No approval granted.")
      default: throw Failure.invalid
      }
    }
  }
}
