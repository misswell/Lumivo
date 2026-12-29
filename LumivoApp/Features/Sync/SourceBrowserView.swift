import CameraCore
import SwiftUI

struct SourceBrowserView: View {
    @Environment(Library.self) private var model
    @Binding var atGalleryRoot: Bool
    @AppStorage("sourceGridColumnCount") private var columnCount = 5
    let onOpenPhotos: () -> Void
    @State private var paused = false
    @State private var scanError: String?
    @Environment(\.scenePhase) private var scenePhase

    private var scanEnabled: Bool {
        atGalleryRoot && !model.busy && !paused && scenePhase == .active && model.labFolder?.complete == false
    }

    private var columns: [GridItem] {
        Array(
            repeating: GridItem(.flexible(minimum: 44), spacing: 8, alignment: .top),
            count: min(max(columnCount, 3), 6)
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if model.canNavigateBack || (model.labFolder != nil && !atGalleryRoot) {
                    Button {
                        if model.labFolder != nil {
                            model.selection = []
                            paused = false
                            scanError = nil
                            atGalleryRoot = true
                        } else {
                            Task { await model.navigateToParentFolder() }
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .frame(width: 32, height: 32)
                            .background(Color.blue.opacity(0.1), in: Circle())
                    }.accessibilityIdentifier("folder.parent")
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(atGalleryRoot ? model.session?.model ?? "设备" : model.currentFolderName).font(.title3.bold())
                    Text(atGalleryRoot ? "设备根目录" : model.currentFolderBreadcrumb)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Menu {
                    Picker("每行显示", selection: $columnCount) {
                        ForEach(3...6, id: \.self) { count in
                            Text("每行 \(count) 个").tag(count)
                        }
                    }
                } label: {
                    Label("\(columnCount) 列", systemImage: "square.grid.3x3")
                        .font(.subheadline.weight(.medium))
                }
                .accessibilityLabel("调整文件夹列数，当前每行 \(columnCount) 个")
                if model.busy { ProgressView() }
            }

            if atGalleryRoot, let folder = model.labFolder {
                HStack {
                    if !folder.complete && !paused { ProgressView().controlSize(.small) }
                    Text(folder.complete ? "共 \(folder.entries.count) 个文件夹" : "已找到 \(folder.entries.count) 个目录入口")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("folder.count")
                    Spacer()
                    if folder.reused {
                        Text("已缓存").foregroundStyle(.secondary)
                        Button("重新查找") {
                            scanError = nil
                            paused = false
                            Task { await model.refreshRootFolders() }
                        }.accessibilityIdentifier("folder.refresh")
                    } else if !folder.complete {
                        Button(paused ? (scanError == nil ? "继续查找" : "重试") : "暂停") {
                            scanError = nil
                            paused.toggle()
                        }.accessibilityIdentifier("folder.scan")
                    }
                }.font(.subheadline)
                if let scanError { Text(scanError).font(.caption).foregroundStyle(.secondary) }
            }

            LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
                if atGalleryRoot, let folder = model.labFolder {
                    ForEach(folder.entries) { entry in
                        let name = entry.number.map(String.init) ?? (entry == folder.active ? "当前页" : "第 \(entry.id) 项及之前")
                        folderButton(name) {
                            paused = true
                            Task {
                                if await model.switchLabFolder(to: entry) { atGalleryRoot = false }
                                else { paused = false }
                            }
                        }
                    }
                } else {
                    ForEach(model.folders) { folder in
                        folderButton(folder.name) { Task { await model.openFolder(folder) } }
                    }
                }

                if !atGalleryRoot && !model.media.isEmpty {
                    Button(action: onOpenPhotos) {
                        VStack(spacing: 6) {
                            Image(systemName: "photo.stack")
                                .font(.system(size: 29, weight: .regular))
                                .foregroundStyle(.blue)
                                .frame(height: 38)
                            Text("照片和视频 \(mediaCount)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity, minHeight: 30, maxHeight: 30, alignment: .top)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("gallery.open")
                    .accessibilityLabel("打开照片和视频，共 \(mediaCount) 项，已加载 \(model.media.count) 个原件")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
            .background(.background, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            if !atGalleryRoot && model.folders.isEmpty && model.media.isEmpty && !model.busy && model.galleryIssue == nil {
                ContentUnavailableView("空文件夹", systemImage: "folder", description: Text("这里没有子文件夹、照片或视频。"))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
            }
        }
        .task(id: scanEnabled) {
            guard scanEnabled else { return }
            do {
                try await model.discoverRootFolders()
            } catch {
                guard !Task.isCancelled, !(error is CancellationError), atGalleryRoot else { return }
                paused = true
                if case Fault.unsupported = error {
                    scanError = "部分编号无法识别，可打开已列出的目录或按页浏览。"
                } else {
                    scanError = "目录还没查完，已保留找到的文件夹。"
                }
            }
        }
    }

    private var mediaCount: Int {
        if model.labFolder != nil, !model.hasCompleteDownloadIndex, let total = model.galleryTotal { return total }
        return model.media.count
    }

    private func folderButton(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 32, weight: .regular)).foregroundStyle(.orange)
                    .frame(height: 38)
                Text(name)
                    .font(.caption2.weight(.medium)).foregroundStyle(.primary)
                    .multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, minHeight: 30, maxHeight: 30, alignment: .top)
            }
            .frame(maxWidth: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("打开文件夹 \(name)")
        .accessibilityIdentifier("folder.open")
    }
}
