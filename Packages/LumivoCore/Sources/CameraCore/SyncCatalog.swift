import Foundation

extension CameraAsset {
  /// Only display images may share a cache entry across connections. Require
  /// fresh metadata from the live folder. Opaque resource URLs are per-session.
  public func pictureIdentity(
    session: CameraSessionInfo, folder: Int?, variant: ResourceVariant, large: Bool
  ) throws -> Data {
    guard variant == .thumbnail || variant == .preview else { throw Fault.invalidInput }
    let sources = originals
    let reusable = session.id.hasPrefix("lab:") && folder != nil
      && LabFolder.number(id: id, filename: filename) == folder
      && !captured.isEmpty && !sources.isEmpty && sources.allSatisfy { ($0.size ?? 0) > 0 }
    var fields = ["display-v2", session.id, reusable ? "" : session.scope, String(folder ?? -1),
                  id, directory, filename, captured, dimensions, variant.rawValue, large ? "1" : "0"]
    for source in sources {
      fields.append(source.variant.rawValue)
      fields.append(String(source.size ?? -1))
    }
    return try JSONEncoder().encode(fields)
  }
}

public enum SourcePath {
  public static func valid(_ name: String) -> Bool {
    !name.isEmpty && !name.hasPrefix(".") && name.utf8.count <= 240
      && !name.contains(where: { "/\\:".contains($0) || $0.isNewline })
      && name.rangeOfCharacter(from: .controlCharacters) == nil
  }

  public static func directory(of name: String) -> String {
    let parts = name.replacingOccurrences(of: "\\", with: "/").split(separator: "/").dropLast()
    guard parts.count <= 16, parts.allSatisfy({ valid(String($0)) }) else { return "" }
    return parts.joined(separator: "/")
  }

  public static func filename(_ original: String, ext: String) -> String {
    let base = (original as NSString).deletingPathExtension
    let suffix = (original as NSString).pathExtension
    let matches = suffix.lowercased() == ext || (ext == "jpg" && suffix.lowercased() == "jpeg")
    let result = base + "." + (matches ? suffix : ext)
    return valid(result) ? result : "LUMIX." + ext
  }
}

public enum CaptureTime {
  // The camera may send local EXIF timestamps or ISO timestamps with an explicit offset.
  public static func parse(_ raw: String, calendar: Calendar = .current) -> Date? {
    guard !raw.isEmpty else { return nil }
    // A time-only ISO parser can accept an EXIF year as a large hour count.
    // Only invoke ISO parsing for a full date-time with an explicit time zone.
    if raw.contains("T"), raw.hasSuffix("Z") || raw.dropFirst(11).contains(where: { "+-".contains($0) }) {
      let style = Date.ISO8601FormatStyle(includingFractionalSeconds: raw.contains("."))
      return try? style.parse(raw)
    }
    if [10,13].contains(raw.count), raw.allSatisfy(\.isNumber), let epoch = Double(raw) {
      return Date(timeIntervalSince1970: raw.count == 13 ? epoch / 1000 : epoch)
    }
    let fields = raw.split(whereSeparator: { !$0.isNumber })
    var numbers = fields.compactMap { Int($0) }
    if fields.count == 1 && [8,14,17].contains(raw.count) {
      let digits = Array(raw)
      numbers = [Int(String(digits[0..<4])) ?? 0]
      for i in stride(from: 4, to: min(14, digits.count), by: 2) {
        numbers.append(Int(String(digits[i..<(i+2)])) ?? 0)
      }
      if digits.count == 17 { numbers.append(Int(String(digits.suffix(3))) ?? 0) }
    }
    guard [3,6,7].contains(numbers.count), (1900...9999).contains(numbers[0]) else { return nil }
    var parts = DateComponents(year: numbers[0], month: numbers[1], day: numbers[2])
    if numbers.count >= 6 { parts.hour = numbers[3]; parts.minute = numbers[4]; parts.second = numbers[5] }
    if numbers.count == 7 {
      let fraction = fields.count == 1 ? String(raw.suffix(3)) : String(fields[6])
      parts.nanosecond = Int((fraction + "000000000").prefix(9))
    }
    var gregorian = Calendar(identifier: .gregorian)
    gregorian.timeZone = calendar.timeZone
    guard parts.isValidDate(in: gregorian) else { return nil }
    return gregorian.date(from: parts)
  }
}

