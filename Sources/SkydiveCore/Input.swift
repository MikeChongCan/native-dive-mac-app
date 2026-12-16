import Foundation

public enum Stroke: Sendable, Equatable {
  case move(Point)
  case drag(Point)
  case button(Point, right: Bool, count: Int, down: Bool)
  case key(String, down: Bool)
  case unicode([UInt16], down: Bool)
  case scroll(Int, Point?)
  var release: Stroke? {
    switch self {
    case .button(let p, let r, let c, true): .button(p, right: r, count: c, down: false)
    case .key(let k, true): .key(k, down: false)
    case .unicode(let u, true): .unicode(u, down: false)
    default: nil
    }
  }
}
public enum Input {
  static func events(_ action: Action) throws -> [Stroke] {
    var events = [Stroke]()
    func tap(_ s: Stroke) { events += [s, s.release!] }
    switch action {
    case .pointer(.move, let p): events = [.move(p)]
    case .pointer(let g, let p):
      guard g != .mark else { throw Failure.invalid }
      for count in 1...(g == .doubleClick ? 2 : 1) {
        tap(.button(p, right: g == .rightClick, count: count, down: true))
      }
    case .drag(let p, let q):
      events.append(.button(p, right: false, count: 1, down: true))
      for n in 1...30 {
        events.append(.drag(Point(p.x + (q.x - p.x) * n / 30, p.y + (q.y - p.y) * n / 30)))
      }
      events.append(.button(q, right: false, count: 1, down: false))
    case .key(let k):
      guard Action.keys.contains(k) else { throw Failure.invalid }
      let down = k.split(separator: "+").map { Stroke.key(String($0), down: true) }
      events = down + down.reversed().compactMap(\.release)
    case .type(let s):
      for scalar in s.unicodeScalars { tap(.unicode(Array(scalar.utf16), down: true)) }
    case .scroll(let d, let p): events = [.scroll(d, p)]
    default: throw Failure.invalid
    }
    return events
  }
  @MainActor public static func perform(
    _ action: Action, token: CancelToken, check: () -> Bool, post: (Stroke) throws -> Void
  ) async throws {
    var held = [Stroke]()
    defer { for up in held.reversed() { try? post(up) } }
    for event in try events(action) {
      guard check() else { throw Failure.blocked }
      try token.check()
      try post(event)
      if let release = event.release {
        held.append(release)
      } else if case .drag(let p) = event {
        held = [.button(p, right: false, count: 1, down: false)]
      } else if held.last == event {
        held.removeLast()
      }
      if case .drag = event {
        try await Task.sleep(for: .milliseconds(12))
      } else {
        try await Task.sleep(for: .milliseconds(3))
      }
    }
  }
}
