import UIKit

/// One-finger horizontal sweep supplements UICollectionView's built-in
/// two-finger multi-selection. A normal vertical pan is left to UIScrollView.
@MainActor final class PhotoSelectionGestures: NSObject, UIGestureRecognizerDelegate {
    private weak var owner: PhotoPickerController?
    private let sweep = UIPanGestureRecognizer()
    private let pinch = UIPinchGestureRecognizer()
    private let hold = UILongPressGestureRecognizer()
    private var first: Int?
    private var previous: ClosedRange<Int>?
    private var original: Set<String> = []
    private var adding = true
    private var location: CGPoint = .zero
    private var link: CADisplayLink?
    private var initialColumns = 5
    private var beforePinch: Set<String>?
    private var animating = false
    private var queuedColumns: Int?
    private var focal: PhotoGridLayout.Anchor?
    var isTracking: Bool { first != nil || focal != nil || animating }

    init(_ owner: PhotoPickerController) { self.owner = owner }

    func install() {
        guard let grid = owner?.grid else { return }
        sweep.maximumNumberOfTouches = 1
        sweep.addTarget(self, action: #selector(drag(_:)))
        pinch.addTarget(self, action: #selector(zoom(_:)))
        hold.minimumPressDuration = 0.4
        hold.addTarget(self, action: #selector(preview(_:)))
        for recognizer in [sweep, pinch, hold] {
            recognizer.delegate = self
            grid.addGestureRecognizer(recognizer)
        }
        grid.panGestureRecognizer.require(toFail: sweep)
    }

    func attachPinchSurface() {
        // Bar controls can extend their hit regions into the first/last row.
        // Listen at the common ancestor, but accept only visible grid touches.
        guard let surface = owner?.navigationController?.view, pinch.view !== surface else { return }
        surface.addGestureRecognizer(pinch)
    }

    func cancel() {
        finishRange(undo: false)
        queuedColumns = nil
        focal = nil
        beforePinch = nil
    }

    private func startPoint(in grid: UICollectionView) -> CGPoint {
        let point = sweep.location(in: grid), delta = sweep.translation(in: grid)
        return CGPoint(x: point.x - delta.x, y: point.y - delta.y)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let owner, !owner.items.isEmpty else { return false }
        if gestureRecognizer === pinch { return first == nil && !owner.gridSuspended }
        guard !animating, focal == nil else { return false }
        if gestureRecognizer == sweep {
            let velocity = sweep.velocity(in: owner.grid)
            let point = startPoint(in: owner.grid)
            guard abs(velocity.x) > abs(velocity.y) * 1.15, let path = owner.grid.indexPathForItem(at: point),
                  let frame = owner.grid.layoutAttributesForItem(at: path)?.frame else { return false }
            return owner.selecting || (point.x > frame.midX && point.y < frame.midY)
        }
        return first == nil
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // UIKit may tentatively mark the first item of a two-finger pan
        // before the touches separate far enough to recognize a pinch.
        if gestureRecognizer === pinch {
            guard let owner, !owner.gridSuspended, owner.grid.window != nil,
                  owner.grid.bounds.contains(touch.location(in: owner.grid)) else { return false }
            if pinch.numberOfTouches == 0 { beforePinch = owner.selected }
        }
        return true
    }

    @objc private func preview(_ sender: UILongPressGestureRecognizer) {
        guard sender.state == .began, let owner,
              let path = owner.grid.indexPathForItem(at: sender.location(in: owner.grid)),
              owner.items.indices.contains(path.item) else { return }
        owner.openPreview(id: owner.items[path.item].id)
    }

    @objc private func drag(_ sender: UIPanGestureRecognizer) {
        guard let owner else { return }
        let grid = owner.grid
        switch sender.state {
        case .began:
            guard let path = grid.indexPathForItem(at: startPoint(in: grid)),
                  owner.items.indices.contains(path.item) else { return }
            if !owner.selecting {
                owner.selecting = true
                owner.updateControls()
            }
            first = path.item
            original = owner.selected
            adding = !original.contains(owner.items[path.item].id)
            fallthrough
        case .changed:
            location = sender.location(in: owner.view)
            extendRange()
            updateAutoScroll()
        case .ended: finishRange(undo: false)
        case .failed, .cancelled: finishRange(undo: true)
        default: break
        }
    }

    private func extendRange() {
        guard let owner, let first, owner.items.indices.contains(first) else { return }
        let grid = owner.grid
        var point = grid.convert(location, from: owner.view)
        point.x = min(max(4, point.x), grid.bounds.width - 4)
        point.y = min(max(point.y, grid.bounds.minY + grid.adjustedContentInset.top + 2),
                      grid.bounds.maxY - grid.adjustedContentInset.bottom - 2)
        // Include the small inter-cell gap without measuring every cell on scroll.
        let hit = grid.indexPathForItem(at: point) ?? grid.indexPathForItem(at: CGPoint(x: point.x + 2, y: point.y + 2))
        let last = hit?.item ?? (point.y >= grid.contentSize.height - 2 ? owner.items.count - 1 : nil)
        guard let index = last ?? (previous == nil ? first : nil), owner.items.indices.contains(index) else { return }
        let range = min(first, index)...max(first, index)
        guard range != previous else { return }

        func apply(_ slice: Range<Int>, restore: Bool) {
            for i in slice {
                let id = owner.items[i].id
                let marked = restore ? original.contains(id) : adding
                if marked { owner.selected.insert(id) } else { owner.selected.remove(id) }
                let path = IndexPath(item: i, section: 0)
                (grid.cellForItem(at: path) as? PhotoGridCell)?.update(marked: marked, selecting: true)
            }
        }
        if let previous {
            // Both ranges contain the same anchor. Only their ends can differ.
            if previous.lowerBound != range.lowerBound {
                apply(min(previous.lowerBound, range.lowerBound)..<max(previous.lowerBound, range.lowerBound),
                      restore: range.lowerBound > previous.lowerBound)
            }
            if previous.upperBound != range.upperBound {
                apply((min(previous.upperBound, range.upperBound) + 1)..<(max(previous.upperBound, range.upperBound) + 1),
                      restore: range.upperBound < previous.upperBound)
            }
        } else {
            apply(range.lowerBound..<(range.upperBound + 1), restore: false)
        }
        previous = range
        owner.updateSweepCount()
    }

    private func finishRange(undo: Bool) {
        link?.invalidate()
        link = nil
        guard first != nil else { return }
        if undo { owner?.selected = original }
        first = nil
        previous = nil
        original = []
        owner?.syncSystemSelection()
        owner?.updateControls()
    }

    private var speed: CGFloat {
        guard let owner else { return 0 }
        let safe = owner.view.safeAreaLayoutGuide.layoutFrame
        let edge: CGFloat = 66
        let factor = max(0, (location.y - safe.maxY + edge) / edge) - max(0, (safe.minY + edge - location.y) / edge)
        return min(1, max(-1, factor)) * 650
    }

    private func updateAutoScroll() {
        if speed == 0 || first == nil {
            link?.invalidate()
            link = nil
        } else if link == nil {
            let timer = CADisplayLink(target: self, selector: #selector(step(_:)))
            timer.add(to: .main, forMode: .common)
            link = timer
        }
    }

    @objc private func step(_ timer: CADisplayLink) {
        guard let grid = owner?.grid, grid.window != nil else { cancel(); return }
        let delta = speed * CGFloat(min(0.035, timer.targetTimestamp - timer.timestamp))
        let bottom = grid.contentSize.height - grid.bounds.height + grid.adjustedContentInset.bottom
        let y = max(-grid.adjustedContentInset.top, min(bottom, grid.contentOffset.y + delta))
        guard y != grid.contentOffset.y else { timer.invalidate(); link = nil; return }
        grid.contentOffset.y = y
        extendRange()
    }

    private func anchor(at point: CGPoint) -> PhotoGridLayout.Anchor? {
        guard let grid = owner?.grid else { return nil }
        let nearest = grid.indexPathForItem(at: point) ?? grid.indexPathsForVisibleItems.min {
            let a = grid.layoutAttributesForItem(at: $0)?.center ?? .zero
            let b = grid.layoutAttributesForItem(at: $1)?.center ?? .zero
            return hypot(a.x - point.x, a.y - point.y) < hypot(b.x - point.x, b.y - point.y)
        }
        guard let index = nearest, let frame = grid.layoutAttributesForItem(at: index)?.frame else { return nil }
        let fraction = min(1, max(0, (point.y - frame.minY) / max(frame.height, 1)))
        return (index, fraction, point.y - grid.contentOffset.y)
    }

    @objc private func zoom(_ sender: UIPinchGestureRecognizer) {
        guard let owner else { return }
        switch sender.state {
        case .began:
            initialColumns = owner.columns
            queuedColumns = nil
            focal = anchor(at: sender.location(in: owner.grid))
            #if DEBUG && LUMIVO_DEVICE_PROBE
            owner.model.bluetooth.trace("picker.pinch.begin cols=\(initialColumns) anchor=\(focal != nil)")
            #endif
            if let beforePinch, beforePinch != owner.selected {
                owner.selected = beforePinch
                owner.syncSystemSelection()
                owner.updateControls()
            }
            beforePinch = nil
        case .changed, .ended:
            guard focal != nil else { return }
            #if DEBUG && LUMIVO_DEVICE_PROBE
            if sender.state == .ended {
                owner.model.bluetooth.trace("picker.pinch.end scalePercent=\(Int(sender.scale * 100))")
            }
            #endif
            let target = CGFloat(initialColumns) / max(0.1, sender.scale)
            if let closest = PhotoPickerController.densities.min(by: { abs(CGFloat($0) - target) < abs(CGFloat($1) - target) }) {
                setColumns(closest)
            }
            if sender.state == .ended && !animating { focal = nil; owner.loadNearEnd() }
        case .failed, .cancelled: queuedColumns = nil; focal = nil
        default: break
        }
    }

    func setColumns(_ count: Int) {
        guard let owner else { return }
        if animating { queuedColumns = count; return }
        guard count != owner.columns else { return }
        let grid = owner.grid
        guard let layout = grid.collectionViewLayout as? PhotoGridLayout else { return }
        let point = focal ?? anchor(at: CGPoint(x: grid.bounds.midX, y: grid.bounds.midY))
        owner.columns = count
        UserDefaults.standard.set(count, forKey: "photoGridColumnCount")
        owner.cancelPrefetch()
        owner.rebuildMenu()
        animating = true
        layout.reflow(to: count, anchor: point) { [weak self] in
            guard let self else { return }
            animating = false
            if let next = queuedColumns, next != owner.columns {
                queuedColumns = nil
                setColumns(next)
                return
            }
            queuedColumns = nil
            if pinch.state != .changed && pinch.state != .began {
                focal = nil
                owner.loadNearEnd()
            }
        }
    }
}
