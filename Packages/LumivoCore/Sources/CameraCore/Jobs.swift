import Foundation

public enum Stage: String, Codable, Sendable, CaseIterable {
  case queued, resolving, downloading, verifying, readyToImport, importing, completed, paused,
    failed, cancelled, importUnknown
}
public enum Destination: String, Codable, Sendable { case files, photos }
extension ResourceVariant {
  public func fileExtension(source: String) -> String {
    let name = source.lowercased()
    if self == .originalVideo, name == "mov" { return name }
    if self == .originalRAW, ["raw", "dng"].contains(name) { return name }
    return ext
  }
}

extension RemoteResource {
  public func fileExtension(filename: String) -> String {
    let source = url.pathExtension
    return variant.fileExtension(
      source: source.isEmpty ? (filename as NSString).pathExtension : source)
  }
}

public struct Item: Codable, Sendable, Identifiable {
  public let id: UUID, job: UUID, device: String, scope: String, remote: String, filename: String,
    date: String, variant: ResourceVariant, destination: Destination, created: Date,
    sourceExtension: String
  // Optional fields keep the original v1 jobs readable, including unconfirmed imports.
  public var targetID: String?, targetName: String?, directory: String?, verifyAfterCopy: Bool?
  // A flat wireless gallery has no path in its receipt identity. Keep the
  // independently verified export subfolder separate for old job compatibility.
  public var exportDirectory: String?
  public var fileReceipt: String?, prefixSHA: String?
  public var outputName: String { SourcePath.filename(filename, ext: fileExtension) }
  public var expected: Int64?, done: Int64 = 0, state: Stage = .queued, sha: String?,
    validator: String?, error: String?, photoID: String?, retries = 0
  public init(
    job: UUID, session: CameraSessionInfo, asset: CameraAsset, resource: RemoteResource,
    destination: Destination
  ) {
    id = UUID()
    self.job = job
    device = session.id
    scope = session.scope
    remote = asset.id
    filename = asset.filename
    date = asset.captured
    sourceExtension = resource.fileExtension(filename: asset.filename)
    variant = resource.variant
    expected = resource.size
    directory = asset.directory
    self.destination = destination
    created = Date()
  }
  public var fileExtension: String { variant.fileExtension(source: sourceExtension) }
  public func path(_ root: URL, part: Bool = false) -> URL {
    return root.appendingPathComponent(job.uuidString).appendingPathComponent(
      id.uuidString + "." + (part ? "part" : fileExtension))
  }
  public func matches(
    _ s: CameraSessionInfo, _ asset: CameraAsset, _ r: RemoteResource, _ target: Destination
  ) -> Bool {
    device == s.id && scope == s.scope && remote == asset.id && date == asset.captured
      && variant == r.variant && expected == r.size && destination == target
  }
}
public protocol Ledger: Sendable {
  func save(_ items: [Item]) async throws
  func item(_ id: UUID) async throws -> Item?
  func existingItems(_ ids: [UUID]) async throws -> [UUID: Item]
  func all() async throws -> [Item]
}
public extension Ledger {
  func existingItems(_ ids: [UUID]) async throws -> [UUID: Item] {
    var result: [UUID: Item] = [:]
    for id in ids {
      try Task.checkCancellation()
      result[id] = try await item(id)
    }
    return result
  }
}
public protocol Exporter: Sendable {
  func save(_ originals: [Item], from root: URL) async throws -> [UUID: String]
}
public func fileSize(_ path: URL) -> Int64 {
  ((try? FileManager.default.attributesOfItem(atPath: path.path)[.size]) as? NSNumber)?.int64Value
    ?? 0
}

/// Build once per import plan. A pending external receipt blocks duplicates even
/// after reconnecting. Named destinations can also match strong media metadata across sessions.
public struct ImportIndex: Sendable {
  private struct Key: Hashable, Sendable {
    let remote: String
    let variant: ResourceVariant
    let filename: String
    let date: String
    let directory: String
  }

  private var blocked: Set<Key> = []
  private var local = Set<Key>()
  private var sizes: [Key: Set<Int64>] = [:]

  public init(
    _ history: [Item], session: CameraSessionInfo, destination: Destination, onlyNew: Bool, targetID: String? = nil, completedOnly: Bool = false
  ) {
    for item in history where item.device == session.id && item.destination == destination {
      let uncertain = item.state == .importUnknown || item.state == .importing
      guard item.targetID == targetID || uncertain,
        !completedOnly || item.state == .completed,
        item.state != .cancelled, onlyNew || item.state != .completed else { continue }
      let key = Key(
        remote: item.remote, variant: item.variant, filename: item.filename, date: item.date, directory: item.directory ?? "")
      if item.state == .importUnknown || item.state == .importing {
        blocked.insert(key)
      } else if item.scope == session.scope || (targetID != nil && !item.date.isEmpty && item.expected != nil) {
        if item.scope == session.scope { local.insert(key) }
        if let size = item.expected {
          sizes[key, default: []].insert(size)
        } else {
          blocked.insert(key)
        }
      }
    }
  }

  public func excludes(_ asset: CameraAsset, _ resource: RemoteResource) -> Bool {
    let key = Key(
      remote: asset.id, variant: resource.variant, filename: asset.filename, date: asset.captured, directory: asset.directory)
    if blocked.contains(key) { return true }
    guard let matches = sizes[key] else { return false }
    return resource.size.map(matches.contains) ?? local.contains(key)
  }
}

/// The summary counts distinct copies. The detail list retains every attempt.
public enum SyncHistory {
  private struct Original: Hashable {
    let device, remote, directory, name, date: String
    let size: Int64?
    let variant: ResourceVariant
    init(_ item: Item) {
      device = item.device
      remote = item.remote
      directory = item.directory ?? ""
      name = item.filename
      date = item.date
      size = item.expected ?? item.done
      variant = item.variant
    }
  }

  public static func savedCount(_ history: [Item]) -> Int {
    var copies = [Original: Set<String>]()
    for item in history where item.state == .completed {
      let source = Original(item)
      if let target = item.targetID { copies[source, default: []].insert(target) }
      else if copies[source] == nil { copies[source] = [] }
    }
    return copies.values.reduce(0) { $0 + max(1, $1.count) }
  }

  /// Input is in creation order. Resume only the most recent unfinished batch.
  /// Older work remains available in History and never changes destination.
  public static func lastPendingBatch(_ history: [Item], matching include: (Item) -> Bool = { _ in true }) -> [Item] {
    var result: [Item] = []
    for item in history.reversed() {
      switch item.state {
      case .cancelled, .importUnknown, .importing, .completed: continue
      default: break
      }
      if let last = result.first, last.device != item.device || last.job != item.job
        || last.destination != item.destination || last.targetID != item.targetID { continue }
      if include(item) { result.append(item) }
    }
    return result.reversed()
  }
}
