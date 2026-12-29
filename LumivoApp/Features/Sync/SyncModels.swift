import Foundation
import CryptoKit
import CameraCore

enum DownloadRequest: Hashable, Identifiable {
    var id: Self { self }
    case selected, new, all, since(Date)

    var needsCompleteDirectory: Bool {
        switch self {
        case .selected: false
        case .all, .new, .since: true
        }
    }

    var onlyNew: Bool {
        switch self {
        case .new, .since: true
        case .selected, .all: false
        }
    }
}

enum MediaFormatFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case jpeg
    case raw
    case video
    case other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "全部格式"
        case .jpeg: "JPG / JPEG"
        case .raw: "RAW"
        case .video: "视频"
        case .other: "其他图片格式"
        }
    }

    func matches(_ item: MediaItem) -> Bool {
        switch item.resource.variant {
        case .originalJPEG: self == .all || self == .jpeg
        case .originalRAW: self == .all || self == .raw
        case .originalVideo: self == .all || self == .video
        default: false
        }
    }

    func count(in counts: MediaCounts, onlyNew: Bool = false) -> Int {
        switch self {
        case .all: counts.count(onlyNew: onlyNew)
        case .jpeg: counts.count(.originalJPEG, onlyNew: onlyNew)
        case .raw: counts.count(.originalRAW, onlyNew: onlyNew)
        case .video: counts.count(.originalVideo, onlyNew: onlyNew)
        case .other: 0
        }
    }
}

enum DestinationKind: String, Codable, CaseIterable, Sendable {
    case photoLibrary
    case files

    var title: String {
        switch self {
        case .photoLibrary: "系统相册"
        case .files: "文件或 iCloud"
        }
    }
}

struct PhotoDestination: Codable, Hashable, Sendable {
    var albumIdentifier: String?
    var albumName: String
    var folderName: String?
    var folderIdentifier: String? = nil
    var folderPath: [String]? = nil
}

enum PhotoCollectionKind: String, Hashable, Sendable {
    case folder
    case album
}

struct PhotoCollectionNode: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let kind: PhotoCollectionKind
    let childCount: Int
}

struct FileDestination: Codable, Hashable, Sendable {
    var bookmark: Data
    var displayName: String
    var identity: String? = nil

    func validate() throws {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard !stale, try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true,
              identity == nil || identity == SyncDestination.folderIdentity(url)
        else { throw CocoaError(.fileReadNoPermission) }
    }
}

enum SyncDestination: Codable, Hashable, Sendable {
    case photoLibrary(PhotoDestination)
    case files(FileDestination)

    func ledgerID() throws -> String {
        switch self {
        case .photoLibrary(let value):
            guard let id = value.albumIdentifier else { return "photos" }
            return "photos:\(id)"
        case .files(let value):
            if value.bookmark.isEmpty { return "documents" }
            if let identity = value.identity { return "files:\(identity)" }
            var stale = false
            let url = try URL(resolvingBookmarkData: value.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            guard !stale else { throw Fault.denied }
            return "files:\(Self.folderIdentity(url))"
        }
    }

    static func folderIdentity(_ url: URL) -> String {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .fileResourceIdentifierKey])
        let identity: String
        if let volume = values?.volumeUUIDString, let file = values?.fileResourceIdentifier as? Data {
            identity = "\(volume)|\(file.base64EncodedString())"
        } else {
            identity = url.standardizedFileURL.path
        }
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    var kind: DestinationKind {
        switch self {
        case .photoLibrary: .photoLibrary
        case .files: .files
        }
    }

    var displayName: String {
        switch self {
        case .photoLibrary(let value):
            let folders = value.folderPath ?? value.folderName.map { [$0] } ?? []
            if !folders.isEmpty {
                return "照片 · \((folders + [value.albumName]).joined(separator: "/"))"
            }
            return "照片 · \(value.albumName)"
        case .files(let value):
            return "文件 · \(value.displayName)"
        }
    }
}

struct CameraProfile: Identifiable, Sendable {
    let id: String
    let model: String
    let lastConnectedAt: Date
}

struct DeviceSettings: Codable, Sendable {
    var model: String?
    var destination: SyncDestination?
    var lastSourceFolderPath: String?
    var verifyAfterCopy = false
    var lastConnectedAt = Date()
}

struct SyncProgress: Sendable {
    var total = 0
    var completed = 0
    var succeeded = 0
    var failed = 0
    var currentFileNames: [String] = []
    var totalBytes: Int64 = 0
    var transferredBytes: Int64 = 0
    var bytesPerSecond: Double = 0
    var phase = "准备传输"
    var remainingSeconds: Double? {
        totalBytes > 0 && bytesPerSecond > 0 ? Double(max(0, totalBytes - transferredBytes)) / bytesPerSecond : nil
    }

    var fraction: Double {
        if totalBytes > 0 { return min(1, Double(transferredBytes) / Double(totalBytes)) }
        return total == 0 ? 0 : Double(completed) / Double(total)
    }
}
