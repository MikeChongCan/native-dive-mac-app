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
@MainActor final class Controller: NSObject, ObservableObject, NSApplicationDelegate {
  let panel = Panel(
    contentRect: CGRect(x: 50, y: 100, width: 394, height: 300),
    styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView], backing: .buffered,
    defer: false)
  var settings: NSWindow?, overlay: NSWindow?, picker: NSWindow?, canvas: NSWindow?
  lazy var monitor = Monitor(self)
  lazy var bridge = Bridge(self)
  private lazy var session = Session(publish: { [weak self] value in
    Task { @MainActor in self?.update(value) }
  })
  private var token = CancelToken()
  private var desktop: Desktop?
  private var speech: Voice?, voiceTask: Task<Void, Never>?
  @Published var config = Configuration.load()
  @Published var phase: Phase = .idle
  @Published var draft = ""
  @Published var goal = ""
  @Published var message = ""
  @Published var log = [String]()
  @Published var tapFailed = false
  @Published var control = false
  @Published var guide = false
  @Published var practice = false
  @Published var recording = false
  @Published var clients = 0
  @Published var observations = 0
  @Published var region = CGDisplayBounds(CGMainDisplayID())
  @Published var marks = [Action]()
  let poster = Practice()
  var destination: String {
    if practice && !config.mcp { return String(localized: "Practice · on device") }
    var labels = [config.online ? config.model.url : String(localized: "Local commands")]
    if config.dual { labels.append(config.decision.url) }
    if config.online || config.dual {
      labels.insert(config.textOnly ? "OCR + AX" : "JPEG + OCR + AX", at: 0)
    }
    if practice {
      labels =
        [String(localized: "Practice · on device")] + (config.dual ? [config.decision.url] : [])
    }
    if config.mcp {
      labels.append(
        "MCP · " + String(localized: "Clients") + " \(clients) · "
          + String(localized: "Observations") + " \(observations)")
    }
    return labels.joined(separator: "\n")
  }
  func applicationDidFinishLaunching(_ notification: Notification) {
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
    if control && !monitor.ready {
      control = false
      tapFailed = true
      takeover(.outside)
    }
    if case .awaitingApproval = phase, !practice, let desktop,
      !desktop.unchanged() || IsSecureEventInputEnabled()
    {
      takeover(.focus)
    }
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
    monitor.watchFocus(nil)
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
  func takeover(_ a: Activity) {
    if a == .escape {
      picker?.orderOut(nil)
      picker = nil
      stop()
      return
    }
    guard !practice else { return }
    if token.observe(a) { stop() }
  }
  func stop() { stop(reason: String(localized: "Stopped")) }
  func stop(reason: String) {
    token.cancel()
    monitor.watchFocus(nil)
    voiceTask?.cancel()
    if let speech { Task { try? await speech.finish(cancel: true) } }
    speech = nil
    recording = false
    Task { await session.stop(reason) }
  }
  func pause() {
    if phase == .paused {
      let fresh = CancelToken()
      token = fresh
      desktop?.token = fresh
      Task { await session.resume(token: fresh) }
    } else {
      token.cancel()
      Task { await session.pause() }
    }
  }
  func allow(_ id: UUID) {
    resign()
    Task { await session.allow(id) }
  }
  func decision() throws -> DecisionClient? {
    guard config.dual else { return nil }
    let c = try config.decision.connection(decision: true)
    return try DecisionClient(Egress(c, key: Keys.read(c)))
  }
  func submit(
    _ text: String, explicit: [Action]? = nil, revision: Bool = false, spoken: Bool = false
  ) async throws {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw Failure.invalid
    }
    if let speech {
      voiceTask?.cancel()
      self.speech = nil
      recording = false
      Task { try? await speech.finish(cancel: true) }
    }
    resign()
    token.cancel()
    let fresh = CancelToken()
    token = fresh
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
            text, vision: config.online, ocr: true, previous: previous)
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
  func run(revision: Bool = false, spoken: Bool = false) {
    let value = draft
    Task {
      do { try await submit(value, revision: revision, spoken: spoken) } catch {
        note(error.localizedDescription)
      }
    }
  }
  func dictate() {
    if let voice = speech {
      guard voice.engine.isRunning, recording else {
        stop()
        return
      }
      recording = false
      voiceTask = Task {
        do {
          try await voice.finish(cancel: false)
          try Task.checkCancellation()
          speech = nil
          run(spoken: true)
        } catch { if !Task.isCancelled { stop(reason: error.localizedDescription) } }
      }
      return
    }
    stop()
    resign()
    token = CancelToken()
    let voice = Voice()
    speech = voice
    draft = ""
    recording = true
    voiceTask = Task {
      await session.listen()
      do { try await voice.start(config.language) { self.draft = $0 } } catch {
        if !Task.isCancelled { stop(reason: error.localizedDescription) }
      }
    }
  }
  func openSettings() {
    stop()
    if let settings, settings.isVisible {
      settings.makeKeyAndOrderFront(nil)
      return
    }
    let window = NSWindow(
      contentViewController: NSHostingController(rootView: SettingsView(ui: self, draft: config)))
    window.title = String(localized: "Settings")
    window.isReleasedWhenClosed = false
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
