import Foundation

/// A Lab request has both an HTTP status and a camera response code.
public enum LabResponseError: Error, Equatable, Sendable {
  case rejected(Int)
}

/// Used by one serial URLSession delegate until the task completes.
public final class LabResponse: Sink, @unchecked Sendable {
  private let media: (any Sink)?
  private var body = Data()
  private var received: Int64 = 0
  private var length: Int64?
  public private(set) var status: Int?

  public init(media: (any Sink)? = nil) { self.media = media }

  public func start(_ reply: Reply) throws {
    guard status == nil else { throw Fault.malformed }
    status = reply.status
    switch reply.status {
    case 200: break
    case 401, 403: throw Fault.denied
    case 429, 503: throw Fault.busy
    default: throw Fault.malformed
    }
    length = reply.length
    if let length, length <= 0 { throw Fault.integrity }
    if let media {
      let type = reply.mime.lowercased()
      guard !type.contains("json"), !type.hasPrefix("text/") else { throw Fault.malformed }
      // Lab downloads are POSTs with no Range contract. Never persist a resumable ETag.
      try media.start(Reply(200, length: length, mime: reply.mime))
    } else if let length, length > 2_097_152 {
      throw Fault.limit
    }
  }

  public func write(_ data: Data) throws {
    guard status == 200, Int64(data.count) <= (length ?? Int64.max) - received else {
      throw Fault.integrity
    }
    if let media {
      try media.write(data)
    } else {
      guard data.count <= 2_097_152 - body.count else { throw Fault.limit }
      body.append(data)
    }
    received += Int64(data.count)
  }

  public func finish() throws {
    guard status == 200, received > 0, length == nil || received == length else {
      throw Fault.integrity
    }
  }

  public func json() throws -> [String: Any] {
    try finish()
    guard media == nil, let root = try JSONSerialization.jsonObject(with: body) as? [String: Any]
    else { throw Fault.malformed }
    if let header = root["Header"] {
      guard let fields = header as? [String: Any] else { throw Fault.malformed }
      if let raw = fields["ResponseCode"] {
        guard let code = raw as? Int else { throw Fault.malformed }
        guard code == 0 || code == 200 else { throw LabResponseError.rejected(code) }
      }
    }
    guard let data = root["Data"] as? [String: Any] else { throw Fault.malformed }
    return data
  }
}

/// Stage one entire response before changing page state. A bad row cannot
/// poison the next retry, or invalidate earlier pages in the same session.
public struct LabCatalog: Sendable {
  public static let browseLimit = 20
  public static let scanLimit = 50

  // The S9 returns the requested window in ascending order. Always work back
  // from the last committed boundary, even when switching batch sizes.
  public static func window(remaining: Int, limit: Int) throws -> Range<Int> {
    guard (1...1_000_000).contains(remaining), (1...500).contains(limit) else { throw Fault.limit }
    return max(0, remaining - min(limit, scanLimit))..<remaining
  }

  private var entries: [String: CameraAsset] = [:]
  private var requests: [URL: (String, ResourceVariant, Int)] = [:]

  public init() {}

