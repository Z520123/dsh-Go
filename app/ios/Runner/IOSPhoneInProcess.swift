import Foundation

/// In-process UI automation, ported from poki
/// (https://github.com/josssphzhou/poki, `native/ios-app/Poki/Native/`), AGPL-3.0-only.
///
/// `PKInProcess` opens the XCTest daemon session from this process itself: no runner
/// app, no port, no Mac. Every one of its methods blocks, so every call here runs on
/// one serial queue and never on the main thread.
///
/// This layer only wraps and translates. It is not wired to a route yet, and it never
/// asks for a passcode: the first `prepare()` makes iOS show its own automation prompt.
final class IOSPhoneInProcess {
  static let shared = IOSPhoneInProcess()

  enum Failure: Error {
    case unavailable(String)
    case refused(code: String, detail: String?)
    case timedOut
  }

  /// One flattened accessibility element, already in plain Swift shapes.
  struct Element {
    let type: String
    let label: String
    let value: String
    let identifier: String
    let frame: CGRect
    let depth: Int
    let node: Int
    let enabled: Bool
    let selected: Bool
  }

  private let queue = DispatchQueue(label: "dsh.phone.inprocess", qos: .userInitiated)
  private let elementsLock = NSLock()
  /// The elements of the latest snapshot, numbered 1... in the order they were read.
  private var lastElements: [Element] = []
  private let stateLock = NSLock()
  private var prepared = false

  private init() {}

  // MARK: - Serial execution

