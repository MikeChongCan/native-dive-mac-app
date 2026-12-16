import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import SkydiveCore

private func target(_ data: Data = Data(), field: String? = "field", end: Target.Endpoint? = nil)
  -> Target
{
  Target(
    pid: 12, window: 15, frame: .zero, focus: field, patch: data, app: "Editor", label: "Source",
    secure: false, end: end)
}
@Test func dragDestination() throws {
  let drag = Action.drag(Point(2, 2), Point(20, 20))
  let start = target(end: .init(patch: Data([1]), label: "Delete", secure: false))
  #expect(try RiskPolicy.check(drag, start, secureInput: false))
  #expect(!start.matches(target()))
  #expect(!start.matches(target(end: .init(patch: Data([1]), label: "Other", secure: false))))
  #expect(!start.matches(target(end: .init(patch: Data([2]), label: "Delete", secure: false))))
  #expect(!start.matches(target(end: .init(patch: Data([1]), label: "Delete", secure: true))))
  #expect(start.matches(start))
}

@Test func optionalField() throws {
  let t = target(field: nil)
  #expect(t.matches(t))
  #expect(!t.matches(target()))
  #expect(!target().matches(t))
  for action in [Action.pointer(.click, Point(1, 2)), .scroll(-1, nil)] {
    #expect(try !RiskPolicy.check(action, t, secureInput: false))
  }
  for action in [Action.type("hi"), .key("enter")] {
    #expect(throws: Failure.self) { try RiskPolicy.check(action, t, secureInput: false) }
  }
}

private func patch(_ glyph: String, caret: Bool = false, background: CGFloat = 1) throws -> Data {
  let ctx = try #require(
    CGContext(
      data: nil, width: 72, height: 48, bitsPerComponent: 8, bytesPerRow: 288,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
  )
  ctx.setFillColor(gray: background, alpha: 1)
  ctx.fill(CGRect(x: 0, y: 0, width: 72, height: 48))
  ctx.setFillColor(gray: 0, alpha: 1)
  for (row, line) in glyph.split(separator: "/").enumerated() {
    for (column, pixel) in line.enumerated() where pixel == "#" {
      ctx.fill(CGRect(x: 16 + column * 3, y: 28 - row * 3, width: 3, height: 3))
    }
  }
  if caret { ctx.fill(CGRect(x: 30, y: 12, width: 2, height: 21)) }
  let data = NSMutableData()
  let output = try #require(
    CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
  let image = try #require(ctx.makeImage())
  CGImageDestinationAddImage(output, image, nil)
  try #require(CGImageDestinationFinalize(output))
  return data as Data
}
@Test func caretAndLabel() throws {
  let e = "###/#../##./#../###"
  let f = "###/#../##./#../#.."
  let a = target(try patch(e))
  let b = target(try patch(e, caret: true))
  #expect(a != b)
  #expect(a.matches(b))
  #expect(try a.matches(target(patch(e, background: 0.97))))
  #expect(try !a.matches(target(patch(f))))
}