  public mutating func append(_ rows: [[String: Any]], host: String) throws -> [CameraAsset] {
    guard (1...Self.scanLimit).contains(rows.count) else { throw Fault.limit }
    _ = try CameraEndpoint(host)
    var pending = [URL: (String, ResourceVariant, Int)]()
    var ids = Set<String>()
    var page: [CameraAsset] = []
    for row in rows.reversed() {
      guard let id = row["ImageId"] as? String, !id.isEmpty, id.utf8.count <= 512,
        entries[id] == nil, ids.insert(id).inserted
      else { throw Fault.changed }
      let source = (row["OriginalFileName"] ?? row["FileName"]) as? String ?? "LUMIX"
      let filename = String(
        source
          .split(whereSeparator: { "/\\:".contains($0) }).last ?? "LUMIX"
      ).prefix(160)
      let date = (row["DateWithMs"] ?? row["Date"]) as? String ?? ""
      let size = (row["Size"] ?? row["FileSize"]) as? Int64
      let raw = row["RawSize"] as? Int64
      guard date.utf8.count <= 128,
        [size, raw].compactMap({ $0 }).allSatisfy({ (0...1_000_000_000_000).contains($0) })
      else { throw Fault.malformed }
      var resources: [RemoteResource] = []
      func add(_ variant: ResourceVariant, _ type: Int, _ length: Int64? = nil) {
        guard let url = URL(string: "https://\(host)/local/\(UUID().uuidString)") else { return }
        pending[url] = (id, variant, type)
        resources.append(
          RemoteResource(
            url, variant, length.flatMap { $0 > 0 ? $0 : nil }, "",
            sourceDate: date, sourceName: String(filename)))
      }
      add(.thumbnail, 1)
      add(.preview, 0)
      switch row["Type"] as? Int {
      case 1: add(.originalRAW, 1, raw ?? size)
      case 2: add(.originalJPEG, 2, size)
      case 3:
        add(.originalJPEG, 2, size)
        add(.originalRAW, 1, raw)
      case 4: add(.originalVideo, 4, size)
      default: break
      }
      let asset = CameraAsset(
        id: id, filename: source, captured: date,
        dimensions: row["Resolution"] as? String ?? "", resources: resources)
      page.append(asset)
    }
    for asset in page { entries[asset.id] = asset }
    requests.merge(pending, uniquingKeysWith: { current, _ in current })
    return page
  }

  public func resource(assetID: String, variant: ResourceVariant) throws -> RemoteResource {
    guard let resource = entries[assetID]?.resources.first(where: { $0.variant == variant }) else {
      throw Fault.changed
    }
    return resource
  }

  public func request(for resource: RemoteResource) -> (String, ResourceVariant, Int)? {
    guard let request = requests[resource.url], request.1 == resource.variant else { return nil }
    return request
  }
}

/// The S9 Lab list is ordered oldest first. Only accept standard DCF names
/// corroborated by the camera ID. Custom names must not join unrelated folders.
public enum LabFolder {
  public static func number(id: String, filename: String) -> Int? {
    let stem = (filename as NSString).deletingPathExtension
    guard id.utf8.count == 8, id.first == "0", id.utf8.allSatisfy({ (48...57).contains($0) }),
      let value = Int(id), (100...999).contains(value / 10_000), value % 10_000 != 0,
      stem.first == "P" || stem.first == "_", stem.dropFirst() == id.dropFirst()
    else { return nil }
    return value / 10_000
  }

  public static func number(_ row: [String: Any]) -> Int? {
    guard let id = row["ImageId"] as? String,
      let file = (row["OriginalFileName"] ?? row["FileName"]) as? String else { return nil }
    return number(id: id, filename: file)
  }

  /// The DCF counter is only a candidate. Gaps, a custom numbering scheme,
  /// or a camera-created directory can make it differ from the item count.
  public static func startHint(end: Int, last row: [String: Any]) -> Int? {
    guard end > 0, number(row) != nil, let id = row["ImageId"] as? String,
          let sequence = Int(id.suffix(4)), sequence > 0 else { return nil }
    let count = (sequence - 1) % 1000 + 1
    return count <= end ? end - count : nil
  }

  /// Locate the start of a contiguous folder ending at 'end'. 1000 is a
  /// safety bound, never a division into fixed pages.
  public struct Search: Sendable {
    public let end: Int
    public let number: Int
    private var outsideNumber: Int?
    public var precedingNumber: Int? { range == nil ? nil : outsideNumber }
    private var outside: Int
    private var inside: Int
    private var checkOutside: Bool
    private var tryFullWindow = false
    public private(set) var valid = true

    public init?(end: Int, tail: [Int?]) {
      guard end >= tail.count, end <= 1_000_000, (1...1000).contains(tail.count),
        let last = tail.last, let last, (100...999).contains(last) else { return nil }
      self.end = end
      number = last
      let matches = tail.reversed().prefix { $0 == last }.count
      inside = end - matches
      if matches < tail.count {
        // An unknown name cannot establish a boundary, even if it appears
        // immediately before the last recognized row.
        guard tail[tail.count - matches - 1] != nil,
          !tail.dropLast(matches).contains(last) else { return nil }
        outsideNumber = tail[tail.count - matches - 1]
        outside = inside - 1
        checkOutside = false
      } else {
        outside = max(-1, end - 1001)
        checkOutside = outside >= 0
        tryFullWindow = inside > outside + 1
      }
    }

