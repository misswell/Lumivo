import CameraCore
import Foundation
#if canImport(CryptoKit)
  import CryptoKit
#endif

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
/// Only throw these before handing a batch to the external destination.
/// Once Photos has received the request, cancellation is an uncertain outcome.
public enum ExportPreflight: Error, Sendable {
  case cancelled, insufficientSpace

  public static func check(free: Int64, sizes: [Int64]) throws {
    if Task.isCancelled { throw Self.cancelled }
    var remaining = free
    for size in sizes {
      do { try checkSpace(remaining, 0, size) } catch { throw Self.insufficientSpace }
      remaining -= size
    }
  }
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
  // A resume tag goes back into an HTTP header. Accept one strong, quoted ETag only.
  static func strongTag(_ value: String?) -> String? {
    guard let value, (2...1024).contains(value.utf8.count),
      value.first == "\"", value.last == "\"",
      value.utf8.dropFirst().dropLast().allSatisfy({ $0 == 33 || (35...126).contains($0) })
    else { return nil }
    return value
  }

  public static func start(_ response: Reply, offset: Int64, total: Int64?, validator: String?)
    throws -> Int64
  {
    guard offset >= 0, total.map({ $0 >= 0 }) ?? true,
      response.length.map({ $0 >= 0 }) ?? true
    else { throw Fault.integrity }
    switch response.status {
    case 200:
      if let total, let length = response.length, total != length { throw Fault.integrity }
      return 0
    case 206:
      guard let total, offset > 0, offset < total,
        response.range == "bytes \(offset)-\(total-1)/\(total)",
        response.length == nil || response.length == total - offset,
        let validator = strongTag(validator),
        validator == response.etag
      else { throw Fault.integrity }
      return offset
    case 416:
      guard let total, total > 0, offset == total, response.range == "bytes */\(total)",
        let validator = strongTag(validator), validator == response.etag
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
  private static let blockSize = 64 * 1024
  private var pending = Data()
  #if canImport(CryptoKit)
    private var incomingSHA: SHA256?
  #endif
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
    guard offset >= 0, item.expected.map({ $0 >= 0 }) ?? true else { throw Fault.integrity }
    try space(offset)
  }
  func space(_ n: Int64) throws {
    let attrs = try FileManager.default.attributesOfFileSystem(
      forPath: path.deletingLastPathComponent().path)
    let free = (attrs[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    try checkSpace(free, max(0, (expected ?? n) - n), expected ?? n)
  }
  func start(_ r: Reply) throws {
    guard !started else { throw Fault.integrity }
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
      if offset > 0 {
        // The camera ignored Range. Keep the previous checkpoint before replacing it.
        try FileManager.default.copyItem(at: path, to: path.appendingPathExtension(UUID().uuidString))
      }
      try file.truncate(atOffset: 0)
    }
    try file.seek(toOffset: UInt64(position))
    validator = Policy.strongTag(r.etag)
    #if canImport(CryptoKit)
      // Lab originals arrive in a single non-resumable response. A resumed
      // download must also cover its on-disk prefix, so keep its full readback.
      if offset == 0 && position == 0 && validator == nil { incomingSHA = SHA256() }
    #endif
    try Data((validator ?? "").utf8).write(to: path.appendingPathExtension("tag"), options: .atomic)
    started = true
  }
  func write(_ data: Data) throws {
    if completeRange { return }
    guard started, Int64(data.count) <= (expected ?? Int64.max) - position - Int64(pending.count) else {
      throw Fault.integrity
    }
    guard !data.isEmpty else { return }
    // Bounded coalescing for small non-resumable packets. Keep checkpoints
    // and progress tied to bytes that actually made it to the file.
    if offset == 0, validator == nil, data.count < Self.blockSize {
      if data.count > Self.blockSize - pending.count { try flush() }
      if pending.isEmpty { pending.reserveCapacity(Self.blockSize) }
      pending.append(data)
      if pending.count == Self.blockSize { try flush() }
    } else {
      try flush()
      try persist(data)
    }
  }
  func flush() throws {
    guard !pending.isEmpty else { return }
    // A write failure may leave a partial block on disk. Never replay it.
    defer { pending.removeAll(keepingCapacity: true) }
    try persist(pending)
  }
  private func persist(_ data: Data) throws {
    if position - lastCheck >= 4_194_304 {
      try space(position)
      lastCheck = position
    }
    do { try file.write(contentsOf: data) } catch { throw Fault.disk }
    #if canImport(CryptoKit)
      incomingSHA?.update(data: data)
    #endif
    position += Int64(data.count)
    meter.add(data.count, item.id, position)
  }
  @discardableResult
  func finish() throws -> String {
    try flush()
    guard started, position > 0, expected == nil || position == expected else {
      throw Fault.transient
    }
    try file.synchronize()
    guard try file.seekToEnd() == UInt64(position) else { throw Fault.integrity }
    try file.seek(toOffset: 0)
    guard signature(try file.read(upToCount: 32) ?? Data(), item.variant) else {
      throw Fault.integrity
    }
    try Task.checkCancellation()
    #if canImport(CryptoKit)
      if let incomingSHA {
        return incomingSHA.finalize().map { String(format: "%02x", $0) }.joined()
      }
    #endif
    return try digest(file: path)
  }
}
public actor Engine {
  public nonisolated let meter = Meter()
  private let driver: any CameraDriver, store: any Ledger, root: URL
  private var running = false
  private var exportFailure: (any Error)?
  private func publish(_ item: Item, _ exporter: any Exporter) async throws {
    if let exportFailure { throw exportFailure }
    do { try await commit([item], exporter) }
    catch {
      if exportFailure == nil { exportFailure = error }
      throw error
    }
  }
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
    guard x.device == session.id else { throw Fault.changed }
    if FileManager.default.fileExists(atPath: final.path) {
      guard let sha = x.sha, fileSize(final) > 0, try digest(file: final) == sha else {
        x.state = .failed
        x.error = Fault.integrity.rawValue
        try await store.save([x])
        throw Fault.integrity
      }
      x.done = fileSize(final)
      x.error = nil
      x.state = .readyToImport
      try await store.save([x])
      return x
    }
    var restart = false
    x.retries = 0
    x.error = nil
    while true {
      do {
        try Task.checkCancellation()
        x.state = .resolving
        try await store.save([x])
        let r = try await driver.resolveResource(assetID: x.remote, variant: x.variant)
        guard r.variant == x.variant, r.size.map({ $0 > 0 }) ?? true else { throw Fault.changed }
        if let size = r.size, let expected = x.expected, size != expected { throw Fault.changed }
        if let date = r.sourceDate, date != x.date { throw Fault.changed }
        if let name = r.sourceName, name != x.filename { throw Fault.changed }
        if session.scope != x.scope
          && (x.date.isEmpty || r.sourceDate == nil || x.expected == nil || r.size == nil)
        {
          throw Fault.changed
        }
        x.expected = x.expected ?? r.size
        let sidecar = part.appendingPathExtension("tag")
        let tag =
          !restart && fileSize(sidecar) <= 1024
          ? Policy.strongTag(try? String(contentsOf: sidecar, encoding: .utf8)) : nil
        let existing = fileSize(part)
        var n: Int64 = 0
        if existing > 0 {
          if tag != nil, existing <= (x.expected ?? 0), let prefix = x.prefixSHA,
            try digest(file: part) == prefix {
            n = existing
          } else {
            // Preserve an unverifiable checkpoint. Never append using size alone.
            try FileManager.default.moveItem(at: part, to: part.appendingPathExtension(UUID().uuidString))
          }
        }
        if n == 0 { x.prefixSHA = nil }
        let sink = try Writer(part, x, meter, n, tag)
        defer { try? sink.file.close() }
        x.state = .downloading
        x.done = n
        x.validator = n > 0 ? tag : nil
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
          try sink.flush()
          // Only attest bytes delivered to this writer. Errors before a response
          // must not turn an unverified or corrupt checkpoint into a valid one.
          if sink.started && sink.position > 0 && sink.validator != nil {
            x.prefixSHA = try? await Task.detached { try digest(file: part) }.value
          }
          if (error as? Fault) == .changed && n > 0 {
            restart = true
            continue
          }
          throw error
        }
        checkpoint.cancel()
        await checkpoint.value
        try sink.flush()
        if Task.isCancelled && sink.validator != nil {
          x.prefixSHA = try? await Task.detached { try digest(file: part) }.value
        }
        try Task.checkCancellation()
        let hash = try sink.finish()
        x.done = sink.position
        x.validator = sink.validator
        x.expected = sink.expected
        x.state = .verifying
        x.sha = hash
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
              for: .seconds(0.5 * Double(x.retries)))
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
    guard let first = items.first else { return }
    try Task.checkCancellation()
    var batch = items
    for i in batch.indices { batch[i].state = .importing }
    try await store.save(batch)
    // The durable importing record precedes the external operation. Never replay an
    // uncertain Photos transaction, including a successful call missing its receipt.
    if Task.isCancelled {
      try await store.save(items)
      throw CancellationError()
    }
    let ids: [UUID: String]
    do {
      ids = try await exporter.save(batch, from: root)
    } catch ExportPreflight.cancelled {
      try await store.save(items)
      throw CancellationError()
    } catch ExportPreflight.insufficientSpace {
      for i in batch.indices {
        batch[i].state = .paused
        batch[i].error = Fault.disk.rawValue
      }
      try await store.save(batch)
      throw Fault.disk
    } catch {
      let fault = error as? Fault
      let knownRejection = fault == .integrity || fault == .unsupported
      if first.destination == .photos && !knownRejection && fault != .denied {
        for i in batch.indices {
          batch[i].state = .importUnknown
          batch[i].error = nil
        }
        try await store.save(batch)
        throw error
      }
      if batch.count > 1 && knownRejection && !Task.isCancelled {
        let n = batch.count / 2
        // An isolated retry must not strand the other half in importing.
        try await store.save(items)
        try await commit(Array(items.prefix(n)), exporter)
        try await commit(Array(items.dropFirst(n)), exporter)
        return
      }
      for i in batch.indices {
        batch[i].state = Task.isCancelled ? .readyToImport : (knownRejection ? .failed : .paused)
        batch[i].error = Task.isCancelled ? nil : (fault?.rawValue ?? "export")
      }
      try await store.save(batch)
      if !knownRejection || Task.isCancelled { throw error }
      return
    }
    var missingReceipt = false
    for i in batch.indices {
      let receipt = ids[batch[i].id]
      if first.destination == .photos { batch[i].photoID = receipt }
      else { batch[i].fileReceipt = receipt }
      if first.destination == .photos && receipt?.isEmpty != false {
        batch[i].state = .importUnknown
        missingReceipt = true
      } else {
        batch[i].state = .completed
      }
      batch[i].error = nil
    }
    try await store.save(batch)
    if missingReceipt { throw Fault.store }
  }
  public func run(
    _ items: [Item], session: CameraSessionInfo, exporter: any Exporter, retries: Int = 3, pipeline: Bool = false
  ) async throws {
    guard !running else { throw Fault.busy }
    guard items.allSatisfy({ $0.variant.original }) else { throw Fault.unsupported }
    running = true
    defer { running = false; exportFailure = nil }
    meter.reset()
    var seen = Set<UUID>()
    var queue = [Item]()
    let blocked: Set<Stage> = [.completed, .importUnknown, .importing, .cancelled]
    let candidates = items.filter { seen.insert($0.id).inserted && !blocked.contains($0.state) }
    let existing = try await store.existingItems(candidates.map(\.id))
    try Task.checkCancellation()
    queue.reserveCapacity(candidates.count)
    for item in candidates {
      let current = existing[item.id] ?? item
      guard !blocked.contains(current.state) else { continue }
      guard current.device == session.id, current.variant.original else { throw Fault.changed }
      queue.append(current)
    }
    try await store.save(queue)
    if pipeline {
      try await transfer(queue, session: session, exporter: exporter, retries: min(2, max(0, retries)))
      return
    }
    var buffer = [Item]()
    for (index, item) in queue.enumerated() {
      try Task.checkCancellation()
      let ready = try await download(item, session, min(3, max(0, retries)))
      if ready.state == .readyToImport { buffer.append(ready) }
      if buffer.count >= 5 || index == queue.count - 1
        || queue[index + 1].destination != item.destination
      {
        // On pause or failure, unsubmitted items remain durably readyToImport.
        try await commit(buffer, exporter)
        buffer.removeAll(keepingCapacity: true)
      }
    }
  }

  // The single camera reader feeds bounded, independent local destination writes.
  // Drain the pipeline before and after large/unknown resources and target changes.
  private func transfer(_ queue: [Item], session: CameraSessionInfo, exporter: any Exporter,
                        retries: Int) async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
      var pending = 0
      var previous: String?
      for item in queue {
        try Task.checkCancellation()
        if let exportFailure { throw exportFailure }
        let large = (item.expected ?? .max) >= 256 * 1024 * 1024
        let limit = item.destination == .photos ? 2 : 3
        while pending > 0 && (large || previous != item.targetID || pending >= limit) {
          try await group.next()
          pending -= 1
        }
        previous = item.targetID
        let ready = try await download(item, session, retries)
        if let exportFailure { throw exportFailure }
        guard ready.state == .readyToImport else { continue }
        if large {
          try await commit([ready], exporter)
        } else {
          group.addTask { try await self.publish(ready, exporter) }
          pending += 1
        }
      }
      while try await group.next() != nil {}
    }
  }
}
