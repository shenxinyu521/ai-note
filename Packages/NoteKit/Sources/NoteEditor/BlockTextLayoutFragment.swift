import AppKit
import Foundation
import NoteDesign

/// 段落左侧或整行装饰类型，由自定义 `NSTextLayoutFragment` 负责绘制。
public enum BlockDecoration: Equatable, Sendable {
    case bullet
    case numbered(Int)
    case todo(checked: Bool)
    case quote
    case callout(icon: String)
    case divider
}

/// TextKit 2 自定义段落布局片段：在段落缩进留白区绘制列表圆点、序号、待办勾选框、引用竖线、提示图标与分隔线。
/// 装饰不占文本字符，避免退格、光标移动与中文输入法组合态被占位字符干扰。
/// 颜色和字体取自 `NoteDesign`；圆点半径、勾选框大小、对勾路径这些是图形本身的几何尺寸，留在这里。
public final class BlockTextLayoutFragment: NSTextLayoutFragment {
    public let decoration: BlockDecoration

    private static let checkboxSize: CGFloat = 15
    private static let checkboxOriginX: CGFloat = 4
    private static let hitGutterWidth: CGFloat = 26

    public init(textElement: NSTextElement, range rangeInElement: NSTextRange?, decoration: BlockDecoration) {
        self.decoration = decoration
        super.init(textElement: textElement, range: rangeInElement)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("BlockTextLayoutFragment does not support NSCoder")
    }

    /// 返回待办勾选框在 TextContainer 坐标系中的点击命中区域；非待办块返回 `nil`。
    public func checkboxHitRect(inContainer containerOrigin: CGPoint = .zero) -> CGRect? {
        guard case .todo = decoration else { return nil }
        let frame = layoutFragmentFrame
        let lineBounds = firstLineRect()
        let height = max(lineBounds.height, 22)
        return CGRect(
            x: containerOrigin.x + frame.minX,
            y: containerOrigin.y + frame.minY + lineBounds.minY,
            width: Self.hitGutterWidth,
            height: height
        )
    }

    public override func draw(at renderingOrigin: CGPoint, in context: CGContext) {
        super.draw(at: renderingOrigin, in: context)

        context.saveGState()
        defer { context.restoreGState() }

        let firstLine = firstLineRect()
        let centerY = renderingOrigin.y + firstLine.midY

        switch decoration {
        case .bullet:
            drawBullet(originX: renderingOrigin.x, centerY: centerY, in: context)
        case .numbered(let number):
            drawNumber(number, originX: renderingOrigin.x, firstLine: firstLine, renderingOriginY: renderingOrigin.y)
        case .todo(let checked):
            drawCheckbox(checked: checked, originX: renderingOrigin.x, centerY: centerY, in: context)
        case .quote:
            drawQuoteBar(renderingOrigin: renderingOrigin, in: context)
        case .callout(let icon):
            drawCalloutIcon(icon, originX: renderingOrigin.x, firstLine: firstLine, renderingOriginY: renderingOrigin.y)
        case .divider:
            drawDivider(renderingOrigin: renderingOrigin, centerY: centerY, in: context)
        }
    }

    private func firstLineRect() -> CGRect {
        if let first = textLineFragments.first {
            return first.typographicBounds
        }
        return CGRect(x: 0, y: 0, width: layoutFragmentFrame.width, height: 22)
    }

    private func drawBullet(originX: CGFloat, centerY: CGFloat, in context: CGContext) {
        let radius: CGFloat = 2.75
        let dotRect = CGRect(
            x: originX + 12 - radius,
            y: centerY - radius,
            width: radius * 2,
            height: radius * 2
        )
        context.setFillColor(NoteColor.secondaryText.nsColor.cgColor)
        context.fillEllipse(in: dotRect)
    }

