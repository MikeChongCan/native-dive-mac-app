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
      try await Input.perform(action, token: token, check: { _ in true }) { event in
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
    #expect(token.rechecking)
    #expect(token.watchesFocus)
    #expect(token.observe(input) == (input != .move && input != .panel))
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
    try await Input.perform(.key("primary+shift+z"), token: token, check: { _ in true }) { stroke in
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

@Test @MainActor func postingBoundary() async throws {
  for activity in [Activity.move, .panel] {
    let f = Fake()
    let s = Session()
    let token = CancelToken()
    await f.configure(block: true)
    await s.start(Job(goal: "test", local: [click], surface: f), token: token)
    let p = try await proposal(s)
    await s.allow(p.id)
    var posted = [Stroke]()
    do {
      try await Input.perform(
        click, token: token,
        check: { _ in
          if posted.isEmpty {
            #expect(token.rechecking)
            #expect(!token.observe(activity))
          }
          return true
        }
      ) { event in
        posted.append(event)
        if posted.count == 1 {
          #expect(!token.rechecking)
          #expect(!token.watchesFocus)
          #expect(token.observe(activity))
        }
      }
      Issue.record("Expected cancellation")
    } catch is CancellationError {}
    #expect(posted.count == 2)
    #expect(posted[0].release == posted[1])
    await s.stop()
  }
}

@Test func pauseDuringPlanning() async throws {
  let s = Session()
  let token = CancelToken()
  let f = Fake()
  await s.start(Job(goal: "pause", local: [.wait(50), click], surface: f), token: token)
  token.cancelIfPerforming()
  #expect(!token.cancelled)
  await s.pause()
  #expect(token.cancelled)
  #expect(await s.phase == .paused)
  let next = CancelToken()
  await f.configure(block: true)
  await s.resume(token: next)
  let p = try await proposal(s)
  await s.allow(p.id)
  next.cancelIfPerforming()
  #expect(next.cancelled)
  await s.stop()
}

@Test func orderedPhases() async throws {
  let s = Session()
  let f = Fake()
  await s.listen()
  await s.start(Job(goal: "one", local: [click], surface: f))
  let p = try await proposal(s)
  await s.pause()
  await s.resume()
  let q = try await proposal(s, excluding: p.id)
  await s.stop("end")
  var stream = s.phases.makeAsyncIterator()
  for expected in [
    Phase.listening, .planning, .awaitingApproval(p), .paused, .planning, .awaitingApproval(q),
    .stopped("end"),
  ] {
    #expect(await stream.next() == expected)
  }
}

@Test func revisionLifetime() async throws {
  let s = Session()
  let f = Fake()
  let model = Model()
  let job = Job(goal: "first", local: [.clear, click], surface: f)
  await s.start(job, revision: true)
  #expect(await s.phase == .idle)
  await s.start(job)
  _ = try await proposal(s)
  await s.pause()
  await s.start(Job(goal: "change", planner: model, surface: f), revision: true)
  _ = try await waitFor(s) { $0 == .stopped("Done") }
  #expect(await model.memories == [[Action.clear.summary]])
  #expect(await s.memory.isEmpty)
  await s.start(job, revision: true)
  #expect(await s.phase == .stopped("Done"))
  #expect(!Phase.idle.canRevise)
  #expect(!Phase.listening.canRevise)
}

@Test func spokenFollowUp() async throws {
  let f = Fake()
  let s = Session(now: { 10 })
  await s.start(Job(goal: "scroll", local: [.scroll(-380, nil)], surface: f))
  let p = try await proposal(s)
  await s.allow(p.id)
  _ = try await waitFor(s) { $0 == .idle }
  await s.listen()
  let previous = await s.previousScroll()
  #expect(
    try LocalCommands.quick("a little more", previous: previous, now: 11) == [.scroll(-200, nil)])
  await s.stop()
  #expect(await s.previousScroll() == nil)
}

@Test func guideRouting() throws {
  for command in ["click 30,40", "scroll down", "全选", "click \"Save\"", "find then type \"hello\""]
  {
    #expect(try LocalCommands.quick(command, ocr: true, guide: true) == nil)
  }
  #expect(try LocalCommands.quick("clear marks", guide: true) == [.clear])
  #expect(try LocalCommands.quick("全选", vision: false, guide: true) == [.key("primary+a")])
}

@Test @MainActor func windowChangesDuringDrag() async throws {
  var posted = [Stroke]()
  do {
    try await Input.perform(
      .drag(Point(1, 1), Point(301, 301)), token: CancelToken(),
      check: { requirement in
        #expect(requirement == .window)
        return posted.count < 2
      }
    ) { posted.append($0) }
    Issue.record("Expected refusal")
  } catch Failure.blocked {}
  #expect(
    posted == [
      .button(Point(1, 1), right: false, count: 1, down: true), .drag(Point(11, 11)),
      .button(Point(11, 11), right: false, count: 1, down: false),
    ])
}

