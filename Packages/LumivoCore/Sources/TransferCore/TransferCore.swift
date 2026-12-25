import CameraCore
import Foundation

public struct Rates: Sendable {
  public let received: Int64, instant: Double, average: Double, active: UUID?, offset: Int64
  public func eta(remaining: Int64?) -> Double? {
    guard average > 0, let remaining else { return nil }
    return Double(max(0, remaining)) / average / 1e6
  }
}
public final class Meter: @unchecked Sendable {
  private let lock = NSLock()
  private var samples: [(Double, Int64)] = [], bytes: Int64 = 0, id: UUID?, offset: Int64 = 0
  public init() { reset() }
  public func reset() {
    lock.withLock {
      bytes = 0
      id = nil
      offset = 0
      samples = [(ProcessInfo.processInfo.systemUptime, 0)]
    }
  }
  func add(_ n: Int, _ item: UUID, _ position: Int64) {
    lock.withLock {
      bytes += Int64(n)
      id = item
      offset = position
    }
  }
  func position(for key: UUID) -> Int64? { lock.withLock { id == key ? offset : nil } }
  public func sample() -> Rates {
    lock.withLock {
      let now = ProcessInfo.processInfo.systemUptime
      while samples.count > 1 && now - samples[1].0 > 12 { samples.removeFirst() }
      func speed(_ s: (Double, Int64)) -> Double {
        Double(bytes - s.1) / max(0.001, now - s.0) / 1e6
      }
      let result = Rates(
        received: bytes, instant: speed(samples.last!), average: speed(samples.first!), active: id,
        offset: offset)
      if now - samples.last!.0 >= 0.18 { samples.append((now, bytes)) }
      return result
    }
  }
}
public func checkSpace(_ free: Int64, _ remaining: Int64, _ copy: Int64) throws {
  guard free > 16_777_216, remaining >= 0, copy >= 0, free - 16_777_216 >= remaining,
    free - 16_777_216 - remaining >= copy
  else { throw Fault.disk }
}
public func signature(_ data: Data, _ variant: ResourceVariant) -> Bool {
  switch variant {
  case .originalRAW:
    return data.starts(with: [73, 73, 85, 0]) || data.starts(with: [73, 73, 42, 0])
      || data.starts(with: [77, 77, 0, 42])
  case .originalVideo:
    return ["ftyp", "moov", "mdat", "wide"].contains(
      String(decoding: data.dropFirst(4).prefix(4), as: UTF8.self))
  default: return data.starts(with: [255, 216, 255])
  }
}
public enum Policy {
  public static func start(_ response: Reply, offset: Int64, total: Int64?, validator: String?)
    throws -> Int64
  {
    switch response.status {
    case 200:
      if let total, let length = response.length, total != length { throw Fault.integrity }
      return 0
    case 206:
      guard let total, offset > 0, offset < total,
        response.range == "bytes \(offset)-\(total-1)/\(total)",
        response.length == nil || response.length == total - offset, let validator,
        validator == response.etag, !validator.hasPrefix("W/")
      else { throw Fault.integrity }
      return offset
    case 416:
      guard let total, total > 0, offset == total, response.range == "bytes */\(total)",
        let validator, validator == response.etag, !validator.hasPrefix("W/")
      else { throw Fault.changed }
      return total
    case 401, 403: throw Fault.denied
    case 429, 503: throw Fault.busy
    case 500...599: throw Fault.transient
    default: throw Fault.malformed
    }
  }
}
// The serial session delegate owns this sink until read returns.
final class Writer: Sink, @unchecked Sendable {
  let file: FileHandle, path: URL, item: Item, meter: Meter, offset: Int64, tag: String?
  var position: Int64 = 0, expected: Int64?, validator: String?, started = false,
    completeRange = false
  private var lastCheck: Int64 = 0
  init(_ path: URL, _ item: Item, _ meter: Meter, _ offset: Int64, _ tag: String?) throws {
    self.path = path
    self.item = item
    self.meter = meter
    self.offset = offset
    self.tag = tag
    expected = item.expected
    if !FileManager.default.fileExists(atPath: path.path) {
      guard FileManager.default.createFile(atPath: path.path, contents: nil) else {
        throw Fault.disk
      }
    }
    file = try FileHandle(forUpdating: path)
    try space(offset)
  }
  func space(_ n: Int64) throws {
    let attrs = try FileManager.default.attributesOfFileSystem(
      forPath: path.deletingLastPathComponent().path)
    let free = (attrs[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    try checkSpace(free, max(0, (expected ?? n) - n), expected ?? n)
  }
  func start(_ r: Reply) throws {
    position = try Policy.start(r, offset: offset, total: expected, validator: tag)
    if r.status == 416 {
      started = true
      completeRange = true
      validator = tag
      return
    }
    let mime = r.mime.lowercased()
    guard
      ["", "application/octet-stream", "binary/octet-stream"].contains(mime)
        || (item.variant == .originalJPEG && mime == "image/jpeg")
        || (item.variant == .originalRAW
          && ["image/x-panasonic-rw2", "image/x-raw", "image/dng", "image/x-adobe-dng"].contains(
            mime))
        || (item.variant == .originalVideo && mime.hasPrefix("video/"))
    else { throw Fault.integrity }
    if position == 0 {
      expected = expected ?? r.length
      try space(0)
      try file.truncate(atOffset: 0)
    }
    try file.seek(toOffset: UInt64(position))
    validator = r.etag.flatMap { $0.hasPrefix("\"") && $0.hasSuffix("\"") ? $0 : nil }
    try Data((validator ?? "").utf8).write(to: path.appendingPathExtension("tag"), options: .atomic)
    started = true
  }
  func write(_ data: Data) throws {
    if completeRange { return }
    guard started, Int64(data.count) <= (expected ?? Int64.max) - position else {
      throw Fault.integrity
    }
    if position - lastCheck >= 4_194_304 {
      try space(position)
      lastCheck = position
    }
    do { try file.write(contentsOf: data) } catch { throw Fault.disk }
    position += Int64(data.count)
    meter.add(data.count, item.id, position)
  }
  func finish() throws {
    guard started, position > 0, expected == nil || position == expected else {
      throw Fault.transient
    }
    try file.synchronize()
    try file.seek(toOffset: 0)
    guard signature(try file.read(upToCount: 32) ?? Data(), item.variant) else {
      throw Fault.integrity
    }
  }
}
public actor Engine {
  public nonisolated let meter = Meter()
  private let driver: any CameraDriver, store: any Ledger, root: URL
  private var running = false
  public init(driver: any CameraDriver, store: any Ledger, root: URL) {
    self.driver = driver
    self.store = store
    self.root = root
  }
  private func download(_ original: Item, _ session: CameraSessionInfo, _ retries: Int) async throws
    -> Item
  {
    var x = original
    let part = x.path(root, part: true)
    let final = x.path(root)
    var folder = part.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    #if os(iOS)
      var flags = URLResourceValues()
      flags.isExcludedFromBackup = true
      try folder.setResourceValues(flags)
    #endif
    if let sha = x.sha, fileSize(final) > 0, try digest(file: final) == sha {
      x.state = .readyToImport
      return x
    }
    var restart = false
    x.retries = 0
    x.error = nil
    while true {
      do {
        try Task.checkCancellation()
        guard x.device == session.id else { throw Fault.changed }
        x.state = .resolving
        try await store.save([x])
        let r = try await driver.resolveResource(assetID: x.remote, variant: x.variant)
        if let size = r.size, let expected = x.expected, size != expected { throw Fault.changed }
        if let date = r.sourceDate, date != x.date { throw Fault.changed }
        if let name = r.sourceName, name != x.filename { throw Fault.changed }
        if session.scope != x.scope
          && (x.date.isEmpty || r.sourceDate == nil || x.expected == nil || r.size == nil)
        {
          throw Fault.changed
        }
        x.expected = x.expected ?? r.size
        let tag = try? String(contentsOf: part.appendingPathExtension("tag"), encoding: .utf8)
        let n = (!restart && x.expected != nil && tag?.isEmpty == false) ? fileSize(part) : 0
        let sink = try Writer(part, x, meter, n, tag)
        defer { try? sink.file.close() }
        x.state = .downloading
        x.done = n
        x.validator = tag
        try await store.save([x])
        let checkpoint = Task { [store, meter, record = x] in
          var progress = record
          while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let current = meter.position(for: record.id), current != progress.done else {
              continue
            }
            progress.done = current
            try? await store.save([progress])
          }
        }
        do { try await driver.read(r, offset: n, validator: n > 0 ? tag : nil, into: sink) } catch {
          checkpoint.cancel()
          await checkpoint.value
          if (error as? Fault) == .changed && n > 0 {
            restart = true
            continue
          }
          throw error
        }
        checkpoint.cancel()
        await checkpoint.value
        try Task.checkCancellation()
        try sink.finish()
        x.done = sink.position
        x.validator = sink.validator
        x.expected = sink.expected
        x.state = .verifying
        try await store.save([x])
        x.sha = try digest(file: part)
        try await store.save([x])
        try FileManager.default.moveItem(at: part, to: final)
        x.state = .readyToImport
        try await store.save([x])
        return x
      } catch {
        x.done = fileSize(part)
        let fault = error as? Fault
        let url = (error as? URLError)?.code
        if (fault == .transient || url == .timedOut) && !Task.isCancelled && x.retries < retries {
          x.retries += 1
          try await store.save([x])
          do {
            try await Task.sleep(
              for: .seconds(Double(1 << (x.retries - 1)) + Double.random(in: 0...0.25)))
          } catch {
            x.state = .paused
            try await store.save([x])
            throw error
          }
          continue
        }
        let pause =
          Task.isCancelled || url != nil || fault == .disk || fault == .denied || fault == .busy
          || fault == .disconnected
        x.state = pause ? .paused : .failed
        x.error = Task.isCancelled ? nil : (fault?.rawValue ?? (url == nil ? "file" : "network"))
        try await store.save([x])
        if pause || fault == .store || retries == 0 { throw error }
        return x
      }
    }
  }
  private func commit(_ items: [Item], _ exporter: any Exporter) async throws {
    guard !items.isEmpty else { return }
    var batch = items
    for i in batch.indices { batch[i].state = .importing }
    try await store.save(batch)
    let ids: [UUID: String]
    do { ids = try await exporter.save(batch, from: root) } catch {
      if batch.count > 1 && (error as? Fault) != .denied {
        let n = batch.count / 2
        try await commit(Array(batch.prefix(n)), exporter)
        try await commit(Array(batch.dropFirst(n)), exporter)
        return
      }
      for i in batch.indices {
        batch[i].state = .failed
        batch[i].error = (error as? Fault)?.rawValue ?? "export"
      }
      try await store.save(batch)
      return
    }
    for i in batch.indices {
      batch[i].photoID = ids[batch[i].id]
      batch[i].state = .completed
      batch[i].error = nil
    }
    try await store.save(batch)
  }
  public func run(
    _ items: [Item], session: CameraSessionInfo, exporter: any Exporter, retries: Int = 3
  ) async throws {
    guard !running else { throw Fault.busy }
    guard items.allSatisfy({ $0.variant.original }) else { throw Fault.unsupported }
    running = true
    defer { running = false }
    meter.reset()
    var seen = Set<UUID>()
    var queue = [Item]()
    let blocked: Set<Stage> = [.completed, .importUnknown, .importing, .cancelled]
    for item in items where seen.insert(item.id).inserted && !blocked.contains(item.state) {
      if let saved = try await store.item(item.id), blocked.contains(saved.state) { continue }
      queue.append(item)
    }
    try await store.save(queue)
    var buffer = [Item]()
    var worker: Task<Void, Error>?
    do {
      for (index, item) in queue.enumerated() {
        try Task.checkCancellation()
        let ready = try await download(item, session, min(3, max(0, retries)))
        if ready.state == .readyToImport { buffer.append(ready) }
        if buffer.count >= 5 || index == queue.count - 1
          || queue[index + 1].destination != item.destination
        {
          try await worker?.value
          let batch = buffer
          buffer = []
          worker = Task { try await self.commit(batch, exporter) }
        }
      }
      try await worker?.value
    } catch {
      try await worker?.value
      try await commit(buffer, exporter)
      throw error
    }
  }
}
