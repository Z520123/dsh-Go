import Foundation
import CryptoKit
import Darwin
import zlib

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
    // 两个源轮流试：这条网络对长连接不客气，直连和中转都会随机把连接掐掉，
    // 谁先答应就用谁。字节仍然逐个校验，换源不降低要求。
    // 注意：不能用 gh-proxy.com —— 它把 .plist 强制 gzip 压缩、把总长报成压缩后的
    // 大小，续传要 bytes=524288- 时直接 416，这正是「下到 512K 就退出来」的根因。
    // ghproxy.net 实测对 .plist 和 .dmg 都正确报总长、支持 Range 续传、不压缩。
    let path = "doronz88/DeveloperDiskImage/\(sourceCommit)/PersonalizedImages/\(directory)/\(asset.filename)"
    return [
      URL(string: "https://raw.githubusercontent.com/\(path)")!,
      URL(string: "https://ghproxy.net/https://raw.githubusercontent.com/\(path)")!,
    ]
  }

  func status() -> [String: Any] {
    // 哪个变体、文件在不在，界面上要靠它把「先下载」和「再挂载」分成两步说清楚。
    let variant: Variant = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 ? .cryptex : .personalized
    return ["catalogId": Self.catalogID, "downloading": busy,
            "verifiedThisProcess": verified.map(\.rawValue).sorted(),
            "variant": variant.rawValue, "imageDownloaded": hasFiles(variant)]
  }

  /// 删掉这个变体已下载的全部镜像文件，下次点下载就是干净的从头来。
  /// 下载失败留下的临时文件由 defer 自己清，这里管的是已经发布成正式名的那些：
  /// 大小或哈希对不上时，用户得有办法把它清掉重来，而不是一直卡在「下过了但用不了」。
  func discard(_ variant: Variant) {
    let directory = root.appendingPathComponent(variant.rawValue, isDirectory: true)
    for asset in Self.assets(variant) {
      try? FileManager.default.removeItem(at: directory.appendingPathComponent(asset.filename))
      // 断点文件和中间文件一起清：留着的话下次会从一段来路不明的字节接着下。
      // 断点是 .download-<名字>.part，中间文件是 .download-<名字>。
      let base = ".download-" + asset.filename
      try? FileManager.default.removeItem(at: directory.appendingPathComponent(base))
      try? FileManager.default.removeItem(at: directory.appendingPathComponent(base + ".part"))
    }
    verified.remove(variant)
  }

  /// Every pinned file of this variant is already on disk. Size is checked, not
  /// only presence: a half file exists too. Rust still verifies every byte before
  /// anything is mounted. Used to keep the download, which needs GitHub, apart
  /// from the mount, which needs the tunnel.
  func hasFiles(_ variant: Variant) -> Bool {
    let directory = root.appendingPathComponent(variant.rawValue, isDirectory: true)
    return Self.assets(variant).allSatisfy { asset in
      let url = directory.appendingPathComponent(asset.filename)
      guard let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64 else {
        return false
      }
      // 光看文件在不在不够：半截文件也在。大小对上才算下齐了，
      // 内容对不对由 prepare 里的 SHA-256 兜底，这里挡掉一眼可见的残缺。
      return size == asset.bytes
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
      // 临时文件按文件名固定：上次下到哪，这次就从哪接着要。
      // 用随机名的话，断一次就找不回已经下好的字节，等于永远从头开始。
      // 失败时不删它，成功发布或明确放弃时才清。
      let temporary = ".download-" + asset.filename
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

  /// 打开用于续写：文件在就接着写（不截断），不在就新建。
  /// 和 create 的区别就是去掉 O_EXCL —— 那是断点续传必须有的一步。
  func createOrOpen(_ temporary: String) throws -> Int32 {
    let output = openat(descriptor, temporary, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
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

/// 分段下载：gh-proxy 这条中转会随机把连接掐掉，整份一次下基本必断。
/// 所以按 512 KB 一段请求，某一段断了只重下这一段；下齐以后仍然照目录的
/// 校验流程验一遍字节，和原来的整份下载一样严。
/// 不把整份响应留在内存里，每一段收到就直接写进临时文件。
private final class IOSPhoneDDITransfer: @unchecked Sendable {
  // 段小一点，断了损失就小；重试给够，因为这条网络一半的连接都撑不到收尾。
  private static let attempts = 40
  private let sources: [URL]
  private let directory: IOSPhoneDDIDirectory
  private let temporary: String
  private let asset: IOSPhoneDDICache.Asset
  private let progress: @Sendable (Int64) -> Void
  private let session: URLSession

  init(sources: [URL], directory: IOSPhoneDDIDirectory, temporary: String, asset: IOSPhoneDDICache.Asset,
       progress: @escaping @Sendable (Int64) -> Void) {
    self.sources = sources; self.directory = directory; self.temporary = temporary
    self.asset = asset; self.progress = progress
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    // 注意：Accept-Encoding 不能放在 httpAdditionalHeaders 里——URLSession 会忽略它、
    // 自己发 gzip，导致文本文件（BuildManifest.plist）被压缩、总长错报成压缩后的
    // 大小，续传就永远 416。要禁止压缩必须在每个请求上单独设，见 download()。
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForRequest = 45
    config.timeoutIntervalForResource = 900
    session = URLSession(configuration: config)
  }

  func run() async throws {
    let partial = temporary + ".part"
    // 接着上次下完的地方继续，不删：这条线路会在收了几百 KB 时把连接掐掉，
    // 每断一次就从头来，就永远下不完。partial 里已经有的字节就是断点。
    // O_CREAT 不带 O_EXCL，文件在就打开它接着写。
    let file = try directory.createOrOpen(partial)
    // 打开时偏移在 0，直接写会覆盖已有的字节。先挪到末尾，接着往后写。
    let resumed = lseek(file, 0, SEEK_END)
    do {
      try await download(to: file, from: resumed > 0 ? Int64(resumed) : 0)
    } catch {
      // 失败时**不删** partial：留着下次接着下。真正的坏文件由校验兜底。
      close(file)
      throw error
    }
    close(file)

    // 下齐了才校验并发布；任何一个字节不对都是 ERR_PHONE_DDI_INTEGRITY。
    let input = open(partial, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard input >= 0 else { throw IOSPhoneDDIError.cache }
    directory.remove(temporary)
    let output = try directory.create(temporary)
    defer { close(output) }
    // 校验不过会抛 ERR_PHONE_DDI_INTEGRITY，这时 partial 也留着没意义：
    // 大小或哈希不对，下次也得重下，删掉免得占地方。
    do {
      _ = try IOSPhoneDDICache.verifyDescriptor(input, asset: asset, copyTo: output)
    } catch {
      close(input)
      directory.remove(partial)
      throw error
    }
    close(input)
    guard fsync(output) == 0 else { throw IOSPhoneDDIError.cache }
    // 发布成功后 partial 就多余了。
    directory.remove(partial)
  }

  /// plist 整份下：文本文件会被 CDN gzip，而 URLSession 强制发 gzip 头、禁不掉，
  /// gzip + Range 会把总长错报成压缩后大小，续传永远 416。所以不带 Range 整份下，
  /// URLSession 自动解压成明文，长度对上就写盘。若 URLSession 没解压，就手动 gunzip。
  private func downloadWhole(to file: Int32) async throws {
    for source in sources {
      var request = URLRequest(url: source)
      request.timeoutInterval = 60
      do {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { continue }
        // URLSession 自动解压 gzip 时 data 是明文；没解压时用 gzip 兜底解。
        let plain: Data
        if data.count == asset.bytes {
          plain = data
        } else if let gunzipped = Self.gunzip(data), gunzipped.count == asset.bytes {
          plain = gunzipped
        } else {
          continue
        }
        guard ftruncate(file, 0) == 0, lseek(file, 0, SEEK_SET) == 0 else {
          throw IOSPhoneDDIError.cache
        }
        try Self.append(plain, to: file)
        progress(Int64(plain.count))
        return
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        continue
      }
    }
    throw IOSPhoneDDIError.unavailable
  }

  /// gzip 解压（windowBits = 15+16，让 zlib 自己识别 gzip 头）。
  private static func gunzip(_ data: Data) -> Data? {
    var stream = z_stream()
    guard inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
      return nil
    }
    defer { inflateEnd(&stream) }
    var out = Data()
    var input = data
    let chunk = 64 * 1024
    var buffer = [UInt8](repeating: 0, count: chunk)
    input.withUnsafeMutableBytes { raw in
      stream.next_in = raw.bindMemory(to: UInt8.self).baseAddress
      stream.avail_in = uInt(raw.count)
    }
    while true {
      buffer.withUnsafeMutableBytes { raw in
        stream.next_out = raw.bindMemory(to: UInt8.self).baseAddress
        stream.avail_out = uInt(raw.count)
      }
      let status = inflate(&stream, Z_NO_FLUSH)
      let produced = chunk - Int(stream.avail_out)
      if produced > 0 {
        buffer.withUnsafeBytes { raw in
          out.append(contentsOf: raw.prefix(produced))
        }
      }
      if status == Z_STREAM_END { break }
      if status != Z_OK { return nil }
    }
    return out
  }

  /// 边收边写：每收到一块就立刻落盘，断了下次从磁盘已有的字节接着要。
  ///
  /// 失败判定看「连续多少次一个字节都没推进」，而不是「失败次数」。
  /// 断开重连是从断点继续的，只要每次都多收一点就不算失败。
  private func download(to file: Int32, from start: Int64) async throws {
    // plist 是文本、会被 CDN gzip，走上面的整份下路径（URLSession 自动解压）。
    if asset.filename.hasSuffix(".plist") {
      try await downloadWhole(to: file)
      return
    }
    // 从磁盘上已有的字节接上：这才是断点续传。dmg/trustcache 是二进制、不 gzip。
    var offset = start
    var failures = 0
    var cursor = 0
    // 有些源会把文件总长报错，续传永远 416。这种源再试也是白搭，永久拉黑，
    // 别让它占轮换名额、把「连续没推进」的计数白白烧掉。
    var blacklisted = Set<Int>()
    while offset < asset.bytes {
      try Task.checkCancellation()
      let start = offset
      let idx = cursor % sources.count
      if blacklisted.contains(idx) {
        cursor += 1
        if blacklisted.count >= sources.count {
          throw IOSPhoneDDIError.unavailable
        }
        continue
      }
      let source = sources[idx]
      var request = URLRequest(url: source)
      // 从磁盘上已经有的位置开始要，一路到底：让服务器一直发，
      // 由我们自己决定什么时候停，而不是每 256 KB 重新握一次手。
      // dmg/trustcache 是二进制，不 gzip，Range 分段续传安全。
      request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
      request.timeoutInterval = 60
      do {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
          throw IOSPhoneDDIError.unavailable
        }
        // 416 = 这个源认为文件总长 ≤ 当前 offset，再要也永远是 416。永久拉黑。
        if http.statusCode == 416 {
          blacklisted.insert(idx)
          cursor += 1
          continue
        }
        // 中转会 302 到别的主机，所以不能要求响应的 URL 和请求的一模一样；
        // 字节对不对由后面的 SHA-256 说了算。
        // 只有 206 才是我们要的那一段。200 说明这个源不认 Range、整份从头回来；
        // 不能清零重来——那样会把别的源已经下好的字节抹掉，进度就永远在
        // 「刚下几百 K 就被清零」里打转。直接当失败，换下一个源。
        guard http.statusCode == 206 else {
          throw IOSPhoneDDIError.unavailable
        }
        // 段太大（服务器把整份都发回来了）时，只取还缺的部分，别超写。
        guard offset + Int64(data.count) <= asset.bytes else {
          throw IOSPhoneDDIError.integrity
        }
        if !data.isEmpty {
          try Self.append(data, to: file)
          offset += Int64(data.count)
          progress(offset)
        }
        // 收完了就到头了；没到说明这条流断在半路，回去再要。
        if offset >= asset.bytes { break }
        failures = offset > start ? 0 : failures + 1
        cursor += 1
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        // 已经写下去的不回退：下一次从 offset 接着要。
        failures = offset > start ? 0 : failures + 1
        cursor += 1
        if failures > Self.attempts { throw error }
        try await Task.sleep(nanoseconds: 1_000_000_000)
      }
    }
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

