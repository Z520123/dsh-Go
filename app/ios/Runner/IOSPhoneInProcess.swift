import Foundation
import UIKit

/// 在 App 自己的进程里开 XCTest 会话（testmanagerd）：读屏、点按、输入、截图都走它。
/// 这条路的用处是不需要另外签名安装 PhoneRunner 那个辅助 App。
///
/// 前提只有一个：本机开发者的磁盘镜像已经挂上，因为 testmanagerd 在镜像里。
/// 挂载还是由 IOSPhoneCoreDevice 负责，这里只负责「镜像在的时候怎么操作」。
///
/// 会话一旦打开，iOS 会把「Automation Running」横幅挂在状态栏上；调用 close() 才会收掉。
final class IOSPhoneInProcess {
  static let shared = IOSPhoneInProcess()

  private let core = PKInProcess.shared()
  private let gate = NSLock()
  private var elements: [Int: CGRect] = [:]
  private var token: String = ""
  private var sessionPrepared = false

  private init() {}

  /// 镜像在不在。不在的时候这里做什么都没意义，别拿它去试。
  var available: Bool { core.developerFrameworksAvailable() }
  /// 上一次读屏留下的编号还能不能用。
  var hasObservation: Bool { !token.isEmpty }

  // MARK: - 会话

  /// 开一次会话，已经有就复用。第一次要等 iOS 那个「允许自动化」的弹窗，所以慢。
  func prepare() async -> (ok: Bool, detail: String) {
    await blocking {
      if self.sessionPrepared { return (true, "") }
      let answer = self.core.prepare()
      let ok = (answer["ok"] as? Bool) ?? false
      self.sessionPrepared = ok
      if ok { return (true, "") }
      let parts = [answer["code"] as? String, answer["detail"] as? String]
        .compactMap { $0 }.filter { !$0.isEmpty }
      return (false, parts.isEmpty ? "自动化会话没有开起来。" : parts.joined(separator: "："))
    }
  }

  func close() {
    gate.lock()
    defer { gate.unlock() }
    _ = core.close()
    sessionPrepared = false
    elements.removeAll()
    token = ""
  }

  /// 换了会话、或者用户切走了 App，旧编号就该作废。
  func invalidate() {
    elements.removeAll()
    token = ""
  }

  // MARK: - 读屏

  /// 读一次屏幕：返回给模型看的编号清单，和上一次的编号作废。
  func observe(image: Bool) async -> (text: String?, image: Data?, error: String?) {
    await blocking {
      if let ready = self.readyError() { return (nil, nil, ready) }
      var code: NSString?
      let xml = self.core.sourceXML(nil, maxDepth: 0, maxChildren: 0, code: &code)
      guard let xml, !xml.isEmpty else {
        let why = (code as String?) ?? "no_source"
        return (nil, nil, "屏幕读不出来（\(why)）。开发者镜像可能已经卸了，或者自动化会话被系统收回。")
      }
      let parsed = Self.condense(xml)
      self.elements = parsed.elements
      self.token = UUID().uuidString
      var text = parsed.lines.isEmpty
        ? "屏幕上没有可读的元素。"
        : parsed.lines.joined(separator: "\n")
      let front = self.core.frontApp()
      if let name = front["name"] as? String, let id = front["bundleId"] as? String {
        text = "前台：\(name) · \(id)\n" + text
      }
      var shot: Data?
      if image {
        var shotCode: NSString?
        shot = self.core.screenshot(&shotCode, refreshViewport: true)
      }
      return (text, shot, nil)
    }
  }

  // MARK: - 动作

  /// 点一个上一次读屏给出的编号。
  func tap(id: Int, long: Bool) async -> (ok: Bool, detail: String) {
    await blocking {
      guard let rect = self.elements[id] else {
        return (false, "编号 \(id) 不在这一次的屏幕观察里，请重新 screen。")
      }
      let point = CGPoint(x: rect.midX, y: rect.midY)
      let hold = long ? 0.9 : 0.0
      let from = PKTouchPoint.at(point, offset: 0)
      let to = PKTouchPoint.at(point, offset: hold)
      return Self.verdict(self.core.touch([[from, to]], timeout: 12))
    }
  }

  /// 按坐标点，坐标是上一次截图上的点。
  func tap(x: Double, y: Double) async -> (ok: Bool, detail: String) {
    await blocking {
      let point = CGPoint(x: x, y: y)
      let from = PKTouchPoint.at(point, offset: 0)
      let to = PKTouchPoint.at(point, offset: 0)
      return Self.verdict(self.core.touch([[from, to]], timeout: 12))
    }
  }

