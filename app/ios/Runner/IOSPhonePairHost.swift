import Foundation

/// 本机配对：让这台 iPhone 把自己当成「可配对主机」，由 App 自己发邀请。
///
/// 原先 dsh-Go 只能用别人给的配对文件（得先有电脑、或者别的 App 生成），
/// 这一层补上的是「自己配自己」：点一下，去「设置」里输六位数字，配对文件就有了。
///
/// 四段各管一段：
///   · Rust 的 `pair_host`（tooling/ios/phone-self-runner/src/pair_host.rs）在本机监听、
///     跑 SRP、把六位数字给出来；
///   · 这里把 Rust 给的端口和 TXT 记录用 Bonjour 广播成
///     `_remotepairing-pairable-host._tcp`，iPhone 才在「设置」里看得见；
///   · 用户输数字、配对成功，配对文件交给调用方存进 `IOSPhonePairingStore`；
///   · 状态变了就更新，页面轮询 `status()` 刷新。
///
/// 说清一件事：配对文件是能直接连这台手机的凭据，所以它只在内存里交一手，
/// 不落文件、不进诊断、不写日志。
@MainActor
@objc(IOSPhonePairHost)
final class IOSPhonePairHost: NSObject {
  @objc static let shared = IOSPhonePairHost()

  /// 配对失败。Result 的失败类型要满足 Error，String 本身不满足，
  /// 所以包一层，把原因原样带出去。
  struct PairFailure: Error {
    let message: String
  }

  enum Stage: String {
    case idle        // 没在配对
    case advertising // 已广播，等用户在「设置」里选中本 App
    case connected   // iPhone 连上来了
    case waitingPin  // 六位数字出来了，等用户输
    case paired      // 成了
    case failed
  }

  /// 这三个一改，界面就该刷新。用 didSet 统一通知，省得每个赋值点都手写一遍。
  private(set) var stage: Stage = .idle { didSet { if oldValue != stage { onStateChanged?() } } }
  private(set) var detail = "" { didSet { if oldValue != detail { onStateChanged?() } } }
  private(set) var pin = "" { didSet { if oldValue != pin { onStateChanged?() } } }

  /// 这一次配对的最终结果。没结果时是 nil，收尾时写进来。
  /// 不用续体：续体带 @Sendable 约束，在 @MainActor 的类里写主线程属性会触发并发报错。
  private var outcome: Result<Data, PairFailure>?
  /// Rust 那边的配对编号，取消时要用。
  private var pairID: UInt64 = 0
  /// 广播出去的 Bonjour 服务。
  private var service: NetService?
  /// 上一次失败的短码，取消和真出错靠它区分。
  private(set) var lastFailureCode = ""

  /// 状态变了就喊一声。界面靠它刷新——配对可能要等几分钟，
  /// 不推的话 Dart 那边一直看的是开局那份状态。
  var onStateChanged: (() -> Void)?

  /// 页面用的快照。不含配对文件本身。
  @objc func status() -> [String: Any] {
    ["stage": stage.rawValue, "detail": detail, "pin": pin, "active": pairID != 0]
  }

  @objc var isPairing: Bool { pairID != 0 }

  /// 起一次配对并等结果。失败带着原因回来，取消也算失败的一种。
  ///
  /// 只在 `waiting` 空着时能起：同一时刻只允许一个配对，这是 Rust 那边的限制，
  /// 也是 iOS 那边的事实（一次只连一个主机）。
  func pair(hostName: String) async -> Result<Data, PairFailure> {
    guard outcome == nil, pairID == 0 else { return .failure(PairFailure(message: "已经有一个配对在进行")) }
    outcome = nil
    start(hostName: hostName)
    // 每半秒看一眼结果。配对是用户手动完成的，本来就要等几分钟，
    // 这里轮询比续体省事，也不必和 @Sendable 较劲。
    // 最多等十一分钟：Rust 那边十分钟会自己收，多留一分钟给收尾。
    var waited = 0.0
    while outcome == nil && waited < 660 {
      try? await Task.sleep(nanoseconds: 500_000_000)
      waited += 0.5
      // 线程被取消（界面关掉、切后台）就别等了，顺手把 Rust 那边也停掉。
      if Task.isCancelled, outcome == nil {
        cancel()
      }
    }
    // 到点还没有结果就当取消，不能让调用方一直挂着。
    if outcome == nil { cancel() }
    return outcome ?? .failure(PairFailure(message: "配对没有结果"))
  }

