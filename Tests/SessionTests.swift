import CoreGraphics
import Foundation
import Testing

@testable import SkydiveCore

private let click = Action.pointer(.click, Point(100, 200))
private func snapshot(_ app: String = "Editor", secure: Bool = false, patch: UInt8 = 1) -> Target {
  Target(
    pid: 5, window: 7, frame: .zero, focus: "field", patch: Data([patch]), app: app, label: "Title",
    secure: secure)
}
private actor Fake: Surface {
  var performed = [Action](), annotations = [Action]()
  var captures = 0
  var secure = false
  var field = false
  var changed = false
  var block = false
  func configure(
    secure: Bool = false, field: Bool = false, changed: Bool = false, block: Bool = false
  ) {
    self.secure = secure
    self.field = field
    self.changed = changed
    self.block = block
  }
  func secureInput() -> Bool { secure }
  func capture() -> Observation {
    captures += 1
    return Observation()
  }
  func target(_ action: Action, recheck: Bool) async throws -> Target {
    if recheck && block { try await Task.sleep(for: .seconds(10)) }
    return snapshot(secure: field, patch: changed && recheck ? 2 : 1)
  }
  func perform(_ p: Proposal, token: CancelToken) throws {
    try token.check()
    performed.append(p.action)
  }
  func annotate(_ action: Action) { annotations.append(action) }
}
private struct Check: Decision {
  let veto: Bool
  func vet(goal: String, action: Action, screen: Observation) throws {
    if veto { throw Failure.blocked }
  }
}
private func waitFor(_ session: Session, _ test: (Phase) -> Bool) async throws -> Phase {
  for _ in 0..<500 {
    let phase = await session.phase
    if test(phase) { return phase }
    try await Task.sleep(for: .milliseconds(2))
  }
  Issue.record("Unexpected phase \(await session.phase)")
  throw Failure.limit
}
private func proposal(_ s: Session, excluding: UUID? = nil) async throws -> Proposal {
  let state = try await waitFor(s) {
    if case .awaitingApproval(let p) = $0 { return p.id != excluding }
    return false
  }
  guard case .awaitingApproval(let p) = state else { throw Failure.invalid }
  return p
}
@Test func consent() async throws {
  let f = Fake()
  let s = Session()
  let list: [Action] = [
    .pointer(.move, Point(1, 1)), click, .pointer(.doubleClick, Point(1, 1)),
    .pointer(.rightClick, Point(1, 1)), .drag(Point(1, 1), Point(2, 2)), .scroll(200, nil),
    .key("primary+f"), .type("hello"),
  ]
  let j = Job(goal: "test", local: list, decision: Check(veto: false), surface: f)
  await s.start(j)
  let stale = try await proposal(s)
  await s.start(j)
  for (i, a) in list.enumerated() {
    let p = try await proposal(s)
    #expect(p.action == a)
    await s.allow(stale.id)
    #expect(await f.performed.count == i)
    async let first: Void = s.allow(p.id)
    async let second: Void = s.allow(p.id)
    _ = await (first, second)
  }
  _ = try await waitFor(s) { $0 == .idle }
  #expect(await f.performed == list)
}
@Test func cancellation() async throws {
  for input in [Activity.escape, .outside, .focus] {
    let f = Fake()
    let s = Session()
    let token = CancelToken()
    await s.start(Job(goal: "test", local: [click], surface: f), token: token)
    let p = try await proposal(s)
    #expect(!token.observe(.move))
    #expect(!token.observe(.panel))
    #expect(!token.cancelled)
    #expect(token.observe(input))
    await s.allow(p.id)
    #expect(await f.performed.isEmpty)
  }
}
@Test func changedAndStopped() async throws {
  let f = Fake()
  let s = Session()
  await f.configure(changed: true)
  await s.start(Job(goal: "test", local: [click], surface: f))
  let first = try await proposal(s)
  await s.allow(first.id)
  let second = try await proposal(s, excluding: first.id)
  #expect(await f.captures == 2)
  await f.configure(block: true)
  await s.allow(second.id)
  await s.stop()
  await s.resume()
  #expect(await f.performed.isEmpty)
  #expect(await s.phase == .stopped("Stopped"))
}
@Test func pauseResumeAndHistory() async throws {
  let f = Fake()
  let s = Session(now: { 45 })
  await s.listen()
  #expect(await s.phase == .listening)
  await s.start(Job(goal: "test", local: [.clear, .scroll(-100, nil)], surface: f))
  let p = try await proposal(s)
  await s.pause()
  #expect(await s.phase == .paused)
  await s.allow(p.id)
  await s.resume()
  let fresh = try await proposal(s, excluding: p.id)
  await s.allow(fresh.id)
  _ = try await waitFor(s) { $0 == .idle }
  #expect(await f.annotations == [.clear])
  #expect(await s.previousScroll()?.time == 45)
  await s.stop()
  #expect(await s.previousScroll() == nil)
}
@Test func safeguards() async throws {
  for i in 0...3 {
    let f = Fake()
    let s = Session()
    await f.configure(secure: i == 0, field: i == 1)
    await s.start(
      Job(
        goal: "test", local: [i == 0 ? click : .key("enter")], decision: Check(veto: i == 2),
        surface: f, guide: i == 3))
    _ = try await waitFor(s) {
      if case .failed = $0 { return true }
      return false
    }
    #expect(await f.performed.isEmpty)
    if i == 3 { #expect(await f.captures == 0) }
  }
  for name in [
    "Terminal", "1Password", "System Settings", "send", "delete", "pay", "credentials", "密码",
    "系统设置", "发送", "删除", "支付", "密钥",
  ] {
    #expect(try RiskPolicy.check(click, snapshot(name), secureInput: false))
  }
  #expect(try RiskPolicy.check(click, snapshot(secure: true), secureInput: false))
  #expect(throws: Failure.self) {
    try RiskPolicy.check(.type("a"), snapshot(secure: true), secureInput: false)
  }
}
@Test @MainActor func releaseOnCancel() async throws {
  for action in [Action.drag(Point(1, 1), Point(6, 6)), .key("primary+shift+z"), .type("文")] {
    let token = CancelToken()

    var posted = [Stroke]()
    do {
      try await Input.perform(action, token: token, check: { true }) { event in
        posted.append(event)
        if posted.count == 1 { token.cancel() }
      }
      Issue.record("Expected cancellation")
    } catch is CancellationError {}
    #expect(posted.count == 2)
    #expect(posted.first?.release == posted.last)
  }
}
private actor Model: Planner {
  var memories = [[String]]()
  func next(goal: String, screen: Observation, memory: [String], guide: Bool) -> Action {
    memories.append(memory)
    return memory.isEmpty ? click : .done("Done")
  }
}
@Test func recapture() async throws {
  let f = Fake()
  let s = Session()
  let model = Model()
  await s.start(Job(goal: "test", planner: model, surface: f))
  let p = try await proposal(s)
  await s.allow(p.id)
  _ = try await waitFor(s) { $0 == .stopped("Done") }
  #expect(await f.captures == 2)
  #expect(await model.memories == [[], [click.summary]])
  #expect(await s.previousScroll() == nil)
}

