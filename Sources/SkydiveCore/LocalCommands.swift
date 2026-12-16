import Foundation

extension String {
  fileprivate func matches(_ pattern: String) -> [[String]] {
    let re = try! NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    return re.matches(in: self, range: NSRange(startIndex..., in: self)).map { m in
      (0..<m.numberOfRanges).map { i in
        Range(m.range(at: i), in: self).map { String(self[$0]) } ?? ""
      }
    }
  }
  fileprivate func has(_ pattern: String) -> Bool { !matches(pattern).isEmpty }
  fileprivate func sub(_ pattern: String, _ replacement: String = "") -> String {
    replacingOccurrences(
      of: pattern, with: replacement, options: [.regularExpression, .caseInsensitive])
  }
  fileprivate var unquoted: String { sub(#"^"([^"]*)"$|^“([^”]*)”$|^「([^」]*)」$"#, "$1$2$3") }
}

public enum LocalCommands {
  static let shortcuts: [(String, String)] = [
    (#"^(?:new tab|open a new tab|(?:新建(?:一个)?|打开(?:一个)?新)标签页)$"#, "primary+t"),
    (#"^(?:(?:go to (?:the )?)?next tab|(?:切换到)?下一个标签页)$"#, "primary+tab"),
    (#"^(?:(?:go to (?:the )?)?previous tab|(?:切换到)?上一个标签页)$"#, "primary+shift+tab"),
    (#"^(?:reopen (?:closed )?tab|恢复标签页)$"#, "primary+shift+t"),
    (#"^(?:bold(?: the selection)?|加粗)$"#, "primary+b"),
    (#"^(?:italic|斜体)$"#, "primary+i"),
    (#"^(?:underline|下划线)$"#, "primary+u"),
    (#"^(?:select all|全选)$"#, "primary+a"),
    (#"^(?:undo|撤销)$"#, "primary+z"),
    (#"^(?:redo|重做)$"#, "primary+shift+z"),
    (
      #"^(?:find(?: on (?:this |the )?page)?|search (?:this |the )?page|查找|(?:在)?(?:本页|网页|页面)内?查找)$"#,
      "primary+f"
    ),
    (#"^(?:scroll to (?:the )?top|(?:回到|滚到|滚动到)(?:页面)?顶部)$"#, "home"),
    (#"^(?:scroll to (?:the )?bottom|(?:滚到|滚动到)(?:页面)?底部)$"#, "end"),
    (#"^(?:page up|上一页|向上翻页)$"#, "pageup"),
    (#"^(?:page down|下一页|向下翻页)$"#, "pagedown"),
  ]
  static func shortcut(_ raw: String) throws -> Action? {
    if raw.has("[?？]$")
      && !raw.has(
        #"^(?:(?:could|can|would) you |please |能不能|可以|能否|请|麻烦|帮我)|(?:please|好吗|可以吗)[?？]$"#)
    {
      return nil
    }
    let s = raw.sub(#"^(?:could|can|would) you (?:please )?|^please[ ,]+"#).sub(
      #"^(?:能不能|可以|能否)?(?:请|麻烦你?)?(?:帮我)?\s*"#
    ).sub(#"(?:,? please|好吗|可以吗|一下)?[。.!！?？]?$"#).trim
    for (regex, key) in shortcuts where s.has(regex) { return .key(key) }
    if s.has("^(清除标注|清空标注|clear marks)$") { return .clear }
    guard
      let m = s.matches(
        #"^(?:scroll (?:the page )?(up|down)|(?:把页面)?[向往]([上下])滚动?)(?:\s*(?:(-?\d+)(?:\s*(?:px|pixels?|像素))?|(一点点?|一小段|a (?:little|bit))))?$"#
      ).first
    else { return nil }
    let d = m[3].isEmpty ? (m[4].isEmpty ? 380 : 200) : (Int(m[3]) ?? 0)
    guard (1...1200).contains(d) else { throw Failure.invalid }
    return .scroll(m[1].lowercased() == "up" || m[2] == "上" ? -d : d, nil)
  }
  public struct Scroll: Sendable {
    public let dy: Int, time: Double
    public init(_ dy: Int, _ time: Double) {
      self.dy = dy
      self.time = time
    }
  }
  public static func quick(
    _ text: String, vision: Bool = true, ocr: Bool = false, previous: Scroll? = nil,
    now: Double = ProcessInfo.processInfo.systemUptime, enabled: Bool = true, desktop: Bool = true,
    guide: Bool = false
  ) throws -> [Action]? {
    let actions = try shortcutPlan(
      text, vision: vision, ocr: ocr, previous: previous, now: now, enabled: enabled,
      desktop: desktop)
    if guide && vision && actions?.contains(where: \.input) == true { return nil }
    return actions
  }
  private static func shortcutPlan(
    _ text: String, vision: Bool, ocr: Bool, previous: Scroll?, now: Double, enabled: Bool,
    desktop: Bool
  ) throws -> [Action]? {
    guard desktop else { return nil }
    let s = text.trim.sub("[。.!！]$", "")
    if s.has(#"^(?:a (?:little|bit) more|scroll a little more|再多一点|再滚一点|再滚动一点)$"#) {
      if enabled, let previous, (0..<15).contains(now - previous.time) {
        return [.scroll(previous.dy < 0 ? -200 : 200, nil)]
      }
      if !vision { throw Failure.invalid }
      return nil
    }
    guard enabled else { return nil }
    if vision,
      let m = text.trim.matches(#"^(?:find then type "([^"“”「」]*)"|查找，然后输入“([^"“”「」]*)”)$"#).first
    {
      let q = m[1] + m[2]
      guard !q.trim.isEmpty else { throw Failure.invalid }
      return [.key("primary+f"), .type(try q.checked(120))]
    }
    if let a = try shortcut(s) { return [a] }
    if s.has(#"^(click|move|mark|circle|点击|移动|标注|圈出)\s*(-?\d+)\s*[,，]\s*(-?\d+)$"#) {
      return try single(s, nil, false)
    }
    if ocr,
      let m = s.matches(#"^(click |circle |mark |点击|圈出|标注)\s*("[^"\n]*"|“[^”\n]*”|「[^」\n]*」)$"#)
        .first
    {
      return [.locate(m[1].has("click|点击") ? .click : .mark, try m[2].unquoted.trim.checked(90))]
    }
    return nil
  }

  public static func plan(_ text: String, anchors: [String: Point]? = nil, voice: Bool = false)
    throws -> [Action]
  {
    var rest = text[...]
    var actions = [Action]()
    let separator = try NSRegularExpression(
      pattern: #""[^"]*"|“[^”]*”|「[^」]*」|\s*[;；]\s*|，?然后|,?\s+then,?\s+"#, options: .caseInsensitive
    )
    for match in separator.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
      guard let r = Range(match.range, in: text) else { continue }
      let delimiter = String(text[r])
      // A literal separator inside quotes must not be found again.
      if delimiter.has(#"^["“「]"#) { continue }
      if delimiter.has(#"\bthen,"#) && (!voice || String(rest).trim.has("^(type |输入)")) { continue }
      let part = String(rest[..<r.lowerBound]).trim
      if !part.isEmpty { actions += try single(part, anchors, voice) }
      rest = rest[r.upperBound...]
    }
    if !String(rest).trim.isEmpty { actions += try single(String(rest).trim, anchors, voice) }
    guard (1...16).contains(actions.count) else { throw Failure.invalid }
    return actions
  }

  static func single(_ text: String, _ anchors: [String: Point]?, _ voice: Bool) throws -> [Action]
  {
    var s = text.sub("[。！!]+$")
    if voice { s = s.sub(#"(?<!\.)\.$"#) }
    if let a = try shortcut(s) { return [a] }
    let plain = s.sub(#""[^"]*"|“[^”]*”|「[^」]*」"#)
    if plain.has(
      #"算了|等等|先别|不要|别点|别动|别滚|取消|停一下|先停|如果|除非|假如|要是|仅当|只在|\b(?:never ?mind|do not|don['’]t|cancel|hold on|stop|actually no|if|unless|when|provided that)\b"#
    ) {
      throw Failure.invalid
    }
    if s.lowercased() == "clear" { return [.clear] }
    if s.has("^(输入|type )") {
      return [.type(try text.sub(#"^(输入|type )\s*"#).unquoted.checked(500))]
    }
    if s.has("^(按下|按|key |press )") {
      let raw = s.sub(#"^(按下|按|key |press )\s*"#).lowercased().sub(
        "^(control|ctrl|command|cmd) ([a-z])$", "primary+$2"
      ).sub("^page (up|down)$", "page$1").sub(#"^(cmd|ctrl|command)\+"#, "primary+")
      let k = ["回车": "enter", "空格": "space", "退格": "backspace"][raw] ?? raw
      guard Action.keys.contains(k) else { throw Failure.invalid }
      return [.key(k)]
    }
    if let m = s.matches(#"^(?:等待|wait)(?:\s*(\d+)(?:\s*(?:ms|毫秒))?)?$"#).first {
      let n = m[1].isEmpty ? 600 : Int(m[1]) ?? 0
      guard (50...3000).contains(n) else { throw Failure.invalid }
      return [.wait(n)]
    }
    let pair = #"(-?\d+)\s*[,， ]\s*(-?\d+)"#
    let pairs = s.matches(pair)
    func point(_ i: Int) throws -> Point {
      guard let x = Int(pairs[i][1]), let y = Int(pairs[i][2]), (0...1000).contains(x),
        (0...1000).contains(y)
      else { throw Failure.invalid }
      return Point(x, y)
    }
    let colors = [
      (#"红|\bred\b"#, "red"), (#"绿|\bgreen\b"#, "green"), (#"黄|橙|\bamber\b"#, "amber"),
      (#"白色|白箭头|(?:^|\s)白(?:\s|$)|\bwhite\b"#, "white"),
      (#"黑色|黑箭头|(?:^|\s)黑(?:\s|$)|\bblack\b"#, "black"),
    ]
    let color = colors.first { s.has($0.0) }?.1 ?? "blue"
    func gesture(_ v: String) -> Gesture {
      if v.has("^移|^move") { return .move }
      if v.has("^双|^double") { return .doubleClick }
      if v.has("^右|^right") { return .rightClick }
      return v.has("click|^点|单击") ? .click : .mark
    }
    if anchors == nil && (pairs.isEmpty || s.has(#"["“「]"#)) {
      if let m = s.matches(
        #"^(click |double[ -]?click |right[ -]?click |circle |mark |highlight |point to |圈出|标注|点击|单击|双击|右击)\s*(.+)$"#
      ).first {
        let raw = m[2].trim
        let label = raw.unquoted
        if raw == label && raw.has(#"["“”「」]"#) { throw Failure.invalid }
        return [.locate(gesture(m[1]), try label.trim.checked(90))]
      }
      if s.has("^(label |标签)") {
        return [
          .mark(
            Point(500, 500), 110, 100, "label", color, try s.sub(#"^(label |标签)\s*"#).checked(100))
        ]
      }
    }
    let shape = s.sub(pair, "#")
    if pairs.count == 2
      && shape.has(
        #"^(?:拖动?|drag|(?:画\s*)?(?:[红绿蓝橙黄白黑]色?\s*)?箭头|用[红绿蓝橙黄白黑]色画箭头|(?:draw\s+(?:an?\s+)?)?(?:(?:red|green|blue|amber|white|black)\s+)?arrow)\s*(?:从|from )?\s*#\s*(?:到|至|to|->|\s)\s*#$"#
      )
    {
      return try [
        s.has("^(拖|drag)") ? .drag(point(0), point(1)) : .arrow(point(0), point(1), color, nil)
      ]
    }
    if pairs.count == 1
      && shape.has(
        #"^(?:点击?|单击|双击|右击|移动?到?|click|double[ -]?click|right[ -]?click|move(?: to)?)\s*#$"#)
    {
      return [.pointer(gesture(s), try point(0))]
    }
    if !pairs.isEmpty && s.has("^(拖|drag|点|单击|双击|右击|移|click|double|right|move)") {
      throw Failure.invalid
    }
    let mark = s.has("圈|标注|标出|指出|哪里|怎么|circle|highlight|mark|where|show me")
    if mark && !pairs.isEmpty {
      let label = s.sub("^.*?" + pair).trim
      return [
        .mark(try point(0), 110, 100, "circle", color, label.isEmpty ? nil : try label.checked(100))
      ]
    }
    if let anchors {
      let targets = [
        ("标题|title", "title"), ("还原|重置|reset", "reset"), ("星|收藏|favorite|star", "star"),
        ("日落|夕阳|橙|晚霞|黄昏|sunset|dusk|orange", "dusk"), ("海蓝|天空|蓝色|蓝天|清晨|blue|ocean|sea", "sea"),
        ("森林|松林|绿色|松绿|绿意|forest|green", "forest"), ("颜色|主题|色板|colour|color", "swatches"),
      ]
      if let key = targets.first(where: {
        s.has($0.0) && (pairs.isEmpty || ["title", "reset", "star"].contains($0.1))
      })?.1, let p = anchors[key] {
        if mark {
          return [
            .mark(
              p, 110, 100, "circle", color,
              ["title": "在这里修改标题", "swatches": "在这里切换配色", "star": "点这里收藏", "reset": "恢复初始画面"][key]
                ?? "试试这个配色")
          ]
        }
        if key == "title",
          let m = s.matches(#"(?:改成|改为|设置为|换成|写上|叫做|title\s+(?:to\s+)?)(.+)$"#).first
        {
          return [
            .pointer(.click, p), .key("primary+a"), .type(try m[1].trim.unquoted.checked(500)),
          ]
        }
        if key != "swatches" { return [.pointer(.click, p)] }
      }
    }
    throw Failure.invalid
  }
}
