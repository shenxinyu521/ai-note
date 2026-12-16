import AppKit
import NoteCore
import PencilKit

/// 已完成笔画的位图缓存，用 PencilKit 自己的渲染器（`PKDrawing.image(from:scale:)`）画。
///
/// 抬笔时只渲染新的那一笔、叠到位图上（增量）；撤销、换外观、改缩放时整张重画。
/// 位图坐标和画布坐标一致：左上角为原点、y 向下。
@MainActor
final class InkRenderCache {
    private(set) var image: CGImage?
    private(set) var canvasSize: CGSize = .zero
    /// 每个画布点对应多少像素
    private(set) var pixelScale: CGFloat = 0
    private(set) var isDark = false
    private var context: CGContext?

    /// 尺寸、缩放或外观变了就返回 true，调用方需要 `renderAll`。
    func configure(canvasSize: CGSize, pixelScale: CGFloat, isDark: Bool) -> Bool {
        let scale = max(pixelScale, 0.1)
        guard canvasSize != self.canvasSize || abs(scale - self.pixelScale) > 0.001 || isDark != self.isDark else {
            return false
        }
        self.canvasSize = canvasSize
        self.pixelScale = scale
        self.isDark = isDark
        context = Self.makeContext(canvasSize: canvasSize, pixelScale: scale)
        image = nil
        return true
    }

    /// 整张重画。
    func renderAll(_ drawing: PKDrawing) {
        guard let context else { return }
        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        context.clear(canvasRect)
        if !drawing.strokes.isEmpty, let rendered = render(drawing, in: canvasRect) {
            Self.draw(rendered, in: canvasRect, context: context)
        }
        image = context.makeImage()
    }

    /// 把一笔叠到现有位图上。
    func append(_ stroke: PKStroke) {
        guard let context else { return }
        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        let rect = pixelAligned(stroke.renderBounds.intersection(canvasRect))
        guard !rect.isNull, rect.width > 0, rect.height > 0 else { return }
        if let rendered = render(PKDrawing(strokes: [stroke]), in: rect) {
            Self.draw(rendered, in: rect, context: context)
        }
        image = context.makeImage()
    }

    private func render(_ drawing: PKDrawing, in rect: CGRect) -> CGImage? {
        var result: CGImage?
        let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        // PencilKit 按当前绘制外观换算墨水颜色：深色外观下黑色墨水渲染成白色（实测，见测试）
        let renderBlock = {
            let image = drawing.image(from: rect, scale: self.pixelScale)
            result = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        if let appearance {
            appearance.performAsCurrentDrawingAppearance(renderBlock)
        } else {
            renderBlock()
        }
        return result
    }

    private func pixelAligned(_ rect: CGRect) -> CGRect {
        guard !rect.isNull else { return rect }
        let minX = (rect.minX * pixelScale).rounded(.down) / pixelScale
        let minY = (rect.minY * pixelScale).rounded(.down) / pixelScale
        let maxX = (rect.maxX * pixelScale).rounded(.up) / pixelScale
        let maxY = (rect.maxY * pixelScale).rounded(.up) / pixelScale
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func makeContext(canvasSize: CGSize, pixelScale: CGFloat) -> CGContext? {
        let width = max(Int((canvasSize.width * pixelScale).rounded(.up)), 1)
        let height = max(Int((canvasSize.height * pixelScale).rounded(.up)), 1)
        guard
            let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            )
        else { return nil }
        // 换成画布坐标：左上角为原点、y 向下、单位为点
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: pixelScale, y: -pixelScale)
        context.interpolationQuality = .high
        return context
    }

    /// 在 y 向下的上下文里画图片，需要局部再翻一次，否则图片是倒的。
    private static func draw(_ image: CGImage, in rect: CGRect, context: CGContext) {
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
    }
}

/// 纸张背景：空白 / 横线 / 方格 / 点阵。纸张样式存在 `InkRef.paper`，不进 `PKDrawing`。
enum InkPaper {
    static let lineSpacing: CGFloat = 32
    static let topMargin: CGFloat = 72
    static let gridSpacing: CGFloat = 24

    /// 纸张图案的路径（画布坐标）。线条用描边，点阵用填充。
    static func pattern(for style: PaperStyle, canvasSize: CGSize) -> (lines: CGPath?, dots: CGPath?) {
        let width = canvasSize.width
        let height = canvasSize.height
        switch style {
        case .blank:
            return (nil, nil)
        case .lined:
            let path = CGMutablePath()
            var y = topMargin
            while y < height {
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: width, y: y))
                y += lineSpacing
            }
            return (path, nil)
        case .grid:
            let path = CGMutablePath()
            var x = gridSpacing
            while x < width {
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: height))
                x += gridSpacing
            }
            var y = gridSpacing
            while y < height {
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: width, y: y))
                y += gridSpacing
            }
            return (path, nil)
        case .dotted:
            let path = CGMutablePath()
            var y = gridSpacing
            while y < height {
                var x = gridSpacing
                while x < width {
                    path.addEllipse(in: CGRect(x: x - 1, y: y - 1, width: 2, height: 2))
                    x += gridSpacing
                }
                y += gridSpacing
            }
            return (nil, path)
        }
    }
}
