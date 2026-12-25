import Foundation

public enum Stage: String, Codable, Sendable, CaseIterable {
  case queued, resolving, downloading, verifying, readyToImport, importing, completed, paused,
    failed, cancelled, importUnknown
}
public enum Destination: String, Codable, Sendable { case files, photos }
public struct Item: Codable, Sendable, Identifiable {
  public let id: UUID, job: UUID, device: String, scope: String, remote: String, filename: String,
    date: String, variant: ResourceVariant, destination: Destination, created: Date,
    sourceExtension: String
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
    sourceExtension = resource.url.pathExtension.lowercased()
    variant = resource.variant
    expected = resource.size
    self.destination = destination
    created = Date()
  }
  public func path(_ root: URL, part: Bool = false) -> URL {
    let ext = sourceExtension
    let suffix =
      (variant == .originalVideo && ext == "mov")
        || (variant == .originalRAW && ["raw", "dng"].contains(ext)) ? ext : variant.ext
    return root.appendingPathComponent(job.uuidString).appendingPathComponent(
      id.uuidString + "." + (part ? "part" : suffix))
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
  func all() async throws -> [Item]
}
public protocol Exporter: Sendable {
  func save(_ originals: [Item], from root: URL) async throws -> [UUID: String]
}
public func fileSize(_ path: URL) -> Int64 {
  ((try? FileManager.default.attributesOfItem(atPath: path.path)[.size]) as? NSNumber)?.int64Value
    ?? 0
}
