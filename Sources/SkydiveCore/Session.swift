import CoreGraphics
import Foundation
import Synchronization

public struct Target: Sendable, Equatable {
  public let pid: Int32, window: UInt32, frame: CGRect, focus: String, patch: Data, app: String,
    label: String, secure: Bool
  public init(
    pid: Int32, window: UInt32, frame: CGRect, focus: String, patch: Data, app: String,
    label: String, secure: Bool
  ) {
    self.pid = pid
    self.window = window
    self.frame = frame
    self.focus = focus
    self.patch = patch
    self.app = app
    self.label = label
    self.secure = secure
  }
}
public enum RiskPolicy {
  public static func check(_ a: Action, _ t: Target, secureInput: Bool) throws -> Bool {
    guard !secureInput, !(a.typing && t.secure) else { throw Failure.blocked }
    let text = (t.app + " " + t.label + " " + a.summary).lowercased()
    return t.secure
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
}
public enum Activity: Sendable { case move, panel, escape, focus, outside }
public final class CancelToken: Sendable {
  private enum Stage { case planning, waiting, posting, cancelled }
  private let stage = Mutex(Stage.planning)
  public init() {}
  public var cancelled: Bool { stage.withLock { $0 == .cancelled } }
  public func cancel() { stage.withLock { $0 = .cancelled } }
  public func observe(_ input: Activity) -> Bool {
    stage.withLock { state in
      if state == .cancelled { return false }
      if state != .posting && (input == .move || input == .panel) { return false }
      state = .cancelled
      return true
    }
  }
  fileprivate func transition(to phase: Phase) {
    stage.withLock { state in
      guard state != .cancelled else { return }
      switch phase {
      case .awaitingApproval: state = .waiting
      case .performing: state = .posting
      default: state = .planning
      }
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
  private var memory = [String]()
  private var index = 0, steps = 0
  private var scroll: LocalCommands.Scroll?
  private let now: @Sendable () -> Double
  private let publish: @Sendable (Phase) -> Void
  public init(
    now: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
    publish: @escaping @Sendable (Phase) -> Void = { _ in }
  ) {
    self.now = now
    self.publish = publish
  }
  private func reduce(_ next: Phase) {
    token.transition(to: next)
    phase = next
    publish(next)
  }
  private func interrupt(_ next: Phase) {
    token.cancel()
    worker?.cancel()
    worker = nil
    scroll = nil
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
        guard live == p.target else { throw Failure.changed }
        try await job.surface.perform(p, token: token)
        try token.check()
        record(p.action)
        plan()
      } catch { fail(error, token) }
    }
  }
}
