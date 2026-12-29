import SwiftUI
import UniformTypeIdentifiers

struct DestinationView: View {
    @Environment(Library.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var photoSelection: PhotoDestination?
    @State private var fileSelection: FileDestination?
    @State private var showFolderPicker = false
    @State private var isConfirming = false
    @State private var failure: String?
    @State private var creating = false
    @State private var restored = false
    let request: DownloadRequest
    let onConfirm: () -> Void
    private var needsIndex: Bool {
        request.needsCompleteDirectory && !model.hasCompleteDownloadIndex
    }
    private var target: SyncDestination? {
        photoSelection.map(SyncDestination.photoLibrary) ?? fileSelection.map(SyncDestination.files)
    }

    var body: some View {
        NavigationStack {
            AlbumBrowserLevel(
                folderID: nil,
                path: [],
                selection: $photoSelection,
                fileSelection: $fileSelection,
                creating: $creating,
                chooseFileFolder: chooseFolder
            )
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.accessibilityIdentifier("destination.cancel")
                }
            }
        }
        .safeAreaInset(edge: .bottom) { destinationActions }
        .disabled(isConfirming || creating)
        .interactiveDismissDisabled(isConfirming || creating)
        .alert("保存位置不可用", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好") { failure = nil }
        } message: { Text(failure ?? "") }
        .fileImporter(
            isPresented: $showFolderPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            do {
                guard let url = try result.get().first else { return }
                fileSelection = try model.fileDestination(for: url)
                photoSelection = nil
            } catch CocoaError.userCancelled {
                return
            } catch {
                failure = error.localizedDescription
            }
        }
        .onChange(of: photoSelection) { _, newValue in
            if newValue != nil { fileSelection = nil }
        }
        .onAppear {
            restoreCurrentSelection()
            model.bluetooth.trace("camera.gallery.destination.visible indexing=\(model.isPreparingDownloadIndex)")
        }
    }

    private func chooseFolder() {
        #if targetEnvironment(simulator)
        // Exercise the same bookmark and export flow without a system picker in UI automation.
        if model.session?.id == "fixture-v1", ProcessInfo.processInfo.arguments.contains("-LumivoTestFolder"),
           let root = model.root {
            do {
                let folder = root.appendingPathComponent("Export", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                fileSelection = try model.fileDestination(for: folder)
                photoSelection = nil
            } catch { failure = error.localizedDescription }
            return
        }
        #endif
        showFolderPicker = true
    }

    private var destinationActions: some View {
        VStack(spacing: 10) {
            if needsIndex {
                HStack(spacing: 8) {
                    if model.isPreparingDownloadIndex {
                        ProgressView().controlSize(.small)
                        Text("正在统计当前文件夹 \(model.assets.count) / \(model.galleryTotal ?? 0) 项")
                            .accessibilityIdentifier("destination.index.progress")
                    } else {
                        Text("当前文件夹还未统计完成")
                        Button("继续统计") { Task { await model.prepareDownloadIndex() } }
                            .accessibilityIdentifier("destination.index.resume")
                            .disabled(model.busy)
                    }
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Toggle("复制后再次校验文件（更慢）", isOn: Binding(
                get: { model.settings.verifyAfterCopy },
                set: { enabled in Task { await model.setVerification(enabled) } }
            ))
            .font(.caption)
            if photoSelection == nil && fileSelection == nil {
                Text("请选择保存位置，然后开始传输")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let fileSelection {
                Label("文件 · \(fileSelection.displayName)", systemImage: "folder.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(1)
            }

            Button(action: confirmSelection) {
                HStack {
                    if isConfirming {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "arrow.down.to.line")
                    }
                    Text(confirmButtonTitle)
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.roundedRectangle(radius: 14))
            .accessibilityIdentifier("start")
            .disabled(target == nil || isConfirming || model.busy || model.running || needsIndex)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }

    private var confirmButtonTitle: String {
        if let photoSelection {
            return "开始传输到“\(photoSelection.albumName)”"
        }
        if let fileSelection {
            return "开始传输到“\(fileSelection.displayName)”"
        }
        return "请先选择保存位置"
    }

    private func restoreCurrentSelection() {
        guard !restored else { return }
        restored = true
        switch model.settings.destination {
        case .photoLibrary(let destination):
            let access = PhotoLibraryService.Access.current
            if destination.albumIdentifier == nil ? access.canAdd : access.canBrowse {
                photoSelection = destination
            }
        case .files(let destination):
            if !destination.bookmark.isEmpty { fileSelection = destination }
        case nil:
            break
        }
    }

    private func confirmSelection() {
        guard !isConfirming, !creating, !needsIndex, !model.busy, !model.running, let target else { return }
        isConfirming = true
        Task {
            do {
                try await model.chooseDestination(target)
            } catch {
                failure = error.localizedDescription
                isConfirming = false
                return
            }
            dismiss()
            DispatchQueue.main.async {
                onConfirm()
            }
        }
    }
}

struct FileDestinationToolbarIcon: View {
    let isActive: Bool

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Image(systemName: isActive ? "folder.fill" : "folder")
                .font(.system(size: 18, weight: .semibold))

            Image(systemName: "icloud.fill")
                .font(.system(size: 8, weight: .bold))
                .padding(2)
                .background(Color(uiColor: .systemBackground), in: Circle())
                .offset(x: 3, y: 2)
        }
        .foregroundStyle(isActive ? Color.accentColor : Color.primary)
        .frame(width: 30, height: 30)
        .contentShape(Rectangle())
    }
}