    public var probe: Int? {
      guard valid else { return nil }
      // A full DCF folder can be proved with its first row and its predecessor.
      // Deleted files and manually created folders still use the binary search.
      if tryFullWindow { return outside + 1 }
      if inside - outside > 1 { return outside + (inside - outside) / 2 }
      return checkOutside ? outside : nil
    }

    public mutating func observe(_ candidate: Int?) {
      guard let index = probe, let candidate else { valid = false; return }
      tryFullWindow = false
      if candidate == number {
        if index == outside { valid = false } else { inside = index }
      } else {
        outsideNumber = candidate
        outside = index
        checkOutside = false
      }
    }

    /// Requests to the middle of a large card are expensive even for one row.
    /// Check both sides of the expected boundary in a single small window.
    /// Allow for up to 15 missing files, then narrow the remaining gap.
    public var boundaryWindow: Range<Int>? {
      guard let probe else { return nil }
      if tryFullWindow { return max(0, outside)..<min(inside, outside + 17) }
      if inside - outside > 1 && inside - outside <= 17 { return (outside + 1)..<inside }
      return probe..<(probe + 1)
    }

    /// A refresh may use an older boundary as a hint, but still reads both
    /// its predecessor and first item. Never advance on an unverified hint.
    public mutating func confirmHint(start: Int, values: [Int?], previous: Int?) -> Bool {
      if start > 0, let previous, values.first != previous { return false }
      return confirm(start: start, values: values)
    }

    public mutating func observeBoundary(_ values: [Int?]) {
      guard let window = boundaryWindow, window.count == values.count else { valid = false; return }
      if window.count == 1 { observe(values[0]); return }
      let matches = values.reversed().prefix { $0 == number }.count
      let others = values.dropLast(matches)
      guard !others.contains(number) else { valid = false; return }
      tryFullWindow = false
      if matches > 0 { inside = window.upperBound - matches }
      if !others.isEmpty {
        guard let preceding = others.last, let preceding else { valid = false; return }
        outsideNumber = preceding
        outside = window.lowerBound + others.count - 1
        checkOutside = false
      } else if inside == outside {
        // Even the predecessor belongs to this folder. The bound isn't reliable.
        valid = false
      }
    }

    /// A remembered start is a hint, never enough to choose a download range.
    public func hintWindow(start: Int) -> Range<Int>? {
      guard valid, probe != nil, start >= 0, start > outside, start <= inside else { return nil }
      return max(0, start - 1)..<(start + 1)
    }

    @discardableResult
    public mutating func confirm(start: Int, values: [Int?]) -> Bool {
      guard let window = hintWindow(start: start), window.count == values.count,
            values.last == number else { return false }
      if start > 0 {
        guard let older = values[0], older != number else { return false }
        outsideNumber = older
      } else { outsideNumber = nil }
      tryFullWindow = false
      checkOutside = false
      inside = start
      outside = start - 1
      return true
    }

    public var range: Range<Int>? {
      guard valid, probe == nil else { return nil }
      return inside..<end
    }
  }

  /// A directory consists of contiguous intervals, ordered by absolute gallery
  /// offset. The active media cursor is independent of this metadata index.
  public struct Directory: Sendable {
    public struct Entry: Identifiable, Equatable, Codable, Sendable {
      public let id: Int
      public let number: Int?
    }

    public private(set) var entries: [Entry] = []
    private var lowerBounds: [Int: Int] = [:]
    public init() {}

    public var isComplete: Bool {
      guard let first = entries.first else { return false }
      return lowerBounds[first.id] == 0 && entries.allSatisfy { $0.number != nil }
    }

    public func start(of entry: Entry) -> Int? {
      guard entries.contains(entry) else { return nil }
      return lowerBounds[entry.id]
    }

    public func nextSearch() throws -> Search? {
      guard !isComplete else { return nil }
      guard let first = entries.first, let number = first.number,
            lowerBounds[first.id] == nil,
            let search = Search(end: first.id, tail: [number]) else { throw Fault.unsupported }
      return search
    }

