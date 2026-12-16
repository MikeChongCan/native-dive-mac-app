import SkydiveCore
import SwiftUI

private final class InstructionField: NSTextField {
  override var needsPanelToBecomeKey: Bool { true }
  override func mouseDown(with event: NSEvent) {
    window?.makeKey()
    super.mouseDown(with: event)
  }
}
private struct Instruction: NSViewRepresentable {
  let ui: Controller
  func makeCoordinator() -> Delegate { Delegate(ui) }
  func makeNSView(context: Context) -> NSTextField {
    let field = InstructionField()
    field.placeholderString = String(localized: "Instruction")
    field.bezelStyle = .roundedBezel
    field.usesSingleLineMode = true
    field.delegate = context.coordinator
    field.target = context.coordinator
    field.action = #selector(Delegate.submit)
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return field
  }
  func updateNSView(_ field: NSTextField, context: Context) {
    field.isEnabled = !ui.voiceBusy
    if field.stringValue != ui.draft { field.stringValue = ui.draft }
  }
  @MainActor final class Delegate: NSObject, NSTextFieldDelegate {
    let ui: Controller
    init(_ ui: Controller) { self.ui = ui }
    func controlTextDidChange(_ obj: Notification) {
      guard let field = obj.object as? NSTextField else { return }
      ui.draft = field.stringValue
    }
    @objc func submit() { ui.run() }
  }
}

