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

/// TextKit 2 自定义段落布局片段：在段落缩进留白区绘制列表圆点、序号、待办勾选框、引用竖线、提示图标与分隔线，
/// 并给行内代码、高亮画圆角底色（`.noteRoundedBackground`）。
/// 装饰不占文本字符，避免退格、光标移动与中文输入法组合态被占位字符干扰。
///
/// 位置：片段的 `layoutFragmentFrame` 从文字起点开始（已经算上了段落缩进），所以装饰画在片段左边的负坐标里，
/// 按“文字起点往左”算，`renderingSurfaceBounds` 也往左扩出这块留白；纵向和第一行文字居中（按字的基线和大写字母高度算，
/// 不按行框算：固定行高时多出来的高度都在字的上方）。
/// 颜色和字体取自 `NoteDesign`；圆点半径、圆圈大小、对勾路径这些是图形本身的几何尺寸，留在这里。
public final class BlockTextLayoutFragment: NSTextLayoutFragment {
    /// 段落本身的装饰，画在第一行。
    public let decoration: BlockDecoration?
    /// 文档末尾空段落（最后一个换行之后）的装饰：TextKit 2 把那一行排在最后一段的片段里，用 `typingAttributes` 的样式。
    public let trailingDecoration: BlockDecoration?
    private let font: NSFont
    private let trailingFont: NSFont
    /// 末尾空段落的文字起点比这一段第一行的文字起点往右多少。TextKit 2 排那一行时用的是光标处的打字属性，
    /// 光标不在文末时那一行的起点不对，所以末尾的装饰按这个偏移定位，不按那一行。
    private let trailingIndentOffset: CGFloat

    /// 列表圆点、序号、勾选框所在的留白宽度（文字起点往左），也是勾选框的点击范围。
    static let gutterWidth: CGFloat = EditorMetrics.listIndent
    private static let bulletDiameter: CGFloat = 5
    /// 圆点在留白里的中心（离留白左边）：设计稿里 5pt 的点放在 14pt 宽的框里
    private static let bulletCenterX: CGFloat = 7
    private static let checkboxDiameter: CGFloat = 16
    /// 序号右边离文字的距离：设计稿里序号放在 16pt 宽的框里右对齐，框和文字间距 8
    private static let numberTrailingGap: CGFloat = 8

    public init(
        textElement: NSTextElement,
        range rangeInElement: NSTextRange?,
        decoration: BlockDecoration?,
        font: NSFont = EditorStylePaletteFonts.body,
        trailingDecoration: BlockDecoration? = nil,
        trailingFont: NSFont = EditorStylePaletteFonts.body,
        trailingIndentOffset: CGFloat = 0
    ) {
        self.decoration = decoration
        self.trailingDecoration = trailingDecoration
        self.font = font
        self.trailingFont = trailingFont
        self.trailingIndentOffset = trailingIndentOffset
        super.init(textElement: textElement, range: rangeInElement)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("BlockTextLayoutFragment does not support NSCoder")
    }

    // MARK: 几何

    private struct LineMetrics {
        /// 文字起点（片段坐标）
        let textStartX: CGFloat
        let baselineY: CGFloat
        let box: CGRect
    }

    private func metrics(ofLineAt index: Int) -> LineMetrics? {
        guard textLineFragments.indices.contains(index) else { return nil }
        let line = textLineFragments[index]
        let bounds = line.typographicBounds
        return LineMetrics(
            textStartX: bounds.minX + line.glyphOrigin.x, baselineY: bounds.minY + line.glyphOrigin.y, box: bounds)
    }

    /// 末尾空段落那一行：纵向按那一行，横向按第一行的文字起点加上缩进差。
    private var trailingLineMetrics: LineMetrics? {
        guard let index = trailingLineIndex, let line = metrics(ofLineAt: index), let first = metrics(ofLineAt: 0)
        else { return nil }
        return LineMetrics(
            textStartX: first.textStartX + trailingIndentOffset, baselineY: line.baselineY, box: line.box)
    }

    /// 装饰画在哪一行：段落自己的画在第一行；末尾空段落的画在最后一行（那一行没有字）。
    private var trailingLineIndex: Int? {
        guard trailingDecoration != nil, let last = textLineFragments.last, last.characterRange.length == 0 else {
            return nil
        }
        return textLineFragments.count - 1
    }

