import Carbon
import SkydiveCore
import SwiftUI

final class Panel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}
@main struct Skydive: App {
  @NSApplicationDelegateAdaptor(Controller.self) var ui
  var body: some Scene { Settings { EmptyView() } }
}
@MainActor
final class Controller: NSObject, ObservableObject, NSApplicationDelegate, NSWindowDelegate {
  let panel = Panel(
    contentRect: CGRect(x: 50, y: 100, width: 394, height: 300),
    styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView], backing: .buffered,
    defer: false)
  var settings: NSWindow?, overlay: NSWindow?, picker: NSWindow?, canvas: NSWindow?
  lazy var monitor = Monitor(self)
  lazy var bridge = Bridge(self)
  private let session = Session()
  private let commands = AsyncStream.makeStream(of: (@MainActor @Sendable () async -> Void).self)
  private func enqueue(_ work: @escaping @MainActor @Sendable () async -> Void) {
    commands.continuation.yield(work)
  }
  private var previousApp: NSRunningApplication?
  enum SettingsTab: Hashable { case connections, permissions, activity }
  @Published var settingsTab: SettingsTab = .connections
  private var token = CancelToken()
  private var desktop: Desktop?
  private var voiceTask: Task<Void, Never>?
  private enum Dictation {
    case off
    case starting(Voice)
    case recording(Voice)
    case finalizing(Voice)
    var session: Voice? {
      switch self {
      case .off: nil
      case .starting(let v), .recording(let v), .finalizing(let v): v
      }
    }
  }
  @Published private var dictation: Dictation = .off
  var voiceBusy: Bool {
    if case .off = dictation { return false }
    return true
  }
  @Published var config = Configuration.load()
  @Published var phase: Phase = .idle
  @Published var draft = ""
  @Published var goal = ""
  @Published var message = ""
  @Published var log = [String]()
  @Published var guide = false
  @Published var practice = false
  @Published var clients = 0
  @Published var observations = 0
  @Published var region = CGDisplayBounds(CGMainDisplayID())
  @Published var marks = [Action]()
  let poster = Practice()
  var destination: String {
    var labels = [config.online ? config.model.url : String(localized: "Local commands")]
    if config.dual { labels.append(config.decision.url) }
    if config.online || config.dual {
      labels.insert(config.textOnly ? "OCR + AX" : "JPEG + OCR + AX", at: 0)
    }
    if practice {
      labels = [String(localized: "Practice · on device")]
    }
    if config.mcp {
      labels.append(
        "MCP · " + String(localized: "Clients") + " \(clients) · "
          + String(localized: "Observations") + " \(observations)")
    }
    return labels.joined(separator: "\n")
  }
  func applicationDidFinishLaunching(_ notification: Notification) {
    AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.15)
    Task { for await work in commands.stream { await work() } }
    Task { for await value in session.phases { update(value) } }
    panel.title = "Skydive Mac"
    panel.titleVisibility = .hidden
    panel.titlebarAppearsTransparent = true
    panel.level = .floating
    panel.hidesOnDeactivate = false
    panel.becomesKeyOnlyIfNeeded = true
    panel.isMovableByWindowBackground = true
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    let hosting = NSHostingView(rootView: PanelView(ui: self))
    hosting.sizingOptions = [.minSize, .maxSize, .intrinsicContentSize]
    panel.contentView = hosting
    panel.setContentSize(hosting.fittingSize)
    panel.center()
    show()
    monitor.start()
    monitor.register()
    if config.mcp {
      do { try bridge.set(true) } catch {
        config.mcp = false
        note(error.localizedDescription)
      }
    }
    Timer.scheduledTimer(withTimeInterval: 0.18, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.poll() }
    }
  }
  func observed() {
    observations += 1
    note(String(localized: "MCP observed screen") + " #\(observations)")
    show()
  }
  func poll() {
    monitor.refresh()
    if token.watchesFocus, !practice, let desktop,
      !desktop.unchanged() || IsSecureEventInputEnabled()
    {
      takeover(.focus)
    }
  }
  func applicationWillTerminate(_ notification: Notification) {
    token.cancel()
    try? bridge.set(false)
  }
  func show() { panel.orderFrontRegardless() }
  func resign() {
    panel.makeFirstResponder(nil)
    if panel.isKeyWindow {
      panel.orderOut(nil)
      show()
    }
  }
  func note(_ s: String) {
    message = s
    log.insert(s, at: 0)
    log = Array(log.prefix(100))
  }
  func update(_ value: Phase) {
    if value != .performing { monitor.watchFocus(nil) }
    if case .performing = value, case .awaitingApproval(let proposal) = phase {
      note(String(localized: "Allow") + " · " + proposal.action.summary)
    }
    phase = value
    switch value {
    case .awaitingApproval(let p):
      if !practice { monitor.watchFocus(p.target.pid) }
      note(p.action.summary)
      show()
    case .failed(let reason), .stopped(let reason): note(reason)
    case .idle: note(String(localized: "Ready"))
    default: message = ""
    }
  }
  func focusChanged() {
    if token.watchesFocus { takeover(.focus) }
  }
  func takeover(_ a: Activity) {
    if a == .escape {
      picker?.orderOut(nil)
      picker = nil
      stop()
      return
    }
    if case .starting = dictation { return }
    guard !practice else { return }
    if token.observe(a) { stop() }
  }
  func stop() { stop(reason: String(localized: "Stopped")) }
  func stop(reason: String) {
    token.cancel()
    monitor.watchFocus(nil)
    cancelVoice()
    enqueue { [session] in await session.stop(reason) }
  }
  private func cancelVoice() {
    voiceTask?.cancel()
    let old = dictation.session
    dictation = .off
    if let old { Task { try? await old.finish(cancel: true) } }
  }
  func pause() {
    if phase == .paused {
      let fresh = CancelToken()
      token = fresh
      desktop?.token = fresh
      enqueue { [session] in await session.resume(token: fresh) }
    } else {
      token.cancelIfPerforming()
      enqueue { [session] in await session.pause() }
    }
  }
  func allow(_ id: UUID) {
    resign()
    enqueue { [session] in await session.allow(id) }
  }
  func decision() throws -> DecisionClient? {
    guard config.dual else { return nil }
    let c = try config.decision.connection(decision: true)
    return try DecisionClient(Egress(c, key: Keys.read(c)))
  }
  func submit(_ text: String, explicit: [Action]) async throws {
    try await withCheckedThrowingContinuation { result in
      schedule(text, explicit: explicit) { result.resume(with: $0) }
    }
  }
  private func schedule(
    _ text: String, explicit: [Action]? = nil, revision: Bool = false, spoken: Bool = false,
    completion: @escaping @MainActor @Sendable (Result<Void, Error>) -> Void = { _ in }
  ) {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      if spoken {
        stop(reason: Failure.invalid.localizedDescription)
      } else {
        note(Failure.invalid.localizedDescription)
      }
      completion(.failure(Failure.invalid))
      return
    }
    cancelVoice()
    resign()
    if revision { token.prepareRevision() } else { token.cancel() }
    let fresh = CancelToken()
    token = fresh
    enqueue { [self] in
      do {
        try await start(text, explicit: explicit, revision: revision, spoken: spoken, fresh: fresh)
        completion(.success(()))
      } catch { completion(.failure(error)) }
    }
  }
  private func start(
    _ text: String, explicit: [Action]?, revision: Bool, spoken: Bool, fresh: CancelToken
  ) async throws {
    let previous = await session.previousScroll()
    try fresh.check()
    do {
      var local = explicit
      var planner: (any Planner)?
      let surface: any Surface
      if practice {
        desktop = nil
        surface = poster
        if local == nil {
          local = try LocalCommands.plan(text, anchors: Practice.anchors, voice: spoken)
        }
      } else {
        let screen = Desktop(
          self, fresh, images: !config.textOnly && (config.online || config.dual),
          mcp: explicit != nil)
        desktop = screen
        surface = screen
        if local == nil {
          local = try LocalCommands.quick(
            text, vision: config.online, ocr: true, previous: previous, guide: guide)
          if local == nil {
            if config.online {
              let c = try config.model.connection(decision: false)
              let model = ModelPlanner(
                try Egress(c, key: Keys.read(c)), instructions: config.instructions)
              if config.textOnly { planner = TextPlanner(model) } else { planner = model }
            } else {
              local = try LocalCommands.plan(text, voice: spoken)
            }
          }
        }
      }
      goal = text
      let job = Job(
        goal: text, local: local, planner: planner, decision: practice ? nil : try decision(),
        surface: surface, guide: guide)
      await session.start(job, token: fresh, revision: revision)
    } catch {
      await session.stop(error.localizedDescription)
      throw error
    }
  }
  func run(revision: Bool = false) {
    guard !voiceBusy, !revision || phase.canRevise else { return }
    schedule(draft, revision: revision)
  }
  func dictate() {
    switch dictation {
    case .starting, .finalizing: stop()
    case .recording(let voice):
      dictation = .finalizing(voice)
      voiceTask = Task { [voice] in
        do {
          try await voice.finish(cancel: false)
          guard dictation.session === voice, !Task.isCancelled else { return }
          dictation = .off
          voiceTask = nil
          schedule(voice.transcript, spoken: true)
        } catch { voiceFailed(error, voice) }
      }
    case .off:
      resign()
      token.cancel()
      token = CancelToken()
      let voice = Voice()
      dictation = .starting(voice)
      draft = ""
      enqueue { [session] in await session.listen() }
      voiceTask = Task { [voice] in
        do {
          try await Voice.authorize()
          try Task.checkCancellation()
          try await voice.start(
            config.language,
            partial: { [weak voice] text in
              guard let voice, self.dictation.session === voice else { return }
              self.draft = text
            },
            failure: { [weak voice] error in
              if let voice { self.voiceFailed(error, voice) }
            })
          if dictation.session === voice { dictation = .recording(voice) }
        } catch { voiceFailed(error, voice) }
      }
    }
  }
  private func voiceFailed(_ error: Error, _ voice: Voice) {
    guard dictation.session === voice else { return }
    stop(reason: error.localizedDescription)
  }
  private func rememberActivation() {
    if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() {
      previousApp = app
    }
  }
  private func restoreActivation() {
    guard NSApp.isActive, let app = previousApp, !app.isTerminated else { return }
    NSApp.yieldActivation(to: app)
    app.activate(options: [])
  }
  func windowWillClose(_ notification: Notification) {
    if notification.object as? NSWindow === settings { restoreActivation() }
  }
  func openSettings(_ tab: SettingsTab = .connections) {
    stop()
    rememberActivation()
    settingsTab = tab
    if let settings, settings.isVisible {
      settings.makeKeyAndOrderFront(nil)
      return
    }
    let window = NSWindow(
      contentViewController: NSHostingController(rootView: SettingsView(ui: self, draft: config)))
    window.title = String(localized: "Settings")
    window.isReleasedWhenClosed = false
    window.delegate = self
    settings = window
    window.center()
    window.makeKeyAndOrderFront(nil)
    NSApp.activate()
  }
  func togglePractice() {
    stop()
    practice.toggle()
    marks = []
    overlay?.orderOut(nil)
    if practice {
      rememberActivation()
      let window = NSWindow(
        contentViewController: NSHostingController(rootView: PosterView(poster: poster)))
      window.title = String(localized: "Practice")
      window.isReleasedWhenClosed = false
      window.styleMask.remove(.closable)
      canvas = window
      window.center()
      window.orderFrontRegardless()
      show()
    } else {
      canvas?.orderOut(nil)
      restoreActivation()
    }
  }
  func floating<V: View>(_ view: V, rect: CGRect, interactive: Bool) -> NSWindow {
    let screen = CGDisplayBounds(CGMainDisplayID())
    let frame = CGRect(
      x: rect.minX, y: screen.height - rect.maxY, width: rect.width, height: rect.height)
    let w = NSPanel(
      contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    w.isOpaque = false
    w.backgroundColor = .clear
    w.ignoresMouseEvents = !interactive
    w.hasShadow = false
    w.level = interactive ? .screenSaver : .statusBar
    w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    w.hidesOnDeactivate = false
    w.contentView = NSHostingView(rootView: view)
    w.setFrame(frame, display: true)
    w.orderFrontRegardless()
    return w
  }
  func annotate(_ a: Action) {
    if practice {
      try? poster.annotate(a)
      return
    }
    if a == .clear {
      marks = []
      overlay?.orderOut(nil)
      overlay = nil
      return
    }
    marks = Array((marks + [a]).suffix(100))
    if overlay == nil { overlay = floating(Overlay(ui: self), rect: region, interactive: false) }
  }
  func pick() {
    stop()
    annotate(.clear)
    let full = CGDisplayBounds(CGMainDisplayID())
    picker = floating(
      RegionPicker { [weak self] rect in
        self?.region = rect.width < 32 || rect.height < 32 ? full : rect.integral.intersection(full)
        self?.picker?.orderOut(nil)
        self?.picker = nil
      }, rect: full, interactive: true)
  }
}
