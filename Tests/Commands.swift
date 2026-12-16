import CoreGraphics
import Foundation
import Testing

@testable import SkydiveCore

@Test func decoding() throws {
  func decode(_ json: String) throws -> Action {
    try JSONDecoder().decode(Action.self, from: Data(json.utf8))
  }
  #expect(
    try decode(#"{"name":"draw","points":[[0.4,10.6],[500,600]],"color":"green","label":"Route"}"#)
      == .draw([Point(0, 11), Point(500, 600)], "green", "Route"))
  #expect(
    try decode(#"{"name":"mark","x":500,"y":500}"#)
      == .mark(Point(500, 500), 110, 100, "circle", "blue", nil))
  #expect(
    try decode(#"{"name":"scroll","dy":200,"x":500,"y":500}"#) == .scroll(200, Point(500, 500)))
  #expect(
    Point(500, 500).inRect(CGRect(x: 100, y: 200, width: 1001, height: 501))
      == CGPoint(x: 600, y: 450))
  for bad in [
    #"{"name":"run"}"#, #"{"name":"click","x":1,"y":1000.1}"#, #"{"name":"key","key":"primary+q"}"#,
    #"{"name":"type","text":"a\nb"}"#, #"{"name":"clear","extra":1}"#, #"{"name":"wait","ms":49}"#,
    #"{"name":"scroll","dy":0}"#, #"{"name":"scroll","dy":1201}"#,
    #"{"name":"scroll","dy":2,"y":2}"#, #"{"name":"mark","x":0,"y":0,"width":3}"#,
    #"{"name":"mark","x":0,"y":0,"color":"pink"}"#,
    #"{"name":"type","text":"\#(String(repeating:"X",count:501))"}"#,
  ] {
    #expect(throws: (any Error).self) { try decode(bad) }
  }
  for pair in ["null", "{}", "[100]", "[100,200,300]", "\"100,200\"", "[1,-1]"] {
    #expect(throws: (any Error).self) {
      try decode(#"{"name":"draw","points":[\#(pair),[10,20]]}"#)
    }
  }
}
@Test func quick() throws {
  let cases: [(String, Action)] = [
    (" Open a new tab! ", .key("primary+t")), ("重做。", .key("primary+shift+z")),
    ("scroll to the bottom", .key("end")), ("清空标注", .clear),
    ("Scroll UP 1200 pixels", .scroll(-1200, nil)), ("向下滚动", .scroll(380, nil)),
    ("向上滚动 250 像素！", .scroll(-250, nil)), ("点击 0，1000", .pointer(.click, Point(0, 1000))),
    ("move 990, 45", .pointer(.move, Point(990, 45))),
    ("could you scroll down please?", .scroll(380, nil)),
    ("please scroll the page up a bit", .scroll(-200, nil)), ("能不能帮我向下滚一点？", .scroll(200, nil)),
    ("请向下滚动", .scroll(380, nil)), ("麻烦你把页面往上滚 250 像素", .scroll(-250, nil)),
    ("请帮我在本页查找", .key("primary+f")), ("find on page", .key("primary+f")),
    ("search this page", .key("primary+f")), ("新建一个标签页", .key("primary+t")),
    ("切换到下一个标签页", .key("primary+tab")), ("go to the previous tab", .key("primary+shift+tab")),
    ("滚动到页面底部", .key("end")), ("向上翻页", .key("pageup")), ("bold the selection", .key("primary+b")),
    ("加粗", .key("primary+b")),
  ]
  for (text, a) in cases { #expect(try LocalCommands.quick(text) == [a], "\(text)") }
  for text in [
    "do not scroll down", "scroll down if the menu is open", "不要点击 1,2", "click 12,13 then undo",
    "新建标签页；全选", "click Save", "type \"x\"", "click \"x\" then click \"y\"",
    "could you scroll down if the menu is open?", "please do not scroll down",
    "please scroll down then undo", "scroll down?", "请向上滚动，先别动", "请向下滚动，如果有菜单", "查找？",
    "find on page \"a phrase\"", "打开计算器", "zoom in", "find then type Sunset Ridge",
    "find then type \"two\" then type \"things\"",
    "find then type \"example\" if the browser is open", "find then type \"example\", never mind",
    "find then type \"example\" then press enter", "find then type \"incomplete”",
    "查找，然后输入“日落山脊”，然后按回车", "查找，然后输入“日落山脊”，算了", "如果找得到，查找，然后输入“日落山脊”", "查找，然后输入“日落山脊”？",
  ] {
    #expect(try LocalCommands.quick(text, ocr: true) == nil, "\(text)")
  }
  for text in [
    "scroll down 0", "向下滚动 1201", "scroll up 10000", "scroll down -1", "click 1001,0", "移动 -1,2",
    "click 1,10000", "click \"  \"", "find then type \"\"", "查找，然后输入“ ”",
    "find then type \"line\nbreak\"",
    "find then type \"" + String(repeating: "a", count: 121) + "\"",
  ] {
    #expect(throws: Failure.self) { try LocalCommands.quick(text, ocr: true) }
  }
  #expect(try LocalCommands.quick("next tab", enabled: false) == nil)
  #expect(try LocalCommands.quick("next tab", desktop: false) == nil)
  #expect(try LocalCommands.quick("click \"Save\"") == nil)
  #expect(
    try LocalCommands.quick("circle \"“Version 1,2”\"", ocr: true) == [
      .locate(.mark, "“Version 1,2”")
    ])
  #expect(
    try LocalCommands.quick("点击「Save; then close」", ocr: true) == [
      .locate(.click, "Save; then close")
    ])
  for (text, value) in [
    ("find then type \"Sunset Ridge\"", "Sunset Ridge"), ("查找，然后输入“日落山脊”", "日落山脊"),
    ("find then type \"if; then cancel\"", "if; then cancel"),
  ] {
    #expect(try LocalCommands.quick(text) == [.key("primary+f"), .type(value)])
    #expect(try LocalCommands.quick(text, vision: false) == nil)
  }
  for text in ["a little more", "再滚动一点", "再滚一点", "a bit more", "scroll a little more"] {
    let prev = LocalCommands.Scroll(-300, 0.5)
    #expect(try LocalCommands.quick(text, previous: prev, now: 15.499) == [.scroll(-200, nil)])
    for time in [0.499, 15.5] {
      #expect(try LocalCommands.quick(text, previous: prev, now: time) == nil)
    }
    #expect(throws: Failure.self) { try LocalCommands.quick(text, vision: false) }
  }
}
@Test func local() throws {
  let p = Point(10, 20)
  let q = Point(30, 40)
  let anchors = ["title": p, "forest": q]
  #expect(try LocalCommands.plan("点击 30,40") == [.pointer(.click, q)])
  #expect(try LocalCommands.plan("click 30,40 then 输入 Sky") == [.pointer(.click, q), .type("Sky")])
  #expect(
    try LocalCommands.plan("move 10,20; wait 200; drag 10,20 to 30,40") == [
      .pointer(.move, p), .wait(200), .drag(p, q),
    ])
  #expect(
    try LocalCommands.plan("画绿色箭头 200,450 720,280") == [
      .arrow(Point(200, 450), Point(720, 280), "green", nil)
    ])
  for (text, color) in [
    ("用绿色画箭头 从10，20到30，40", "green"), ("draw a white arrow from 10,20 to 30,40", "white"),
    ("black arrow 10,20 30,40", "black"),
  ] {
    #expect(try LocalCommands.plan(text, anchors: anchors) == [.arrow(p, q, color, nil)])
  }
  for (label, color) in [
    ("白色 标题", "white"), ("黑色 标题", "black"), ("Whiteboard", "blue"), ("空白处", "blue"),
  ] {
    #expect(
      try LocalCommands.plan("圈出 500,500 " + label) == [
        .mark(Point(500, 500), 110, 100, "circle", color, label)
      ])
  }
  #expect(try LocalCommands.plan("把配色换成松林", anchors: anchors) == [.pointer(.click, q)])
  #expect(try LocalCommands.plan("换成松林，然后把标题改成 远山", anchors: anchors).last == .type("远山"))
  #expect(
    try LocalCommands.plan("把标题改成 12,34", anchors: anchors) == [
      .pointer(.click, p), .key("primary+a"), .type("12,34"),
    ])
  #expect(
    try LocalCommands.plan("把标题改成“箭头 10,20 30,40”", anchors: anchors).last
      == .type("箭头 10,20 30,40"))
  for text in [
    "未知动作 绿色 200,450", "press", "不要画箭头 10,20 30,40，然后点击 500,500",
    "narrow 10,20 30,40 then click 500,500", "draw a green arrow 10,20 30,40 50,60",
    "画绿色箭头 10,20 30,40 还有别的", "画绿色箭头 10,20 30,40 如果可以", "draw red arrow 10,20 1010,40",
  ] {
    #expect(throws: Failure.self) { try LocalCommands.plan(text, anchors: anchors) }
    #expect(throws: Failure.self) { try LocalCommands.plan(text) }
  }
  #expect(
    try LocalCommands.plan("click \"Save note\" then type \"春天；then 夏天\"；按下 回车") == [
      .locate(.click, "Save note"), .type("春天；then 夏天"), .key("enter"),
    ])
  #expect(
    try LocalCommands.plan("全选；加粗；next tab") == [
      .key("primary+a"), .key("primary+b"), .key("primary+tab"),
    ])
  #expect(try LocalCommands.plan("圈出“Save note”") == [.locate(.mark, "Save note")])
  #expect(try LocalCommands.plan("Click File.") == [.locate(.click, "File.")])
  #expect(
    try LocalCommands.plan("Type until then, press enter") == [.type("until then, press enter")])
  let label = LabelBox("Save note", p)
  let cmd = Action.locate(.click, "save NOTE")
  #expect(try cmd.resolved([label]) == .pointer(.click, p))
  for labels in [[], [label, label], [LabelBox("Save notebook", p)]] {
    #expect(throws: Failure.self) { try cmd.resolved(labels) }
  }
}
@Test func spoken() throws {
  #expect(
    try LocalCommands.plan("Press up then, press enter then select all.", voice: true) == [
      .key("up"), .key("enter"), .key("primary+a"),
    ])
  let cases: [(String, Action)] = [
    ("Press Enter.", .key("enter")), ("Press Page Up.", .key("pageup")),
    ("Press control S.", .key("primary+s")),
    ("Click Run Selected Cell.", .locate(.click, "Run Selected Cell")),
    ("Click Open...", .locate(.click, "Open...")), ("Click \"File.\".", .locate(.click, "File.")),
    ("Type Hello.", .type("Hello.")),
    ("Type until then, press enter", .type("until then, press enter")),
    ("Type \"until then, press enter\"", .type("until then, press enter")),
  ]
  for (s, a) in cases { #expect(try LocalCommands.plan(s, voice: true) == [a]) }
  for s in ["Press control Q.", "Press enter if ready."] {
    #expect(throws: Failure.self) { try LocalCommands.plan(s, voice: true) }
  }
}