    /// 装饰的范围（片段坐标）。测试用它确认装饰在文字左边、和第一行文字垂直居中。
    public func markerRect(trailing: Bool = false) -> CGRect? {
        guard let decoration = trailing ? trailingDecoration : decoration,
            let line = trailing ? trailingLineMetrics : metrics(ofLineAt: 0)
        else { return nil }
        return markerRect(for: decoration, line: line, font: trailing ? trailingFont : font)
    }

    /// 第一行文字的垂直中心：基线往上半个大写字母高度（中文方块字的中心也在这附近）。
    private func textCenterY(_ line: LineMetrics, font: NSFont) -> CGFloat {
        line.baselineY - font.capHeight / 2
    }

    private func markerRect(for decoration: BlockDecoration, line: LineMetrics, font: NSFont) -> CGRect {
        let gutterMinX = line.textStartX - Self.gutterWidth
        let centerY = textCenterY(line, font: font)
        switch decoration {
        case .bullet:
            let d = Self.bulletDiameter
            return CGRect(x: gutterMinX + Self.bulletCenterX - d / 2, y: centerY - d / 2, width: d, height: d)
        case .todo:
            let d = Self.checkboxDiameter
            return CGRect(x: gutterMinX, y: centerY - d / 2, width: d, height: d)
        case .numbered(let number):
            // 序号和文字基线对齐；范围按字的高度（ascender 到 descender）算
            let markerFont = EditorStylePaletteFonts.listMarker
            let width = Self.numberLabel(number).size().width
            return CGRect(
                x: line.textStartX - Self.numberTrailingGap - width,
                y: line.baselineY - markerFont.ascender,
                width: width, height: markerFont.ascender - markerFont.descender)
        case .callout:
            return CGRect(x: line.textStartX - 23, y: line.box.minY, width: 20, height: line.box.height)
        case .quote:
            let lastBaseline = metrics(ofLineAt: textLineFragments.count - 1)?.baselineY ?? line.baselineY
            let top = line.baselineY - font.ascender
            return CGRect(
                x: line.textStartX - EditorMetrics.quoteTextIndent, y: top, width: EditorMetrics.quoteBarWidth,
                height: lastBaseline - font.descender - top)
        case .divider:
            return CGRect(x: line.textStartX, y: line.box.midY.rounded(.down), width: textWidth, height: 1)
        }
    }

    /// 文本容器里文字能占的宽度（分隔线画这么长）
    private var textWidth: CGFloat {
        guard let container = textLayoutManager?.textContainer else { return 240 }
        return max(0, container.size.width - container.lineFragmentPadding * 2)
    }

    /// 待办勾选框在 TextContainer 坐标系里的点击范围：文字左边的整块留白、第一行的高度。不是待办返回 `nil`。
    public func checkboxHitRect(inContainer containerOrigin: CGPoint = .zero, trailing: Bool = false) -> CGRect? {
        guard case .todo = trailing ? trailingDecoration : decoration,
            let line = trailing ? trailingLineMetrics : metrics(ofLineAt: 0)
        else { return nil }
        let frame = layoutFragmentFrame
        return CGRect(
            x: containerOrigin.x + frame.minX + line.textStartX - Self.gutterWidth,
            y: containerOrigin.y + frame.minY + line.box.minY,
            width: Self.gutterWidth,
            height: max(line.box.height, Self.checkboxDiameter)
        )
    }

    public override var renderingSurfaceBounds: CGRect {
        var bounds = super.renderingSurfaceBounds
        if decoration != nil || trailingDecoration != nil {
            let gutter = Self.gutterWidth + EditorMetrics.listIndent * CGFloat(EditorMetrics.maxIndentLevel) + 2
            // 末尾空段落比这一段缩进得深时，它的装饰在这一段文字起点的右边
            let width = gutter + max(0, trailingIndentOffset)
            bounds = bounds.union(CGRect(x: -gutter, y: 0, width: width, height: layoutFragmentFrame.height))
        }
        if decoration == .divider {
            bounds = bounds.union(CGRect(x: 0, y: 0, width: textWidth, height: layoutFragmentFrame.height))
        }
        return bounds
    }

    // MARK: 绘制

    public override func draw(at renderingOrigin: CGPoint, in context: CGContext) {
        drawRoundedBackgrounds(at: renderingOrigin, in: context)
        super.draw(at: renderingOrigin, in: context)

        context.saveGState()
        defer { context.restoreGState() }
        if let decoration, let line = metrics(ofLineAt: 0) {
            draw(decoration, line: line, font: font, origin: renderingOrigin, in: context)
        }
        if let trailingDecoration, let line = trailingLineMetrics {
            draw(trailingDecoration, line: line, font: trailingFont, origin: renderingOrigin, in: context)
        }
    }

