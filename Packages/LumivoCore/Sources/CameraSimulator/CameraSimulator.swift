import CameraCore
import Foundation

public actor MockCamera: CameraDriver {
  private let gate = Gate(), count: Int, delay: Duration
  private var connected = false
  private var denyFirstGallery: Bool
  public init(count: Int = 1050, delay: Duration = .milliseconds(50), denyFirstGallery: Bool = false) {
    self.denyFirstGallery = denyFirstGallery
    self.count = count
    self.delay = delay
  }
  public func connect(to endpoint: CameraEndpoint) -> CameraSessionInfo {
    connected = true
    return CameraSessionInfo(
      id: "fixture-v1", model: "Mock Camera", firmware: "simulation", scope: "mock-card-1")
  }
  public func disconnect() { connected = false }
  public func capabilities() -> CameraCapabilities {
    var c = CameraCapabilities()
    c.range = .verified
    return c
  }
  private func asset(_ i: Int) throws -> CameraAsset {
    guard connected, (0..<count).contains(i),
      let jpg = Bundle.module.url(forResource: "frame\(i%6+1)", withExtension: "jpg"),
      let clip = Bundle.module.url(forResource: "clip", withExtension: "mp4")
    else { throw Fault.disconnected }
    let video = i % 9 == 8
    let url = video ? clip : jpg
    var resources = [
      RemoteResource(jpg, .thumbnail, fileSize(jpg), "image/jpeg"),
      RemoteResource(jpg, .preview, fileSize(jpg), "image/jpeg"),
    ]
    resources.append(
      .init(
        url, video ? .originalVideo : .originalJPEG, fileSize(url),
        video ? "video/mp4" : "image/jpeg"))
    return CameraAsset(
      id: String(i), filename: String(format: "MOCK%04d.", i) + (video ? "MP4" : "JPG"),
      captured: Date(timeIntervalSince1970: 1_767_225_600 - Double(i * 3600)).ISO8601Format(),
      dimensions: video ? "320×180" : "1280×720", resources: resources)
  }
  public func listAssets(cursor: String?, limit: Int) throws -> AssetPage {
    guard connected else { throw Fault.disconnected }
    if denyFirstGallery {
      denyFirstGallery = false
      throw LabResponseError.rejected(403)
    }
    let start = Int(cursor ?? "0") ?? -1
    guard (0...count).contains(start), (1...500).contains(limit) else { throw Fault.limit }
    let end = min(count, start + limit)
    return try AssetPage(
      (start..<end).map(asset), next: end < count ? String(end) : nil, total: count)
  }
  public func resolveResource(assetID: String, variant: ResourceVariant) throws -> RemoteResource {
    guard let i = Int(assetID),
      let resource = try asset(i).resources.first(where: { $0.variant == variant })
    else { throw Fault.unsupported }
    return resource
  }
  public func read(
    _ resource: RemoteResource, offset: Int64, validator: String?, into sink: any Sink
  ) async throws {
    guard connected, offset >= 0,
      resource.url.deletingLastPathComponent().standardizedFileURL
        == Bundle.module.resourceURL?.standardizedFileURL
    else { throw Fault.unsafeURL }
    let delay = self.delay
    try await gate.run {
      let total = fileSize(resource.url)
      let tag = "\"mock-\(resource.url.lastPathComponent)\""
      let n = validator == tag ? offset : 0
      if n >= total {
        try sink.start(.init(416, range: "bytes */\(total)", etag: tag))
        return
      }
      try sink.start(
        .init(
          n == 0 ? 200 : 206, length: total - n, range: "bytes \(n)-\(total-1)/\(total)",
          mime: resource.mime, etag: tag))
      let handle = try FileHandle(forReadingFrom: resource.url)
      defer { try? handle.close() }
      try handle.seek(toOffset: UInt64(n))
      while let data = try handle.read(upToCount: 4096), !data.isEmpty {
        if resource.variant.original { try await Task.sleep(for: delay) }
        try sink.write(data)
      }
    }
  }
}
