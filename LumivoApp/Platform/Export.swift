import CameraCore
import Foundation
@preconcurrency import Photos
import TransferCore
import TransferStore

private final class Identifiers: @unchecked Sendable {
  // Written only in the Photos change block and read after Photos returns.
  var ids: [UUID: String] = [:]
}

struct DeviceExporter: Exporter {
  let store: Store

  func save(_ originals: [Item], from root: URL) async throws -> [UUID: String] {
    guard let first = originals.first else { return [:] }
    guard originals.count == 1 else { throw Fault.unsupported }
    let target: SyncDestination
    if let key = first.targetID {
      guard let data = try await store.configuration(device: first.device, key: key),
        let restored = try? JSONDecoder().decode(SyncDestination.self, from: data),
        try restored.ledgerID() == key else { throw Fault.denied }
      target = restored
    } else {
      // Existing tasks keep their old destination, even after choosing a different album.
      target = first.destination == .photos
        ? .photoLibrary(PhotoDestination(albumIdentifier: nil, albumName: "照片图库"))
        : .files(FileDestination(bookmark: Data(), displayName: "Lumivo"))
    }
    if Task.isCancelled { throw ExportPreflight.cancelled }
    switch target {
    case .files(let value):
      guard first.destination == .files else { throw Fault.denied }
      for attempt in 0...2 {
        do {
          let path = try saveFile(first, root: root, destination: value)
          return [first.id: path]
        } catch {
          let failure = error as NSError
          let code = (failure.userInfo[NSUnderlyingErrorKey] as? NSError) ?? failure
          if code.domain == NSPOSIXErrorDomain && code.code == ENOSPC { throw ExportPreflight.insufficientSpace }
          guard attempt < 2, code.domain == NSPOSIXErrorDomain,
            [EINTR, EAGAIN, ETIMEDOUT, EBUSY].contains(Int32(code.code)) else { throw error }
          try await Task.sleep(for: .milliseconds(500 * (attempt + 1)))
        }
      }
      throw Fault.disk
    case .photoLibrary(let value):
      guard first.destination == .photos else { throw Fault.denied }
      return try await savePhoto(first, root: root, albumID: value.albumIdentifier)
    }
  }

  private func saveFile(_ item: Item, root: URL, destination: FileDestination) throws -> String {
    let folder: URL
    if destination.bookmark.isEmpty {
      folder = try FileManager.default.url(
        for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    } else {
      var stale = false
      folder = try URL(resolvingBookmarkData: destination.bookmark, options: [],
                       relativeTo: nil, bookmarkDataIsStale: &stale)
      guard !stale else { throw Fault.denied }
    }
    let access = folder.startAccessingSecurityScopedResource()
    defer { if access { folder.stopAccessingSecurityScopedResource() } }
    guard try folder.checkResourceIsReachable() else { throw Fault.denied }
    if let expected = destination.identity, SyncDestination.folderIdentity(folder) != expected { throw Fault.changed }
    if item.targetID == nil {
      let legacy = folder.appendingPathComponent(item.path(root).lastPathComponent)
      if FileManager.default.fileExists(atPath: legacy.path), try digest(file: legacy) == item.sha {
        return legacy.lastPathComponent
      }
    }
    var coordinationError: NSError?
    var result: Result<String, Error>?
    NSFileCoordinator().coordinate(writingItemAt: folder, options: .forMerging, error: &coordinationError) { url in
      result = Result { try FileCommit(item: item, root: root, folder: url).save() }
    }
    if let coordinationError { throw coordinationError }
    guard let result else { throw Fault.disk }
    return try result.get()
  }

  private func savePhoto(_ item: Item, root: URL, albumID: String?) async throws -> [UUID: String] {
    let status = await PHPhotoLibrary.requestAuthorization(for: albumID == nil ? .addOnly : .readWrite)
    if Task.isCancelled { throw ExportPreflight.cancelled }
    guard status == .authorized || (albumID == nil && status == .limited) else { throw Fault.denied }
    let album = albumID.flatMap {
      PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [$0], options: nil).firstObject
    }
    guard albumID == nil || album != nil else { throw Fault.denied }
    let url = item.path(root)
    if item.verifyAfterCopy == true {
      do {
        guard try digest(file: url) == item.sha else { throw Fault.integrity }
      } catch is CancellationError { throw ExportPreflight.cancelled }
    }
    let receipt = url.appendingPathExtension("photo")
    let result = Identifiers()
    if Task.isCancelled { throw ExportPreflight.cancelled }
    try await PHPhotoLibrary.shared().performChanges {
      let collection = album.flatMap { PHAssetCollectionChangeRequest(for: $0) }
      guard album == nil || collection != nil else { return }
      let request = PHAssetCreationRequest.forAsset()
      guard let placeholder = request.placeholderForCreatedAsset else { return }
      // Record the provisional identifier before handing off our private staged original.
      // A missing completion is never a reason to submit a second Photos transaction.
      do { try Data(placeholder.localIdentifier.utf8).write(to: receipt, options: .atomic) }
      catch { return }
      request.creationDate = CaptureTime.parse(item.date)
      let options = PHAssetResourceCreationOptions()
      options.shouldMoveFile = true
      options.originalFilename = item.outputName
      request.addResource(with: item.variant == .originalVideo ? .video : .photo,
                          fileURL: url, options: options)
      collection?.addAssets([placeholder] as NSArray)
      result.ids[item.id] = placeholder.localIdentifier
    }
    return result.ids
  }
}
