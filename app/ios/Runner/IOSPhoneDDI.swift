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

/// 并发分块下载：这条网络撑不住任何一条长连接——800 KB 的文件，整份、分段、
/// 流式接收，怎么试都会在半路被掐断；但它的短连接又快又稳。
/// 所以这里反过来做：把文件切成许多块，几条连接同时去抢，每块单独重试。
/// 每块写完就用 pwrite 落到自己的偏移上，块之间互不干扰；
/// 全部下齐以后再照目录的流程验一遍 SHA-256，一个字节不对都不算数。
private final class IOSPhoneDDITransfer: @unchecked Sendable {
  // 块越小单次越不容易被掐断，但也越多连接开销，512 KB 是这两个的折中。
  private static let block: Int64 = 512 * 1024
  // 同时抢的块数。实测 8 条能把这条网络的可用带宽吃满。
  private static let workers = 8
  // 单块最多试这么多次，试满就记成失败块，最后统一再补一轮。
  private static let attempts = 40

  private let sources: [URL]
  private let directory: IOSPhoneDDIDirectory
  private let temporary: String
  private let asset: IOSPhoneDDICache.Asset
  private let progress: @Sendable (Int64) -> Void
  private let session: URLSession
  private let lock = NSLock()

  private var file: Int32 = -1
  private var completed: Int64 = 0
  private var reported: Int64 = 0
  private var dead = Set<Int>()
  private var turn = 0

  init(sources: [URL], directory: IOSPhoneDDIDirectory, temporary: String, asset: IOSPhoneDDICache.Asset,
       progress: @escaping @Sendable (Int64) -> Void) {
    self.sources = sources
    self.directory = directory
    self.temporary = temporary
    self.asset = asset
    self.progress = progress
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    config.httpAdditionalHeaders = ["Accept-Encoding": "identity"]
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForRequest = 30
    config.timeoutIntervalForResource = 600
    config.httpMaximumConnectionsPerHost = Self.workers * 2
    session = URLSession(configuration: config)
  }

  func run() async throws {
    let partial = temporary + ".part"
    directory.remove(partial)
    defer { directory.remove(partial) }
    let handle = try directory.create(partial)
    file = handle
    defer {
      if file >= 0 { close(file); file = -1 }
    }
    // 先占满整份大小，各块按自己的偏移直接往里写，不用按顺序。
    guard ftruncate(file, asset.bytes) == 0 else { throw IOSPhoneDDIError.cache }

    try await gather()
    session.invalidateAndCancel()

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

  /// 一轮轮把块抢完；这一轮里没抢到的，下一轮再试，最多补 8 轮。
  private func gather() async throws {
    let count = Int((asset.bytes + Self.block - 1) / Self.block)
    var pending = Array(0..<count)
    var round = 0
    while !pending.isEmpty {
      try Task.checkCancellation()
      round += 1
      if round > 8 { throw IOSPhoneDDIError.unavailable }
      var missed: [Int] = []
      var index = 0
      while index < pending.count {
        try Task.checkCancellation()
        let slice = Array(pending[index..<min(index + Self.workers, pending.count)])
        index += Self.workers
        let outcomes = await withTaskGroup(of: (Int, Bool).self, returning: [(Int, Bool)].self) { group in
          for blockIndex in slice {
            group.addTask { (blockIndex, await self.fetch(blockIndex)) }
          }
          var all: [(Int, Bool)] = []
          for await outcome in group { all.append(outcome) }
          return all
        }
        for (blockIndex, ok) in outcomes where !ok {
          missed.append(blockIndex)
        }
      }
      pending = missed
    }
  }

  /// 抢一块：从还没被判死的源里挑一个，要这一段，写完就返回成功。
  private func fetch(_ index: Int) async -> Bool {
    let offset = Int64(index) * Self.block
    let end = min(offset + Self.block, asset.bytes) - 1
    let need = Int(end - offset + 1)
    guard need > 0 else { return true }

    for _ in 0..<Self.attempts {
      if Task.isCancelled { return false }
      guard let which = pick() else { return false }
      var request = URLRequest(url: sources[which])
      request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
      do {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { continue }
        if http.statusCode == 416 {
          // 这个源对这个文件给出的总长和目录里的对不上，别再问它了。
          retire(which)
          continue
        }
        guard http.statusCode == 206 || http.statusCode == 200, data.count == need else { continue }
        let written = data.withUnsafeBytes { buffer -> Int in
          guard let base = buffer.baseAddress else { return -1 }
          return pwrite(file, base, need, offset)
        }
        guard written == need else { continue }
        report(need)
        return true
      } catch is CancellationError {
        return false
      } catch {
        continue
      }
    }
    return false
  }

  private func pick() -> Int? {
    lock.lock()
    defer { lock.unlock() }
    guard !sources.isEmpty else { return nil }
    for _ in 0..<sources.count {
      let index = turn % sources.count
      turn += 1
      if !dead.contains(index) { return index }
    }
    return nil
  }

  private func retire(_ index: Int) {
    lock.lock()
    dead.insert(index)
    lock.unlock()
  }

  private func report(_ bytes: Int) {
    lock.lock()
    completed += Int64(bytes)
    let now = completed
    // 进度是给人看的，没必要每块都推一次。
    let shouldTell = now == asset.bytes || now - reported >= 262_144
    if shouldTell { reported = now }
    lock.unlock()
    if shouldTell { progress(now) }
  }
}

