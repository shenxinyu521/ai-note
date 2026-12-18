import AppKit
import ImageIO
import NoteCore
import NoteDesign
import NoteInk
import PencilKit

/// 列表卡片右边的缩略图（docs/04 第 2 节）。
enum NoteThumbnail: Hashable {
    /// 笔记里第一张图片
    case image(AttachmentRef)
    /// 手写画布：取笔迹左上角的一块
    case ink(InkRef)
}

/// 列表卡片的缩略图：第一次用到时加载、渲染，之后从缓存取。
///
/// - 图片：从附件存储拿到文件位置，在后台线程用 ImageIO 解出 104 像素见方的缩略图（裁成正方形），不读整张原图。
///   后台线程上只用 ImageIO 和 CoreGraphics，不取字体（进程里第一次取系统字体要在主线程上，见 `NoteFont.nsFont`）。
/// - 手写：从 `InkLibrary` 读（还没写完的数据也读得到），在主线程上用 PencilKit 渲染。深色外观下黑色墨水渲染成白色，
///   所以深浅色各缓存一张。手写数据保存时笔记的 `updatedAt` 不变，选中从手写笔记移走时由调用方 `invalidate`。
/// - 读不到（附件还没同步下来、手写数据损坏）时缓存一个空白占位，不反复重试；换外观或 `invalidate` 后再试。
@MainActor
final class NoteThumbnailCache {
    /// 缩略图的像素边长：52pt 的两倍
    static let pixelSize: CGFloat = NoteCardLayout.thumbnailSize * 2

    private struct Key: Hashable {
        let thumbnail: NoteThumbnail
        /// 图片和外观无关，总是 false
        let isDark: Bool
    }

    private let attachments: any AttachmentStore
    private let inkLibrary: InkLibrary
    private var images: [Key: NSImage] = [:]
    /// 最近用到的在后面，超过上限时从前面丢
    private var recent: [Key] = []
    private var loading: Set<Key> = []
    private let limit = 400

    /// 有一张缩略图加载好了（参数是哪一张）。列表据此刷新显示它的卡片。
    var onLoad: ((NoteThumbnail) -> Void)?

    init(attachments: any AttachmentStore, inkLibrary: InkLibrary) {
        self.attachments = attachments
        self.inkLibrary = inkLibrary
    }

    /// 缓存里有就返回；没有就开始加载（加载好后调用 `onLoad`），这次返回 nil。
    func image(for thumbnail: NoteThumbnail, isDark: Bool) -> NSImage? {
        let key = Key(thumbnail: thumbnail, isDark: Self.dependsOnAppearance(thumbnail) && isDark)
        if let image = images[key] {
            touch(key)
            return image
        }
        startLoading(key)
        return nil
    }

    /// 手写画布改过了：用到过的重画，画好后照常调用 `onLoad`，列表上的卡片跟着换。重画期间还显示旧的，不闪占位
    func invalidate(_ drawingID: UUID) {
        let stale = images.keys.filter {
            if case .ink(let ref) = $0.thumbnail { return ref.drawingID == drawingID }
            return false
        }
        for key in stale { startLoading(key) }
    }

    private func startLoading(_ key: Key) {
        guard loading.insert(key).inserted else { return }
        Task { [weak self] in
            guard let self else { return }
            let image = await self.render(key)
            self.loading.remove(key)
            self.store(image ?? Self.placeholder, for: key)
            self.onLoad?(key.thumbnail)
        }
    }

    private static func dependsOnAppearance(_ thumbnail: NoteThumbnail) -> Bool {
        if case .ink = thumbnail { return true }
        return false
    }

    private func touch(_ key: Key) {
        if let index = recent.lastIndex(of: key), index != recent.count - 1 {
            recent.remove(at: index)
            recent.append(key)
        }
    }

