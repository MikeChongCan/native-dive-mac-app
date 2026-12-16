import AppKit
import Carbon
import Observation

import struct SkydiveCore.PanelShortcut

@Observable @MainActor final class Monitor {
  nonisolated static let tag = Int64.random(in: 1...Int64.max)
  unowned let ui: Controller
  private var port: CFMachPort?
  private var panelKeys = Set<Int64>()
  private var hotkeys = [EventHotKeyRef]()
  init(_ ui: Controller) { self.ui = ui }
  private var panelButtons = Set<Int64>()
  private var showRegistered = false
  private var shortcut = PanelShortcut()
  private(set) var missing = [String]()
  var ready: Bool { missing.isEmpty && port.map { CGEvent.tapIsEnabled(tap: $0) } == true }
  private func invalidate() {
    if let port {
      CFMachPortInvalidate(port)
      self.port = nil
    }
    panelButtons.removeAll()
    panelKeys.removeAll()
    shortcut = PanelShortcut()
  }
  func refresh(retry: Bool = false) {
    let listen = CGPreflightListenEventAccess()
    var required = [String]()
    if !CGPreflightScreenCaptureAccess() { required.append(String(localized: "Screen Recording")) }
    if !AXIsProcessTrusted() { required.append(String(localized: "Accessibility")) }
    if !listen { required.append(String(localized: "Input Monitoring")) }
    let changed = required != missing
    if changed {
      if missing.isEmpty && port != nil { ui.takeover(.outside) }
      missing = required
    }
    if let port, !listen || !CGEvent.tapIsEnabled(tap: port) {
      invalidate()
      ui.takeover(.outside)
    }
    if listen && port == nil && (retry || changed) { install() }
  }
  private var focusObserver: AXObserver?
  func watchFocus(_ pid: pid_t?) {
    if let focusObserver {
      CFRunLoopRemoveSource(
        CFRunLoopGetMain(), AXObserverGetRunLoopSource(focusObserver), .commonModes)
      self.focusObserver = nil
    }
    guard let pid else { return }
    var observer: AXObserver?
    let result = AXObserverCreate(
      pid,
      { _, _, _, context in
        guard let context else { return }
        let monitor = Unmanaged<Monitor>.fromOpaque(context).takeUnretainedValue()
        MainActor.assumeIsolated {
          monitor.ui.focusChanged()
        }
      }, &observer)
    guard result == .success, let observer else { return }
    // Some apps do not support all three notifications. The timer also checks identity.
    let root = AXUIElementCreateApplication(pid)
    for name in [
      kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification,
      kAXApplicationDeactivatedNotification,
    ] {
      AXObserverAddNotification(
        observer, root, name as CFString, Unmanaged.passUnretained(self).toOpaque())
    }
    focusObserver = observer
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
  }
  func start() { refresh(retry: true) }
  private func install() {
    let types: [CGEventType] = [
      .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .leftMouseDown,
      .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp, .scrollWheel,
      .keyDown, .keyUp, .flagsChanged,
    ]
    let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
    let tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
      eventsOfInterest: mask,
      callback: { _, type, event, ctx in
        let monitor = Unmanaged<Monitor>.fromOpaque(ctx!).takeUnretainedValue()
        MainActor.assumeIsolated { monitor.handle(type, event) }
        return Unmanaged.passUnretained(event)
      }, userInfo: Unmanaged.passUnretained(self).toOpaque())
    if let tap {
      port = tap
      CFRunLoopAddSource(
        CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
      CGEvent.tapEnable(tap: tap, enable: true)
    }
    if let tap, !CGEvent.tapIsEnabled(tap: tap) { invalidate() }
  }
  func handle(_ type: CGEventType, _ e: CGEvent) {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      invalidate()
      ui.takeover(.outside)
      return
    }
    guard e.getIntegerValueField(.eventSourceUserData) != Self.tag else { return }
    if type == .mouseMoved {
      ui.takeover(.move)
      return
    }
    let keyboard = type == .keyDown || type == .keyUp || type == .flagsChanged
    if type == .keyDown && e.getIntegerValueField(.keyboardEventKeycode) == 53 {
      ui.takeover(.escape)
      return
    }
    let code = e.getIntegerValueField(.keyboardEventKeycode)
    let inside: Bool
    if keyboard {
      if type == .flagsChanged {
        let command = code == kVK_Command || code == kVK_RightCommand
        let option = code == kVK_Option || code == kVK_RightOption
        if showRegistered && (command || option) {
          inside = shortcut.modifier(
            code, down: e.flags.contains(command ? .maskCommand : .maskAlternate),
            inPanel: ui.panel.isKeyWindow)
        } else {
          let released = panelKeys.remove(code) != nil
          if !released && ui.panel.isKeyWindow { panelKeys.insert(code) }
          inside = released || ui.panel.isKeyWindow
        }
      } else {
        let show =
          showRegistered && type == .keyDown && code == kVK_ANSI_S
          && shortcut.showKeyDown(flags: e.flags)
        if type == .keyDown && (ui.panel.isKeyWindow || show) { panelKeys.insert(code) }
        let released = type == .keyUp && panelKeys.remove(code) != nil
        inside = ui.panel.isKeyWindow || show || released
      }
    } else {
      let hit = ui.panel.frame.contains(
        CGPoint(x: e.location.x, y: CGDisplayBounds(CGMainDisplayID()).height - e.location.y))
      let button = e.getIntegerValueField(.mouseEventButtonNumber)
      switch type {
      case .leftMouseDown, .rightMouseDown, .otherMouseDown:
        if hit { panelButtons.insert(button) } else { panelButtons.remove(button) }
        inside = hit
      case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
        inside = panelButtons.contains(button)
      case .leftMouseUp, .rightMouseUp, .otherMouseUp:
        inside = panelButtons.remove(button) != nil || hit
      default: inside = hit
      }
    }
    ui.takeover(inside ? .panel : .outside)
  }
  func register() {
    var spec = EventTypeSpec(
      eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    let result = InstallEventHandler(
      GetApplicationEventTarget(),
      { _, event, ctx in
        var hot = EventHotKeyID()
        let status = GetEventParameter(
          event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
          MemoryLayout<EventHotKeyID>.size, nil, &hot)
        guard status == noErr else { return status }
        let id = hot.id
        let monitor = Unmanaged<Monitor>.fromOpaque(ctx!).takeUnretainedValue()
        MainActor.assumeIsolated {
          if id == 1 { monitor.ui.show() } else { monitor.ui.stop() }
        }
        return noErr
      }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
    guard result == noErr else {
      ui.note(String(localized: "Hotkeys unavailable"))
      return
    }
    for (i, code) in [kVK_ANSI_S, kVK_ANSI_X].enumerated() {
      var ref: EventHotKeyRef?
      if RegisterEventHotKey(
        UInt32(code), UInt32(cmdKey | optionKey),
        EventHotKeyID(signature: 0x534B_5944, id: UInt32(i + 1)), GetApplicationEventTarget(), 0,
        &ref) == noErr, let ref
      {
        if i == 0 { showRegistered = true }
        hotkeys.append(ref)
      } else {
        ui.note(String(localized: "Hotkey unavailable"))
      }
    }
  }
}
