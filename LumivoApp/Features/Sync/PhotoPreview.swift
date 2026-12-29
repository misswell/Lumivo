import CameraCore
import UIKit

/// UIKit owns horizontal paging and the interactive zoom transition back
/// to the current cell. Adjacent pages only hold a thumbnail.
final class PhotoPreview: UIViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    private weak var owner: PhotoPickerController?
    private let images: PickerImages
    private let pager = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal,
                                             options: [.interPageSpacing: 14])
    private let close = UIButton(type: .system), check = UIButton(type: .system)
    private let name = UILabel(), position = UILabel()
    private let top = UIView()
    private var controlsHidden = false
    private var page: PreviewPage? { pager.viewControllers?.first as? PreviewPage }
    private(set) var currentID: String
    var allowsDismissal: Bool { page?.atMinimumZoom == true }

    init(owner: PhotoPickerController, index: Int, images: PickerImages) {
        self.owner = owner
        self.images = images
        currentID = owner.items[index].id
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    override var prefersStatusBarHidden: Bool { controlsHidden }
    override var prefersHomeIndicatorAutoHidden: Bool { controlsHidden }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        overrideUserInterfaceStyle = .dark
        pager.delegate = self
        addChild(pager)
        pager.view.frame = view.bounds
        pager.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(pager.view)
        pager.didMove(toParent: self)
        if let i = owner?.positions[currentID], let initial = makePage(at: i) {
            pager.setViewControllers([initial], direction: .forward, animated: false)
            // Start the current image while UIKit animates from the thumbnail.
            // Neighbors stay cache-only until paging settles.
            initial.activate(opening: true)
        }
        close.setImage(UIImage(systemName: "xmark", withConfiguration:
            UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)), for: .normal)
        close.tintColor = .white
        close.accessibilityIdentifier = "preview.close"
        close.accessibilityLabel = "关闭预览"
        close.addTarget(self, action: #selector(exitPreview), for: .touchUpInside)
        check.accessibilityIdentifier = "preview.select"
        check.addTarget(self, action: #selector(selectCurrent), for: .touchUpInside)
        name.font = .preferredFont(forTextStyle: .headline)
        name.accessibilityIdentifier = "preview.title"
        position.font = .preferredFont(forTextStyle: .caption1)
        position.textColor = .secondaryLabel
        position.accessibilityIdentifier = "preview.position"
        for label in [name, position] {
            label.textAlignment = .center
            label.lineBreakMode = .byTruncatingMiddle
            label.adjustsFontForContentSizeCategory = true
        }
        let labels = UIStackView(arrangedSubviews: [name, position])
        labels.axis = .vertical
        top.backgroundColor = UIColor.black.withAlphaComponent(0.76)
        top.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(top)
        for subview in [close, labels, check] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            top.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: view.topAnchor),
            top.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            top.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            close.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8),
            close.centerYAnchor.constraint(equalTo: labels.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 48), close.heightAnchor.constraint(equalToConstant: 48),
            check.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -8),
            check.centerYAnchor.constraint(equalTo: labels.centerYAnchor),
            check.widthAnchor.constraint(equalToConstant: 48), check.heightAnchor.constraint(equalToConstant: 48),
            labels.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
            labels.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
            labels.bottomAnchor.constraint(equalTo: top.bottomAnchor, constant: -8),
            labels.leadingAnchor.constraint(equalTo: close.trailingAnchor, constant: 6),
            labels.trailingAnchor.constraint(equalTo: check.leadingAnchor, constant: -6)
        ])
        catalogChanged()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        page?.finishOpening()
        if pager.dataSource == nil { pager.dataSource = self }
        if let index = owner?.positions[currentID] { owner?.loadNearEnd(previewIndex: index) }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        page?.deactivate()
    }

    @objc private func exitPreview() { dismiss(animated: true) }
    override func accessibilityPerformEscape() -> Bool { exitPreview(); return true }

    @objc private func selectCurrent() {
        guard let owner, let i = owner.positions[currentID] else { return }
        owner.toggle(owner.items[i])
        catalogChanged()
    }

    func catalogChanged() {
        guard let owner, let i = owner.positions[currentID] else { return }
        let file = owner.items[i]
        let marked = owner.selected.contains(file.id)
        name.text = file.fileName
        let suffix = owner.model.hasCompleteDownloadIndex ? "" : "（已加载）"
        position.text = "\(i + 1) / \(owner.items.count)\(suffix)" + (file.isVideo ? " · 视频预览图" : "")
        check.setImage(UIImage(systemName: marked ? "checkmark.circle.fill" : "circle", withConfiguration:
            UIImage.SymbolConfiguration(pointSize: 24, weight: .medium)), for: .normal)
        check.tintColor = marked ? .systemBlue : .white
        check.accessibilityLabel = marked ? "取消选择" : "选择这张"
        check.accessibilityValue = marked ? "已选择" : "未选择"
    }

    private func toggleChrome() {
        controlsHidden.toggle()
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.2) {
            self.top.alpha = self.controlsHidden ? 0 : 1
            self.setNeedsStatusBarAppearanceUpdate()
            self.setNeedsUpdateOfHomeIndicatorAutoHidden()
        }
    }

    private func makePage(at index: Int) -> PreviewPage? {
        guard let owner, owner.items.indices.contains(index) else { return nil }
        let item = owner.items[index]
        let cell = owner.grid.cellForItem(at: IndexPath(item: index, section: 0)) as? PhotoGridCell
        let page = PreviewPage(file: item, images: images, thumbnail: cell?.photo.image)
        page.toggleChrome = { [weak self] in self?.toggleChrome() }
        return page
    }

    private func neighbor(_ controller: UIViewController, _ delta: Int) -> UIViewController? {
        guard let item = controller as? PreviewPage, let index = owner?.positions[item.file.id] else { return nil }
        return makePage(at: index + delta)
    }

    func pageViewController(_ pageViewController: UIPageViewController,
                            viewControllerBefore viewController: UIViewController) -> UIViewController? {
        neighbor(viewController, -1)
    }
    func pageViewController(_ pageViewController: UIPageViewController,
                            viewControllerAfter viewController: UIViewController) -> UIViewController? {
        neighbor(viewController, 1)
    }

    func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool,
                            previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        guard completed, let page, let owner, let index = owner.positions[page.file.id] else { return }
        for case let old as PreviewPage in previousViewControllers { old.deactivate() }
        currentID = page.file.id
        page.activate()
        catalogChanged()
        let path = IndexPath(item: index, section: 0)
        if !owner.grid.indexPathsForVisibleItems.contains(path) {
            owner.grid.scrollToItem(at: path, at: .centeredVertically, animated: false)
            owner.grid.layoutIfNeeded()
        }
        owner.loadNearEnd(previewIndex: index)
    }
}

