import Foundation
import CryptoKit
import Darwin

enum IOSPhoneDDIError: String, Error {
  case unavailable = "ERR_PHONE_DDI_DOWNLOAD"
  case integrity = "ERR_PHONE_DDI_INTEGRITY"
  case cache = "ERR_PHONE_DDI_CACHE"
  case cancelled = "ERR_PHONE_CANCELLED"
}

/// Public, fixed build assets only. Pairing records/TSS responses never enter
/// this downloader, its cache, URLSession configuration, or progress messages.
@MainActor
final class IOSPhoneDDICache {
  enum Variant: String, CaseIterable { case personalized, cryptex }
  struct Asset: Sendable {
    let key: String
    let filename: String
    let bytes: Int64
    let sha256: String
  }
  static let catalogID = "ddi-e2aaeac89ca8fa56c2fa1f144d182994e07a525b-v1"
  static let sourceCommit = "e2aaeac89ca8fa56c2fa1f144d182994e07a525b"
  static let shared = IOSPhoneDDICache()
  private let root: URL
  private let anchor: URL
  private let components: [String]
  private var verified = Set<Variant>()
  private var busy = false
  private var progressID: UUID?
  private var progressCompleted: Int64 = 0

  init(root: URL? = nil) {
    // Resolve only the trusted container prefix. Never resolve a cache-owned
    // symlink into authority to write elsewhere. Library/Caches is not backed up.
    let container = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).resolvingSymlinksInPath()
    if let root {
      // Test seam: an already-created, trusted directory. Never a channel input.
      self.root = root; self.anchor = root; self.components = []
    } else {
      self.anchor = container
      self.components = ["Library", "Caches", "phone-ddi", Self.catalogID]
      self.root = components.reduce(container) { $0.appendingPathComponent($1, isDirectory: true) }
    }
  }

  static func assets(_ variant: Variant) -> [Asset] {
    switch variant {
    case .personalized:
      return [
        Asset(key: "manifest", filename: "BuildManifest.plist", bytes: 801_505,
          sha256: "8edd4a2f4f4ef1fbd7bfe49785d8badc673d1395d1d94d85b132ca8ab5ecaf54"),
        Asset(key: "image", filename: "Image.dmg", bytes: 15_733_248,
          sha256: "05fd807da5e19f030fa4941f24800c965c6c77982ab572dd5d1ef778fb69f9ca"),
        Asset(key: "trustCache", filename: "Image.dmg.trustcache", bytes: 1_895,
          sha256: "36af60889ff5a737874a26daeb8e1a0139ebfebec6ec2e4d8f6a3c1bf1dce35c"),
      ]
    case .cryptex:
      return [
        Asset(key: "manifest", filename: "BuildManifest.plist", bytes: 804_946,
          sha256: "27385d7582b03b36bb3104e22b520aee0c47d72fecb4e8ecfe12ef5d966c7012"),
        Asset(key: "image", filename: "Image.dmg", bytes: 15_895_040,
          sha256: "873097f695a8b9734e2abc54f795a8874d40ff6fd11208ecb01ef29534c7c176"),
        Asset(key: "trustCache", filename: "Image.dmg.trustcache", bytes: 1_895,
          sha256: "f7f21986074eee03a215aca16ecfc78d6bf183600d8a0d2fb691f9896782e6f0"),
        Asset(key: "info", filename: "Image.dmg.cryptex_info", bytes: 430,
          sha256: "edf49aef55aacc063d4d7be05b713bb545ce2993b3f62bcc15eccd75e610ee6c"),
        Asset(key: "rootHash", filename: "Image.dmg.root_hash", bytes: 229,
          sha256: "3543fad2805b88119695c417e12679380b3b5a2742994bbcc839c8e2de5d7302"),
      ]
    }
  }

  static func source(_ variant: Variant, asset: Asset) -> [URL] {
    let directory = variant == .personalized ? "Xcode_iOS_DDI_Personalized" : "Xcode_iOS_DDI_Cryptex"
    // Exact commit and filenames; neither the model nor a channel argument can
    // select a host, URL, archive entry, hash, or destination path. The host is
    // a fixed front for the same pinned commit: this download runs while the
    // developer tunnel's VPN is already up, and raw.githubusercontent.com is
    // unreachable from that state. Every byte is still checked against the
    // pinned SHA-256 below, so a wrong body fails as ERR_PHONE_DDI_INTEGRITY.
    //
    // 三个源轮流试：这条网络对长连接不客气，直连和两个中转都会随机把连接掐掉，
    // 谁先答应就用谁。每段收到多少算多少，剩下的从断点续，所以断一次只损失几个字节。
    // 字节仍然逐个校验，换源不降低要求。
    // 注意 gh-proxy.com 对 BuildManifest.plist 这类小文件会给出和目录不符的总长
    // （实测回 416），第一次撞到就会被拉黑，不再浪费重试。
    let path = "doronz88/DeveloperDiskImage/\(sourceCommit)/PersonalizedImages/\(directory)/\(asset.filename)"
    return [
      URL(string: "https://raw.githubusercontent.com/\(path)")!,
      URL(string: "https://ghproxy.net/https://raw.githubusercontent.com/\(path)")!,
      URL(string: "https://gh-proxy.com/https://raw.githubusercontent.com/\(path)")!,
    ]
  }

  func status() -> [String: Any] {
    // 哪个变体、文件在不在，界面上要靠它把「先下载」和「再挂载」分成两步说清楚。
    let variant: Variant = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 ? .cryptex : .personalized
    return ["catalogId": Self.catalogID, "downloading": busy,
            "verifiedThisProcess": verified.map(\.rawValue).sorted(),
            "variant": variant.rawValue, "imageDownloaded": hasFiles(variant)]
  }

  /// Every pinned file of this variant is already on disk. Existence only: Rust
  /// still verifies each byte before anything is mounted. Used to keep the
  /// download, which needs GitHub, apart from the mount, which needs the tunnel.
  func hasFiles(_ variant: Variant) -> Bool {
    let directory = root.appendingPathComponent(variant.rawValue, isDirectory: true)
    return Self.assets(variant).allSatisfy {
      FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.filename).path)
    }
  }

  /// Internal FFI input. Rust independently opens anchored, no-follow FDs and
  /// verifies every byte; a previous Swift cache check grants no file authority.
  func nativeConfiguration() -> [String: Any] {
    var result: [String: Any] = ["catalogId": Self.catalogID, "directory": root.path]
    for variant in Variant.allCases {
      let directory = root.appendingPathComponent(variant.rawValue, isDirectory: true)
      if Self.assets(variant).allSatisfy({ FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.filename).path) }) {
        result[variant.rawValue] = Dictionary(uniqueKeysWithValues: Self.assets(variant).map { ($0.key, $0.sha256) })
      }
    }
    return result
  }

  func prepare(_ variant: Variant,
               progress: @escaping @MainActor (Int64, Int64) -> Void) async throws {
    guard !busy else { throw IOSPhoneDDIError.unavailable }
    busy = true
    let preparation = UUID()
    progressID = preparation; progressCompleted = 0
    defer { busy = false; if progressID == preparation { progressID = nil } }
    let directory = try IOSPhoneDDIDirectory.openPath(anchor: anchor, components: components + [variant.rawValue])
    let assets = Self.assets(variant)
    let total = assets.reduce(Int64(0)) { $0 + $1.bytes }
    var completed: Int64 = 0
    report(completed, total: total, id: preparation, sink: progress)
    for asset in assets {
      try Task.checkCancellation()
      let cached = try? await Self.verifyOnWorker { try directory.verify(asset) }
      // A cancelled verifier is not a cache miss that may start a download.
      try Task.checkCancellation()
      if cached == true {
        completed += asset.bytes; report(completed, total: total, id: preparation, sink: progress); continue
      }
      let temporary = ".download-" + UUID().uuidString
      defer { directory.remove(temporary) }
      let before = completed
      let transfer = IOSPhoneDDITransfer(sources: Self.source(variant, asset: asset), directory: directory, temporary: temporary,
        asset: asset, progress: { [weak self] received in
          Task { @MainActor in self?.report(before + received, total: total, id: preparation, sink: progress) }
        })
      try await transfer.run()
      try Task.checkCancellation()
      // Each immutable catalog file is individually published atomically. A
      // cancelled partial bundle is never accepted by Rust's all-file checks.
      try directory.publish(temporary, as: asset.filename)
      completed += asset.bytes; report(completed, total: total, id: preparation, sink: progress)
    }
    verified.insert(variant)
  }

  private func report(_ completed: Int64, total: Int64, id: UUID,
                      sink: @MainActor (Int64, Int64) -> Void) {
    guard progressID == id else { return }
    progressCompleted = max(progressCompleted, min(total, completed))
    sink(progressCompleted, total)
  }

  /// The caller retains its busy gate and directory capability until this
  /// worker has joined, including cancellation. No verification result is
  /// accepted after cancellation; a blocking filesystem call can still finish
  /// before the next cooperative check. This never grants Rust file authority.
  nonisolated static func verifyOnWorker(_ work: @escaping @Sendable () throws -> Bool) async throws -> Bool {
    try Task.checkCancellation()
    let worker = Task.detached(priority: .utility) {
      try Task.checkCancellation()
      let verified = try work()
      try Task.checkCancellation()
      return verified
    }
    let verified = try await withTaskCancellationHandler {
      try await worker.value
    } onCancel: {
      worker.cancel()
    }
    try Task.checkCancellation()
    return verified
  }

  nonisolated static func verify(_ url: URL, asset: Asset) throws -> Bool {
    let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard descriptor >= 0 else { throw IOSPhoneDDIError.cache }
    defer { close(descriptor) }
    return try verifyDescriptor(descriptor, asset: asset)
  }

  nonisolated static func verifyDescriptor(_ descriptor: Int32, asset: Asset, copyTo output: Int32? = nil) throws -> Bool {
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_size == asset.bytes else { throw IOSPhoneDDIError.integrity }
    var digest = SHA256()
    var buffer = [UInt8](repeating: 0, count: 65_536)
    var received: Int64 = 0
    while true {
      try Task.checkCancellation()
      let count = buffer.withUnsafeMutableBytes { raw in
        Darwin.read(descriptor, raw.baseAddress, raw.count)
      }
      if count == 0 { break }
      if count < 0 {
        if errno == EINTR { continue }
        throw IOSPhoneDDIError.cache
      }
      received += Int64(count)
      guard received <= asset.bytes else { throw IOSPhoneDDIError.integrity }
      digest.update(data: Data(buffer.prefix(count)))
      if let output {
        try buffer.withUnsafeBytes { raw in
          var offset = 0
          while offset < count {
            let written = Darwin.write(output, raw.baseAddress!.advanced(by: offset), count - offset)
            if written < 0, errno == EINTR { continue }
            guard written > 0 else { throw IOSPhoneDDIError.cache }
            offset += written
          }
        }
      }
    }
    let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
    guard received == asset.bytes, hash == asset.sha256 else { throw IOSPhoneDDIError.integrity }
    return true
  }
}

