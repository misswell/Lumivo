import Foundation
@preconcurrency import Photos

actor PhotoLibraryService {
    // Only written during the PhotoKit change and read after completion.
    private final class Receipt: @unchecked Sendable { var identifier: String? }

    enum PhotoError: LocalizedError {
        case permissionDenied
        case collectionNotFound
        case cannotCreateCollection

        var errorDescription: String? {
            switch self {
            case .permissionDenied: Access.current.explanation
            case .collectionNotFound: "目标相册或文件夹已不存在。"
            case .cannotCreateCollection: "无法创建相册或文件夹。"
            }
        }
    }

    struct Access: Equatable, Sendable {
        let albums: PHAuthorizationStatus
        let adding: PHAuthorizationStatus

        static var current: Self {
            Self(albums: PHPhotoLibrary.authorizationStatus(for: .readWrite),
                 adding: PHPhotoLibrary.authorizationStatus(for: .addOnly))
        }

        var canBrowse: Bool { albums == .authorized }
        var canAdd: Bool { canBrowse || albums == .limited || adding == .authorized }
        var canOfferLibrary: Bool { canAdd || adding == .notDetermined }
        var isRestricted: Bool { albums == .restricted }
        var canRequestAlbums: Bool { albums == .notDetermined }

        var explanation: String {
            if isRestricted { return "此设备限制了相册访问。你仍可选择“文件”或 iCloud Drive。" }
            if albums == .limited { return "当前只允许访问部分照片。可以直接保存到照片图库，选择或新建相册需要完全访问权限。" }
            if canAdd { return "当前允许添加照片。可以直接保存到照片图库，选择或新建相册需要完全访问权限。" }
            if canRequestAlbums { return "允许完全访问后，可以浏览相册和文件夹，或在其中新建相册。也可以只添加照片到图库。" }
            return "要浏览或新建相册，请在系统设置中将“照片”改为“完全访问”。也可以保存到“文件”或 iCloud Drive。"
        }
    }

    func requestAlbums() async {
        guard Access.current.canRequestAlbums else { return }
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    func collections(inFolder identifier: String?) async throws -> [PhotoCollectionNode] {
        guard Access.current.canBrowse else { throw PhotoError.permissionDenied }
        let fetch: PHFetchResult<PHCollection>
        if let identifier {
            guard let folder = PHCollectionList.fetchCollectionLists(
                withLocalIdentifiers: [identifier], options: nil
            ).firstObject else { throw PhotoError.collectionNotFound }
            fetch = PHCollection.fetchCollections(in: folder, options: nil)
        } else {
            fetch = PHCollection.fetchTopLevelUserCollections(with: nil)
        }

        var nodes: [PhotoCollectionNode] = []
        fetch.enumerateObjects { collection, _, _ in
            if let folder = collection as? PHCollectionList, folder.collectionListType == .folder {
                nodes.append(PhotoCollectionNode(
                    id: folder.localIdentifier,
                    title: folder.localizedTitle ?? "未命名文件夹",
                    kind: .folder,
                    childCount: PHCollection.fetchCollections(in: folder, options: nil).count
                ))
            } else if let album = collection as? PHAssetCollection,
                      album.assetCollectionType == .album {
                nodes.append(PhotoCollectionNode(
                    id: album.localIdentifier,
                    title: album.localizedTitle ?? "未命名相册",
                    kind: .album,
                    childCount: PHAsset.fetchAssets(in: album, options: nil).count
                ))
            }
        }
        return nodes.sorted { lhs, rhs in
            if lhs.kind != rhs.kind { return lhs.kind == .folder }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    func validate(_ destination: PhotoDestination) async throws {
        if destination.albumIdentifier == nil {
            // Only an explicit library target may use add-only access. Never
            // redirect an unavailable album to the system library.
            guard destination.folderIdentifier == nil else { throw PhotoError.collectionNotFound }
            let access = Access.current
            if !access.canAdd && access.adding == .notDetermined {
                _ = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            }
            guard Access.current.canAdd else { throw PhotoError.permissionDenied }
            return
        }
        guard Access.current.canBrowse else { throw PhotoError.permissionDenied }
        guard let id = destination.albumIdentifier,
              let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject,
              album.assetCollectionType == .album, album.canPerform(.addContent)
        else { throw PhotoError.collectionNotFound }
    }

    func createAlbum(named name: String, inFolder folderID: String?) async throws -> PhotoCollectionNode {
        try await create(.album, named: name, inFolder: folderID)
    }

    func createFolder(named name: String, inFolder parentID: String?) async throws -> PhotoCollectionNode {
        try await create(.folder, named: name, inFolder: parentID)
    }

    private func create(_ kind: PhotoCollectionKind, named name: String,
                        inFolder parentID: String?) async throws -> PhotoCollectionNode {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw PhotoError.cannotCreateCollection }
        guard Access.current.canBrowse else { throw PhotoError.permissionDenied }
        let parent = parentID.flatMap {
            PHCollectionList.fetchCollectionLists(withLocalIdentifiers: [$0], options: nil).firstObject
        }
        guard parentID == nil || parent?.collectionListType == .folder else { throw PhotoError.collectionNotFound }
        let receipt = Receipt()
        // Link the placeholder in the same Photos transaction. A missing parent
        // must not leave a new collection at the top level.
        try await performChanges {
            let link = parent.flatMap { PHCollectionListChangeRequest(for: $0) }
            guard parentID == nil || link != nil else { return }
            let child: PHObjectPlaceholder
            switch kind {
            case .folder:
                child = PHCollectionListChangeRequest.creationRequestForCollectionList(withTitle: title)
                    .placeholderForCreatedCollectionList
            case .album:
                child = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                    .placeholderForCreatedAssetCollection
            }
            link?.addChildCollections([child] as NSArray)
            receipt.identifier = child.localIdentifier
        }
        guard let identifier = receipt.identifier else { throw PhotoError.cannotCreateCollection }
        return PhotoCollectionNode(id: identifier, title: title, kind: kind, childCount: 0)
    }

    // Receipt verification must never open a permission prompt or modify the library.
    func verifiedIdentifiers(in albumIdentifier: String?, candidates: Set<String>) -> Set<String> {
        guard !candidates.isEmpty, [.authorized, .limited].contains(PHPhotoLibrary.authorizationStatus(for: .readWrite))
        else { return [] }
        if albumIdentifier == nil {
            let result = PHAsset.fetchAssets(withLocalIdentifiers: Array(candidates), options: nil)
            return Set((0..<result.count).map { result.object(at: $0).localIdentifier })
        }
        guard let albumIdentifier,
              let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumIdentifier], options: nil).firstObject else { return [] }
        var identifiers = Set<String>()
        PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { asset, _, _ in
            if candidates.contains(asset.localIdentifier) { identifiers.insert(asset.localIdentifier) }
        }
        return identifiers
    }

    private func performChanges(_ changes: @escaping @Sendable () -> Void) async throws {
        try await withCheckedThrowingContinuation { continuation in
            PHPhotoLibrary.shared().performChanges(changes) { success, error in
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: error ?? PhotoError.cannotCreateCollection)
                }
            }
        }
    }
}