@Test @MainActor func focusOnTriggerOnly() async throws {
  for key in ["primary+f", "primary+t", "tab", "enter"] {
    var checks = 0
    var posted = [Stroke]()
    try await Input.perform(
      .key(key), token: CancelToken(),
      check: { requirement in
        if requirement == .focus { checks += 1 }
        return checks <= 1
      }
    ) { posted.append($0) }
    #expect(checks == 1)
    #expect(try posted == Input.events(.key(key)))
  }
  var count = 0
  var posted = [Stroke]()
  do {
    try await Input.perform(
      .type("ab"), token: CancelToken(),
      check: { requirement in
        if requirement == .focus { count += 1 }
        return count == 1
      }
    ) { posted.append($0) }
    Issue.record("Expected refusal")
  } catch Failure.blocked {}
  #expect(posted == [.unicode([97], down: true), .unicode([97], down: false)])
}

@Test @MainActor func scrollMoveFirst() async throws {
  var posted = [Stroke]()
  try await Input.perform(.scroll(100, nil), token: CancelToken(), check: { $0 == .window }) {
    posted.append($0)
  }
  #expect(posted == [.moveToScrollTarget, .scroll(100, nil)])
}

@Test func clippedTypingPosition() throws {
  let window = CGRect(x: 10, y: 10, width: 100, height: 80)
  let region = CGRect(x: 40, y: 40, width: 100, height: 100)
  #expect(
    try Target.typingPoint(
      field: CGRect(x: 0, y: 60, width: 60, height: 9000), window: window, region: region)
      == CGPoint(x: 50, y: 75))
  #expect(
    try Target.typingPoint(
      field: CGRect(x: 0, y: 0, width: 10, height: 10), window: window, region: region)
      == CGPoint(x: 75, y: 65))
  #expect(throws: Failure.self) {
    try Target.typingPoint(field: nil, window: window, region: .zero)
  }
}

@Test func reviseDuringPlanning() async throws {
  let session = Session()
  let surface = Fake()
  let token = CancelToken()
  let model = Model()
  await session.start(
    Job(goal: "original", local: [.clear, .wait(3000)], surface: surface), token: token)
  _ = try await waitFor(session) { $0 == .planning }
  for _ in 0..<500 {
    if await session.memory == [Action.clear.summary] { break }
    try await Task.sleep(for: .milliseconds(2))
  }
  #expect(await session.memory == [Action.clear.summary])
  token.prepareRevision()
  #expect(!token.cancelled)
  await session.start(Job(goal: "replacement", planner: model, surface: surface), revision: true)
  #expect(token.cancelled)
  _ = try await waitFor(session) { $0 == .stopped("Done") }
  #expect(await model.memories == [[Action.clear.summary]])
}

@Test @MainActor func revisionStopsPostingImmediately() async throws {
  let token = CancelToken()
  var posted = [Stroke]()
  do {
    try await Input.perform(.key("primary+f"), token: token, check: { _ in true }) { event in
      posted.append(event)
      if posted.count == 1 { token.prepareRevision() }
    }
    Issue.record("Expected interruption")
  } catch is CancellationError {}
  #expect(posted == [.key("primary", down: true), .key("primary", down: false)])
}

@Test func standaloneShortcutModifiersCancel() {
  for code: Int64 in [55, 58, 54, 61] {
    var shortcut = PanelShortcut()
    let token = CancelToken()
    let down = shortcut.modifier(code, down: true, inPanel: false)
    #expect(!token.observe(down ? .panel : .outside))
    let up = shortcut.modifier(code, down: false, inPanel: false)
    #expect(token.observe(up ? .panel : .outside))
  }
}

@Test func showPanelShortcutPreservesApproval() {
  var shortcut = PanelShortcut()
  let chord = [
    shortcut.modifier(58, down: true, inPanel: false),
    shortcut.modifier(55, down: true, inPanel: false),
    shortcut.showKeyDown(flags: [.maskAlternate, .maskCommand]),
    shortcut.modifier(55, down: false, inPanel: false),
    shortcut.modifier(58, down: false, inPanel: false),
  ]
  #expect(chord.allSatisfy { $0 })
  let incomplete = [
    shortcut.modifier(55, down: true, inPanel: false),
    shortcut.showKeyDown(flags: [.maskCommand]),
    shortcut.modifier(55, down: false, inPanel: false),
  ]
  #expect(incomplete == [true, false, false])
  let panelPress = shortcut.modifier(58, down: true, inPanel: true)
  let panelRelease = shortcut.modifier(58, down: false, inPanel: false)
  #expect(panelPress && panelRelease)
}
