import Foundation

/// A count hint only. Never provides media, URLs, a cursor or transfer eligibility.
/// The live S9 list and the import ledger remain authoritative.
public struct LabCountIndex: Sendable {
  private struct Original: Codable, Equatable, Sendable {
    let variant: ResourceVariant
    let digest: Data
  }
  private struct Snapshot: Codable, Sendable {
    let number, start: Int
    let rows: [[Original]]
  }
  private let number, start, total: Int
  private let hash: @Sendable (Data) -> Data
  private let receipts: ImportIndex
  private var rows = [[Original]]()
  private var previous: Snapshot?
  private var projected = MediaCounts([])
  private var reusable = true
  public private(set) var verified = MediaCounts([])
  public var loaded: Int { rows.count }
  public var estimate: MediaCounts? {
    guard let previous, loaded < total,
          loaded >= total - previous.rows.count + min(4, previous.rows.count) else { return nil }
    return projected
  }

  /// Bound disk usage to eight slots per device. A collision is a cache miss.
  public static func key(_ number: Int) -> String { "gallery.count.v1.\(number % 8)" }

  public init?(number: Int, end: Int, total: Int, saved: Data?, session: CameraSessionInfo,
               history: [Item], destination: Destination, target: String?,
               hash: @escaping @Sendable (Data) -> Data) {
    guard (100...999).contains(number), (1...1000).contains(total), end >= total, end <= 1_000_000
    else { return nil }
    self.number = number
    self.total = total
    self.start = end - total
    self.hash = hash
    receipts = ImportIndex(target == nil ? [] : history, session: session, destination: destination,
                           onlyNew: true, targetID: target, completedOnly: true)
    guard let saved, saved.count <= 256 * 1024,
          let old = try? JSONDecoder().decode(Snapshot.self, from: saved),
          old.number == number, old.start == start, (1...total).contains(old.rows.count),
          old.rows.allSatisfy({ (1...2).contains($0.count) && $0.allSatisfy {
            $0.variant.original && $0.digest.count == 32
          } }) else { return }
    // Recompute for the current destination on every open, including after
    // a download or history clear. Only strong cross-session receipts qualify.
    var done = Set<Data>()
    if let target {
      for item in history where item.state == .completed && item.device == session.id
        && item.targetID == target && item.destination == destination && item.variant.original
        && !item.date.isEmpty && item.expected != nil {
        done.insert(digest(item.remote, item.filename, item.directory ?? "", item.date, item.variant, item.expected))
      }
    }
    for row in old.rows {
      for original in row { projected.add(original.variant, synced: done.contains(original.digest)) }
    }
    previous = old
  }

  private func digest(_ id: String, _ name: String, _ path: String, _ date: String,
                      _ type: ResourceVariant, _ size: Int64?) -> Data {
    let fields = [id, name, path, date, type.rawValue, size.map(String.init) ?? ""]
    guard let bytes = try? JSONEncoder().encode(fields) else { return Data() }
    return hash(bytes)
  }

  /// Newest first. Only added rows precede the old tail on an append.
  /// Invalidate immediately on any observed difference, including interior edits.
  public mutating func append(_ page: ArraySlice<CameraAsset>) {
    for asset in page {
      var row = [Original]()
      let added = total - (previous?.rows.count ?? 0)
      let valid = LabFolder.number(id: asset.id, filename: asset.filename) == number
      for file in asset.originals {
        let synced = receipts.excludes(asset, file)
        verified.add(file.variant, synced: synced)
        if loaded < added { projected.add(file.variant, synced: synced) }
        let key = digest(asset.id, asset.filename, asset.directory, asset.captured, file.variant, file.size)
        if key.count != 32 || (asset.captured.isEmpty && file.size == nil) { reusable = false }
        row.append(Original(variant: file.variant, digest: key))
      }
      if !valid || !(1...2).contains(row.count) || loaded >= total { reusable = false }
      if !reusable { previous = nil }
      if let old = previous, loaded >= added, old.rows[loaded - added] != row { previous = nil }
      rows.append(row)
    }
  }

  public func completedSnapshot() -> Data? {
    guard reusable, loaded == total else { return nil }
    return try? JSONEncoder().encode(Snapshot(number: number, start: start, rows: rows))
  }
}
