import CameraCore
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

private final class PictureBody: Sink, @unchecked Sendable {
  var data = Data()
  func start(_ r: Reply) throws {
    guard r.status == 200, (r.length ?? 0) <= 8_388_608 else { throw Fault.limit }
    if let n = r.length, n > 0 { data.reserveCapacity(Int(n)) }
  }
  func write(_ chunk: Data) throws {
    guard data.count + chunk.count <= 8_388_608 else { throw Fault.limit }
    data.append(chunk)
  }
}
actor Pictures {
  private let cache = NSCache<NSString, CGImage>()
  private let folder = URL.cachesDirectory.appendingPathComponent("Thumbnails")
  private var loading: [String: [CheckedContinuation<Void, Never>]] = [:]
  private var generation = 0
  private var diskUsage: Int?
  private let diskLimit = 96 << 20
  private static let hex = Array("0123456789abcdef".utf8)
  private var directoryReady = false
  #if DEBUG && LUMIVO_DEVICE_PROBE
    private var sampleScope = ""
    private var hits = 0, disk = 0, fetched = 0
    private var started = ContinuousClock.now
    private func sample(_ source: String, radio: CameraBluetooth) {
      if source == "memory" { hits += 1 }
      else if source == "disk" { disk += 1 }
      else { fetched += 1 }
      let count = hits + disk + fetched
      guard count == 1 || count.isMultiple(of: 10) else { return }
      let delta = started.duration(to: .now).components
      let ms = delta.seconds * 1000 + delta.attoseconds / 1_000_000_000_000_000
      let event = "camera.gallery.images memory=\(hits) disk=\(disk) fetched=\(fetched) elapsed=\(ms)"
      Task { @MainActor in radio.trace(event) }
    }
  #endif
  init() {
    cache.totalCostLimit = 24 << 20
    cache.countLimit = 150
  }
  func clear() {
    generation += 1
    diskUsage = nil
    directoryReady = false
    cache.removeAllObjects()
    try? FileManager.default.removeItem(at: folder)
  }
  func picture(
    _ asset: CameraAsset, session: CameraSessionInfo, folderNumber: Int?, large: Bool,
    driver: any CameraDriver, offline: Bool, radio: CameraBluetooth
  ) async throws -> CGImage? {
    try Task.checkCancellation()
    #if DEBUG && LUMIVO_DEVICE_PROBE
      if sampleScope != session.scope {
        sampleScope = session.scope
        hits = 0; disk = 0; fetched = 0
        started = .now
      }
    #endif
    let variant: ResourceVariant =
      large && asset.resources.contains(where: { $0.variant == .preview }) ? .preview : .thumbnail
    guard asset.resources.contains(where: { $0.variant == variant }) else { return nil }
    let identity = try asset.pictureIdentity(session: session, folder: folderNumber, variant: variant, large: large)
    var bytes = [UInt8]()
    bytes.reserveCapacity(64)
    for value in SHA256.hash(data: identity) {
      bytes.append(Self.hex[Int(value >> 4)])
      bytes.append(Self.hex[Int(value & 15)])
    }
    let key = String(decoding: bytes, as: UTF8.self)
    let epoch = generation
    while loading[key] != nil {
      if offline { return nil }
      await withCheckedContinuation { loading[key, default: []].append($0) }
      try Task.checkCancellation()
      guard generation == epoch else { return nil }
    }
    if let image = cache.object(forKey: key as NSString) {
      #if DEBUG && LUMIVO_DEVICE_PROBE
        sample("memory", radio: radio)
      #endif
      return image
    }
    loading[key] = []
    defer { loading.removeValue(forKey: key)?.forEach { $0.resume() } }
    let url = folder.appendingPathComponent(key)
    if (1...8_388_608).contains(fileSize(url)), let bytes = try? Data(contentsOf: url) {
      if let image = decode(bytes, large: large) {
        cache.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        #if DEBUG && LUMIVO_DEVICE_PROBE
          sample("disk", radio: radio)
        #endif
        return image
      }
      // A corrupt preview is a cache miss. Leave transfer staging untouched.
      diskUsage = nil
    }
    guard !offline else { return nil }
    try Task.checkCancellation()
    let r = try await driver.resolveResource(assetID: asset.id, variant: variant)
    // Lab uses one immutable handle per request. A legacy driver may have
    // renewed its URL after resolving an original from the same asset.
    guard r.variant == variant, !(driver is LabCamera) ||
      asset.resources.contains(where: { $0.variant == variant && $0.url == r.url })
    else { throw Fault.changed }
    let body = PictureBody()
    try await driver.read(r, offset: 0, validator: nil, into: body)
    try Task.checkCancellation()
    guard generation == epoch, let image = decode(body.data, large: large) else { return nil }
    cache.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
    #if DEBUG && LUMIVO_DEVICE_PROBE
      sample("camera", radio: radio)
    #endif
    do {
      if !directoryReady {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        directoryReady = true
      }
      try body.data.write(to: url, options: .atomic)
      if let usage = diskUsage { diskUsage = usage + body.data.count }
      if diskUsage == nil || (diskUsage ?? 0) > diskLimit { trim() }
    } catch {
      directoryReady = false
      diskUsage = nil
    }
    return image
  }

  private func decode(_ data: Data, large: Bool) -> CGImage? {
    let opts: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: large ? 1600 : 360,
      kCGImageSourceShouldCacheImmediately: true,
    ]
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
    else { return nil }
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
      // Leave headroom so the next download doesn't cause another directory scan.
      if used + size > diskLimit * 7 / 8 {
        do { try FileManager.default.removeItem(at: url) } catch { used += size }
      } else { used += size }
    }
    diskUsage = used
  }
}
