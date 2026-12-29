import CameraCore
import SwiftUI
import UIKit

/// SwiftUI owns the sheet. The picker keeps a private selection until confirmation,
/// including when iOS dismisses the sheet by dragging it down.
struct PhotoSelectionView: UIViewControllerRepresentable {
    @Environment(Library.self) private var model
    @Environment(\.dismiss) private var dismiss
    var onConfirm: (() -> Void)? = nil

    func makeUIViewController(context: Context) -> UINavigationController {
        let picker = PhotoPickerController(model: model)
        let navigation = UINavigationController(rootViewController: picker)
        navigation.setToolbarHidden(false, animated: false)
        return navigation
    }

    func updateUIViewController(_ navigation: UINavigationController, context: Context) {
        guard let picker = navigation.viewControllers.first as? PhotoPickerController else { return }
        picker.finish = { [dismiss, onConfirm] confirmed in
            dismiss()
            if confirmed { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { onConfirm?() } }
        }
        picker.synchronize()
    }

    static func dismantleUIViewController(_ navigation: UINavigationController, coordinator: ()) {
        (navigation.viewControllers.first as? PhotoPickerController)?.stop()
    }
}

@MainActor final class PhotoPickerController: UIViewController {
    let model: Library
    let scope: String?
    var finish: ((Bool) -> Void)?
    var selected: Set<String>
    var selecting: Bool
    var items: [MediaItem] = []
    var positions: [String: Int] = [:]
    var columns: Int
    static let densities = [2, 3, 4, 5, 6, 8]
    var format: MediaFormatFilter = .all
    private var loadingPage = false
    private var selectAllTask: Task<Void, Never>?
    private var stopped = false
    private var requestedAt: String?
    var prefetch: [IndexPath: Task<Void, Never>] = [:]
    weak var preview: PhotoPreview?
    var gridSuspended = false
    lazy var grid = UICollectionView(frame: .zero, collectionViewLayout: PhotoGridLayout(columns: columns))
    lazy var gestures = PhotoSelectionGestures(self)
    let empty = UILabel()
    private let headline = UILabel(), detail = UILabel()
    private let selectMode = UIBarButtonItem(), choose = UIBarButtonItem()
    private let options = UIBarButtonItem(), all = UIBarButtonItem(), status = UIBarButtonItem()

