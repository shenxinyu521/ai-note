import AppKit
import Foundation
import NoteCore
import NoteDesign

/// 图片块的 TextKit 2 附件模型，通过 `NSTextAttachmentViewProvider` 嵌入原生图片卡片视图。
public final class NoteImageTextAttachment: NSTextAttachment {
    public static let customFileType = "dev.ainote.image-block"

    public let attachmentRef: AttachmentRef
    public let preferredWidth: Double?
    public let resolvedImage: NSImage?
    public let attachmentStore: (any AttachmentStore)?

    public init(
        attachmentRef: AttachmentRef,
        preferredWidth: Double? = nil,
        resolvedImage: NSImage? = nil,
        attachmentStore: (any AttachmentStore)? = nil
    ) {
        self.attachmentRef = attachmentRef
        self.preferredWidth = preferredWidth
        self.resolvedImage = resolvedImage
        self.attachmentStore = attachmentStore
        super.init(data: nil, ofType: Self.customFileType)
        self.allowsTextAttachmentView = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("NoteImageTextAttachment does not support NSCoder")
    }

    public override func viewProvider(
        for parentView: NSView?,
        location: any NSTextLocation,
        textContainer: NSTextContainer?
    ) -> NSTextAttachmentViewProvider? {
        NoteImageAttachmentViewProvider(
            textAttachment: self,
            parentView: parentView,
            textLayoutManager: textContainer?.textLayoutManager,
            location: location
        )
    }
}

/// 图片附件视图提供者：按视口生命周期创建和布局 `NoteImageAttachmentView`。
public final class NoteImageAttachmentViewProvider: NSTextAttachmentViewProvider {
    private static let captionHeight: CGFloat = 26
    private static let defaultPlaceholderAspectRatio: CGFloat = 16.0 / 9.0

    public override init(
        textAttachment: NSTextAttachment,
        parentView: NSView?,
        textLayoutManager: NSTextLayoutManager?,
        location: any NSTextLocation
    ) {
        super.init(
            textAttachment: textAttachment,
            parentView: parentView,
            textLayoutManager: textLayoutManager,
            location: location
        )
        tracksTextAttachmentViewBounds = true
    }

    public override func loadView() {
        // AppKit SDK 中 NSTextAttachmentViewProvider.loadView() 尚未标注 @MainActor，
        // 但 TextKit 2 始终在主线程调用该方法创建 NSView；此处通过 MainActor.assumeIsolated 做运行期主线程断言。
        nonisolated(unsafe) let provider = self
        MainActor.assumeIsolated {
            guard let imageAttachment = provider.textAttachment as? NoteImageTextAttachment else {
                provider.view = NSView()
                return
            }
            provider.view = NoteImageAttachmentView(attachment: imageAttachment)
        }
    }

    public override func attachmentBounds(
        for attributes: [NSAttributedString.Key: Any],
        location: any NSTextLocation,
        textContainer: NSTextContainer?,
        proposedLineFragment: CGRect,
        position: CGPoint
    ) -> CGRect {
        let availableWidth = max(180, proposedLineFragment.width - 16)
        guard let imageAttachment = textAttachment as? NoteImageTextAttachment else {
            return CGRect(x: 0, y: 0, width: min(360, availableWidth), height: 180)
        }
        let targetWidth: CGFloat
        if let preferred = imageAttachment.preferredWidth, preferred > 0 {
            targetWidth = min(CGFloat(preferred), availableWidth)
        } else {
            targetWidth = min(460, availableWidth)
        }

        let aspectRatio: CGFloat
        if let size = imageAttachment.resolvedImage?.size, size.width > 0, size.height > 0 {
            aspectRatio = size.width / size.height
        } else {
            aspectRatio = Self.defaultPlaceholderAspectRatio
        }
        let imageHeight = min(max(targetWidth / aspectRatio, 90), 340)
        return CGRect(x: 0, y: 0, width: targetWidth, height: imageHeight + Self.captionHeight)
    }
}

/// 原生 AppKit 图片附件卡片视图：自动适配浅色/深色模式，支持异步从 `AttachmentStore` 加载图片。
@MainActor
public final class NoteImageAttachmentView: NSView {
    public let attachmentRef: AttachmentRef

    private let imageView = NSImageView()
    private let captionLabel = NSTextField(labelWithString: "")
    private var loadTask: Task<Void, Never>?

    public init(attachment: NoteImageTextAttachment) {
        self.attachmentRef = attachment.attachmentRef
        super.init(frame: .zero)
        wantsLayer = true
        setupSubviews(with: attachment)
        applyAppearanceColors()
        loadImageIfNeeded(from: attachment)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("NoteImageAttachmentView does not support NSCoder")
    }

    public override func viewWillMove(toSuperview newSuperview: NSView?) {
        super.viewWillMove(toSuperview: newSuperview)
        if newSuperview == nil {
            loadTask?.cancel()
            loadTask = nil
        }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceColors()
    }

    public var displayedImage: NSImage? {
        imageView.image
    }

    private func setupSubviews(with attachment: NoteImageTextAttachment) {
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.image = attachment.resolvedImage ?? Self.placeholderImage()

        let sizeText = ByteCountFormatter.string(
            fromByteCount: attachment.attachmentRef.byteCount,
            countStyle: .file
        )
        captionLabel.stringValue = "\(attachment.attachmentRef.fileName) · \(sizeText)"
        captionLabel.font = NoteFont.subheadline.nsFont
        captionLabel.textColor = NoteColor.secondaryText.nsColor
        captionLabel.lineBreakMode = .byTruncatingMiddle
        captionLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(imageView)
        addSubview(captionLabel)

        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: topAnchor, constant: NoteSpacing.xs),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: NoteSpacing.xs),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -NoteSpacing.xs),
            imageView.bottomAnchor.constraint(equalTo: captionLabel.topAnchor, constant: -NoteSpacing.xs),

            captionLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: NoteSpacing.sm),
            captionLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -NoteSpacing.sm),
            captionLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -NoteSpacing.xs),
            captionLabel.heightAnchor.constraint(equalToConstant: 18),
        ])
    }

    private func applyAppearanceColors() {
        layer?.cornerRadius = NoteRadius.medium
        layer?.borderWidth = 1
        layer?.masksToBounds = true
        layer?.backgroundColor = NoteColor.blockBackground.cgColor(in: effectiveAppearance)
        layer?.borderColor = NoteColor.separator.cgColor(in: effectiveAppearance)
    }

    private func loadImageIfNeeded(from attachment: NoteImageTextAttachment) {
        guard attachment.resolvedImage == nil, let store = attachment.attachmentStore else { return }
        let targetRef = attachment.attachmentRef
        loadTask = Task { [weak self] in
            guard let url = try? await store.url(for: targetRef), !Task.isCancelled else { return }
            guard let loaded = NSImage(contentsOf: url), !Task.isCancelled else { return }
            guard let self, self.attachmentRef.sha256 == targetRef.sha256 else { return }
            self.imageView.image = loaded
        }
    }

    private static func placeholderImage() -> NSImage? {
        NSImage(systemSymbolName: "photo", accessibilityDescription: "图片占位")
    }
}
