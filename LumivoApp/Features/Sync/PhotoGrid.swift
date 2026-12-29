import CameraCore
import UIKit

/// One section of square cells. Geometry is constant per row, so offscreen
/// frames and the pinch anchor can be resolved without building the whole grid.
final class PhotoGridLayout: UICollectionViewLayout {
    typealias Anchor = (index: IndexPath, fraction: CGFloat, screenY: CGFloat)
    private var columns: Int
    private var width: CGFloat = 0
    private var side: CGFloat = 1
    private let gap: CGFloat = 2
    private var pitch: CGFloat { side + gap }
    private var count: Int {
        guard let collectionView, collectionView.numberOfSections > 0 else { return 0 }
        return collectionView.numberOfItems(inSection: 0)
    }

    init(columns: Int) {
        self.columns = columns
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func measure(_ width: CGFloat) {
        self.width = width
        let scale = max(1, collectionView?.traitCollection.displayScale ?? 3)
        let available = width - CGFloat(columns + 1) * gap
        side = max(1, floor(available / CGFloat(columns) * scale) / scale)
    }

    func updateWidth(_ proposed: CGFloat) {
        guard proposed > 0, proposed != width else { return }
        measure(proposed)
        invalidateLayout()
    }

    override func prepare() {
        super.prepare()
        if let width = collectionView?.bounds.width, width > 0, self.width != width { measure(width) }
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        newBounds.width != width
    }

    override var collectionViewContentSize: CGSize {
        CGSize(width: width, height: CGFloat((count + columns - 1) / columns) * pitch + gap)
    }

    private func frame(_ index: Int) -> CGRect {
        let x = (width - CGFloat(columns) * pitch + gap) / 2 + CGFloat(index % columns) * pitch
        return CGRect(x: x, y: gap + CGFloat(index / columns) * pitch, width: side, height: side)
    }

    private func attributes(_ index: Int) -> UICollectionViewLayoutAttributes {
        let attr = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: index, section: 0))
        attr.frame = frame(index)
        return attr
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.section == 0, indexPath.item < count else { return nil }
        return attributes(indexPath.item)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        let total = count
        guard total > 0, width > 0, !rect.isEmpty else { return [] }
        let rows = CGFloat((total + columns - 1) / columns)
        let start = Int(max(0, min(rows, floor((rect.minY - gap) / pitch)))) * columns
        let end = min(total, Int(max(0, min(rows, ceil((rect.maxY - gap) / pitch)))) * columns)
        guard end > start else { return [] }
        var result: [UICollectionViewLayoutAttributes] = []
        result.reserveCapacity(end - start)
        for index in start..<end where frame(index).intersects(rect) { result.append(attributes(index)) }
        return result
    }

    /// Update the offset and geometry together. Animate transforms on intersecting
    /// cells only, with no intermediate changes to bounds or thumbnail sizes.
    func reflow(to columns: Int, anchor: Anchor?, completion: @escaping () -> Void) {
        guard let grid = collectionView, grid.bounds.width > 0 else { completion(); return }
        let animate = !UIAccessibility.isReduceMotionEnabled && grid.window != nil
        let oldSide = side
        var centers: [IndexPath: CGPoint] = [:]
        if animate {
            for path in grid.indexPathsForVisibleItems {
                let rect = frame(path.item)
                centers[path] = CGPoint(x: rect.midX, y: rect.midY - grid.contentOffset.y)
            }
        }
        self.columns = columns
        measure(grid.bounds.width)
        let context = UICollectionViewLayoutInvalidationContext()
        if let anchor, anchor.index.item < count {
            let top = -grid.adjustedContentInset.top
            let bottom = collectionViewContentSize.height - grid.bounds.height + grid.adjustedContentInset.bottom
            let wanted = frame(anchor.index.item).minY + side * anchor.fraction - anchor.screenY
            context.contentOffsetAdjustment.y = max(top, min(bottom, wanted)) - grid.contentOffset.y
        }
        UIView.performWithoutAnimation {
            invalidateLayout(with: context)
            grid.layoutIfNeeded()
        }
        guard animate else { completion(); return }
        let ratio = oldSide / side
        let moving = grid.visibleCells
        for cell in moving {
            guard let path = grid.indexPath(for: cell), let center = centers[path] else {
                cell.alpha = 0
                continue
            }
            let dx = center.x - cell.center.x
            let dy = center.y - (cell.center.y - grid.contentOffset.y)
            cell.transform = CGAffineTransform(translationX: dx, y: dy).scaledBy(x: ratio, y: ratio)
        }
        UIView.animate(withDuration: 0.21, delay: 0, options: [.allowUserInteraction, .curveEaseOut]) {
            for cell in moving {
                cell.transform = .identity
                cell.alpha = 1
            }
        } completion: { _ in completion() }
    }
}