    init(model: Library) {
        self.model = model
        scope = model.session?.scope
        selected = model.selection
        selecting = !selected.isEmpty
        let stored = UserDefaults.standard.integer(forKey: "photoGridColumnCount")
        columns = Self.densities.contains(stored) ? stored : 5
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        configureGrid()
        let cancel = UIBarButtonItem(title: "取消", style: .plain, target: self, action: #selector(cancelTapped))
        cancel.accessibilityIdentifier = "selection.cancel"
        navigationItem.leftBarButtonItem = cancel
        selectMode.target = self
        selectMode.action = #selector(modeTapped)
        selectMode.accessibilityIdentifier = "selection.mode"
        options.image = UIImage(systemName: "ellipsis.circle")
        options.accessibilityIdentifier = "selection.options"
        navigationItem.rightBarButtonItems = [options, selectMode]

        headline.font = .preferredFont(forTextStyle: .headline)
        detail.font = .preferredFont(forTextStyle: .caption1)
        detail.textColor = .secondaryLabel
        for label in [headline, detail] {
            label.textAlignment = .center
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.73
            label.adjustsFontForContentSizeCategory = true
        }
        let stack = UIStackView(arrangedSubviews: [headline, detail])
        stack.axis = .vertical
        navigationItem.titleView = stack
        all.target = self
        all.action = #selector(allTapped)
        all.accessibilityIdentifier = "selection.all"
        status.target = self
        status.action = #selector(moreTapped)
        status.accessibilityIdentifier = "selection.more"
        choose.title = "下一步"
        choose.style = .done
        choose.target = self
        choose.action = #selector(confirmTapped)
        choose.accessibilityIdentifier = "choose"
        toolbarItems = [all, .flexibleSpace(), status, .flexibleSpace(), choose]
        synchronize()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let layout = grid.collectionViewLayout as? PhotoGridLayout { layout.updateWidth(grid.bounds.width) }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !stopped else { return }
        gestures.attachPinchSurface()
        if gridSuspended {
            gridSuspended = false
            preview = nil
            resumeVisibleImages()
        }
        loadNearEnd()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        cancelPrefetch()
    }

    func synchronize() {
        guard isViewLoaded, !stopped else { return }
        guard scope == model.session?.scope else {
            stop()
            finish?(false)
            return
        }
        let visible = model.visibleItems
        let files = format == .all ? visible : visible.filter(format.matches)
        updateGrid(files)
        rebuildMenu()
        updateControls()
        preview?.catalogChanged()
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        gridSuspended = true
        gestures.cancel()
        cancelPrefetch()
        if selectAllTask != nil { model.cancelDownloadIndex() }
        selectAllTask?.cancel()
        for case let cell as PhotoGridCell in grid.visibleCells { cell.releaseImage() }
    }

    @objc private func cancelTapped() { stop(); finish?(false) }

    @objc private func confirmTapped() {
        guard !stopped, scope == model.session?.scope, !model.busy, !model.running,
              selectAllTask == nil, !selected.isEmpty else { return }
        model.selection = selected
        stop()
        finish?(true)
    }

    @objc private func modeTapped() {
        gestures.cancel()
        selecting.toggle()
        updateControls()
    }

    func toggle(_ item: MediaItem) {
        if !selected.insert(item.id).inserted { selected.remove(item.id) }
        selecting = true
        syncSystemSelection()
        updateControls()
    }

    func updateSweepCount() {
        guard !stopped else { return }
        let title = selected.isEmpty ? "选择项目" : "已选 \(selected.count) 个"
        guard headline.text != title else { return }
        headline.text = title
        navigationItem.titleView?.sizeToFit()
    }

    func updateControls() {
        guard !stopped else { return }
        headline.text = selected.isEmpty ? (selecting ? "选择项目" : "照片与视频") : "已选 \(selected.count) 个"
        let count = items.count
        let countText = model.hasCompleteDownloadIndex ? "共 \(count) 个" : "已加载 \(count) 个"
        detail.text = format == .all ? "\(countText) · 新增 \(model.newItemCount) 个" : "\(format.title) · \(countText)"
        navigationItem.titleView?.sizeToFit()
        selectMode.title = selecting ? "完成" : "选择"
        selectMode.accessibilityHint = selecting ? "切换为点按预览，保留勾选" : "点按或滑动连续选择"
        choose.isEnabled = !selected.isEmpty && !model.busy && !model.running && selectAllTask == nil
        let scanning = selectAllTask != nil
        options.isEnabled = !scanning
        all.isEnabled = scanning || (!model.busy && (count > 0 || !model.hasCompleteDownloadIndex))
        let entire = model.hasCompleteDownloadIndex && count > 0 && selected.count >= count
            && items.allSatisfy { selected.contains($0.id) }
        all.title = scanning ? "取消扫描" : (entire ? "取消全选" : "全选")
        status.isEnabled = !model.busy && (model.next != nil || model.galleryIssue != nil)
        if model.galleryIssue != nil { status.title = "重新读取" }
        else if model.busy { status.title = scanning ? "统计中 \(model.assets.count)" : "加载中…" }
        else if model.next != nil { status.title = "加载更多" }
        else { status.title = nil }
        empty.isHidden = count > 0
        empty.text = model.galleryIssue ?? (model.busy ? "正在读取照片…" :
            model.hasCompleteDownloadIndex ? "没有符合条件的项目\n可在右上角调整筛选" : "当前没有匹配项目\n请加载更多或调整筛选")
        updateVisibleSelection()
    }

    @objc private func allTapped() {
        if let task = selectAllTask {
            task.cancel()
            model.cancelDownloadIndex()
            return
        }
        guard !model.busy else { return }
        selecting = true
        if model.hasCompleteDownloadIndex {
            let ids = Set(items.lazy.map(\.id))
            if ids.isSubset(of: selected) { selected.subtract(ids) } else { selected.formUnion(ids) }
            syncSystemSelection()
            updateControls()
        } else {
            selectAllTask = Task { [weak self, model] in
                await model.prepareDownloadIndex()
                guard let self, !stopped else { return }
                selectAllTask = nil
                synchronize()
                guard !Task.isCancelled, model.hasCompleteDownloadIndex else { return }
                selected.formUnion(items.lazy.map(\.id))
                syncSystemSelection()
                updateControls()
            }
            updateControls()
        }
    }

    @objc private func moreTapped() { loadNextPage() }

    func loadNearEnd(previewIndex: Int? = nil) {
        guard !stopped, model.labFolder?.number != nil, let token = model.next, requestedAt != token,
              !model.busy, !model.running, model.galleryIssue == nil, !loadingPage, selectAllTask == nil,
              !gestures.isTracking else { return }
        if let previewIndex {
            // A full-screen presentation removes the collection view from its window.
            guard preview?.viewIfLoaded?.window != nil, previewIndex >= items.count - 2 else { return }
        } else {
            guard !gridSuspended, grid.window != nil, grid.bounds.height > 0,
                  grid.contentOffset.y + grid.bounds.height >= grid.contentSize.height - 100 else { return }
        }
        requestedAt = token
        loadNextPage()
    }

    private func loadNextPage() {
        guard !loadingPage, !stopped, !model.busy, !model.running else { return }
        loadingPage = true
        // Once a page starts, Library must commit both the page and camera cursor
        // even if this sheet closes. Never start another page after dismissal.
        Task { [weak self, model] in
            guard self?.stopped == false else { return }
            await model.more()
            guard let self, !stopped else { return }
            loadingPage = false
            synchronize()
            // A page may contain only filtered-out photos. Keep a visible retry
            // action, and never page through a whole folder on an empty filter.
        }
    }

    func rebuildMenu() {
        let densities = Self.densities.map { value in
            UIAction(title: "每行 \(value) 张", state: value == columns ? .on : .off) { [weak self] _ in
                self?.gestures.setColumns(value)
            }
        }
        let formats = MediaFormatFilter.allCases.map { value in
            let count = value.count(in: model.directory.counts, onlyNew: !model.showPreviouslySynced)
            return UIAction(title: "\(value.title)（\(count)）", state: value == format ? .on : .off) { [weak self] _ in
                self?.format = value
                self?.synchronize()
            }
        }
        let synced = UIAction(title: "显示已同步", image: UIImage(systemName: "checkmark.circle"),
                              state: model.showPreviouslySynced ? .on : .off) { [weak self] _ in
            self?.model.showPreviouslySynced.toggle()
            self?.synchronize()
        }
        options.accessibilityLabel = "显示选项，每行 \(columns) 张"
        options.accessibilityValue = "\(columns)"
        options.menu = UIMenu(children: [
            UIMenu(title: "每行显示", image: UIImage(systemName: "square.grid.3x3"), children: densities),
            UIMenu(title: "媒体格式", image: UIImage(systemName: "line.3.horizontal.decrease.circle"), children: formats),
            synced
        ])
    }
}