struct PanelView: View {
  @ObservedObject var ui: Controller
  var status: LocalizedStringKey {
    switch ui.phase {
    case .planning: "Planning"
    case .listening: "Listening"
    case .performing: "Performing"
    case .awaitingApproval: "Review"
    case .paused: "Paused"
    case .failed: "Failed"
    case .idle: "Ready"
    case .stopped: "Stopped"
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Image(systemName: "paperplane.fill").foregroundStyle(.teal)
        Text("Skydive Mac").font(.headline)
        Spacer()
        Text(status).foregroundStyle(.secondary)
        Button(action: { ui.openSettings() }) { Image(systemName: "gearshape") }
        Menu {
          Button("Quit") {
            ui.stop()
            NSApp.terminate(nil)
          }
        } label: {
          Image(systemName: "ellipsis.circle")
        }.menuStyle(.borderlessButton).fixedSize()
      }
      Text(verbatim: ui.destination).font(.caption.monospaced()).foregroundStyle(
        ui.clients > 0 ? Color.orange : Color.secondary
      ).fixedSize(horizontal: false, vertical: true)
      if !ui.monitor.ready && !ui.practice {
        if ui.monitor.missing.isEmpty {
          Text("Control off · event tap disabled").foregroundStyle(.orange)
        } else {
          Text(verbatim: ui.monitor.missing.joined(separator: " · ")).foregroundStyle(.orange)
        }
        Button("Settings → Permissions") { ui.openSettings(.permissions) }
      }
      HStack {
        Instruction(ui: ui).frame(height: 26)
        Button(action: ui.dictate) {
          Image(systemName: ui.voiceBusy ? "stop.circle.fill" : "mic.fill")
        }.tint(ui.voiceBusy ? .red : .accentColor)
        Button("Run") { ui.run() }.disabled(ui.voiceBusy)
      }
      HStack {
        Toggle("Guide", isOn: $ui.guide).toggleStyle(.checkbox).onChange(of: ui.guide) { ui.stop() }
        Button("Practice", action: ui.togglePractice).tint(ui.practice ? .teal : nil)
        if !ui.practice {
          Button(
            ui.region == CGDisplayBounds(CGMainDisplayID()) ? "Region" : "Crop ✓", action: ui.pick)
        }
        Spacer()
        Button("Clear") { ui.annotate(.clear) }
      }
      if case .awaitingApproval(let p) = ui.phase {
        VStack(alignment: .leading, spacing: 6) {
          Text(verbatim: ui.goal).font(.caption).lineLimit(2)
          HStack {
            if let patch = NSImage(data: p.target.patch) {
              Image(nsImage: patch).clipShape(RoundedRectangle(cornerRadius: 5))
            }
            if let end = p.target.end, let image = NSImage(data: end.patch) {
              Image(systemName: "arrow.right")
              Image(nsImage: image).clipShape(RoundedRectangle(cornerRadius: 5))
            }
            Text(
              verbatim: p.target.app + "\n" + p.target.label
                + (p.target.end.map { " → " + $0.label } ?? "")
            ).lineLimit(4)
          }
          ScrollView {
            Text(verbatim: p.action.summary).font(.body.monospaced()).frame(
              maxWidth: .infinity, alignment: .leading)
          }.frame(height: 64)
          HStack {
            if p.risky {
              Label("Sensitive action", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            }
            Spacer()
            Button("Deny", action: ui.stop)
            Button("Allow") { ui.allow(p.id) }.buttonStyle(.borderedProminent).tint(
              p.risky ? .red : .teal
            ).id(p.id)
          }
        }.padding(10).background(
          (p.risky ? Color.red : Color.teal).opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
      } else if !ui.message.isEmpty {
        Text(verbatim: ui.message).font(.callout).lineLimit(3)
      }
      HStack {
        Button("Revise") { ui.run(revision: true) }.disabled(ui.voiceBusy || !ui.phase.canRevise)
        Button(ui.phase == .paused ? "Resume" : "Pause", action: ui.pause)
        Spacer()
        Button("Stop", action: ui.stop).foregroundStyle(.red)
      }
    }.padding(16).padding(.top, 10).frame(width: 400).fixedSize(horizontal: false, vertical: true)
      .background(.regularMaterial)
      .onGeometryChange(for: CGSize.self) {
        $0.size
      } action: { size in
        guard size.height > 0, ui.panel.frame.size != size else { return }
        var frame = ui.panel.frame
        frame.origin.y = frame.maxY - size.height
        frame.size = size
        ui.panel.setFrame(ui.panel.constrainFrameRect(frame, to: ui.panel.screen), display: true)
      }
  }
}

struct RegionPicker: View {
  let select: (CGRect) -> Void
  @State private var rect = CGRect.zero
  var body: some View {
    ZStack {
      Color.black.opacity(0.35)
      Text("Drag to select · click for full display").padding().background(
        .regularMaterial, in: Capsule())
      Rectangle().stroke(.cyan, lineWidth: 3).frame(width: rect.width, height: rect.height)
        .position(x: rect.midX, y: rect.midY)
    }.contentShape(Rectangle()).gesture(
      DragGesture(minimumDistance: 0).onChanged { v in
        rect =
          CGRect(
            x: v.startLocation.x, y: v.startLocation.y, width: v.location.x - v.startLocation.x,
            height: v.location.y - v.startLocation.y
          ).standardized
      }.onEnded { _ in select(rect) })
  }
}
struct Overlay: View {
  @ObservedObject var ui: Controller
  var body: some View { Drawing(actions: ui.marks) }
}
struct Drawing: View {
  let actions: [Action]
  var body: some View {
    Canvas { context, size in
      let rect = CGRect(origin: .zero, size: size)
      for a in actions {
        var path = Path()
        var color = "blue"
        var label: String?
        var point = CGPoint.zero
        switch a {
        case .mark(let p, let w, let h, let shape, let c, let l):
          point = p.inRect(rect)
          color = c
          label = l
          let width = CGFloat(w) * size.width / 1000
          let height = CGFloat(h) * size.height / 1000
          let box = CGRect(
            x: point.x - width / 2, y: point.y - height / 2, width: width, height: height)
          if shape == "box" {
            path.addRect(box)
          } else if shape != "label" {
            path.addEllipse(in: box)
          }
          point.y = box.minY
        case .arrow(let p, let q, let c, let l):
          color = c
          label = l
          let start = p.inRect(rect)
          point = q.inRect(rect)
          path.move(to: start)
          path.addLine(to: point)
          let angle = atan2(point.y - start.y, point.x - start.x)
          for offset in [-0.5, 0.5] {
            path.move(to: point)
            path.addLine(
              to: CGPoint(
                x: point.x - 18 * cos(angle + offset), y: point.y - 18 * sin(angle + offset)))
          }
        case .draw(let points, let c, let l):
          color = c
          label = l
          for (i, p) in points.enumerated() {
            point = p.inRect(rect)
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
          }
        default: continue
        }
        let ink: [String: Color] = [
          "blue": .blue, "green": .green, "red": .red, "amber": .orange, "white": .white,
          "black": .black,
        ]
        let tint = ink[color] ?? .blue
        context.stroke(path, with: .color(tint), lineWidth: 4)
        if let label {
          context.draw(
            Text(verbatim: label).bold().foregroundStyle(tint), at: point, anchor: .bottom)
        }
      }
    }.allowsHitTesting(false)
  }
}

@MainActor final class Practice: ObservableObject, Surface {
  static let anchors = [
    "title": Point(500, 350), "star": Point(900, 120), "reset": Point(100, 120),
    "sea": Point(340, 850), "dusk": Point(500, 850), "forest": Point(660, 850),
    "swatches": Point(500, 850),
  ]
  @Published var title = "Skydive"
  @Published var favorite = false
  @Published var theme = "sea"
  @Published var marks = [Action]()
  private var editing = false, selected = false
  func capture() async throws -> Observation {
    Observation(labels: Self.anchors.map { LabelBox($0.key, $0.value) })
  }
  func secureInput() -> Bool { false }
  func target(_ a: Action, recheck: Bool) throws -> Target {
    Target(
      pid: 0, window: 0, frame: .zero, focus: editing ? "title" : "poster", patch: Data(),
      app: "Practice", label: title, secure: false)
  }
  func perform(_ proposal: Proposal, token: CancelToken) throws {
    try token.check()
    switch proposal.action {
    case .pointer(.click, let p):
      guard
        let key = Self.anchors.first(where: {
          $0.key != "swatches" && abs($0.value.x - p.x) < 75 && abs($0.value.y - p.y) < 70
        })?.key
      else { throw Failure.invalid }
      tap(key)
    case .key("primary+a") where editing: selected = true
    case .type(let value) where editing:
      title = (selected ? "" : title) + value
      selected = false
    default: throw Failure.invalid
    }
  }
  func tap(_ key: String) {
    editing = key == "title"
    selected = false
    switch key {
    case "star": favorite.toggle()
    case "reset":
      theme = "sea"
      favorite = false
      title = "Skydive"
      marks = []
    case "sea", "dusk", "forest": theme = key
    default: break
    }
  }
  func annotate(_ a: Action) throws { marks = a == .clear ? [] : Array((marks + [a]).suffix(100)) }
}
struct PosterView: View {
  @ObservedObject var poster: Practice
  let palette: [String: Color] = ["sea": .cyan, "forest": .green, "dusk": .orange]
  var body: some View {
    ZStack {
      LinearGradient(
        colors: [palette[poster.theme] ?? .cyan, .indigo], startPoint: .topLeading,
        endPoint: .bottomTrailing)
      ForEach(Practice.anchors.keys.sorted().filter { $0 != "swatches" }, id: \.self) { key in
        if let p = Practice.anchors[key] {
          Button {
            poster.tap(key)
          } label: {
            if key == "title" {
              Text(poster.title).font(.system(size: 40, weight: .black)).lineLimit(2)
            } else if key == "star" {
              Image(systemName: poster.favorite ? "star.fill" : "star").font(.title)
            } else if key == "reset" {
              Image(systemName: "arrow.counterclockwise").font(.title)
            } else {
              Circle().fill(palette[key] ?? .cyan).overlay(Circle().stroke(.white, lineWidth: 3))
                .frame(width: 42, height: 42)
            }
          }.buttonStyle(.plain).foregroundStyle(.white).position(
            x: CGFloat(p.x) * 0.6, y: CGFloat(p.y) * 0.4)
        }
      }
      Text("Try “title to Summit” or “forest”").foregroundStyle(.white).offset(y: 50)
      Drawing(actions: poster.marks)
    }.frame(width: 600, height: 400)
  }
}