extension PhotoPickerController: UICollectionViewDataSource, UICollectionViewDelegate, UICollectionViewDataSourcePrefetching {
    func configureGrid() {
        view.backgroundColor = .systemBackground
        grid.backgroundColor = .systemBackground
        grid.accessibilityIdentifier = "selection.grid"
        grid.alwaysBounceVertical = true
        grid.allowsMultipleSelection = true
        grid.allowsMultipleSelectionDuringEditing = true
        grid.register(PhotoGridCell.self, forCellWithReuseIdentifier: PhotoGridCell.reuse)
        grid.dataSource = self
        grid.delegate = self
        grid.prefetchDataSource = self
        // Both pinch contacts must land in the grid, including near the bars.
        // Content insets alone would leave the hit area behind the toolbar.
        let safe = view.safeAreaLayoutGuide
        grid.contentInsetAdjustmentBehavior = .never
        grid.frame = safe.layoutFrame
        grid.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            grid.topAnchor.constraint(equalTo: safe.topAnchor),
            grid.bottomAnchor.constraint(equalTo: safe.bottomAnchor)
        ])
        empty.numberOfLines = 0
        empty.textAlignment = .center
        empty.font = .preferredFont(forTextStyle: .body)
        empty.textColor = .secondaryLabel
        grid.backgroundView = empty
        gestures.install()
    }

    func updateGrid(_ files: [MediaItem]) {
        let oldCount = items.count
        let prefixMatches = files.count >= oldCount && zip(items, files).allSatisfy {
            $0.id == $1.id && $0.synced == $1.synced
        }
        if prefixMatches && files.count == oldCount { return }
        // Appending a page keeps every existing index and the pinch anchor valid.
        if !prefixMatches { gestures.cancel() }
        cancelPrefetch()
        let first = grid.indexPathsForVisibleItems.min()
        let restore = first.flatMap { items.indices.contains($0.item) ? items[$0.item].id : nil }
        items = files
        if prefixMatches && oldCount > 0 {
            let inserted = (oldCount..<items.count).map { IndexPath(item: $0, section: 0) }
            for path in inserted { positions[items[path.item].id] = path.item }
            UIView.performWithoutAnimation { grid.insertItems(at: inserted) }
        } else {
            positions = Dictionary(uniqueKeysWithValues: items.indices.map { (items[$0].id, $0) })
            grid.reloadData()
            grid.layoutIfNeeded()
            if let restore, let index = positions[restore] {
                grid.scrollToItem(at: IndexPath(item: index, section: 0), at: .top, animated: false)
            } else {
                grid.setContentOffset(CGPoint(x: 0, y: -grid.adjustedContentInset.top), animated: false)
            }
        }
        syncSystemSelection()
    }

    func syncSystemSelection() {
        let wanted = Set(selected.compactMap { positions[$0].map { IndexPath(item: $0, section: 0) } })
        let current = Set(grid.indexPathsForSelectedItems ?? [])
        for path in current.subtracting(wanted) { grid.deselectItem(at: path, animated: false) }
        for path in wanted.subtracting(current) { grid.selectItem(at: path, animated: false, scrollPosition: []) }
    }

    func updateVisibleSelection() {
        for case let cell as PhotoGridCell in grid.visibleCells {
            guard let id = cell.itemID else { continue }
            cell.update(marked: selected.contains(id), selecting: selecting)
        }
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { items.count }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let item = items[indexPath.item]
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: PhotoGridCell.reuse, for: indexPath)
        guard let cell = cell as? PhotoGridCell else { return cell }
        cell.configure(item, fixture: model.session?.id == "fixture-v1", mark: { [weak self] in
            self?.toggle(item)
        }, open: { [weak self] in self?.openPreview(id: item.id) })
        cell.update(marked: selected.contains(item.id), selecting: selecting)
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell,
                        forItemAt indexPath: IndexPath) {
        guard let photo = cell as? PhotoGridCell, items.indices.contains(indexPath.item) else { return }
        let file = items[indexPath.item]
        photo.update(marked: selected.contains(file.id), selecting: selecting)
        guard !gridSuspended, let images = PickerImages(model) else { return }
        photo.load(file, images: images)
    }

    func resumeVisibleImages() {
        guard let images = PickerImages(model) else { return }
        for case let cell as PhotoGridCell in grid.visibleCells {
            guard let id = cell.itemID, let i = positions[id] else { continue }
            cell.load(items[i], images: images)
        }
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell,
                        forItemAt indexPath: IndexPath) {
        (cell as? PhotoGridCell)?.releaseImage()
    }

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard !gridSuspended, let images = PickerImages(model), !gestures.isTracking else { return }
        // Speculation can warm the disk cache but must never queue camera work.
        for path in indexPaths.prefix(max(0, columns - prefetch.count)) {
            guard items.indices.contains(path.item), prefetch[path] == nil else { continue }
            let asset = items[path.item].asset
            prefetch[path] = Task(priority: .utility) { [weak self] in
                _ = await images.image(asset, cachedOnly: true)
                if !Task.isCancelled { self?.prefetch.removeValue(forKey: path) }
            }
        }
    }

    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        for path in indexPaths { prefetch.removeValue(forKey: path)?.cancel() }
    }

    func cancelPrefetch() {
        for task in prefetch.values { task.cancel() }
        prefetch.removeAll(keepingCapacity: true)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if scrollView.isDragging || scrollView.isDecelerating { loadNearEnd() }
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        guard items.indices.contains(indexPath.item), !gestures.isTracking else { return false }
        if selecting { return true }
        openPreview(id: items[indexPath.item].id)
        return false
    }

    func collectionView(_ collectionView: UICollectionView, shouldDeselectItemAt indexPath: IndexPath) -> Bool {
        self.collectionView(collectionView, shouldSelectItemAt: indexPath)
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard items.indices.contains(indexPath.item) else { return }
        selected.insert(items[indexPath.item].id)
        updateControls()
    }

    func collectionView(_ collectionView: UICollectionView, didDeselectItemAt indexPath: IndexPath) {
        guard items.indices.contains(indexPath.item) else { return }
        selected.remove(items[indexPath.item].id)
        updateControls()
    }

    func collectionView(_ collectionView: UICollectionView,
                        shouldBeginMultipleSelectionInteractionAt indexPath: IndexPath) -> Bool {
        selecting && !gestures.isTracking
    }

    func collectionViewDidEndMultipleSelectionInteraction(_ collectionView: UICollectionView) {
        collectionView.isEditing = false
        collectionView.allowsMultipleSelection = true
        syncSystemSelection()
        updateControls()
    }

    func openPreview(id: String) {
        guard !gridSuspended, presentedViewController == nil,
              let index = positions[id], let images = PickerImages(model) else { return }
        gridSuspended = true
        cancelPrefetch()
        for case let cell as PhotoGridCell in grid.visibleCells { cell.pauseLoading() }
        let viewer = PhotoPreview(owner: self, index: index, images: images)
        preview = viewer
        viewer.modalPresentationStyle = .fullScreen
        if !UIAccessibility.isReduceMotionEnabled {
            let options = UIViewController.Transition.ZoomOptions()
            options.interactiveDismissShouldBegin = { [weak viewer] context in
                let velocity = context.velocity
                return velocity.dy > abs(velocity.dx) && viewer?.allowsDismissal == true
            }
            viewer.preferredTransition = .zoom(options: options) { [weak self, weak viewer] _ in
                guard let self, let id = viewer?.currentID, let i = positions[id] else { return nil }
                return (grid.cellForItem(at: IndexPath(item: i, section: 0)) as? PhotoGridCell)?.photo
            }
        }
        present(viewer, animated: true)
    }
}
