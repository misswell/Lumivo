import CameraCore
import UIKit

// A request has a fixed session and folder. A recycled cell never resolves
// the old row against a newer camera, even when the filenames are identical.
@MainActor struct PickerImages {
    private let pictures: Pictures
    private let driver: any CameraDriver
    private let session: CameraSessionInfo
    private let folder: Int?
    private let radio: CameraBluetooth
    private let offline: Bool

    init?(_ model: Library) {
        guard let driver = model.camera, let info = model.session else { return nil }
        self.driver = driver
        session = info
        pictures = model.pictures
        radio = model.bluetooth
        folder = model.labFolder?.number
        offline = model.running
    }

    func image(_ asset: CameraAsset, large: Bool = false, cachedOnly: Bool = false) async -> UIImage? {
        guard !Task.isCancelled,
              let image = try? await pictures.picture(asset, session: session, folderNumber: folder,
                  large: large, driver: driver, offline: offline || cachedOnly, radio: radio),
              !Task.isCancelled else { return nil }
        return UIImage(cgImage: image)
    }
}

/// Keep a center tap available for preview even at eight columns.
private final class PhotoCheckControl: UIControl {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard super.point(inside: point, with: event), let superview else { return false }
        let location = convert(point, to: superview)
        return location.x > superview.bounds.midX + 1 && location.y < superview.bounds.midY - 1
    }
}

final class PhotoGridCell: UICollectionViewCell {
    static let reuse = "photo"
    let photo = UIImageView()
    private let tick = PhotoCheckControl()
    private var badge: CALayer?
    private var request: Task<Void, Never>?
    private(set) var itemID: String?
    private var mark: (() -> Void)?
    private var open: (() -> Void)?
    private var displayedMark: Bool?
    private var mode = false
    // These decorations never depend on the photo. Rasterize each one once
    // rather than compositing a shadow and laying out a button for every cell.
    private static let unchecked = checkImage(selected: false)
    private static let checked = checkImage(selected: true)
    private static let video = badgeImage("视频")
    private static let raw = badgeImage("RAW")
    private static let empty = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { _ in
        UIImage(systemName: "photo")?.withTintColor(.systemGray, renderingMode: .alwaysOriginal)
            .draw(in: CGRect(x: 1, y: 3, width: 22, height: 18))
    }

    private static func checkImage(selected: Bool) -> UIImage {
        let symbol = UIImage(systemName: selected ? "checkmark.circle.fill" : "circle",
                             withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .medium))
        return UIGraphicsImageRenderer(size: CGSize(width: 26, height: 26)).image { context in
            let rect = CGRect(x: 2, y: 2, width: 22, height: 22)
            context.cgContext.setShadow(offset: .zero, blur: 2, color: UIColor.black.withAlphaComponent(0.75).cgColor)
            if selected {
                UIColor.white.setFill()
                UIBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
                context.cgContext.setShadow(offset: .zero, blur: 0, color: nil)
            }
            symbol?.withTintColor(selected ? .systemBlue : .white, renderingMode: .alwaysOriginal).draw(in: rect)
        }
    }

    private static func badgeImage(_ title: String) -> UIImage {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 10, weight: .bold), .foregroundColor: UIColor.white
        ]
        let text = title as NSString
        let size = CGSize(width: ceil(text.size(withAttributes: attributes).width) + 7, height: 15)
        return UIGraphicsImageRenderer(size: size).image { _ in
            UIColor.black.withAlphaComponent(0.52).setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 3).fill()
            text.draw(at: CGPoint(x: 3.5, y: 1), withAttributes: attributes)
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .secondarySystemBackground
        photo.contentMode = .scaleAspectFill
        photo.clipsToBounds = true
        contentView.layer.contentsGravity = .center
        contentView.layer.contentsScale = Self.empty.scale
        contentView.layer.contents = Self.empty.cgImage
        tick.isAccessibilityElement = false
        tick.layer.contentsGravity = .topRight
        tick.layer.contentsScale = Self.unchecked.scale
        tick.addTarget(self, action: #selector(checkTapped), for: .touchUpInside)
        contentView.addSubview(photo)
        contentView.addSubview(tick)
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "预览", target: self, selector: #selector(previewAction)),
            UIAccessibilityCustomAction(name: "切换选择", target: self, selector: #selector(toggleAction))
        ]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let rect = contentView.bounds
        photo.bounds = rect
        photo.center = CGPoint(x: rect.midX, y: rect.midY)
        let extent = min(44, max(26, rect.width * 0.5 - 3))
        tick.frame = CGRect(x: rect.maxX - extent - 2, y: 2, width: extent, height: extent)
        if let badge, !badge.isHidden {
            badge.position = CGPoint(x: 3, y: rect.height - 3)
        }
    }

    private func displayBadge(_ image: UIImage?) {
        guard let image else { badge?.isHidden = true; return }
        if badge == nil {
            let layer = CALayer()
            layer.anchorPoint = CGPoint(x: 0, y: 1)
            layer.actions = ["contents": NSNull(), "position": NSNull(), "bounds": NSNull(), "hidden": NSNull()]
            contentView.layer.addSublayer(layer)
            badge = layer
        }
        badge?.contentsScale = image.scale
        badge?.contents = image.cgImage
        badge?.bounds = CGRect(origin: .zero, size: image.size)
        badge?.isHidden = false
    }

    func configure(_ item: MediaItem, fixture: Bool, mark: @escaping () -> Void, open: @escaping () -> Void) {
        if itemID != item.id { releaseImage() }
        itemID = item.id
        self.mark = mark
        self.open = open
        displayBadge(item.isVideo ? Self.video : item.resource.variant == .originalRAW ? Self.raw : nil)
        accessibilityIdentifier = fixture ? "asset-\(item.asset.id)-\(item.resource.variant.rawValue)" : "camera.media"
        accessibilityLabel = "\(item.fileName)，\(item.synced ? "已同步" : "未同步")"
        setNeedsLayout()
    }

    func load(_ item: MediaItem, images: PickerImages) {
        guard photo.image == nil, request == nil, itemID == item.id else { return }
        request = Task { [weak self] in
            let result = await images.image(item.asset)
            guard !Task.isCancelled, let self, itemID == item.id else { return }
            photo.image = result
            contentView.layer.contents = result == nil ? Self.empty.cgImage : nil
            request = nil
        }
    }

    func pauseLoading() {
        request?.cancel()
        request = nil
    }

    func releaseImage() {
        pauseLoading()
        photo.image = nil
        contentView.layer.contents = Self.empty.cgImage
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        releaseImage()
        itemID = nil
        mark = nil
        open = nil
        displayedMark = nil
        photo.transform = .identity
    }

    func update(marked: Bool, selecting: Bool) {
        guard displayedMark != marked || mode != selecting else { return }
        displayedMark = marked
        mode = selecting
        tick.layer.contents = (marked ? Self.checked : Self.unchecked).cgImage
        tick.alpha = selecting || marked ? 1 : 0.75
        photo.transform = marked ? CGAffineTransform(scaleX: 0.90, y: 0.90) : .identity
        accessibilityTraits = marked ? [.button, .selected] : .button
        accessibilityValue = marked ? "已选择" : "未选择"
        accessibilityHint = selecting ? "轻点切换选择，长按预览" : "轻点预览，使用操作切换选择"
    }

    @objc private func checkTapped() { mark?() }
    @objc private func toggleAction() -> Bool { mark?(); return true }
    @objc private func previewAction() -> Bool { open?(); return true }
    override func accessibilityActivate() -> Bool {
        if mode { mark?() } else { open?() }
        return true
    }
}