    private func drawNumber(_ number: Int, originX: CGFloat, firstLine: CGRect, renderingOriginY: CGFloat) {
        let label = "\(number)." as NSString
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NoteFont.listMarker.nsFont,
            .foregroundColor: NoteColor.secondaryText.nsColor,
            .paragraphStyle: style,
        ]
        let rect = CGRect(
            x: originX,
            y: renderingOriginY + firstLine.minY + 1,
            width: 22,
            height: max(firstLine.height, 20)
        )
        label.draw(in: rect, withAttributes: attrs)
    }

    private func drawCheckbox(checked: Bool, originX: CGFloat, centerY: CGFloat, in context: CGContext) {
        let size = Self.checkboxSize
        let boxRect = CGRect(
            x: originX + Self.checkboxOriginX,
            y: centerY - size / 2,
            width: size,
            height: size
        )
        let path = CGPath(roundedRect: boxRect, cornerWidth: 3.5, cornerHeight: 3.5, transform: nil)
        if checked {
            context.setFillColor(NoteColor.accentFill.nsColor.cgColor)
            context.addPath(path)
            context.fillPath()

            // 填充上的对勾
            context.setStrokeColor(NoteColor.textOnAccent.nsColor.cgColor)
            context.setLineWidth(1.8)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.beginPath()
            context.move(to: CGPoint(x: boxRect.minX + 3.6, y: boxRect.midY + 0.3))
            context.addLine(to: CGPoint(x: boxRect.minX + 6.5, y: boxRect.maxY - 3.6))
            context.addLine(to: CGPoint(x: boxRect.maxX - 3.3, y: boxRect.minY + 4.0))
            context.strokePath()
        } else {
            context.setStrokeColor(NoteColor.secondaryText.nsColor.cgColor)
            context.setLineWidth(1.4)
            context.addPath(path)
            context.strokePath()
        }
    }

    private func drawQuoteBar(renderingOrigin: CGPoint, in context: CGContext) {
        let height = max(layoutFragmentFrame.height - 6, 16)
        let barRect = CGRect(
            x: renderingOrigin.x + 4,
            y: renderingOrigin.y + 2,
            width: 3,
            height: height
        )
        let path = CGPath(roundedRect: barRect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
        context.setFillColor(NoteColor.tertiaryText.nsColor.cgColor)
        context.addPath(path)
        context.fillPath()
    }

    private func drawCalloutIcon(_ icon: String, originX: CGFloat, firstLine: CGRect, renderingOriginY: CGFloat) {
        let label = icon as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NoteFont.listMarker.nsFont
        ]
        let rect = CGRect(
            x: originX + 5,
            y: renderingOriginY + firstLine.minY + 1,
            width: 20,
            height: max(firstLine.height, 20)
        )
        label.draw(in: rect, withAttributes: attrs)
    }

    private func drawDivider(renderingOrigin: CGPoint, centerY: CGFloat, in context: CGContext) {
        let width = max(layoutFragmentFrame.width, 240)
        context.setStrokeColor(NoteColor.separator.nsColor.cgColor)
        context.setLineWidth(1)
        context.beginPath()
        context.move(to: CGPoint(x: renderingOrigin.x, y: centerY))
        context.addLine(to: CGPoint(x: renderingOrigin.x + width, y: centerY))
        context.strokePath()
    }
}

/// TextKit 2 布局管理器代理：按需为带装饰的段落返回 `BlockTextLayoutFragment`，
/// 普通段落和标题复用系统默认 `NSTextLayoutFragment` 以降低长文档开销。
@MainActor
public final class NoteEditorLayoutManagerDelegate: NSObject, NSTextLayoutManagerDelegate {
    /// 用于文档末尾空行（`attributedString.length == 0`）读取当前待输入段落的块样式与序号。
    public var trailingEmptyBlockProvider: (@MainActor () -> (kind: EditorBlockKind, listNumber: Int))?

    public nonisolated func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager,
        textLayoutFragmentFor location: any NSTextLocation,
        in textElement: NSTextElement
    ) -> NSTextLayoutFragment {
        guard let paragraph = textElement as? NSTextParagraph else {
            return NSTextLayoutFragment(textElement: textElement, range: textElement.elementRange)
        }

        let attrString = paragraph.attributedString
        let kind: EditorBlockKind
        let listNumber: Int
        let calloutIcon: String

        if attrString.length > 0 {
            let attrs = attrString.attributes(at: 0, effectiveRange: nil)
            kind = EditorBlockKind.decode(attrs[.noteBlockKind] as? String)
            listNumber = (attrs[.noteListNumber] as? Int) ?? 1
            calloutIcon = (attrs[.noteCalloutIcon] as? String) ?? "💡"
        } else if let trailing = MainActor.assumeIsolated({ self.trailingEmptyBlockProvider?() }) {
            kind = trailing.kind
            listNumber = trailing.listNumber
            calloutIcon = "💡"
        } else {
            return NSTextLayoutFragment(textElement: textElement, range: textElement.elementRange)
        }

        let decoration: BlockDecoration? =
            switch kind {
            case .bulletItem: .bullet
            case .numberedItem: .numbered(listNumber)
            case .todo(let checked): .todo(checked: checked)
            case .quote: .quote
            case .callout: .callout(icon: calloutIcon)
            case .divider: .divider
            default: nil
            }

        if let decoration {
            return BlockTextLayoutFragment(
                textElement: textElement,
                range: textElement.elementRange,
                decoration: decoration
            )
        }
        return NSTextLayoutFragment(textElement: textElement, range: textElement.elementRange)
    }
}