private final class PreviewPage: UIViewController, UIScrollViewDelegate {
    let file: MediaItem
    private let images: PickerImages
    var toggleChrome: (() -> Void)?
    private let scroll = UIScrollView(), image = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let retry = UIButton(type: .system)
    private var thumbnail: UIImage?
    private var request: Task<Void, Never>?
    private var current = false
    private var opening = false
    private var pendingImage: UIImage?
    private var spinnerDelay: Task<Void, Never>?
    private var lastSize: CGSize = .zero
    var atMinimumZoom: Bool { scroll.zoomScale <= 1.01 && !scroll.isZooming }

    init(file: MediaItem, images: PickerImages, thumbnail: UIImage?) {
        self.file = file
        self.images = images
        self.thumbnail = thumbnail
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        scroll.delegate = self
        scroll.frame = view.bounds
        scroll.autoresizingMask = [.flexibleHeight, .flexibleWidth]
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 6
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.scrollsToTop = false
        scroll.accessibilityIdentifier = "preview.zoom"
        view.addSubview(scroll)
        image.isAccessibilityElement = true
        image.accessibilityTraits = .image
        image.accessibilityIdentifier = "preview.image"
        image.accessibilityLabel = file.fileName
        image.contentMode = .scaleAspectFit
        image.image = thumbnail
        scroll.addSubview(image)
        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
        double.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: self, action: #selector(singleTap))
        single.require(toFail: double)
        scroll.addGestureRecognizer(single)
        scroll.addGestureRecognizer(double)
        retry.setTitle("重新加载预览", for: .normal)
        retry.accessibilityIdentifier = "preview.retry"
        retry.isHidden = true
        retry.addTarget(self, action: #selector(reload), for: .touchUpInside)
        for control in [spinner, retry] {
            control.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(control)
            NSLayoutConstraint.activate([
                control.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                control.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -28)
            ])
        }
        if thumbnail == nil {
            request = Task { [weak self, images, file] in
                let small = await images.image(file.asset, cachedOnly: true)
                guard let self, !Task.isCancelled else { return }
                thumbnail = small
                image.image = small
                fit()
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if lastSize != scroll.bounds.size { fit() }
    }

    private func fit() {
        let viewport = scroll.bounds.size
        guard viewport.width > 0, viewport.height > 0 else { return }
        lastSize = viewport
        scroll.zoomScale = 1
        let size = image.image?.size ?? viewport
        let scale = min(viewport.width / size.width, viewport.height / size.height)
        image.frame = CGRect(origin: .zero, size: CGSize(width: size.width * scale, height: size.height * scale))
        scroll.contentSize = image.frame.size
        scrollViewDidZoom(scroll)
    }

    func activate(opening: Bool = false) {
        loadViewIfNeeded()
        guard !current else { return }
        current = true
        self.opening = opening
        reload()
    }

    // Decode while zooming, but keep a stable source texture until the system
    // has finished its transition. A missing thumbnail should never delay display.
    func finishOpening() {
        opening = false
        if let pendingImage {
            self.pendingImage = nil
            display(pendingImage)
        }
    }

    private func display(_ result: UIImage) {
        let before = image.image?.size
        image.image = result
        guard atMinimumZoom else { return }
        if let before, before.height > 0, result.size.height > 0,
           abs(before.width / before.height - result.size.width / result.size.height) < 0.005 { return }
        fit()
    }

    func deactivate() {
        current = false
        opening = false
        pendingImage = nil
        spinnerDelay?.cancel()
        spinnerDelay = nil
        request?.cancel()
        request = nil
        spinner.stopAnimating()
        image.image = thumbnail
        fit()
    }

    @objc private func reload() {
        request?.cancel()
        retry.isHidden = true
        spinnerDelay?.cancel()
        spinnerDelay = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, current else { return }
            spinner.startAnimating()
        }
        let needsThumb = thumbnail == nil
        request = Task { [weak self, images, file] in
            if needsThumb, let small = await images.image(file.asset, cachedOnly: true), !Task.isCancelled {
                self?.thumbnail = small
                self?.image.image = small
                self?.fit()
            }
            let result = await images.image(file.asset, large: true)
            guard !Task.isCancelled, let self, current else { return }
            spinnerDelay?.cancel()
            spinnerDelay = nil
            spinner.stopAnimating()
            retry.isHidden = result != nil
            if let result {
                if opening && image.image != nil { pendingImage = result }
                else { display(result) }
            }
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { image }
    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        let x = max((scrollView.bounds.width - scrollView.contentSize.width) / 2, 0)
        let y = max((scrollView.bounds.height - scrollView.contentSize.height) / 2, 0)
        scrollView.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
        image.accessibilityValue = "\(Int((scrollView.zoomScale * 100).rounded()))%"
    }

    @objc private func singleTap() { toggleChrome?() }
    @objc private func doubleTap(_ sender: UITapGestureRecognizer) {
        if !atMinimumZoom {
            scroll.setZoomScale(1, animated: !UIAccessibility.isReduceMotionEnabled)
        } else {
            let point = sender.location(in: image)
            let target = CGSize(width: scroll.bounds.width / 2.5, height: scroll.bounds.height / 2.5)
            scroll.zoom(to: CGRect(x: point.x - target.width / 2, y: point.y - target.height / 2,
                                   width: target.width, height: target.height), animated: !UIAccessibility.isReduceMotionEnabled)
        }
    }
}