    private func draw(
        _ decoration: BlockDecoration, line: LineMetrics, font: NSFont, origin: CGPoint, in context: CGContext
    ) {
        let rect = markerRect(for: decoration, line: line, font: font).offsetBy(dx: origin.x, dy: origin.y)
        switch decoration {
        case .bullet:
            context.setFillColor(NoteColor.accent.nsColor.cgColor)
            context.fillEllipse(in: rect)
        case .numbered(let number):
            Self.numberLabel(number).draw(at: rect.origin)
        case .todo(let checked):
            drawCheckbox(checked: checked, in: rect, context: context)
        case .quote:
            context.setFillColor(NoteColor.quoteBar.nsColor.cgColor)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
            context.fillPath()
        case .callout(let icon):
            (icon as NSString).draw(in: rect, withAttributes: [.font: EditorStylePaletteFonts.listMarker])
        case .divider:
            context.setFillColor(NoteColor.separator.nsColor.cgColor)
            context.fill(rect)
        }
    }

    private static func numberLabel(_ number: Int) -> NSAttributedString {
        NSAttributedString(
            string: "\(number).",
            attributes: [.font: EditorStylePaletteFonts.listMarker, .foregroundColor: NoteColor.accent.nsColor])
    }

    /// 16pt 圆圈：没勾是 `tertiaryText` 空心圆；勾上是 `accentFill` 实心圆加 `textOnAccent` 的勾（docs/04 第 5.1 节）
    private func drawCheckbox(checked: Bool, in rect: CGRect, context: CGContext) {
        if checked {
            context.setFillColor(NoteColor.accentFill.nsColor.cgColor)
            context.fillEllipse(in: rect)
            context.setStrokeColor(NoteColor.textOnAccent.nsColor.cgColor)
            context.setLineWidth(1.6)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.beginPath()
            // 坐标是翻转的（y 向下）
            context.move(to: CGPoint(x: rect.minX + rect.width * 0.29, y: rect.minY + rect.height * 0.52))
            context.addLine(to: CGPoint(x: rect.minX + rect.width * 0.44, y: rect.minY + rect.height * 0.67))
            context.addLine(to: CGPoint(x: rect.minX + rect.width * 0.72, y: rect.minY + rect.height * 0.36))
            context.strokePath()
        } else {
            let lineWidth: CGFloat = 1.5
            context.setStrokeColor(NoteColor.tertiaryText.nsColor.cgColor)
            context.setLineWidth(lineWidth)
            context.strokeEllipse(in: rect.insetBy(dx: lineWidth / 2, dy: lineWidth / 2))
        }
    }

    /// 行内代码、高亮的圆角底色：按字的高度（基线往上 ascender、往下 descender），圆角 `NoteRadius.small`
    private func drawRoundedBackgrounds(at origin: CGPoint, in context: CGContext) {
        guard let paragraph = textElement as? NSTextParagraph else { return }
        let text = paragraph.attributedString
        guard text.length > 0 else { return }
        var found = false
        text.enumerateAttribute(.noteRoundedBackground, in: NSRange(location: 0, length: text.length)) {
            value, _, stop in
            if value != nil {
                found = true
                stop.pointee = true
            }
        }
        guard found else { return }

        let string = text.string as NSString
        for line in textLineFragments where line.characterRange.length > 0 {
            var lineRange = line.characterRange
            // 行尾的换行不画
            while lineRange.length > 0, string.character(at: NSMaxRange(lineRange) - 1) == 0x0A {
                lineRange.length -= 1
            }
            guard lineRange.length > 0, NSMaxRange(lineRange) <= text.length else { continue }
            let lineOrigin = line.typographicBounds.origin
            let baseline = lineOrigin.y + line.glyphOrigin.y
            text.enumerateAttributes(in: lineRange) { attrs, range, _ in
                guard let color = attrs[.noteRoundedBackground] as? NSColor else { return }
                let runFont = (attrs[.font] as? NSFont) ?? font
                let startX = line.locationForCharacter(at: range.location).x
                let endX = line.locationForCharacter(at: NSMaxRange(range)).x
                let rect = CGRect(
                    x: origin.x + lineOrigin.x + min(startX, endX),
                    y: origin.y + baseline - runFont.ascender,
                    width: abs(endX - startX),
                    height: runFont.ascender - runFont.descender
                )
                guard rect.width > 0 else { return }
                context.setFillColor(color.cgColor)
                context.addPath(
                    CGPath(
                        roundedRect: rect, cornerWidth: NoteRadius.small, cornerHeight: NoteRadius.small,
                        transform: nil))
                context.fillPath()
            }
        }
    }
}

