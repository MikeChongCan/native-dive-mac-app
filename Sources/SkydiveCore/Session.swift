import CoreGraphics
import Foundation
import ImageIO
import Synchronization

public struct Target: Sendable, Equatable {
  public let pid: Int32, window: UInt32, frame: CGRect, focus: String?, patch: Data, app: String,
    label: String, secure: Bool
  public struct Endpoint: Sendable, Equatable {
    public let patch: Data, label: String, secure: Bool
    public init(patch: Data, label: String, secure: Bool) {
      self.patch = patch
      self.label = label
      self.secure = secure
    }
  }
  public let end: Endpoint?
  public init(
    pid: Int32, window: UInt32, frame: CGRect, focus: String?, patch: Data, app: String,
    label: String, secure: Bool, end: Endpoint? = nil
  ) {
    self.end = end
    self.pid = pid
    self.window = window
    self.frame = frame
    self.focus = focus
    self.patch = patch
    self.app = app
    self.label = label
    self.secure = secure
  }
  public func matches(_ other: Target) -> Bool {
    guard pid == other.pid, window == other.window, frame == other.frame, focus == other.focus,
      secure == other.secure, app == other.app, label == other.label,
      Self.similar(patch, other.patch)
    else { return false }
    switch (end, other.end) {
    case (nil, nil): return true
    case (let a?, let b?):
      return a.label == b.label && a.secure == b.secure && Self.similar(a.patch, b.patch)
    default: return false
    }
  }
  private static func similar(_ a: Data, _ b: Data) -> Bool {
    if a == b { return true }
    func decode(_ data: Data) -> CGImage? {
      guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
      return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
    guard let lhs = decode(a), let rhs = decode(b), lhs.width == rhs.width, lhs.height == rhs.height
    else { return false }
    let width = lhs.width
    let height = lhs.height
    func pixels(_ image: CGImage) -> [UInt8]? {
      guard
        let ctx = CGContext(
          data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return nil }
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      guard let data = ctx.data else { return nil }
      return withExtendedLifetime(ctx) {
        Array(UnsafeRawBufferPointer(start: data, count: width * height * 4))
      }
    }
    guard let x = pixels(lhs), let y = pixels(rhs) else { return false }
    return similarPixels(x, y, width: width)
  }
  // Ignore slight hover tint and narrow caret changes, not displaced glyphs.
  static func similarPixels(_ a: [UInt8], _ b: [UInt8], width: Int) -> Bool {
    guard width > 0, a.count == b.count, !a.isEmpty, a.count % 4 == 0 else { return false }
    var changed = 0
    var left = width
    var right = 0
    for i in stride(from: 0, to: a.count, by: 4) {
      if (0..<3).contains(where: { abs(Int(a[i + $0]) - Int(b[i + $0])) > 18 }) {
        changed += 1
        let column = i / 4 % width
        left = min(left, column)
        right = max(right, column)
      }
    }
    return changed <= a.count / 4 / 500 || (right - left <= 1 && changed <= 64)
  }
  public static func typingPoint(field: CGRect?, window: CGRect, region: CGRect) throws -> CGPoint {
    let visible = window.intersection(region)
    guard !visible.isEmpty else { throw Failure.blocked }
    let clipped = field?.intersection(visible) ?? .null
    let area = clipped.isEmpty ? visible : clipped
    return CGPoint(x: area.midX, y: area.midY)
  }
}
public enum RiskPolicy {
  public static func check(_ a: Action, _ t: Target, secureInput: Bool) throws -> Bool {
    guard !secureInput, !(a.typing && (t.secure || t.focus == nil)) else { throw Failure.blocked }
    let text = (t.app + " " + t.label + " " + (t.end?.label ?? "") + " " + a.summary).lowercased()
    return t.secure || t.end?.secure == true
      || [
        "terminal", "iterm", "warp", "ghostty", "kitty", "alacritty", "终端", "password", "keychain",
        "bitwarden", "lastpass", "keepass", "dashlane", "system settings", "systempreferences",
        "系统设置", "send", "submit", "delete", "remove", "pay", "purchase", "transfer", "credential",
        "login", "sign in", "token", "passcode", "secret", "api key", "发送", "提交", "删除", "移除", "支付",
        "付款", "购买", "转账", "登录", "密码", "钥匙串", "凭据", "验证码", "密钥",
      ].contains { text.contains($0) }
  }
}
public struct Proposal: Sendable, Equatable, Identifiable {
  public let id = UUID()
  public let action: Action, target: Target, risky: Bool
}
public enum Phase: Sendable, Equatable {
  case idle, listening, planning
  case awaitingApproval(Proposal)
  case performing, paused
  case stopped(String)
  case failed(String)
  public var canRevise: Bool {
    switch self {
    case .planning, .awaitingApproval, .performing, .paused: true
    default: false
    }
  }
}
public enum Activity: Sendable { case move, panel, escape, focus, outside }
public final class CancelToken: Sendable {
  private enum Stage { case planning, waiting, rechecking, posting, replacing, cancelled }
  private let stage = Mutex(Stage.planning)
  public init() {}
  public var cancelled: Bool { stage.withLock { $0 == .cancelled || $0 == .replacing } }
  fileprivate var replacing: Bool { stage.withLock { $0 == .replacing } }
  // Session.start retires a planning worker together with installing its successor.
  // An input worker must stop immediately without ending the job and clearing memory.
  public func prepareRevision() {
    stage.withLock {
      if $0 == .posting || $0 == .rechecking { $0 = .replacing }
    }
  }
  public func cancel() { stage.withLock { $0 = .cancelled } }
  public func observe(_ input: Activity) -> Bool {
    stage.withLock { state in
      if state == .cancelled || state == .replacing { return false }
      if state != .posting && (input == .move || input == .panel) { return false }
      state = .cancelled
      return true
    }
  }
  fileprivate func transition(to phase: Phase) {
    stage.withLock { state in
      guard state != .cancelled, state != .replacing else { return }
      switch phase {
      case .awaitingApproval: state = .waiting
      case .performing: state = .rechecking
      default: state = .planning
      }
    }
  }
  public var watchesFocus: Bool { stage.withLock { $0 == .waiting || $0 == .rechecking } }
  var rechecking: Bool { stage.withLock { $0 == .rechecking } }
  public func cancelIfPerforming() {
    stage.withLock { if $0 == .rechecking || $0 == .posting { $0 = .cancelled } }
  }
  func beginPosting() throws {
    try stage.withLock { state in
      guard state != .cancelled, state != .replacing else { throw CancellationError() }
      state = .posting
    }
  }
  public func check() throws { if cancelled || Task.isCancelled { throw CancellationError() } }
}

public struct Observation: Sendable {
  public let labels: [LabelBox], image: Data?
  public init(labels: [LabelBox] = [], image: Data? = nil) {
    self.labels = labels
    self.image = image
  }
}
public protocol Planner: Sendable {
  func next(goal: String, screen: Observation, memory: [String], guide: Bool) async throws -> Action
}
public protocol Decision: Sendable {
  func vet(goal: String, action: Action, screen: Observation) async throws
}
public protocol Surface: Sendable {
  func capture() async throws -> Observation
  func target(_ action: Action, recheck: Bool) async throws -> Target
  func secureInput() async -> Bool
  func perform(_ proposal: Proposal, token: CancelToken) async throws
  func annotate(_ action: Action) async throws
}
public struct Job: Sendable {
  let goal: String, local: [Action]?, planner: (any Planner)?, decision: (any Decision)?,
    surface: any Surface, guide: Bool
  public init(
    goal: String, local: [Action]? = nil, planner: (any Planner)? = nil,
    decision: (any Decision)? = nil, surface: any Surface, guide: Bool = false
  ) {
    self.goal = goal
    self.local = local
    self.planner = planner
    self.decision = decision
    self.surface = surface
    self.guide = guide
  }
}
public actor Session {
  public private(set) var phase: Phase = .idle
  private var token = CancelToken()
  private var job: Job?
  private var worker: Task<Void, Never>?
  private(set) var memory = [String]()
  private var index = 0, steps = 0
  private var scroll: LocalCommands.Scroll?
  private let now: @Sendable () -> Double
  private let updates = AsyncStream.makeStream(of: Phase.self)
  public nonisolated var phases: AsyncStream<Phase> { updates.stream }
  public init(now: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) {
    self.now = now
  }
  private func reduce(_ next: Phase) {
    token.transition(to: next)
    phase = next
    updates.continuation.yield(next)
  }
  private func interrupt(_ next: Phase) {
    token.cancel()
    worker?.cancel()
    worker = nil
    if next != .listening { scroll = nil }
    if next != .paused {
      job = nil
      memory = []
    }
    reduce(next)
  }
  public func stop(_ reason: String = String(localized: "Stopped")) { interrupt(.stopped(reason)) }
  public func listen() { interrupt(.listening) }
  public func pause() {
    guard job != nil else { return }
    if phase == .performing {
      stop()
      return
    }
    interrupt(.paused)
  }
  public func resume(token fresh: CancelToken = CancelToken()) {
    guard phase == .paused, job != nil else { return }
    token = fresh
    plan()
  }
  public func previousScroll() -> LocalCommands.Scroll? { scroll }
  public func start(
    _ request: Job, token fresh: CancelToken = CancelToken(), revision: Bool = false
  ) {
    guard !revision || phase.canRevise else { return }
    let history = revision ? memory : []
    token.cancel()
    worker?.cancel()
    token = fresh
    job = request
    index = 0
    steps = 0
    memory = history
    scroll = nil
    plan()
  }
  private func plan() {
    reduce(.planning)
    worker = Task { [token] in await self.advance(token) }
  }
  private func advance(_ current: CancelToken) async {
    guard current === token, let job else { return }
    do {
      while true {
        try current.check()
        guard steps < 24 else { throw Failure.limit }
        steps += 1
        let a: Action
        var screen: Observation?
        if let list = job.local {
          guard index < list.count else {
            finish()
            return
          }
          a = list[index]
        } else {
          guard let planner = job.planner else { throw Failure.invalid }
          let shot = try await job.surface.capture()
          try current.check()
          screen = shot
          a = try await planner.next(goal: job.goal, screen: shot, memory: memory, guide: job.guide)
        }
        try current.check()
        if job.guide && a.input { throw Failure.blocked }
        if case .done(let message) = a {
          finish(message)
          return
        }
        if case .locate = a, screen == nil { screen = try await job.surface.capture() }
        try current.check()
        let action = try a.resolved(screen?.labels ?? [])
        if action.input {
          if screen == nil { screen = try await job.surface.capture() }
          try current.check()
          let t = try await job.surface.target(action, recheck: false)
          let red = try RiskPolicy.check(action, t, secureInput: await job.surface.secureInput())
          try current.check()
          if let d = job.decision, let screen {
            try await d.vet(goal: job.goal, action: action, screen: screen)
          }
          try current.check()
          reduce(.awaitingApproval(Proposal(action: action, target: t, risky: red)))
          return
        }
        if case .wait(let ms) = action {
          try await Task.sleep(for: .milliseconds(ms))
        } else {
          try await job.surface.annotate(action)
        }
        try current.check()
        record(action)
      }
    } catch { fail(error, current) }
  }
  private func finish(_ message: String? = nil) {
    job = nil
    memory = []
    token.cancel()
    reduce(message.map { .stopped($0) } ?? .idle)
  }
  private func record(_ a: Action) {
    index += 1
    memory = Array((memory + [a.summary]).suffix(6))
    if job?.local != nil, case .scroll(let d, _) = a {
      scroll = .init(d, now())
    } else {
      scroll = nil
    }
  }
  private func fail(_ error: Error, _ current: CancelToken) {
    guard current === token, job != nil, phase != .paused else { return }
    if current.cancelled {
      if current.replacing { return }
      stop(String(localized: "Cancelled"))
      return
    }
    if error as? Failure == .changed {
      plan()
      return
    }
    interrupt(.failed(error.localizedDescription))
  }
  public func allow(_ id: UUID) {
    guard case .awaitingApproval(let p) = phase, p.id == id, let job, !token.cancelled else {
      return
    }
    reduce(.performing)
    worker = Task { [token] in
      do {
        try token.check()
        let live = try await job.surface.target(p.action, recheck: true)
        try token.check()
        _ = try RiskPolicy.check(p.action, live, secureInput: await job.surface.secureInput())
        try token.check()
        guard live.matches(p.target) else { throw Failure.changed }
        try await job.surface.perform(p, token: token)
        try token.check()
        record(p.action)
        plan()
      } catch { fail(error, token) }
    }
  }
}