/// Retained across every await and delegate callback. All cache mutations use
/// this directory capability, never a path re-resolved after network activity.
/// A swapped ancestor/symlink cannot redirect writes into another directory.
private final class IOSPhoneDDIDirectory: @unchecked Sendable {
  private let descriptor: Int32
  private init(_ descriptor: Int32) { self.descriptor = descriptor }
  deinit { close(descriptor) }

  static func openPath(anchor: URL, components: [String]) throws -> IOSPhoneDDIDirectory {
    guard anchor.isFileURL, anchor.path.hasPrefix("/"), !components.isEmpty,
      components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\0") }) else {
      throw IOSPhoneDDIError.cache
    }
    // Start at the app container itself. Opening its ancestors would ask for
    // directory access that the iOS sandbox does not grant to the application.
    var parent = open(anchor.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard parent >= 0 else { throw IOSPhoneDDIError.cache }
    do {
      for name in components {
        var child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        if child < 0, errno == ENOENT {
          guard mkdirat(parent, name, 0o700) == 0 || errno == EEXIST else { throw IOSPhoneDDIError.cache }
          child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard child >= 0 else { throw IOSPhoneDDIError.cache }
        close(parent); parent = child
      }
      return IOSPhoneDDIDirectory(parent)
    } catch { close(parent); throw error }
  }

  func verify(_ asset: IOSPhoneDDICache.Asset) throws -> Bool {
    let input = openat(descriptor, asset.filename, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard input >= 0 else { throw IOSPhoneDDIError.cache }
    defer { close(input) }
    return try IOSPhoneDDICache.verifyDescriptor(input, asset: asset)
  }

  func create(_ temporary: String) throws -> Int32 {
    let output = openat(descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard output >= 0 else { throw IOSPhoneDDIError.cache }
    return output
  }

  func publish(_ temporary: String, as name: String) throws {
    guard renameat(descriptor, temporary, descriptor, name) == 0, fsync(descriptor) == 0 else {
      throw IOSPhoneDDIError.cache
    }
  }

  func remove(_ temporary: String) { _ = unlinkat(descriptor, temporary, 0) }
}

/// 分段下载：这条网络对长连接很不客气，尤其是文件末尾那几个 KB，
/// 常常是收了大半才被掐掉。所以这里不放「整段收全才算成功」的账：
/// 每收到一块就立刻写进文件，断了就从已经落盘的字节接着要。
/// 一次请求失败只损失最后没收到的那一点，不会把整段白扔。
/// 下齐以后仍然照目录的校验流程验一遍字节，和整份下载一样严。
private final class IOSPhoneDDITransfer: NSObject, @unchecked Sendable, URLSessionDataDelegate {
  // 单次请求最多要这么多；这是请求上限，不是「必须一次拿全」的块。
  private static let segment: Int64 = 256 * 1024
  // 连续多少次请求一个字节都没推进，才算这条线真的废了。
  private static let stalls = 150
  // 总请求数上限，防死循环。
  private static let budget = 6000

  private let sources: [URL]
  private let directory: IOSPhoneDDIDirectory
  private let temporary: String
  private let asset: IOSPhoneDDICache.Asset
  private let progress: @Sendable (Int64) -> Void
  private let queue = DispatchQueue(label: "io.github.ccch1mneyyy.dshgo.ddi")
  private var session: URLSession!

  // 以下状态只在 queue 上读写。
  private var file: Int32 = -1
  private var offset: Int64 = 0
  private var reported: Int64 = 0
  private var dead = Set<Int>()
  private var next = 0
  private var currentTask = -1
  private var currentSource = -1
  private var stalled = 0
  private var requests = 0
  private var receiver: ((Result<Void, Error>) -> Void)?

  init(sources: [URL], directory: IOSPhoneDDIDirectory, temporary: String, asset: IOSPhoneDDICache.Asset,
       progress: @escaping @Sendable (Int64) -> Void) {
    self.sources = sources
    self.directory = directory
    self.temporary = temporary
    self.asset = asset
    self.progress = progress
    super.init()
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    config.httpAdditionalHeaders = ["Accept-Encoding": "identity"]
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForRequest = 45
    config.timeoutIntervalForResource = 900
    session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
  }

  func run() async throws {
    let partial = temporary + ".part"
    // 上一次中断留下的半截先删掉：create 用的是 O_EXCL，留着它只会让每次重试都失败。
    directory.remove(partial)
    defer { directory.remove(partial) }
    file = try directory.create(partial)
    do {
      try await drive()
    } catch {
      await settle()
      if file >= 0 { close(file); file = -1 }
      throw error
    }
    await settle()
    if file >= 0 { close(file); file = -1 }

    // 下齐了才校验并发布；任何一个字节不对都是 ERR_PHONE_DDI_INTEGRITY。
    let input = open(partial, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard input >= 0 else { throw IOSPhoneDDIError.cache }
    defer { close(input) }
    directory.remove(temporary)
    let output = try directory.create(temporary)
    defer { close(output) }
    _ = try IOSPhoneDDICache.verifyDescriptor(input, asset: asset, copyTo: output)
    guard fsync(output) == 0 else { throw IOSPhoneDDIError.cache }
  }

  private enum Step { case finished, gave, fetch(Int) }

  private func drive() async throws {
    while true {
      try Task.checkCancellation()
      let step = queue.sync { () -> Step in
        if self.offset >= self.asset.bytes { return .finished }
        if self.requests >= Self.budget { return .gave }
        guard let index = self.pick() else { return .gave }
        self.requests += 1
        return .fetch(index)
      }
      switch step {
      case .finished:
        return
      case .gave:
        throw IOSPhoneDDIError.unavailable
      case .fetch(let index):
        let before = queue.sync { self.offset }
        do {
          try await one(index)
        } catch is CancellationError {
          throw CancellationError()
        } catch {
          // 这一下没成，但已经落盘的字节算数，下面照实记推进。
        }
        let advanced = queue.sync { () -> Bool in
          let moved = self.offset > before
          self.stalled = moved ? 0 : self.stalled + 1
          return moved
        }
        if advanced { continue }
        let stalled = queue.sync { self.stalled }
        if stalled > Self.stalls { throw IOSPhoneDDIError.unavailable }
        try await Task.sleep(nanoseconds: 600_000_000)
      }
    }
  }

  /// 轮着用还没被拉黑的源。被 416 判死的源不再参与。
  private func pick() -> Int? {
    guard !sources.isEmpty else { return nil }
    for _ in 0..<sources.count {
      let index = next % sources.count
      next += 1
      if !dead.contains(index) { return index }
    }
    return nil
  }

  private func one(_ index: Int) async throws {
    let request: URLRequest = queue.sync {
      let end = min(self.offset + Self.segment, self.asset.bytes)
      var request = URLRequest(url: self.sources[index])
      request.setValue("bytes=\(self.offset)-\(end - 1)", forHTTPHeaderField: "Range")
      return request
    }
    let task = session.dataTask(with: request)
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        queue.sync {
          // 每个请求认自己的号：上一个请求被取消以后，它的回包可能晚到，
          // 不能让它把这一轮的源记成坏的，也不能把它的数据写进文件。
          self.currentTask = task.taskIdentifier
          self.currentSource = index
          self.receiver = { result in continuation.resume(with: result) }
          task.resume()
        }
      }
    } onCancel: {
      task.cancel()
    }
  }

  private func settle() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      queue.async {
        self.receiver = nil
        continuation.resume()
      }
    }
    // 收 session 放在队列外面：invalidateAndCancel 可能回调 delegate，
    // delegate 又要进这个队列，在队列里调就等于自己等自己。
    session.invalidateAndCancel()
  }