/// 装饰用的字体。片段在 TextKit 的线程上创建，不碰 `@MainActor` 的样式表，直接取 `NoteFont`。
public enum EditorStylePaletteFonts {
    public static var body: NSFont { NoteFont.editorBody.nsFont }
    public static var listMarker: NSFont { NoteFont.listMarker.nsFont }

    /// 块类型对应的基础字体（和 `EditorStylePalette.baseFont(for:)` 一致），给装饰算文字的高度。
    static func font(for kind: EditorBlockKind) -> NSFont {
        switch kind {
        case .heading(let level):
            let tokens: [NoteFont] = [.heading1, .heading2, .heading3, .heading4, .heading5, .heading6]
            return tokens[min(max(level, 1), tokens.count) - 1].nsFont
        case .code: return NoteFont.editorCode.nsFont
        default: return NoteFont.editorBody.nsFont
        }
    }
}

/// TextKit 2 布局管理器代理：每个段落都用 `BlockTextLayoutFragment`（要给行内代码、高亮画圆角底色），
/// 列表、待办、引用、分隔线这些段落再带上装饰。
@MainActor
public final class NoteEditorLayoutManagerDelegate: NSObject, NSTextLayoutManagerDelegate {
    /// 文档末尾空段落（空文档，或最后一个换行之后）的块样式与序号。
    /// `textIndent` 是这个空段落文字起点的缩进（段落样式的 `firstLineHeadIndent`）。
    public var trailingEmptyBlockProvider:
        (@MainActor () -> (kind: EditorBlockKind, listNumber: Int, textIndent: CGFloat))?

    public nonisolated func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager,
        textLayoutFragmentFor location: any NSTextLocation,
        in textElement: NSTextElement
    ) -> NSTextLayoutFragment {
        guard let paragraph = textElement as? NSTextParagraph else {
            return NSTextLayoutFragment(textElement: textElement, range: textElement.elementRange)
        }

        let attrString = paragraph.attributedString
        let trailing = MainActor.assumeIsolated { self.trailingEmptyBlockProvider?() }
        var decoration: BlockDecoration?
        var font = EditorStylePaletteFonts.body
        var trailingDecoration: BlockDecoration?
        var trailingFont = EditorStylePaletteFonts.body
        var trailingIndentOffset: CGFloat = 0

        if attrString.length > 0 {
            let attrs = attrString.attributes(at: 0, effectiveRange: nil)
            let kind = EditorBlockKind.decode(attrs[.noteBlockKind] as? String)
            decoration = Self.decoration(
                for: kind, listNumber: (attrs[.noteListNumber] as? Int) ?? 1,
                calloutIcon: (attrs[.noteCalloutIcon] as? String) ?? "💡")
            font = EditorStylePaletteFonts.font(for: kind)

            // 最后一段以换行结尾：末尾空段落排在这个片段的最后一行
            let isLastParagraph =
                textElement.elementRange.map {
                    $0.endLocation.compare(textLayoutManager.documentRange.endLocation) != .orderedAscending
                } ?? false
            if isLastParagraph, attrString.string.hasSuffix("\n"), let trailing {
                trailingDecoration = Self.decoration(
                    for: trailing.kind, listNumber: trailing.listNumber, calloutIcon: "💡")
                trailingFont = EditorStylePaletteFonts.font(for: trailing.kind)
                let style = attrs[.paragraphStyle] as? NSParagraphStyle
                trailingIndentOffset = trailing.textIndent - (style?.firstLineHeadIndent ?? 0)
            }
        } else if let trailing {
            decoration = Self.decoration(for: trailing.kind, listNumber: trailing.listNumber, calloutIcon: "💡")
            font = EditorStylePaletteFonts.font(for: trailing.kind)
        }

        return BlockTextLayoutFragment(
            textElement: textElement,
            range: textElement.elementRange,
            decoration: decoration,
            font: font,
            trailingDecoration: trailingDecoration,
            trailingFont: trailingFont,
            trailingIndentOffset: trailingIndentOffset
        )
    }

    nonisolated static func decoration(
        for kind: EditorBlockKind, listNumber: Int, calloutIcon: String
    ) -> BlockDecoration? {
        switch kind {
        case .bulletItem: .bullet
        case .numberedItem: .numbered(listNumber)
        case .todo(let checked): .todo(checked: checked)
        case .quote: .quote
        case .callout: .callout(icon: calloutIcon)
        case .divider: .divider
        default: nil
        }
    }
}
