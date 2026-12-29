import Foundation

#if canImport(CryptoKit)
  import CryptoKit
#else
  import COpenSSL
#endif
public enum Fault: String, Error, Codable, Sendable {
  case unsafeURL, malformed, limit, denied, busy, unsupported, changed, disconnected, disk,
    integrity, transient, store, invalidInput
}
public enum ResourceVariant: String, Codable, Sendable, CaseIterable {
  case thumbnail, preview, originalJPEG, originalRAW, originalVideo
  public var ext: String {
    switch self {
    case .originalRAW: "rw2"
    case .originalVideo: "mp4"
    default: "jpg"
    }
  }
  public var original: Bool { self != .thumbnail && self != .preview }
}
public struct CameraEndpoint: Sendable {
  public let host: String, control: Int, directory: Int, files: Int, source: String
  public init(
    _ host: String, control: Int = 80, directory: Int = 60606, files: Int = 50001,
    source: String = "manual"
  ) throws {
    let ip = host.split(separator: ".").compactMap { UInt8($0) }
    guard ip.count == 4, ip.map(String.init).joined(separator: ".") == host,
      ip[0] == 10 || ip[0] == 192 && ip[1] == 168 || ip[0] == 172 && (16...31).contains(ip[1])
        || host == "127.0.0.1",
      [control, directory, files].allSatisfy({ (1...65535).contains($0) })
    else { throw Fault.unsafeURL }
    self.host = host
    self.control = control
    self.directory = directory
    self.files = files
    self.source = source
  }
  public func checked(_ path: String, port: Int) throws -> URL {
    guard [control, directory, files].contains(port),
      let base = URL(string: "http://\(host):\(port)/"),
      let url = URL(string: path, relativeTo: base)?.absoluteURL, url.scheme == "http",
      url.host == host, (url.port ?? 80) == port,
      url.user == nil, url.password == nil, url.fragment == nil, !path.contains("\\"),
      !path.contains("..")
    else { throw Fault.unsafeURL }
    return url
  }
}
public struct CameraSessionInfo: Codable, Sendable {
  public let id: String, model: String, firmware: String, scope: String
  public var state: String { "ready" }
  public init(id: String, model: String, firmware: String, scope: String) {
    self.id = id
    self.model = model
    self.firmware = firmware
    self.scope = scope
  }
}
public enum Evidence: String, Codable, Sendable { case unverified, verified, unsupported }
public struct CameraCapabilities: Codable, Sendable {
  public var range: Evidence = .unverified, ble: Evidence = .unverified,
    originals: Evidence = .unverified
  public var maxParallelDownloads: Int { 1 }
  public init() {}
}
public struct RemoteResource: Sendable, Identifiable {
  public let url: URL, variant: ResourceVariant, size: Int64?, mime: String, etag: String?,
    modified: String?, session: String?, sourceDate: String?, sourceName: String?
  public var id: ResourceVariant { variant }
  public init(
    _ url: URL, _ variant: ResourceVariant, _ size: Int64?, _ mime: String, etag: String? = nil,
    modified: String? = nil, session: String? = nil, sourceDate: String? = nil,
    sourceName: String? = nil
  ) {
    self.url = url
    self.variant = variant
    self.size = size
    self.mime = mime
    self.etag = etag
    self.modified = modified
    self.session = session
    self.sourceDate = sourceDate
    self.sourceName = sourceName
  }
}
public struct CameraAsset: Identifiable, Sendable {
  public let id: String, filename: String, directory: String, captured: String, dimensions: String,
    resources: [RemoteResource]
  public var originals: [RemoteResource] { resources.filter { $0.variant.original } }
  public init(
    id: String, filename: String, captured: String = "", dimensions: String = "",
    resources: [RemoteResource]
  ) {
    self.id = id
    self.directory = SourcePath.directory(of: filename)
    self.filename = String(
      (filename.split(whereSeparator: { "/\\:".contains($0) }).last ?? "unnamed").prefix(160))
    self.captured = captured
    self.dimensions = dimensions
    self.resources = resources
  }
}
public struct AssetPage: Sendable {
  public let assets: [CameraAsset], next: String?, total: Int?
  public init(_ assets: [CameraAsset], next: String?, total: Int?) {
    self.assets = assets
    self.next = next
    self.total = total
  }
}
public struct Reply: Sendable {
  public let status: Int, length: Int64?, range: String?, mime: String, etag: String?,
    modified: String?
  public init(
    _ status: Int, length: Int64? = nil, range: String? = nil, mime: String = "",
    etag: String? = nil, modified: String? = nil
  ) {
    self.status = status
    self.length = length
    self.range = range
    self.mime = mime
    self.etag = etag
    self.modified = modified
  }
}
public protocol Sink: Sendable {
  func start(_ response: Reply) throws
  func write(_ data: Data) throws
}
public protocol CameraDriver: Sendable {
  func connect(to endpoint: CameraEndpoint) async throws -> CameraSessionInfo
  func disconnect() async
  func capabilities() async throws -> CameraCapabilities
  func listAssets(cursor: String?, limit: Int) async throws -> AssetPage
  func resolveResource(assetID: String, variant: ResourceVariant) async throws -> RemoteResource
  func read(_ resource: RemoteResource, offset: Int64, validator: String?, into sink: any Sink)
    async throws
}
public actor Gate {
  private struct Waiter { let id: UUID, file: Bool, continuation: CheckedContinuation<Void, Error> }
  private var active = 0, exclusive = false, waiting = [Waiter]()
  private var thumbnails = [Waiter]()
  var queuedCount: Int { waiting.count + thumbnails.count }
  private let fileLimit: Int
  public init(experimentalPair: Bool = false) { fileLimit = experimentalPair ? 2 : 1 }
  private func cancel(_ id: UUID) {
    if let i = waiting.firstIndex(where: { $0.id == id }) {
      waiting.remove(at: i).continuation.resume(throwing: CancellationError())
      admit()
    } else if let i = thumbnails.firstIndex(where: { $0.id == id }) {
      thumbnails.remove(at: i).continuation.resume(throwing: CancellationError())
      admit()
    }
  }
  private func admit() {
    // A grid can submit dozens of thumbnail requests. A tap or an original
    // should have to wait only for the in-flight request, not the entire grid.
    while let next = waiting.first ?? thumbnails.first, !exclusive, active == 0 || next.file && active < fileLimit {
      active += 1
      exclusive = !next.file
      let admitted = waiting.isEmpty ? thumbnails.removeFirst() : waiting.removeFirst()
      admitted.continuation.resume()
    }
  }
  public func run<T: Sendable>(file: Bool = false, thumbnail: Bool = false, _ body: @Sendable () async throws -> T)
    async throws -> T
  {
    try Task.checkCancellation()
    if active == 0 && waiting.isEmpty && thumbnails.isEmpty {
      active = 1
      exclusive = !file
      defer { release() }
      return try await body()
    }
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
        let entry = Waiter(id: id, file: file, continuation: c)
        if thumbnail { thumbnails.append(entry) } else { waiting.append(entry) }
        admit()
      }
    } onCancel: {
      Task { await self.cancel(id) }
    }
    defer { release() }
    try Task.checkCancellation()
    return try await body()
  }
  private func release() {
    active -= 1
    exclusive = false
    admit()
  }
}
public func digest(file: URL) throws -> String {
  let f = try FileHandle(forReadingFrom: file)
  defer { try? f.close() }
  #if canImport(CryptoKit)
    var h = SHA256()
    while let d = try f.read(upToCount: 524288), !d.isEmpty {
      try Task.checkCancellation()
      h.update(data: d)
    }
    let bytes = Array(h.finalize())
  #else
    guard let h = EVP_MD_CTX_new() else { throw Fault.integrity }
    defer { EVP_MD_CTX_free(h) }
    guard EVP_DigestInit_ex(h, EVP_sha256(), nil) == 1 else { throw Fault.integrity }
    while let d = try f.read(upToCount: 524288), !d.isEmpty {
      try Task.checkCancellation()
      guard d.withUnsafeBytes({ EVP_DigestUpdate(h, $0.baseAddress, $0.count) }) == 1 else {
        throw Fault.integrity
      }
    }
    var bytes = [UInt8](repeating: 0, count: 32)
    guard EVP_DigestFinal_ex(h, &bytes, nil) == 1 else { throw Fault.integrity }
  #endif
  return bytes.map { String(format: "%02x", $0) }.joined()
}