  private func finish(_ result: Result<Void, Error>) {
    guard let receiver = self.receiver else { return }
    self.receiver = nil
    receiver(result)
  }

  // MARK: - URLSessionDataDelegate

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                  completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
    queue.sync {
      guard dataTask.taskIdentifier == self.currentTask else {
        completionHandler(.cancel)
        return
      }
      guard let http = response as? HTTPURLResponse else {
        self.finish(.failure(IOSPhoneDDIError.unavailable))
        completionHandler(.cancel)
        return
      }
      switch http.statusCode {
      case 206:
        // 有些中转会把这个头去掉；留着头就必须和我们要的位置对上，否则数据是错位的。
        if let value = http.value(forHTTPHeaderField: "Content-Range"),
          let start = Self.rangeStart(value), start != self.offset {
          self.finish(.failure(IOSPhoneDDIError.integrity))
          completionHandler(.cancel)
          return
        }
        completionHandler(.allow)
      case 200:
        // 这个源不认 Range，整份都发回来了：只能从头写。
        if self.offset != 0 {
          guard ftruncate(self.file, 0) == 0 else {
            self.finish(.failure(IOSPhoneDDIError.cache))
            completionHandler(.cancel)
            return
          }
          self.offset = 0
        }
        completionHandler(.allow)
      case 416:
        // 这个源对这个文件给出的总长和目录里的对不上，别再问它了。
        self.dead.insert(self.currentSource)
        self.finish(.failure(IOSPhoneDDIError.unavailable))
        completionHandler(.cancel)
      default:
        self.finish(.failure(IOSPhoneDDIError.unavailable))
        completionHandler(.cancel)
      }
    }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    queue.sync {
      guard dataTask.taskIdentifier == self.currentTask else { return }
      guard self.receiver != nil, !data.isEmpty else { return }
      guard self.offset + Int64(data.count) <= self.asset.bytes else {
        self.finish(.failure(IOSPhoneDDIError.integrity))
        return
      }
      do {
        try Self.append(data, to: self.file)
      } catch {
        self.finish(.failure(error))
        return
      }
      self.offset += Int64(data.count)
      // 进度是给人看的，没必要每几 KB 就推一次。
      if self.offset - self.reported >= 65_536 || self.offset == self.asset.bytes {
        self.reported = self.offset
        self.progress(self.offset)
      }
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    queue.sync {
      guard task.taskIdentifier == self.currentTask else { return }
      guard let error else {
        self.finish(.success(()))
        return
      }
      if (error as? URLError)?.code == .cancelled {
        self.finish(.failure(CancellationError()))
      } else {
        self.finish(.failure(error))
      }
    }
  }

  private static func rangeStart(_ value: String) -> Int64? {
    guard value.hasPrefix("bytes ") else { return nil }
    let body = value.dropFirst("bytes ".count)
    guard let dash = body.firstIndex(of: "-") else { return nil }
    return Int64(body[..<dash])
  }

  private static func append(_ data: Data, to file: Int32) throws {
    var written = 0
    while written < data.count {
      let result = data.withUnsafeBytes { buffer -> Int in
        guard let base = buffer.baseAddress else { return -1 }
        return Darwin.write(file, base.advanced(by: written), data.count - written)
      }
      if result > 0 { written += result; continue }
      if result < 0, errno == EINTR { continue }
      throw IOSPhoneDDIError.cache
    }
  }
}