  private func start(hostName: String) {
    pin = ""
    detail = ""
    stage = .idle
    lastFailureCode = ""
    // 主机身份存这里：有了它，iPhone 下次还认得出这个 App，不用每次重配。
    let identity = Self.supportDirectory.appendingPathComponent("pair-host-identity")
    let config: [String: Any] = ["host_name": hostName, "identity_path": identity.path]
    guard
      let data = try? JSONSerialization.data(withJSONObject: config),
      let json = String(data: data, encoding: .utf8)
    else {
      settle(.failure(PairFailure(message: "配置写不出来")))
      return
    }
    let id = json.withCString { text in
      dsh_phone_pair_start(text, IOSPhonePairHost.onEvent)
    }
    guard id > 0 else {
      settle(.failure(PairFailure(message: "配对没有启动起来")))
      return
    }
    pairID = id
    stage = .advertising
    detail = "正在广播，等你在「设置」里选中本 App"
  }

  /// 取消正在进行的配对。
  @objc func cancel() {
    if pairID != 0 {
      _ = dsh_phone_pair_cancel(pairID)
      pairID = 0
    }
    stopAdvertising()
    settle(.failure(PairFailure(message: "配对被取消了")))
  }

  private func stopAdvertising() {
    service?.stop()
    service = nil
  }

  /// 收尾：让出位置、停广播、把结果交给等的人。只会生效一次。
  private func settle(_ result: Result<Data, PairFailure>) {
    if pairID != 0 {
      _ = dsh_phone_pair_cancel(pairID)
      pairID = 0
    }
    stopAdvertising()
    pin = ""
    switch result {
    case .success:
      stage = .paired
      detail = "配对完成"
    case .failure(let failure):
      stage = .failed
      detail = failure.message
    }
    // 结果只写一次：先到的那个说了算。
    if outcome == nil { outcome = result }
  }

  /// Rust 发来的事件。调用方（onEvent）已经把它送回主线程了，这里直接处理。
  fileprivate func handle(event text: String) {
    apply(event: text)
  }

  private func apply(event text: String) {
    guard
      let data = text.data(using: .utf8),
      let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let event = value["event"] as? String
    else { return }

    switch event {
    case "advertise":
      let type = value["service_type"] as? String ?? "_remotepairing-pairable-host._tcp"
      let name = value["instance"] as? String ?? "DSH Go"
      let port = (value["port"] as? NSNumber)?.int32Value ?? 0
      let txt = value["txt"] as? [String: String] ?? [:]
      stopAdvertising()
      let service = NetService(domain: "local.", type: type, name: name, port: port)
      service.setTXTRecord(NetService.data(fromTXTRecord: txt.mapValues { Data($0.utf8) }))
      service.delegate = self
      service.publish()
      self.service = service
      stage = .advertising
      detail = "已广播，去「设置 › 蓝牙与网络 › 本机配对」里找 DSH Go"

    case "connected":
      stage = .connected
      detail = "iPhone 连上来了，正在核对身份"

    case "pin":
      stage = .waitingPin
      detail = "在「设置」的配对页里输入这串数字"
      pin = value["pin"] as? String ?? ""

    case "paired":
      guard
        let base64 = value["pairing_base64"] as? String,
        let record = Data(base64Encoded: base64)
      else {
        settle(.failure(PairFailure(message: "配对成了，但没拿到配对文件")))
        return
      }
      settle(.success(record))

    case "failed":
      // code 单独记下来，调用方靠它区分「用户取消」和真的出错，比猜文字可靠。
      lastFailureCode = value["code"] as? String ?? "pairing_failed"
      settle(.failure(PairFailure(message: value["detail"] as? String ?? "配对失败")))

    default:
      break
    }
  }

  private static let supportDirectory: URL = {
    let fm = FileManager.default
    let base = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
      ?? fm.temporaryDirectory
    let dir = base.appendingPathComponent("PhoneControl", isDirectory: true)
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }()

  /// C 回调：Rust 这一套不带 context 指针，只能走单例。
  /// 同一时刻只允许一个配对，所以这样是安全的。
  nonisolated static let onEvent: dsh_phone_pair_callback = { text in
    guard let text else { return }
    // 这个回调在 Rust 的配对线程上跑，不能直接碰主线程的东西：
    // 先把自己的那份字符串拷出来，再交给主线程处理。
    let line = String(cString: text)
    Task { @MainActor in
      IOSPhonePairHost.shared.handle(event: line)
    }
  }
}

extension IOSPhonePairHost: NetServiceDelegate {
  func netServiceDidPublish(_ sender: NetService) {
    Task { @MainActor in
      self.stage = .advertising
      self.detail = "已广播，去「设置 › 蓝牙与网络 › 本机配对」里找 DSH Go"
    }
  }

  func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
    // 广播失败多半是本地网络权限没给：这一条要让人知道，不然界面上会一直等。
    let why = "广播失败，检查「设置 › 隐私与安全性 › 本地网络」里有没有允许 DSH Go：\(errorDict)"
    Task { @MainActor in
      self.settle(.failure(PairFailure(message: why)))
    }
  }
}
