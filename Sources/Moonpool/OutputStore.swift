import Foundation

/// Exec output kept on the host (SPEC §3.4, `outputRef`): for each ref, `<home>/outputs/<ref>.stdout` and
/// `<ref>.stderr`, each cut at a cap. The bytes are guest output: they are stored and paged, never
/// interpreted.
public final class OutputStore: Sendable {
  public static let streams = ["stdout", "stderr"]
  /// The largest page `read` returns. As base64 inside JSON it still fits one frame.
  public static let maxPage = 256 * 1024

  let directory: URL
  let totalCap: UInt64
  private let pruning = Locked(())

  init(home: URL, totalCap: UInt64) {
    directory = home.appendingPathComponent("outputs", isDirectory: true)
    self.totalCap = totalCap
  }

  private static let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")

  /// A ref is `out-` and 16 characters of this store's alphabet. Nothing else becomes a file name.
  public static func isRef(_ text: String) -> Bool {
    text.hasPrefix("out-") && text.utf8.count == 20 && text.dropFirst(4).allSatisfy { alphabet.contains($0) }
  }

  private func file(_ ref: String, _ stream: String) -> String {
    directory.appendingPathComponent("\(ref).\(stream)").path
  }

  /// Starts a new pair of files. `cap` is the most kept of each stream; `tail` is how much of each
  /// stream's end the writer also keeps in memory.
  public func create(cap: UInt64, tail: Int = 0) throws -> OutputWriter {
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    } catch {
      throw MoonpoolError(.internal, "cannot create \(directory.path): \(error.localizedDescription)")
    }
    prune()
    var generator = SystemRandomNumberGenerator()
    let ref = "out-" + String((0..<16).map { _ in Self.alphabet[Int.random(in: 0..<32, using: &generator)] })
    let out = try HostFile.createExclusive(path: file(ref, "stdout"), mode: 0o600)
    do {
      let err = try HostFile.createExclusive(path: file(ref, "stderr"), mode: 0o600)
      return OutputWriter(ref: ref, fds: [out, err], cap: cap, tail: tail)
    } catch {
      close(out)
      unlink(file(ref, "stdout"))
      throw error
    }
  }

  /// Deletes the oldest files until the directory is under its cap.
  func prune() {
    pruning.withLock { _ in
      let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
      guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
      var files = urls.compactMap { url -> (url: URL, size: UInt64, at: Date)? in
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        return (url, UInt64(values.fileSize ?? 0), values.contentModificationDate ?? .distantPast)
      }
      var total = files.reduce(0) { $0 + $1.size }
      guard total > totalCap else { return }
      files.sort { $0.at < $1.at }
      for file in files where total > totalCap {
        if unlink(file.url.path) == 0 { total -= min(total, file.size) }
      }
    }
  }

  /// One page of a kept stream. `limit` is clamped to `maxPage`.
  public func read(ref: String, stream: String = "stdout", offset: UInt64 = 0, limit: Int = OutputStore.maxPage, base64: Bool = false) throws -> OutputPage {
    guard Self.isRef(ref) else {
      throw MoonpoolError(.invalid, "\(ref.prefix(40).debugDescription) is not an output ref", hint: "pass the outputRef of a check or an exec as it was returned")
    }
    guard Self.streams.contains(stream) else { throw MoonpoolError(.invalid, "stream must be stdout or stderr") }
    guard limit >= 0 else { throw MoonpoolError(.invalid, "limit must not be negative") }
    let fd = open(file(ref, stream), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else {
      throw MoonpoolError(
        .notFound, "no output is kept under \(ref)",
        hint: "the oldest output is deleted when \(directory.path) passes \(totalCap >> 20) MiB")
    }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw MoonpoolError(.internal, "cannot stat the output file") }
    let size = UInt64(max(0, info.st_size))
    let start = min(offset, size)
    let count = Int(min(UInt64(min(limit, Self.maxPage)), size - start))
    var data = Data(count: count)
    let got = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(start)) }
    guard got >= 0 else { throw MoonpoolError(.internal, "cannot read the output file: \(String(cString: strerror(errno)))") }
    data.count = got
    var page = OutputPage(ref: ref, stream: stream, offset: start, bytes: got, size: size, eof: start + UInt64(got) >= size)
    if base64 { page.base64 = data.base64EncodedString() } else { page.text = String(decoding: data, as: UTF8.self) }
    return page
  }
}

/// Writes one exec's two streams into the store. One task uses it at a time.
public final class OutputWriter {
  public let ref: String
  private let fds: [Int32]
  private let cap: UInt64
  private let tail: Int
  private var written: [UInt64] = [0, 0]
  private var dropped: [UInt64] = [0, 0]
  private var tails: [Data] = [Data(), Data()]

  init(ref: String, fds: [Int32], cap: UInt64, tail: Int) {
    self.ref = ref
    self.fds = fds
    self.cap = cap
    self.tail = tail
  }

  deinit { for fd in fds { close(fd) } }

  /// Appends to a stream, up to the cap. What does not fit is counted and dropped.
  public func append(_ data: Data, stderr: Bool) throws {
    let index = stderr ? 1 : 0
    let room = Int(min(UInt64(data.count), cap - min(cap, written[index])))
    if room > 0 { try HostFile.writeAll(fd: fds[index], data.prefix(room)) }
    written[index] += UInt64(room)
    dropped[index] += UInt64(data.count - room)
    guard tail > 0 else { return }
    tails[index].append(data.suffix(tail))
    if tails[index].count > 2 * tail { tails[index] = Data(tails[index].suffix(tail)) }
  }

  /// Bytes this writer was given and did not keep.
  public var droppedBytes: StreamBytes { StreamBytes(stdout: dropped[0], stderr: dropped[1]) }

  /// The end of a stream as text, with invalid UTF-8 replaced.
  public func tailText(stderr: Bool) -> String {
    String(decoding: tails[stderr ? 1 : 0].suffix(tail), as: UTF8.self)
  }
}
