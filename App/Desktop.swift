import AppKit
import Carbon
import ScreenCaptureKit
import SkydiveCore
import Vision

private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
  var v: CFTypeRef?
  guard AXUIElementCopyAttributeValue(element, name as CFString, &v) == .success else { return nil }
  return v
}
private func element(_ root: AXUIElement, _ name: String) throws -> AXUIElement {
  guard let value = attribute(root, name), CFGetTypeID(value) == AXUIElementGetTypeID() else {
    throw Failure.unavailable
  }
  return value as! AXUIElement
}
private func frame(_ element: AXUIElement) throws -> CGRect {
  var p = CGPoint.zero
  var s = CGSize.zero
  guard let pos = attribute(element, kAXPositionAttribute),
    let size = attribute(element, kAXSizeAttribute),
    CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
    AXValueGetValue(pos as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s)
  else { throw Failure.unavailable }
  return CGRect(origin: p, size: s)
}
private struct Focus {
  let pid: pid_t, window: AXUIElement, field: AXUIElement, rect: CGRect, secure: Bool, app: String
  @MainActor init() throws {
    guard AXIsProcessTrusted(), let front = NSWorkspace.shared.frontmostApplication,
      front.processIdentifier != getpid()
    else { throw Failure.unavailable }
    pid = front.processIdentifier
    app = (front.localizedName ?? "") + " " + (front.bundleIdentifier ?? "")
    let root = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(root, 0.15)
    window = try element(root, kAXFocusedWindowAttribute)
    field = try element(root, kAXFocusedUIElementAttribute)
    rect = try frame(window)
    secure = attribute(field, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole
  }
  func matches(_ other: Focus) -> Bool {
    pid == other.pid && rect == other.rect && CFEqual(window, other.window)
      && CFEqual(field, other.field) && secure == other.secure
  }
}
struct Capture {
  let image: CGImage, windows: [SCWindow], labels: [LabelBox]
  static func read(_ rect: CGRect, ocr: Bool) async throws -> Capture {
    guard CGPreflightScreenCaptureAccess(), CGDisplayBounds(CGMainDisplayID()).contains(rect) else {
      throw Failure.unavailable
    }
    let content = try await SCShareableContent.excludingDesktopWindows(
      false, onScreenWindowsOnly: true)
    guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
      throw Failure.unavailable
    }
    let excluded = content.applications.filter { $0.processID == getpid() }
    let filter = SCContentFilter(
      display: display, excludingApplications: excluded, exceptingWindows: [])
    let config = SCStreamConfiguration()
    config.sourceRect = rect
    config.width = Int(rect.width)
    config.height = Int(rect.height)
    config.showsCursor = false
    let image = try await SCScreenshotManager.captureImage(
      contentFilter: filter, configuration: config)
    var labels = [LabelBox]()
    if ocr {
      let request = VNRecognizeTextRequest()
      request.recognitionLanguages = ["en-US", "zh-Hans"]
      request.recognitionLevel = .accurate
      try VNImageRequestHandler(cgImage: image).perform([request])
      for r in request.results ?? [] {
        guard let text = r.topCandidates(1).first?.string else { continue }
        labels.append(
          LabelBox(
            text,
            Point(
              Int((1000 * r.boundingBox.midX).rounded()),
              Int((1000 * (1 - r.boundingBox.midY)).rounded()))))
      }
    }
    return Capture(image: image, windows: content.windows, labels: labels)
  }
  var jpeg: Data? {
    NSBitmapImageRep(cgImage: image).representation(
      using: .jpeg, properties: [.compressionFactor: 0.8])
  }
}
@MainActor final class Desktop: Surface {
  unowned let ui: Controller
  let rect: CGRect, images: Bool, mcp: Bool
  var token: CancelToken
  private var shot: Capture?, focus: Focus?, position: CGPoint?
  init(_ ui: Controller, _ token: CancelToken, images: Bool, mcp: Bool) {
    self.mcp = mcp
    self.ui = ui
    self.token = token
    self.rect = ui.region
    self.images = images
  }
  func capture() async throws -> Observation {
    try token.check()
    if mcp { ui.observed() }
    focus = try? Focus()
    let shot = try await Capture.read(rect, ocr: true)
    try token.check()
    self.shot = shot
    var labels = shot.labels
    if let f = focus, !f.secure, let box = try? frame(f.field),
      rect.contains(CGPoint(x: box.midX, y: box.midY)),
      let title = attribute(f.field, kAXTitleAttribute) as? String, !title.isEmpty,
      !labels.contains(where: { $0.text == title })
    {
      labels.append(
        LabelBox(
          title,
          Point(
            Int(1000 * (box.midX - rect.minX) / rect.width),
            Int(1000 * (box.midY - rect.minY) / rect.height))))
    }
    return Observation(labels: labels, image: images ? shot.jpeg : nil)
  }
  func secureInput() -> Bool { IsSecureEventInputEnabled() }
  func unchanged() -> Bool {
    guard let focus, let live = try? Focus() else { return false }
    return focus.matches(live)
  }
  func target(_ action: Action, recheck: Bool) async throws -> Target {
    guard ui.monitor.ready, !secureInput(), let focus, let shot else { throw Failure.unavailable }
    if recheck {
      ui.resign()
      if mcp { ui.observed() }
    }
    let current = recheck ? try await Capture.read(rect, ocr: false) : shot
    try token.check()
    guard unchanged() else { throw Failure.changed }
    let matches = current.windows.filter {
      $0.owningApplication?.processID == focus.pid && $0.frame == focus.rect && $0.windowLayer == 0
    }
    guard matches.count == 1, let w = matches.first else {
      throw recheck ? Failure.changed : Failure.unavailable
    }
    if !recheck {
      let field = (try? frame(focus.field)) ?? focus.rect
      let center = CGPoint(x: field.midX, y: field.midY)
      position =
        action.point?.inRect(rect)
        ?? (action.typing
          ? center
          : CGPoint(x: rect.intersection(focus.rect).midX, y: rect.intersection(focus.rect).midY))
    }
    guard let point = position, rect.contains(point) else { throw Failure.blocked }
    if case .drag(_, let end) = action {
      guard focus.rect.contains(end.inRect(rect)) else { throw Failure.blocked }
    }
    var label = attribute(focus.field, kAXTitleAttribute) as? String ?? ""
    var secure = focus.secure
    if !action.typing {
      var hit: AXUIElement?
      var pid: pid_t = 0
      guard focus.rect.contains(point),
        AXUIElementCopyElementAtPosition(
          AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success, let hit,
        AXUIElementGetPid(hit, &pid) == .success, pid == focus.pid
      else { throw Failure.blocked }
      if let window = try? element(hit, kAXWindowAttribute), !CFEqual(window, focus.window) {
        throw Failure.blocked
      }
      secure = secure || attribute(hit, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole
      label +=
        " "
        + ([kAXTitleAttribute, kAXDescriptionAttribute].compactMap { attribute(hit, $0) as? String })
        .joined(separator: " ")
    }
    let near = shot.labels.filter {
      let p = $0.center.inRect(rect)
      return abs(p.x - point.x) < 110 && abs(p.y - point.y) < 35
    }
    label += " " + near.map(\.text).joined(separator: " ")
    let area = CGRect(
      x: point.x - rect.minX - 36, y: point.y - rect.minY - 24, width: 72, height: 48
    ).integral
    guard let patch = current.image.cropping(to: area),
      let bytes = NSBitmapImageRep(cgImage: patch).representation(using: .png, properties: [:])
    else { throw Failure.unavailable }
    return Target(
      pid: focus.pid, window: w.windowID, frame: w.frame, focus: String(CFHash(focus.field)),
      patch: bytes, app: focus.app, label: label, secure: secure)
  }
  func perform(_ p: Proposal, token: CancelToken) async throws {
    guard unchanged(), !ui.panel.isKeyWindow else { throw Failure.changed }
    let poster = Poster(rect, position)
    // macOS reserves Command-Tab for app switching.
    if case .key(let key) = p.action, key.hasSuffix("+tab") { poster.tabShortcut = true }
    try await Input.perform(
      p.action, token: token,
      check: {
        self.ui.monitor.ready && !self.secureInput() && (!p.action.typing || self.unchanged())
      }, post: poster.post)
  }
  func annotate(_ action: Action) throws {
    try token.check()
    ui.annotate(action)
  }
}

@MainActor private final class Poster {
  let rect: CGRect, position: CGPoint?
  var flags = CGEventFlags()
  var tabShortcut = false
  init(_ rect: CGRect, _ position: CGPoint?) {
    self.rect = rect
    self.position = position
  }
  static let codes: [String: CGKeyCode] = [
    "primary": 55, "shift": 56, "enter": 36, "tab": 48, "space": 49, "escape": 53, "backspace": 51,
    "delete": 117, "left": 123, "right": 124, "up": 126, "down": 125, "home": 115, "end": 119,
    "pageup": 116, "pagedown": 121, "a": 0, "c": 8, "z": 6, "f": 3, "b": 11, "i": 34, "u": 32,
    "s": 1, "l": 37, "t": 17, "n": 45,
  ]
  func post(_ stroke: Stroke) throws {
    let e: CGEvent?
    switch stroke {
    case .move(let p), .drag(let p):
      let type: CGEventType = stroke == .move(p) ? .mouseMoved : .leftMouseDragged
      e = CGEvent(
        mouseEventSource: nil, mouseType: type, mouseCursorPosition: p.inRect(rect),
        mouseButton: .left)
    case .button(let p, let right, let count, let down):
      e = CGEvent(
        mouseEventSource: nil,
        mouseType: right
          ? (down ? .rightMouseDown : .rightMouseUp) : (down ? .leftMouseDown : .leftMouseUp),
        mouseCursorPosition: p.inRect(rect), mouseButton: right ? .right : .left)
      e?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
    case .scroll(let d, _):
      e = CGEvent(
        scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(-d), wheel2: 0,
        wheel3: 0)
      if let position { e?.location = position }
    case .unicode(let units, let down):
      e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
      e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
    case .key(let k, let down):
      guard var code = Self.codes[k] else { throw Failure.invalid }
      if tabShortcut && k == "primary" { code = 59 }
      if k == "primary" || k == "shift" {
        let flag: CGEventFlags =
          k == "primary" ? (tabShortcut ? .maskControl : .maskCommand) : .maskShift
        if down { flags.insert(flag) } else { flags.remove(flag) }
      }
      e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
    }
    guard let e else { throw Failure.unavailable }
    e.flags = flags
    e.setIntegerValueField(.eventSourceUserData, value: Monitor.tag)
    e.post(tap: .cghidEventTap)
  }
}