public struct MediaItem: Identifiable, Sendable {
  public let asset: CameraAsset
  public let resource: RemoteResource
  public let createdAt: Date
  public let fileName: String
  public var synced = false
  public var isVideo: Bool { resource.variant == .originalVideo }
  public let id: String
  public var relativePath: String {
    asset.directory.isEmpty ? fileName : asset.directory + "/" + fileName
  }

  public static func catalog(_ assets: [CameraAsset]) -> [Self] {
    var seen = Set<String>()
    var files = [Self]()
    files.reserveCapacity(assets.count)
    let calendar = Calendar.current
    for asset in assets {
      let date = CaptureTime.parse(asset.captured, calendar: calendar) ?? .distantPast
      for resource in asset.originals {
        let id = resource.variant.rawValue + ":" + asset.id
        guard seen.insert(id).inserted else { continue }
        let ext = resource.fileExtension(filename: asset.filename)
        let file = Self(asset: asset, resource: resource, createdAt: date,
                        fileName: SourcePath.filename(asset.filename, ext: ext), id: id)
        files.append(file)
      }
    }
    return files
  }

  public static func ordered(_ files: [Self]) -> [Self] {
    var seen = Set<String>()
    return files.filter { seen.insert($0.id).inserted }.sorted {
      if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
      if $0.relativePath != $1.relativePath { return $0.relativePath < $1.relativePath }
      return $0.id < $1.id
    }
  }
}

public struct SourceFolder: Identifiable, Sendable {
  public let name: String
  public let relativePath: String
  public var id: String { relativePath }
}

/// A combined JPEG + RAW asset contributes two original files. Build the
/// counts once when the directory changes, not once per SwiftUI menu row.
public struct MediaCounts: Sendable {
  private var all = 0, unsynced = 0
  private var totals = [ResourceVariant: Int]()
  private var pending = [ResourceVariant: Int]()

  init(_ files: [MediaItem]) {
    for file in files {
      add(file.resource.variant, synced: file.synced)
    }
  }
  mutating func add(_ variant: ResourceVariant, synced: Bool) {
    all += 1
    totals[variant, default: 0] += 1
    if !synced {
      unsynced += 1
      pending[variant, default: 0] += 1
    }
  }
  public func count(_ variant: ResourceVariant? = nil, onlyNew: Bool = false) -> Int {
    guard let variant else { return onlyNew ? unsynced : all }
    return (onlyNew ? pending[variant] : totals[variant]) ?? 0
  }
}

public struct SourceDirectory: Sendable {
  public let folders: [SourceFolder]
  public let counts: MediaCounts
  public let recursiveCounts: MediaCounts
  public let media: [MediaItem]
  public let newMedia: [MediaItem]
  public let recursive: [MediaItem]

  public init(_ catalog: [MediaItem] = [], path: String = "") {
    // A Lab page already contains only the active folder. Share storage
    // across these views instead of rebuilding it on each selection change.
    if path.isEmpty && catalog.allSatisfy({ $0.asset.directory.isEmpty }) {
      folders = []
      media = catalog
      counts = MediaCounts(catalog)
      recursiveCounts = counts
      newMedia = counts.count(onlyNew: true) == catalog.count ? catalog : catalog.filter { !$0.synced }
      recursive = catalog
      return
    }
    let prefix = path.isEmpty ? "" : path + "/"
    var names = Set<String>(), here = [MediaItem](), descendants = [MediaItem]()
    for file in catalog where file.relativePath.hasPrefix(prefix) {
      if file.asset.directory == path { here.append(file) }
      else if let name = file.asset.directory.dropFirst(prefix.count).split(separator: "/").first {
        names.insert(String(name))
      }
      descendants.append(file)
    }
    folders = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
      .map { SourceFolder(name: $0, relativePath: prefix + $0) }
    media = here
    counts = MediaCounts(here)
    recursiveCounts = here.count == descendants.count ? counts : MediaCounts(descendants)
    newMedia = here.filter { !$0.synced }
    recursive = descendants
  }
}
