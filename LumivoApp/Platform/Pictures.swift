import CameraCore
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

private final class PictureBody: Sink, @unchecked Sendable {
  var data = Data()
  func start(_ r: Reply) throws {
    guard r.status == 200, (r.length ?? 0) <= 8_388_608 else { throw Fault.limit }
  }
  func write(_ chunk: Data) throws {
    guard data.count + chunk.count <= 8_388_608 else { throw Fault.limit }
    data.append(chunk)
  }
}
actor Pictures {
  private let cache = NSCache<NSString, CGImage>()
  private let folder = URL.cachesDirectory.appendingPathComponent("Thumbnails")
  private var loading = Set<String>()
  init() {
    cache.totalCostLimit = 24 << 20
    cache.countLimit = 150
  }
  func clear() {
    cache.removeAllObjects()
    try? FileManager.default.removeItem(at: folder)
  }
  func picture(
    _ asset: CameraAsset, scope: String, large: Bool, driver: any CameraDriver, offline: Bool
  ) async throws -> CGImage? {
    let variant: ResourceVariant =
      large && asset.resources.contains(where: { $0.variant == .preview }) ? .preview : .thumbnail
    guard asset.resources.contains(where: { $0.variant == variant }) else { return nil }
    let key = SHA256.hash(data: Data("\(scope)|\(asset.id)|\(variant)|\(large)".utf8)).map {
      String(format: "%02x", $0)
    }.joined()
    if let image = cache.object(forKey: key as NSString) { return image }
    guard loading.insert(key).inserted else { return nil }
    defer { loading.remove(key) }
    let url = folder.appendingPathComponent(key)
    let data: Data
    if let bytes = try? Data(contentsOf: url) {
      data = bytes
      try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    } else {
      guard !offline else { return nil }
      let r = try await driver.resolveResource(assetID: asset.id, variant: variant)
      let body = PictureBody()
      try await driver.read(r, offset: 0, validator: nil, into: body)
      try Task.checkCancellation()
      data = body.data
      try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try? data.write(to: url, options: .atomic)
      trim()
    }
    let opts: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: large ? 1600 : 360,
      kCGImageSourceShouldCacheImmediately: true,
    ]
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
    else { return nil }
    cache.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
    return image
  }
  private func trim() {
    let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
    guard
      let urls = try? FileManager.default.contentsOfDirectory(
        at: folder, includingPropertiesForKeys: Array(keys))
    else { return }
    let files = urls.compactMap { url -> (URL, Date, Int)? in
      guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
      return (url, values.contentModificationDate ?? .distantPast, values.fileSize ?? 0)
    }.sorted { $0.1 > $1.1 }
    var used = 0
    for (url, _, size) in files {
      used += size
      if used > 96 << 20 { try? FileManager.default.removeItem(at: url) }
    }
  }
}