    // Joining a validated sorted prefix must not sort and copy the entire
    // directory for each restored entry. Reject any conflicting live interval.
    fileprivate func restoring(prefix: ArraySlice<Entry>) -> Self? {
      guard let boundary = entries.first, lowerBounds[boundary.id] == nil else { return nil }
      var result = self
      result.entries.insert(contentsOf: prefix, at: 0)
      var numbers = Set<Int>()
      var start = 0
      for entry in result.entries {
        guard let n = entry.number, (100...999).contains(n), numbers.insert(n).inserted,
          entry.id > start, entry.id - start <= 1000 else { return nil }
        if entry.id > boundary.id, lowerBounds[entry.id] != start { return nil }
        result.lowerBounds[entry.id] = start
        start = entry.id
      }
      return result
    }

    /// Commit only a complete, verified boundary. Neither a cancelled probe nor
    /// a changed card may replace previously discovered entries.
    @discardableResult
    public mutating func record(_ range: Range<Int>, number: Int?, preceding: Int?) throws -> Entry {
      let end = range.upperBound, start = range.lowerBound
      guard start >= 0, (1...1000).contains(range.count), end <= 1_000_000 else { throw Fault.limit }
      let active = Entry(id: end, number: number)
      guard entries.isEmpty || entries.contains(where: { $0.id == end && ($0.number == nil || $0.number == number) }),
            lowerBounds[end] == nil || lowerBounds[end] == start,
            !entries.contains(where: { $0.id > start && $0.id < end }) else { throw Fault.changed }
      if let number {
        guard (100...999).contains(number), (start == 0) == (preceding == nil),
              !entries.contains(where: { $0.number == number && $0.id != end }) else { throw Fault.changed }
      }
      if let preceding {
        guard (100...999).contains(preceding), preceding != number,
              !entries.contains(where: { $0.number == preceding && $0.id != start }) else { throw Fault.changed }
      }
      let older = Entry(id: start, number: preceding)
      if let known = entries.first(where: { $0.id == start }),
         known.number != nil && known.number != preceding { throw Fault.changed }
      var updated = entries.filter { $0.id != end && $0.id != start }
      updated.append(active)
      if start > 0 { updated.append(older) }
      entries = updated.sorted { $0.id < $1.id }
      lowerBounds[end] = start
      return active
    }
  }

  /// Only folder numbers, offsets and two opaque metadata digests survive a
  /// session. Validate persisted offsets before using them for any request.
  public struct Snapshot: Codable, Sendable {
    private let entries: [Directory.Entry]
    private let first: Data
    private let last: Data

    public init?(directory: Directory, first: Data, last: Data) {
      guard directory.isComplete, first.count == 32, last.count == 32 else { return nil }
      entries = directory.entries
      self.first = first
      self.last = last
    }

    public var total: Int? {
      guard (1...900).contains(entries.count), first.count == 32, last.count == 32 else { return nil }
      var seen = Set<Int>()
      var cursor = 0
      for entry in entries {
        guard let n = entry.number, (100...999).contains(n), seen.insert(n).inserted,
              entry.id > cursor, entry.id <= cursor + 1000 else { return nil }
        cursor = entry.id
      }
      return cursor
    }

    public func suggestedStart(end: Int, number: Int, tail: Data) -> Int? {
      guard let total, total <= end, last == tail || end > total, entries.last?.number == number else { return nil }
      return entries.dropLast().last?.id ?? 0
    }

    /// Reuse only an unbroken prefix connected to a freshly verified boundary.
    /// 'oldTail' must come from the original offset, including after appends.
    public func restoring(_ fresh: Directory, head: Data, oldTail: Data) -> Directory? {
      guard let total, head == first, oldTail == last,
            let newest = fresh.entries.last, newest.id >= total,
            newest.id != total || newest == entries.last,
            let boundary = fresh.entries.first, fresh.start(of: boundary) == nil,
            let i = entries.firstIndex(of: boundary) else { return nil }
      return fresh.restoring(prefix: entries[..<i])
    }
  }
}
