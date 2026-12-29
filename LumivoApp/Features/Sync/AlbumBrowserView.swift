import SwiftUI

struct AlbumBrowserLevel: View {
    @Environment(Library.self) private var model
    let folderID: String?
    let path: [String]
    @Binding var selection: PhotoDestination?
    @Binding var fileSelection: FileDestination?
    @Binding var creating: Bool
    let chooseFileFolder: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var access = PhotoLibraryService.Access.current
    @State private var failure: String?
    @State private var collections: [PhotoCollectionNode] = []
    @State private var isLoading = true
    @State private var showCreateDialog = false
    @State private var showNamePrompt = false
    @State private var createKind: PhotoCollectionKind = .album
    @State private var newName = ""

    var body: some View {
        List {
            if access.canOfferLibrary && (folderID == nil || !access.canBrowse) {
                Button {
                    fileSelection = nil
                    selection = PhotoDestination(albumIdentifier: nil, albumName: "照片图库")
                } label: {
                    HStack {
                        Label("保存到照片图库", systemImage: "photo.on.rectangle")
                        Spacer()
                        if selection != nil && selection?.albumIdentifier == nil {
                            Image(systemName: "checkmark").fontWeight(.semibold)
                        }
                    }
                }
                .accessibilityIdentifier("destination.library")
            }
            if !access.canBrowse {
                Section("选择保存相册") {
                    Text(access.explanation).font(.subheadline).foregroundStyle(.secondary)
                        .accessibilityIdentifier("photos.explanation")
                    if access.canRequestAlbums {
                        Button("允许访问相册") {
                            Task {
                                await model.photoLibrary.requestAlbums()
                                await reload()
                            }
                        }.accessibilityIdentifier("photos.request")
                    } else if !access.isRestricted {
                        Button("前往设置") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }.accessibilityIdentifier("photos.settings")
                    }
                    Button(action: chooseFileFolder) {
                        Label("保存到“文件”或 iCloud Drive", systemImage: "folder")
                    }.accessibilityIdentifier("photos.files")
                }
            } else if let failure {
                Text(failure).foregroundStyle(.secondary)
                Button("重新读取相册") { Task { await reload() } }
            } else if isLoading {
                HStack { Spacer(); ProgressView("正在读取相册…"); Spacer() }
            } else if collections.isEmpty {
                ContentUnavailableView(
                    "这一层是空的",
                    systemImage: "rectangle.stack",
                    description: Text("点击右上角加号新建相册或文件夹。")
                )
            } else {
                ForEach(collections) { node in
                    if node.kind == .folder {
                        NavigationLink {
                            AlbumBrowserLevel(
                                folderID: node.id,
                                path: path + [node.title],
                                selection: $selection,
                                fileSelection: $fileSelection,
                                creating: $creating,
                                chooseFileFolder: chooseFileFolder
                            )
                        } label: {
                            collectionRow(node)
                        }
                    } else {
                        Button { selectAlbum(node) } label: { collectionRow(node) }
                            .buttonStyle(.plain)
                    }
                }
            }
        }
        .navigationTitle(path.last ?? "选择保存相册")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button {
                        fileSelection = nil
                    } label: {
                        Label("保存到照片相册", systemImage: "photo.on.rectangle")
                    }.accessibilityIdentifier("destination.photos")

                    Button(action: chooseFileFolder) {
                        Label("选择“文件”或 iCloud Drive", systemImage: "folder")
                    }.accessibilityIdentifier("destination.files")
                } label: {
                    FileDestinationToolbarIcon(isActive: fileSelection != nil)
                }
                .accessibilityLabel("切换保存位置")
                .accessibilityIdentifier("destination.switch")
                .accessibilityValue(fileSelection == nil ? "照片相册" : "文件或 iCloud Drive")

                if access.canBrowse {
                    Button { showCreateDialog = true } label: { Image(systemName: "plus") }
                        .accessibilityLabel("新建相册或文件夹")
                        .accessibilityIdentifier("collection.add")
                }
            }
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await reload() }
        }
        .confirmationDialog("在“\(path.last ?? "照片")”中新建", isPresented: $showCreateDialog) {
            Button("新建相册") { beginCreating(.album) }.accessibilityIdentifier("collection.album")
            Button("新建文件夹") { beginCreating(.folder) }.accessibilityIdentifier("collection.folder")
            Button("取消", role: .cancel) {}
        }
        .alert(createKind == .album ? "新建相册" : "新建文件夹", isPresented: $showNamePrompt) {
            TextField(createKind == .album ? "相册名称" : "文件夹名称", text: $newName)
            Button("取消", role: .cancel) {}
            Button("创建") {
                guard !creating else { return }
                creating = true
                Task { await createCollection() }
            }
                .accessibilityIdentifier("collection.create")
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("将创建在当前层级：\((path.isEmpty ? ["照片"] : path).joined(separator: " / "))")
        }
    }

    private func collectionRow(_ node: PhotoCollectionNode) -> some View {
        HStack(spacing: 13) {
            Image(systemName: node.kind == .folder ? "folder.fill" : "rectangle.stack.fill")
                .font(.title2)
                .foregroundStyle(node.kind == .folder ? .orange : .blue)
                .frame(width: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(node.title).foregroundStyle(.primary)
                Text(node.kind == .folder ? "\(node.childCount) 个项目 · 文件夹" : "\(node.childCount) 个项目 · 相册")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if node.kind == .album, selection?.albumIdentifier == node.id {
                Image(systemName: "checkmark").font(.headline).foregroundStyle(.blue)
            }
        }
        .padding(.vertical, 4)
    }

    private func selectAlbum(_ album: PhotoCollectionNode) {
        fileSelection = nil
        selection = PhotoDestination(
            albumIdentifier: album.id,
            albumName: album.title,
            folderName: path.last,
            folderIdentifier: folderID,
            folderPath: path
        )
    }

    private func beginCreating(_ kind: PhotoCollectionKind) {
        createKind = kind
        newName = ""
        showNamePrompt = true
    }

    private func reload() async {
        failure = nil
        access = .current
        if !access.canBrowse {
            collections = []
            if selection?.albumIdentifier != nil || !access.canOfferLibrary { selection = nil }
            isLoading = false
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let result = try await model.photoCollections(inFolder: folderID)
            guard !Task.isCancelled, PhotoLibraryService.Access.current.canBrowse else { return }
            collections = result
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    private func createCollection() async {
        defer { creating = false }
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            if createKind == .album {
                let album = try await model.createPhotoAlbum(named: name, inFolder: folderID)
                selectAlbum(album)
                await reload()
            } else {
                _ = try await model.createPhotoFolder(named: name, inFolder: folderID)
                await reload()
            }
        } catch {
            failure = error.localizedDescription
        }
    }
}
