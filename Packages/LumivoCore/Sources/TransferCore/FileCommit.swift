import CameraCore
import Foundation

/// Each operation owns a unique staging name. Persist the chosen relative path before
/// publishing it so SQLite can recover a move that completed just before termination.
public struct FileCommit: Sendable {
  private let item: Item
  private let source: URL
  private let manifest: URL
  private let folder: URL
  private var manager: FileManager { .default }

  public init(item: Item, root: URL, folder: URL) {
    self.item = item
    source = item.path(root)
    manifest = source.appendingPathExtension("intent")
    self.folder = folder.standardizedFileURL
  }

  private func checked(_ relative: String) throws -> URL {
    let parts = relative.components(separatedBy: "/")
    guard parts.count <= 17, parts.allSatisfy(SourcePath.valid) else { throw Fault.unsafeURL }
    var url = folder
    for part in parts {
      url.appendPathComponent(part)
      if (try? manager.destinationOfSymbolicLink(atPath: url.path)) != nil { throw Fault.unsafeURL }
    }
    return url
  }

  public func save() throws -> String {
    guard let hash = item.sha, item.done > 0, fileSize(source) == item.done else { throw Fault.integrity }
    let directory = item.exportDirectory ?? item.directory ?? ""
    let prefix = directory.isEmpty ? "" : directory + "/"
    let base = (item.outputName as NSString).deletingPathExtension
    let ext = (item.outputName as NSString).pathExtension
    var relative = prefix + item.outputName
    if manager.fileExists(atPath: manifest.path) {
      relative = try String(contentsOf: manifest, encoding: .utf8)
      let committed = try checked(relative)
      if manager.fileExists(atPath: committed.path) {
        guard fileSize(committed) == item.done, try digest(file: committed) == hash else { throw Fault.changed }
        return relative
      }
    } else {
      for i in 0...10_000 {
        relative = prefix + base + (i == 0 ? "" : " (\(i))") + "." + ext
        let candidate = try checked(relative)
        if !manager.fileExists(atPath: candidate.path) { break }
        if fileSize(candidate) == item.done, try digest(file: candidate) == hash { return relative }
        guard i < 10_000 else { throw Fault.limit }
      }
    }
    let final = try checked(relative)
    try manager.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
    let partial = folder.appendingPathComponent(".lumivo-\(item.id.uuidString).partial")
    guard (try? manager.destinationOfSymbolicLink(atPath: partial.path)) == nil else { throw Fault.unsafeURL }
    try copy(to: partial)
    try Task.checkCancellation()
    guard fileSize(partial) == item.done else { throw Fault.integrity }
    if item.verifyAfterCopy == true, try digest(file: partial) != hash { throw Fault.integrity }
    try Data(relative.utf8).write(to: manifest, options: .atomic)
    try Task.checkCancellation()
    try manager.moveItem(at: partial, to: final)
    guard fileSize(final) == item.done else { throw Fault.integrity }
    if let date = CaptureTime.parse(item.date) {
      try? manager.setAttributes([.modificationDate: date], ofItemAtPath: final.path)
    }
    return relative
  }

  private func copy(to partial: URL) throws {
    let input = try FileHandle(forReadingFrom: source)
    defer { try? input.close() }
    let chunk = 1_048_576
    var offset = fileSize(partial)
    if manager.fileExists(atPath: partial.path) {
      let attributes = try manager.attributesOfItem(atPath: partial.path)
      guard attributes[.type] as? FileAttributeType == .typeRegular,
            (attributes[.referenceCount] as? NSNumber)?.intValue == 1 else { throw Fault.unsafeURL }
      let saved = try FileHandle(forReadingFrom: partial)
      defer { try? saved.close() }
      var checked: Int64 = 0
      while checked < offset && offset <= item.done {
        try Task.checkCancellation()
        let count = Int(min(Int64(chunk), offset - checked))
        guard let bytes = try saved.read(upToCount: count), !bytes.isEmpty,
          try input.read(upToCount: bytes.count) == bytes else { break }
        checked += Int64(bytes.count)
      }
      if checked != offset {
        try manager.moveItem(at: partial, to: partial.appendingPathExtension(UUID().uuidString))
        try input.seek(toOffset: 0)
        offset = 0
      }
    }
    if !manager.fileExists(atPath: partial.path) {
      try Data().write(to: partial, options: .withoutOverwriting)
    }
    let output = try FileHandle(forWritingTo: partial)
    defer { try? output.close() }
    try output.seek(toOffset: UInt64(offset))
    while let bytes = try input.read(upToCount: chunk), !bytes.isEmpty {
      try Task.checkCancellation()
      guard Int64(bytes.count) <= item.done - offset else { throw Fault.changed }
      try output.write(contentsOf: bytes)
      offset += Int64(bytes.count)
    }
    try output.synchronize()
    guard offset == item.done, fileSize(source) == item.done else { throw Fault.changed }
  }
}
