import SwiftUI

struct DeviceBrowserView: View {
    @Environment(Library.self) private var model
    @State private var atGalleryRoot = false
    @State private var showPhotoSelection = false
    @State private var showDownloadOptions = false
    @State private var showCustomDate = false
    @State private var pendingDownload: DownloadRequest?
    @State private var preparingDestination = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                if model.galleryIssue != nil || (model.labFolder == nil && model.next != nil) {
                    GalleryPaging()
                }
                SourceBrowserView(atGalleryRoot: $atGalleryRoot) { showPhotoSelection = true }
                    .disabled(model.busy || model.running)
                    .padding()
                    .padding(.bottom, 90)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            if !atGalleryRoot { downloadBar }
        }
        .navigationTitle(model.session?.model ?? "设备文件")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if model.labFolder != nil && model.galleryIssue == nil {
                model.bluetooth.trace("camera.gallery.display count=\(model.assets.count)")
            }
        }
        .sheet(isPresented: $showPhotoSelection) {
            PhotoSelectionView {
                presentDestination(for: .selected, delay: 0.15)
            }
        }
        .sheet(item: $pendingDownload, onDismiss: {
            if preparingDestination { model.cancelDownloadIndex() }
            preparingDestination = false
        }) { request in
            DestinationView(request: request) { model.sync(request) }
        }
        .onChange(of: showDownloadOptions) { _, shown in
            if !shown && !preparingDestination { model.cancelDownloadIndex() }
        }
        .onDisappear { if !preparingDestination { model.cancelDownloadIndex() } }
        .sheet(isPresented: $showCustomDate) {
            DownloadDateView(countForDate: model.downloadCount) { date in
                presentDestination(for: .since(date), delay: 0.35)
            }
        }
    }

    private var downloadBar: some View {
        VStack(spacing: 8) {
            if let progress = model.progress {
                ProgressView(value: progress.fraction)
                Text("下载中 \(progress.completed)/\(progress.total) · 成功 \(progress.succeeded) · 失败 \(progress.failed)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(progressDescription(progress))
                    .font(.caption2).foregroundStyle(.secondary)
                Text(progress.phase).font(.caption2).foregroundStyle(.secondary)
            } else if model.pendingTransferCount > 0 {
                Button("继续上次未完成的传输（\(model.pendingTransferCount) 个）") {
                    Task { await model.resumePendingTransfer() }
                }
                .font(.subheadline)
                .disabled(model.busy)
                .accessibilityIdentifier("resume")
            }
            Button {
                if model.progress != nil {
                    model.cancelSync()
                } else {
                    model.bluetooth.trace("camera.gallery.options loaded=\(model.assets.count) total=\(model.galleryTotal ?? 0)")
                    showDownloadOptions = true
                }
            } label: {
                Label(
                    model.progress == nil ? "下载" : (model.isCancellingSync ? "正在取消…" : "取消传输"),
                    systemImage: model.progress == nil ? "arrow.down.circle.fill" : "xmark.circle.fill"
                )
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(model.progress == nil ? Color.accentColor : .red)
            .disabled(model.session == nil || model.isCancellingSync || (model.busy && !model.isPreparingDownloadIndex) || (model.galleryIssue != nil && model.assets.isEmpty))
            .accessibilityIdentifier(model.progress == nil ? "download" : "pause")
            .popover(
                isPresented: $showDownloadOptions,
                attachmentAnchor: .rect(.bounds),
                arrowEdge: .bottom
            ) {
                DownloadScopePopover(
                    selectSelected: { presentDestination(for: .selected) },
                    selectNew: { presentDestination(for: .new) },
                    selectAll: { presentDestination(for: .all) },
                    selectSince: { presentDestination(for: .since($0)) },
                    selectCustomDate: {
                        showDownloadOptions = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                            showCustomDate = true
                        }
                    },
                    modifySelection: {
                        showDownloadOptions = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                            showPhotoSelection = true
                        }
                    }
                )
                .presentationCompactAdaptation(.popover)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    private func progressDescription(_ progress: SyncProgress) -> String {
        let done = ByteCountFormatter.string(fromByteCount: progress.transferredBytes, countStyle: .file)
        let total = progress.totalBytes > 0 ? ByteCountFormatter.string(fromByteCount: progress.totalBytes, countStyle: .file) : "大小未知"
        var text = "\(done) / \(total)"
        if progress.bytesPerSecond > 0 {
            text += " · " + ByteCountFormatter.string(fromByteCount: Int64(progress.bytesPerSecond), countStyle: .file) + "/秒"
        }
        if let seconds = progress.remainingSeconds, seconds >= 1 {
            text += " · 复制预计剩余 \(Int(ceil(seconds / 60))) 分钟"
        }
        return text
    }

    private func presentDestination(for request: DownloadRequest, delay: Double = 0.2) {
        // Keep the same index task alive across the popover-to-sheet transition.
        // Dismissing the destination cancels it, without discarding committed pages.
        preparingDestination = request.needsCompleteDirectory && !model.hasCompleteDownloadIndex
        showDownloadOptions = false
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            pendingDownload = request
        }
    }
}

private struct DownloadScopePopover: View {
    @Environment(Library.self) private var model
    @State private var showsTimeRanges = false
    @State private var showsFormatFilters = false
    let selectSelected: () -> Void
    let selectNew: () -> Void
    let selectAll: () -> Void
    let selectSince: (Date) -> Void
    let selectCustomDate: () -> Void
    let modifySelection: () -> Void

    private var canChooseDestination: Bool {
        if model.hasCompleteDownloadIndex { return model.downloadScopeCount > 0 }
        // An independently verified Lab folder already has an exact row count.
        // RAW pairs, format filters and receipts still need live metadata.
        return model.labFolder?.number != nil && (model.galleryTotal ?? 0) > 0
            && model.downloadFormatFilter == .all && model.galleryIssue == nil
            && model.isPreparingDownloadIndex
    }

    // Never pass a partial or predicted count to the transfer planner.
    private var newCountHint: String? {
        guard !model.hasCompleteDownloadIndex, model.labFolder?.number != nil,
              model.galleryIssue == nil else { return nil }
        let preview = model.indexPreview
        let count = model.downloadFormatFilter.count(in: preview?.counts ?? model.downloadCounts, onlyNew: true)
        return preview?.estimated == true ? "约 \(count) 个" : "已核对 \(count) 个"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("下载哪些照片和视频？")
                .font(.headline)
            Text(model.labFolder == nil ? "范围：\(model.currentFolderName)及其子目录" : model.scopeDescription)
                .font(.caption)
                .foregroundStyle(.secondary)

            if model.isPreparingDownloadIndex {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(model.galleryTotal.map { "正在统计 \(model.assets.count) / \($0) 项" } ?? "正在统计当前目录…")
                        .accessibilityIdentifier("index.progress")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("取消扫描") { model.cancelDownloadIndex() }.font(.caption).accessibilityIdentifier("index.pause")
                }
                .padding(.vertical, 4)
            }

            if !model.isPreparingDownloadIndex && !model.hasCompleteDownloadIndex {
                Button("重新统计当前目录") { Task { await model.prepareDownloadIndex() } }
                    .accessibilityIdentifier("index.resume")
                    .font(.subheadline)
            }

            VStack(spacing: 10) {
                scopeButton("已选媒体", count: model.selection.count, systemImage: "checkmark.circle", disabled: model.selection.isEmpty, action: selectSelected)
                scopeButton("新增媒体", count: model.hasCompleteDownloadIndex ? model.downloadScopeNewCount : nil,
                            hint: newCountHint, systemImage: "sparkles.rectangle.stack",
                            disabled: !canChooseDestination, action: selectNew)
                scopeButton(model.pageOnly ? "本页媒体" : "全部媒体",
                            count: model.hasCompleteDownloadIndex ? model.downloadScopeCount :
                                (model.downloadFormatFilter == .all && model.labFolder != nil ? model.galleryTotal : nil),
                            unit: model.hasCompleteDownloadIndex ? "个" : "项", systemImage: "photo.stack", disabled: !canChooseDestination, action: selectAll)
            }

            if let destination = model.settings.destination {
                Text("新增数量按“\(destination.displayName)”统计，选择其他保存位置后会重新计算。")
                    .font(.caption2).foregroundStyle(.secondary)
            }

            Divider()
            DisclosureGroup(isExpanded: formatExpansion) {
                VStack(spacing: 6) {
                    ForEach(MediaFormatFilter.allCases) { filter in
                        formatButton(filter)
                    }
                }
                .padding(.top, 8)
            } label: {
                HStack {
                    Label("按格式", systemImage: "line.3.horizontal.decrease.circle")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(model.downloadFormatFilter.title)
                        .font(.subheadline)
                        .foregroundStyle(model.downloadFormatFilter == .all ? Color.secondary : Color.accentColor)
                }
                .frame(minHeight: 44)
            }

            Divider()
            DisclosureGroup(isExpanded: timeRangeExpansion) {
                VStack(spacing: 6) {
                    timeButton("今天（00:00 至现在）", since: Calendar.current.startOfDay(for: Date()))
                    timeButton("最近 24 小时", since: date(daysAgo: 1))
                    timeButton("最近 7 天", since: date(daysAgo: 7))
                    timeButton("最近 30 天", since: date(daysAgo: 30))

                    Button(action: selectCustomDate) {
                        Label("指定开始日期…", systemImage: "calendar")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.hasCompleteDownloadIndex)
                }
                .padding(.top, 8)
            } label: {
                Label("按时间段", systemImage: "calendar.badge.clock")
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44)
            }

            Divider()
            Button(action: modifySelection) {
                Label("修改已选媒体", systemImage: "checklist")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("scope.edit")
        }
        .padding(16)
        .frame(minWidth: 300, idealWidth: 330, maxWidth: 360)
        .onAppear { model.bluetooth.trace("camera.gallery.options.visible") }
        .task { await model.prepareDownloadIndex() }
    }

    private func scopeButton(
        _ title: String,
        count: Int?,
        unit: String = "个",
        hint: String? = nil,
        systemImage: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack {
                Label(title, systemImage: systemImage)
                Spacer()
                Text(count.map { "\($0) \(unit)" } ?? hint ?? "—").foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 50)
            .contentShape(Rectangle())
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityIdentifier("scope." + systemImage)
        .accessibilityValue(count.map(String.init) ?? hint ?? "")
    }

    // 两个展开区互斥，避免弹窗同时展开后超出屏幕高度。
    private var formatExpansion: Binding<Bool> {
        Binding(
            get: { showsFormatFilters },
            set: {
                showsFormatFilters = $0
                if $0 { showsTimeRanges = false }
            }
        )
    }

    private var timeRangeExpansion: Binding<Bool> {
        Binding(
            get: { showsTimeRanges },
            set: {
                showsTimeRanges = $0
                if $0 { showsFormatFilters = false }
            }
        )
    }

    private func formatButton(_ filter: MediaFormatFilter) -> some View {
        let count = model.hasCompleteDownloadIndex ? filter.count(in: model.downloadCounts) : nil
        let isSelected = model.downloadFormatFilter == filter
        return Button {
            model.downloadFormatFilter = filter
        } label: {
            HStack {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                Text(filter.title)
                Spacer()
                Text(count.map { "\($0) 个" } ?? "—").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func timeButton(_ title: String, since date: Date) -> some View {
        let count = model.hasCompleteDownloadIndex ? model.downloadCount(since: date) : nil
        return Button { selectSince(date) } label: {
            HStack {
                Text(title)
                Spacer()
                Text(count.map { "\($0) 个" } ?? "—").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!model.hasCompleteDownloadIndex || !model.hasDownloadEligible(since: date))
    }

    private func date(daysAgo: Int) -> Date {
        Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date()) ?? .distantPast
    }
}

private struct DownloadDateView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var date = Date()
    let countForDate: (Date) -> Int
    let onSelect: (Date) -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                DatePicker("开始日期", selection: $date, in: ...Date(), displayedComponents: .date)
                    .datePickerStyle(.graphical)
                LabeledContent("符合条件", value: "\(countForDate(Calendar.current.startOfDay(for: date))) 个媒体文件")
                    .font(.headline)
                    .padding(.horizontal)
            }
            .padding()
                .navigationTitle("按时间段下载")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("下一步") {
                            let start = Calendar.current.startOfDay(for: date)
                            dismiss()
                            onSelect(start)
                        }
                    }
                }
        }
        .presentationDetents([.medium])
    }
}