  /// 往当前有键盘焦点的输入框里打字。要先把焦点点进去，这里不替它聚焦。
  func type(_ text: String, submit: Bool) async -> (ok: Bool, detail: String) {
    await blocking {
      let body = submit ? text + "\n" : text
      return Self.verdict(self.core.type(body, timeout: 20))
    }
  }

  /// 先点元素拿到焦点，再打字。
  func type(id: Int, text: String, submit: Bool) async -> (ok: Bool, detail: String) {
    guard let rect = elements[id] else {
      return (false, "编号 \(id) 不在这一次的屏幕观察里，请重新 screen。")
    }
    let focus = await tap(id: id, long: false)
    guard focus.ok else { return focus }
    // 键盘弹出来要一会儿；给系统一点时间再写，否则字会丢。
    try? await Task.sleep(nanoseconds: 350_000_000)
    return await type(text, submit: submit)
  }

  /// 滚一下：在屏幕中间划一段，方向由参数给。
  func scroll(_ direction: String, id: Int?) async -> (ok: Bool, detail: String) {
    // UIScreen 只能在主线程问。
    let bounds = await MainActor.run { UIScreen.main.bounds }
    return await blocking {
      var center = CGPoint(x: bounds.midX, y: bounds.midY)
      if let id {
        guard let rect = self.elements[id] else {
          return (false, "编号 \(id) 不在这一次的屏幕观察里，请重新 screen。")
        }
        center = CGPoint(x: rect.midX, y: rect.midY)
      }
      let reach = min(bounds.width, bounds.height) * 0.28
      let (dx, dy): (CGFloat, CGFloat)
      switch direction {
      case "up": (dx, dy) = (0, reach)
      case "down": (dx, dy) = (0, -reach)
      case "left": (dx, dy) = (reach, 0)
      default: (dx, dy) = (-reach, 0)
      }
      let start = CGPoint(x: center.x, y: center.y)
      let end = CGPoint(x: center.x + dx, y: center.y + dy)
      let from = PKTouchPoint.at(start, offset: 0)
      let mid = PKTouchPoint.at(CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2), offset: 0.2)
      let to = PKTouchPoint.at(end, offset: 0.4)
      return Self.verdict(self.core.touch([[from, mid, to]], timeout: 12))
    }
  }

  /// 返回、回主屏、下拉通知。iOS 没有「返回键」，只能用手势。
  func key(_ name: String) async -> (ok: Bool, detail: String) {
    switch name {
    case "home":
      return await blocking {
        if let why = self.core.press("home") { return (false, why) }
        return (true, "")
      }
    case "back":
      // 从左边缘往里划：系统的返回手势。
      let edge = await MainActor.run { UIScreen.main.bounds }
      return await blocking {
        let bounds = edge
        let from = PKTouchPoint.at(CGPoint(x: 2, y: bounds.midY), offset: 0)
        let to = PKTouchPoint.at(CGPoint(x: bounds.width * 0.6, y: bounds.midY), offset: 0.28)
        return Self.verdict(self.core.touch([[from, to]], timeout: 12))
      }
    case "notifications":
      let top = await MainActor.run { UIScreen.main.bounds }
      return await blocking {
        let bounds = top
        let from = PKTouchPoint.at(CGPoint(x: bounds.midX, y: 2), offset: 0)
        let to = PKTouchPoint.at(CGPoint(x: bounds.midX, y: bounds.height * 0.55), offset: 0.35)
        return Self.verdict(self.core.touch([[from, to]], timeout: 12))
      }
    default:
      return (false, "iOS 只有 back、home、notifications；要切应用请用 open。")
    }
  }

  /// 启动、切回或者关掉一个 App。
  func app(_ bundle: String, action: String) async -> (ok: Bool, detail: String) {
    await blocking {
      if let why = self.core.app(bundle, action: action) { return (false, why) }
      self.invalidate()
      return (true, "")
    }
  }

  /// 前台是谁。
  func frontApp() async -> [String: Any] {
    await blocking { self.core.frontApp() }
  }

  /// 截一张图。调用前不用先读屏。
  func screenshot() async -> (data: Data?, error: String?) {
    await blocking {
      if let ready = self.readyError() { return (nil, ready) }
      var code: NSString?
      let data = self.core.screenshot(&code, refreshViewport: true)
      if let data, !data.isEmpty { return (data, nil) }
      return (nil, (code as String?) ?? "no_picture")
    }
  }

  // MARK: - 内部

  private func readyError() -> String? {
    if !sessionPrepared {
      return "自动化会话还没打开，请先 prepare；这一步通常和挂载开发者镜像一起做。"
    }
    return nil
  }

  /// PKInProcess 每个方法都会阻塞到 daemon 回话，不能放在主线程上。
  private func blocking<T>(_ work: @escaping () -> T) async -> T {
    await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        self.gate.lock()
        let value = work()
        self.gate.unlock()
        continuation.resume(returning: value)
      }
    }
  }

  /// PKOutcome 转成「成没成 + 一句话」。
  private static func verdict(_ outcome: PKOutcome?) -> (ok: Bool, detail: String) {
    guard let outcome else { return (false, "事件没有派发出去。") }
    switch outcome.delivery {
    case .sent: return (true, "")
    case .unknown: return (false, "事件派发了，但没等到回话，可能已经生效也可能没有。不要自动重试。")
    default: break
    }
    let code = outcome.code ?? "not_sent"
    let detail = outcome.detail ?? ""
    return (false, detail.isEmpty ? "事件没有派发出去（\(code)）。" : "\(detail)（\(code)）")
  }

  /// 界面上要给人看的那些元素：有文字的、或者天生是可点的控件。
  private static let alwaysListed: Set<String> = [
    "Button", "TextField", "SecureTextField", "SearchField", "Cell", "Link", "Switch",
    "Slider", "SegmentedControl", "Tab", "Icon", "Stepper", "Picker", "PickerWheel",
    "DatePicker", "TextView", "Alert", "StaticText",
  ]

  /// 原始的界面树一万个节点、六万多字符，整棵塞进上下文会把会话撑爆。
  /// 压成一行一个：编号、文字、类型、坐标、大小。屏幕外的和没有文字的容器都丢掉。
  private static func condense(_ xml: String) -> (lines: [String], elements: [Int: CGRect]) {
    var lines: [String] = []
    var elements: [Int: CGRect] = [:]
    guard let regex = try? NSRegularExpression(pattern: "<XCUIElementType([A-Za-z]+)([^>]*)>") else {
      return ([], [:])
    }
    let range = NSRange(xml.startIndex..<xml.endIndex, in: xml)
    let limit = 400
    for hit in regex.matches(in: xml, range: range) {
      if lines.count >= limit { break }
      guard let kindRange = Range(hit.range(at: 1), in: xml),
            let attrsRange = Range(hit.range(at: 2), in: xml) else { continue }
      let kind = String(xml[kindRange])
      let attrs = String(xml[attrsRange])

      let x = attribute(attrs, "x") ?? 0
      let y = attribute(attrs, "y") ?? 0
      let w = attribute(attrs, "width") ?? 0
      let h = attribute(attrs, "height") ?? 0
      if w <= 0 || h <= 0 { continue }
      // 滚动到屏幕外面去的坐标会是负的，或者远大于屏幕。
      if x < 0 || y < 0 || x > 4000 || y > 4000 { continue }

      let label = unescape(attributeText(attrs, "label") ?? "")
      let name = unescape(attributeText(attrs, "name") ?? "")
      let value = unescape(attributeText(attrs, "value") ?? "")
      let raw = !label.isEmpty ? label : (!name.isEmpty ? name : value)
      let text = oneLine(raw, limit: 60)
      if text.isEmpty && !alwaysListed.contains(kind) { continue }

      let id = lines.count + 1
      elements[id] = CGRect(x: x, y: y, width: w, height: h)
      let shown = text.isEmpty ? kind : text
      lines.append("\(id). \(shown)  \(kind)  (\(Int(x.rounded())),\(Int(y.rounded()))) \(Int(w.rounded()))x\(Int(h.rounded()))")
    }
    return (lines, elements)
  }

  private static func attribute(_ attrs: String, _ key: String) -> Double? {
    guard let raw = attributeText(attrs, key) else { return nil }
    return Double(raw)
  }

  private static func attributeText(_ attrs: String, _ key: String) -> String? {
    let needle = " \(key)=\""
    guard let hit = attrs.range(of: needle) else { return nil }
    let rest = attrs[hit.upperBound...]
    guard let close = rest.firstIndex(of: "\"") else { return nil }
    return String(rest[..<close])
  }

  private static func unescape(_ text: String) -> String {
    if text.isEmpty { return text }
    var out = text
    for (from, to) in [("&quot;", "\""), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&")] {
      out = out.replacingOccurrences(of: from, with: to)
    }
    return out
  }

  private static func oneLine(_ text: String, limit: Int) -> String {
    if text.isEmpty { return "" }
    let flat = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
      .joined(separator: " ")
    if flat.count > limit { return String(flat.prefix(limit)) + "…" }
    return flat
  }
}
