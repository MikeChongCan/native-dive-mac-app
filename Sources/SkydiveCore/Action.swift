import CoreGraphics
import Foundation

public enum Failure: Error, LocalizedError {
  case invalid, ambiguous, blocked, changed, unavailable, network, limit
  public var errorDescription: String? {
    switch self {
    case .invalid: String(localized: "Invalid command, action or connection")
    case .ambiguous: String(localized: "Expected one exact label match")
    case .blocked: String(localized: "Blocked by safety check")
    case .changed: String(localized: "Target changed")
    case .unavailable: String(localized: "Check permissions, target and installed speech assets")
    case .network: String(localized: "Request or response failed")
    case .limit: String(localized: "Step limit reached")
    }
  }
}

public struct Point: Codable, Sendable, Equatable {
  public let x, y: Int
  public init(_ x: Int, _ y: Int) {
    self.x = x
    self.y = y
  }
  public func inRect(_ r: CGRect) -> CGPoint {
    CGPoint(
      x: (r.minX + CGFloat(x) / 1000 * (r.width - 1)).rounded(),
      y: (r.minY + CGFloat(y) / 1000 * (r.height - 1)).rounded())
  }
}
public struct LabelBox: Codable, Sendable, Equatable {
  static func locate(_ name: String, in labels: [LabelBox]) throws -> LabelBox {
    let matches = labels.filter { $0.text.trim.lowercased() == name.trim.lowercased() }
    guard matches.count == 1, let box = matches.first else { throw Failure.ambiguous }
    return box
  }
  public let text: String
  public let center: Point
  public init(_ text: String, _ center: Point) {
    self.text = text
    self.center = center
  }
}
public enum Gesture: String, Sendable { case move, click, doubleClick, rightClick, mark }
public enum Action: Sendable, Equatable, Decodable {
  case pointer(Gesture, Point)
  case drag(Point, Point)
  case scroll(Int, Point?)
  case type(String)
  case key(String)
  case mark(Point, Int, Int, String, String, String?)
  case arrow(Point, Point, String, String?)
  case draw([Point], String, String?)
  case clear
  case wait(Int)
  case done(String)
  case locate(Gesture, String)
  public static let keys = Set(
    "enter tab space escape backspace delete left right up down home end pageup pagedown shift+tab primary+a primary+c primary+z primary+shift+z primary+f primary+b primary+i primary+u primary+s primary+l primary+t primary+shift+t primary+n primary+tab primary+shift+tab"
      .split(separator: " ").map(String.init))
  public var input: Bool {
    switch self {
    case .pointer, .drag, .scroll, .type, .key: true
    case .locate(let g, _): g != .mark
    default: false
    }
  }
  public var typing: Bool {
    switch self {
    case .type, .key: true
    default: false
    }
  }
  public var point: Point? {
    switch self {
    case .pointer(_, let p), .drag(let p, _), .mark(let p, _, _, _, _, _), .arrow(let p, _, _, _): p
    case .scroll(_, let p): p
    default: nil
    }
  }
  public var summary: String {
    switch self {
    case .pointer(let g, let p): "\(g.rawValue) (\(p.x), \(p.y))"
    case .drag(let p, let q): "drag (\(p.x), \(p.y)) → (\(q.x), \(q.y))"
    case .scroll(let d, let p): "scroll \(d) " + (p.map { "(\($0.x), \($0.y))" } ?? "")
    case .type(let s): "type " + String(reflecting: s)
    case .key(let k): "key " + k
    case .done(let s): s
    default: String(describing: self)
    }
  }
  public func resolved(_ labels: [LabelBox]) throws -> Action {
    guard case .locate(let g, let s) = self else { return self }
    let box = try LabelBox.locate(s, in: labels)
    return g == .mark ? .mark(box.center, 110, 100, "circle", "blue", s) : .pointer(g, box.center)
  }
  enum Field: String, CodingKey, CaseIterable {
    case name, x, y, x2, y2, points, width, height, shape, color, label, dy, text, key, ms, review,
      expectedEffect
  }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: Field.self)
    func number(_ key: Field, _ min: Int = 0, _ max: Int = 1000, _ fallback: Int? = nil) throws
      -> Int
    {
      if !c.contains(key), let fallback { return fallback }
      let v = try c.decode(Double.self, forKey: key)
      guard v >= Double(min), v <= Double(max) else { throw Failure.invalid }
      return Int(floor(v + 0.5))
    }
    func string(_ key: Field, _ max: Int) throws -> String {
      try c.decode(String.self, forKey: key).checked(max)
    }
    func p() throws -> Point { try Point(number(.x), number(.y)) }
    func end() throws -> Point { try Point(number(.x2), number(.y2)) }
    let name = try string(.name, 20)
    var allowed: Set<Field> = [.name, .review, .expectedEffect]
    if c.contains(.review) { _ = try string(.review, 160) }
    if c.contains(.expectedEffect) { _ = try string(.expectedEffect, 240) }
    let color = try c.decodeIfPresent(String.self, forKey: .color) ?? "blue"
    guard ["blue", "red", "green", "amber", "white", "black"].contains(color) else {
      throw Failure.invalid
    }
    let label = c.contains(.label) ? try string(.label, 100) : nil
    if ["mark", "arrow", "draw"].contains(name) { allowed.formUnion([.color, .label]) }
    switch name {
    case "move", "doubleClick", "click", "rightClick":
      allowed.formUnion([.x, .y])
      self = .pointer(Gesture(rawValue: name)!, try p())
    case "drag", "arrow":
      allowed.formUnion([.x, .y, .x2, .y2])
      self = try name == "drag" ? .drag(p(), end()) : .arrow(p(), end(), color, label)
    case "draw":
      allowed.insert(.points)
      let pairs = try c.decode([[Double]].self, forKey: .points)
      guard (2...100).contains(pairs.count) else { throw Failure.invalid }
      self = .draw(
        try pairs.map { a in
          guard a.count == 2, a.allSatisfy({ (0...1000).contains($0) }) else {
            throw Failure.invalid
          }
          return Point(Int(a[0].rounded()), Int(a[1].rounded()))
        }, color, label)
    case "mark":
      allowed.formUnion([.x, .y, .width, .height, .shape])
      let shape = try c.decodeIfPresent(String.self, forKey: .shape) ?? "circle"
      guard ["circle", "label", "box"].contains(shape) else { throw Failure.invalid }
      self = try .mark(
        p(), number(.width, 4, 1000, 110), number(.height, 4, 1000, 100), shape, color, label)
    case "scroll":
      allowed.formUnion([.dy, .x, .y])
      let d = try number(.dy, -1200, 1200)
      guard d != 0 else { throw Failure.invalid }
      self = .scroll(d, c.contains(.x) || c.contains(.y) ? try p() : nil)
    case "key":
      allowed.insert(.key)
      let k = try string(.key, 32)
      guard Self.keys.contains(k) else { throw Failure.invalid }
      self = .key(k)
    case "type":
      allowed.insert(.text)
      self = .type(try string(.text, 500))
    case "clear": self = .clear
    case "wait":
      allowed.insert(.ms)
      self = .wait(try number(.ms, 50, 3000, 450))
    case "done":
      allowed.insert(.text)
      self = .done(c.contains(.text) ? try string(.text, 600) : "已完成")
    default: throw Failure.invalid
    }
    let raw = try decoder.container(keyedBy: AnyKey.self)
    guard
      raw.allKeys.allSatisfy({ k in Field(rawValue: k.stringValue).map(allowed.contains) == true })
    else { throw Failure.invalid }
  }
  private struct AnyKey: CodingKey {
    let stringValue: String
    init?(stringValue: String) { self.stringValue = stringValue }
    var intValue: Int? { nil }
    init?(intValue: Int) { return nil }
  }
}
extension String {
  var trim: String { trimmingCharacters(in: .whitespacesAndNewlines) }
  func checked(_ n: Int) throws -> String {
    guard !isEmpty, utf16.count <= n,
      !unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 })
    else { throw Failure.invalid }
    return self
  }
}
