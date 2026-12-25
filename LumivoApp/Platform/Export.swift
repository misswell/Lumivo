import CameraCore
import Foundation
@preconcurrency import Photos

private final class Identifiers: @unchecked Sendable {
  // Written only in the Photos change block and read after Photos returns.
  var ids: [UUID: String] = [:]
}
struct DeviceExporter: Exporter {
  func save(_ originals: [Item], from root: URL) async throws -> [UUID: String] {
    guard let first = originals.first else { return [:] }
    if first.destination == .files {
      let folder = try FileManager.default.url(
        for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      for item in originals {
        let source = item.path(root)
        let dest = folder.appendingPathComponent(source.lastPathComponent)
        if FileManager.default.fileExists(atPath: dest.path) {
          guard try digest(file: dest) == item.sha else { throw Fault.integrity }
        } else {
          let temp = folder.appendingPathComponent("." + UUID().uuidString)
          try FileManager.default.copyItem(at: source, to: temp)
          try FileManager.default.moveItem(at: temp, to: dest)
        }
      }
      return [:]
    }
    let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
    guard status == .authorized || status == .limited else { throw Fault.denied }
    let result = Identifiers()
    try await PHPhotoLibrary.shared().performChanges {
      for item in originals {
        let request = PHAssetCreationRequest.forAsset()
        request.creationDate = ISO8601DateFormatter().date(from: item.date)
        let options = PHAssetResourceCreationOptions()
        options.shouldMoveFile = false
        let url = item.path(root)
        options.originalFilename =
          (item.filename as NSString).deletingPathExtension + "." + url.pathExtension
        request.addResource(
          with: item.variant == .originalVideo ? .video : .photo, fileURL: url, options: options)
        result.ids[item.id] = request.placeholderForCreatedAsset?.localIdentifier
      }
    }
    return result.ids
  }
}