@Test func takeoverDuringRecheck() async throws {
  for input in [Activity.move, .panel, .outside, .focus, .escape] {
    let f = Fake()
    let s = Session()
    let token = CancelToken()
    await f.configure(block: true)
    await s.start(Job(goal: "test", local: [click], surface: f), token: token)
    let p = try await proposal(s)
    await s.allow(p.id)
    #expect(await s.phase == .performing)
    #expect(token.observe(input))
    await s.stop()
    #expect(await f.performed.isEmpty)
  }
}
@Test func secureAfterApproval() async throws {
  for secure in [true, false] {
    let f = Fake()
    let s = Session()
    await s.start(Job(goal: "test", local: [.type("test")], surface: f))
    let p = try await proposal(s)
    await f.configure(secure: secure, field: !secure)
    await s.allow(p.id)
    _ = try await waitFor(s) {
      if case .failed = $0 { return true }
      return false
    }
    #expect(await f.performed.isEmpty)
  }
}
@Test @MainActor func releaseAllModifiers() async throws {
  let token = CancelToken()
  var posted = [Stroke]()
  do {
    try await Input.perform(.key("primary+shift+z"), token: token, check: { true }) { stroke in
      posted.append(stroke)
      if posted.count == 2 { token.cancel() }
    }
    Issue.record("Expected interruption")
  } catch is CancellationError {}
  #expect(
    posted == [
      .key("primary", down: true), .key("shift", down: true), .key("shift", down: false),
      .key("primary", down: false),
    ])
}
private struct Endless: Planner {
  func next(goal: String, screen: Observation, memory: [String], guide: Bool) -> Action { .clear }
}
@Test func limit() async throws {
  let f = Fake()
  let s = Session()
  await s.start(Job(goal: "test", planner: Endless(), surface: f))
  _ = try await waitFor(s) {
    if case .failed = $0 { return true }
    return false
  }
  #expect(await f.captures == 24)
}