  private func run<T>(_ body: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      queue.async {
        do {
          continuation.resume(returning: try body())
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }

  // MARK: - Readiness

  /// Whether the developer frameworks can even be loaded here. Cheap, no session.
  var developerFrameworksAvailable: Bool {
    PKInProcess.shared().developerFrameworksAvailable()
  }

  var isPrepared: Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return prepared
  }

  /// Opens the daemon session and turns Automation Mode on. The first call can wait on
  /// the system prompt, so give it a generous timeout at the call site.
  func prepare() async throws -> [String: Any] {
    let result = try await run { PKInProcess.shared().prepare() as? [String: Any] ?? [:] }
    if let ok = result["ok"] as? Bool, ok {
      stateLock.lock()
      prepared = true
      stateLock.unlock()
    } else {
      let code = result["code"] as? String ?? "prepare_failed"
      throw Failure.refused(code: code, detail: result["detail"] as? String)
    }
    return result
  }

  /// Ends the session and with it Automation Mode and the system banner.
  func close() async {
    _ = try? await run { PKInProcess.shared().close() }
    stateLock.lock()
    prepared = false
    stateLock.unlock()
  }

  /// Turns Automation Mode off while keeping the session open, where iOS allows it.
  func pauseAutomation() async -> [String: Any] {
    (try? await run { PKInProcess.shared().pauseAutomation() as? [String: Any] ?? [:] }) ?? [:]
  }

  /// What can be read from here right now: front app, element tree, screenshot, timings.
  func readProbe() async throws -> [String: Any] {
    try await run { PKInProcess.shared().readProbe() as? [String: Any] ?? [:] }
  }

  func frontApp() async throws -> [String: Any] {
    try await run { PKInProcess.shared().frontApp() as? [String: Any] ?? [:] }
  }

  var screenLocked: Bool {
    PKInProcess.shared().screenLocked()
  }

  // MARK: - Reading the screen

  /// The element a `tap(id)` / `type(id)` refers to: the same numbering the last
  /// `screen` reported. Nil when there was no snapshot or the id is out of range.
  func element(_ id: Int) -> Element? {
    elementsLock.lock()
    defer { elementsLock.unlock() }
    guard id >= 1, id <= lastElements.count else { return nil }
    return lastElements[id - 1]
  }

  var elementCount: Int {
    elementsLock.lock()
    defer { elementsLock.unlock() }
    return lastElements.count
  }


  /// The real accessibility tree, flattened. `maxDepth`/`maxChildren` bound the walk the
  /// way WebDriverAgent's snapshot settings do; 0 means no bound beyond the AX server's.
  func snapshot(maxDepth: Int = 0, maxChildren: Int = 0) async throws -> [Element] {
    try await run {
      var code: NSString?
      let nodes = PKInProcess.shared().sourceSnapshot(
        nil, focused: nil, maxDepth: maxDepth, maxChildren: maxChildren, code: &code) ?? []
      if nodes.isEmpty, let code {
        throw Failure.refused(code: code as String, detail: nil)
      }
      let mapped: [Element] = nodes.map { node -> Element in
        Element(type: node.type,
                label: node.label ?? "",
                value: node.value ?? "",
                identifier: node.identifier ?? "",
                frame: node.frame,
                depth: node.depth,
                node: node.node,
                enabled: node.enabled,
                selected: node.selected)
      }
      self.elementsLock.lock()
      self.lastElements = mapped
      self.elementsLock.unlock()
      return mapped
    }
  }

  /// The tree in WebDriverAgent's XML source format, for callers that already speak it.
  func sourceXML(maxDepth: Int = 0, maxChildren: Int = 0) async throws -> String {
    try await run {
      var code: NSString?
      let xml = PKInProcess.shared().sourceXML(
        nil, maxDepth: maxDepth, maxChildren: maxChildren, code: &code)
      guard let xml else {
        throw Failure.refused(code: (code as String?) ?? "snapshot_failed", detail: nil)
      }
      return xml
    }
  }

  /// A picture of the screen, JPEG through XCTest's quality API where it exists.
  func screenshot() async throws -> Data? {
    try await run {
      var code: NSString?
      let data = PKInProcess.shared().screenshot(&code, refreshViewport: true)
      if data == nil, let code { throw Failure.refused(code: code as String, detail: nil) }
      return data
    }
  }

  // MARK: - Acting

  private struct Outcome {
    let delivery: PKDelivery
    let code: String?
    let detail: String?
    let seconds: Double
  }

  private func check(_ outcome: PKOutcome) throws -> [String: Any] {
    if outcome.delivery == PKDelivery.notSent {
      throw Failure.refused(code: outcome.code ?? "not_sent", detail: outcome.detail)
    }
    return ["delivery": outcome.delivery.rawValue,
            "code": outcome.code ?? "",
            "seconds": outcome.seconds,
            "generation": outcome.generation]
  }

  /// A single tap at a point in the coordinate space the last read reported.
  func tap(x: Double, y: Double, timeout: Double = 10) async throws -> [String: Any] {
    try await run {
      let point = PKTouchPoint.at(CGPoint(x: x, y: y), offset: 0)
      return try self.check(PKInProcess.shared().touch([[point]], timeout: timeout))
    }
  }

  /// A one-finger path: press, hold while the offsets advance, lift.
  func drag(points: [(x: Double, y: Double, offset: Double)], timeout: Double = 10) async throws -> [String: Any] {
    try await run {
      let path = points.map { PKTouchPoint.at(CGPoint(x: $0.x, y: $0.y), offset: $0.offset) }
      return try self.check(PKInProcess.shared().touch([path], timeout: timeout))
    }
  }

  /// Types into whatever holds keyboard focus. Does not focus or clear first.
  func type(_ text: String, speed: Int = 120, timeout: Double = 15) async throws -> [String: Any] {
    try await run {
      let outcome = speed > 0
        ? PKInProcess.shared().type(text, typingSpeed: UInt(speed), timeout: timeout)
        : PKInProcess.shared().type(text, timeout: timeout)
      return try self.check(outcome)
    }
  }

  /// home, lock, volumeUp or volumeDown. Returns nil on success, else why not.
  func press(_ name: String) async throws -> String? {
    try await run { PKInProcess.shared().press(name) }
  }

  /// launch, activate or terminate an app by bundle id. Returns nil on success.
  func app(_ bundle: String, action: String) async throws -> String? {
    try await run { PKInProcess.shared().app(bundle, action: action) }
  }
}