    private func store(_ image: NSImage, for key: Key) {
        images[key] = image
        recent.removeAll { $0 == key }
        recent.append(key)
        while recent.count > limit {
            images[recent.removeFirst()] = nil
        }
    }

    private func render(_ key: Key) async -> NSImage? {
        switch key.thumbnail {
        case .image(let ref):
            guard let url = try? await attachments.url(for: ref) else { return nil }
            let side = Int(Self.pixelSize)
            let cgImage = await Task.detached(priority: .utility) { Self.squareThumbnail(of: url, side: side) }.value
            let points = NoteCardLayout.thumbnailSize
            return cgImage.map { NSImage(cgImage: $0, size: NSSize(width: points, height: points)) }
        case .ink(let ref):
            guard let drawing = try? await inkLibrary.load(ref.drawingID) else { return nil }
            return Self.inkThumbnail(drawing, isDark: key.isDark)
        }
    }

    /// 读不到时显示的空白方块（底色由卡片的缩略图框画）
    private static let placeholder = NSImage(size: NSSize(width: 1, height: 1))

    // MARK: 图片

    /// 短边缩到 `side` 像素再从中间裁成正方形（等比填满）。只解码需要的大小，不读整张原图。
    nonisolated static func squareThumbnail(of url: URL, side: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0
        else { return nil }
        // 长边要多大，短边才有 side 像素；太细长的图限制一下，免得解出很大的图
        let longSide = min(Double(max(width, height)) * Double(side) / Double(min(width, height)), Double(side * 8))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(longSide.rounded(.up)),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let scaled = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let crop = min(scaled.width, scaled.height)
        let rect = CGRect(x: (scaled.width - crop) / 2, y: (scaled.height - crop) / 2, width: crop, height: crop)
        return scaled.cropping(to: rect) ?? scaled
    }

    // MARK: 手写

    /// 取笔迹左上角的一块正方形：从笔迹最左、最上处起，边长取笔迹宽高里大的那个，限制在 160～480pt。
    /// 只取画布左上角的话，横线纸上面留白 72pt，缩略图常常是空的；限制边长是为了笔画缩小后还看得清。
    static func inkCropRect(for drawing: PKDrawing) -> CGRect? {
        let bounds = drawing.bounds
        guard !drawing.strokes.isEmpty, !bounds.isNull, !bounds.isEmpty else { return nil }
        let side = min(max(max(bounds.width, bounds.height) + 24, 160), 480)
        return CGRect(x: max(bounds.minX - 12, 0), y: max(bounds.minY - 12, 0), width: side, height: side)
    }

    /// 纸色底、细边框，笔迹按外观渲染（深色外观下黑色墨水是白色，和画布上一样）。
    static func inkThumbnail(_ drawing: PKDrawing, isDark: Bool) -> NSImage? {
        let side = NoteCardLayout.thumbnailSize
        guard
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(pixelSize), pixelsHigh: Int(pixelSize), bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                bitsPerPixel: 0)
        else { return nil }
        // 按点画：52pt 见方，像素是两倍。要在建绘图上下文之前设：上下文按这时的尺寸定缩放，
        // 之后再设的话还是一个点一个像素，整张缩略图会挤在左下角四分之一
        rep.size = NSSize(width: side, height: side)
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua) ?? NSAppearance.currentDrawing()
        appearance.performAsCurrentDrawingAppearance {
            let strokes = inkCropRect(for: drawing).map { drawing.image(from: $0, scale: pixelSize / $0.width) }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            let canvas = NSRect(x: 0, y: 0, width: side, height: side)
            let frame = NSBezierPath(
                roundedRect: canvas.insetBy(dx: 0.5, dy: 0.5), xRadius: NoteRadius.medium, yRadius: NoteRadius.medium)
            NoteColor.contentBackground.nsColor.setFill()
            frame.fill()
            strokes?.draw(in: canvas)
            NoteColor.separator.nsColor.setStroke()
            frame.lineWidth = 1
            frame.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
