import AppKit
import Foundation
import NoteCore
import NoteDesign

// MARK: - 自定义属性键

extension NSAttributedString.Key {
    /// 块唯一标识（UUID 字符串），绑定在对应段落范围内。
    public static let noteBlockID = NSAttributedString.Key("dev.ainote.blockID")
    /// 块类型编码字符串（见 `EditorBlockKind.encodedValue`）。
    public static let noteBlockKind = NSAttributedString.Key("dev.ainote.blockKind")
    /// 有序列表序号（从 1 开始，由编辑器动态维护，不单独污染撤销栈）。
    public static let noteListNumber = NSAttributedString.Key("dev.ainote.listNumber")
    /// 列表和待办的缩进级别（Int，0 是顶格）。只在大于 0 时有；存的时候换成 `Block.parentID`。
    public static let noteIndentLevel = NSAttributedString.Key("dev.ainote.indentLevel")
    /// 提示块图标（如 "💡"）。
    public static let noteCalloutIcon = NSAttributedString.Key("dev.ainote.calloutIcon")

    // MARK: 行内标记
    //
    // 每种行内样式都用自己的属性记下来，存的时候只看这些属性，不从字体、颜色反推：
    // 标题本来就是中粗、待办勾上后有删除线、链接有颜色和下划线，从样子反推会把它们误存成行内标记。

    /// 粗体。
    public static let noteBold = NSAttributedString.Key("dev.ainote.bold")
    /// 斜体。
    public static let noteItalic = NSAttributedString.Key("dev.ainote.italic")
    /// 下划线（网址自带的下划线不算）。
    public static let noteUnderline = NSAttributedString.Key("dev.ainote.underline")
    /// 行内代码。
    public static let noteInlineCode = NSAttributedString.Key("dev.ainote.inlineCode")
    /// 删除线（勾上的待办自带的删除线不算）。
    public static let noteInlineStrikethrough = NSAttributedString.Key("dev.ainote.inlineStrikethrough")
    /// 高亮颜色名（用户数据，原样存回去）。
    public static let noteHighlightColor = NSAttributedString.Key("dev.ainote.highlightColor")
    /// 笔记双向链接目标（`<noteUUID>` 或 `<noteUUID>#<blockUUID>`）。
    public static let noteLinkTarget = NSAttributedString.Key("dev.ainote.noteLinkTarget")
    /// 行内标签文本。
    public static let noteTag = NSAttributedString.Key("dev.ainote.tag")

    /// 行内代码、高亮的圆角底色（`NSColor`）。系统的 `.backgroundColor` 只能画直角，
    /// 这个由 `BlockTextLayoutFragment` 画成圆角（docs/04 第 3.6 节，`NoteRadius.small`）。
    public static let noteRoundedBackground = NSAttributedString.Key("dev.ainote.roundedBackground")

    /// 斜体里的中文换成了倾斜的回退字体时，记下原来的斜体字体（`NSFont`），这些字以后不是中文了换回来。
    /// 只管显示，不存（见 `NoteEditorDocumentMapper.applyItalicCJKSlant`）。
    public static let noteItalicFont = NSAttributedString.Key("dev.ainote.italicFont")
}

// MARK: - 块类型枚举

/// 编辑器内可表示的段落块类型。
public enum EditorBlockKind: Hashable, Sendable {
    case paragraph
    case heading(level: Int)
    case bulletItem
    case numberedItem
    case todo(checked: Bool)
    case quote
    case callout
    case toggle
    case code
    case math
    case divider
    case image
    case file
    case ink
    case embed
    case table

    /// 能装子块的块（`Block.parentID` 指向它）：折叠块的内容、表格的单元格。列表的层级另外按缩进算。
    public var canContainChildBlocks: Bool {
        switch self {
        case .toggle, .table: true
        default: false
        }
    }

    /// 标题级别的范围（docs/04 第 5.1 节：标题 1～6）。
    public static let headingLevels = 1...6

    private static func clampedHeading(_ level: Int) -> Int {
        min(max(level, headingLevels.lowerBound), headingLevels.upperBound)
    }

    public var encodedValue: String {
        switch self {
        case .paragraph: "paragraph"
        case .heading(let level): "heading:\(Self.clampedHeading(level))"
        case .bulletItem: "bulletItem"
        case .numberedItem: "numberedItem"
        case .todo(let checked): checked ? "todo:checked" : "todo:unchecked"
        case .quote: "quote"
        case .callout: "callout"
        case .toggle: "toggle"
        case .code: "code"
        case .math: "math"
        case .divider: "divider"
        case .image: "image"
        case .file: "file"
        case .ink: "ink"
        case .embed: "embed"
        case .table: "table"
        }
    }

    public static func decode(_ raw: String?) -> EditorBlockKind {
        guard let raw else { return .paragraph }
        if raw.hasPrefix("heading:"), let level = Int(raw.dropFirst("heading:".count)) {
            return .heading(level: clampedHeading(level))
        }
        switch raw {
        case "paragraph": return .paragraph
        case "bulletItem": return .bulletItem
        case "numberedItem": return .numberedItem
        case "todo:checked": return .todo(checked: true)
        case "todo:unchecked": return .todo(checked: false)
        case "quote": return .quote
        case "callout": return .callout
        case "toggle": return .toggle
        case "code": return .code
        case "math": return .math
        case "divider": return .divider
        case "image": return .image
        case "file": return .file
        case "ink": return .ink
        case "embed": return .embed
        case "table": return .table
        default: return .paragraph
        }
    }

    public static func from(_ content: BlockContent) -> EditorBlockKind {
        switch content {
        case .paragraph: .paragraph
        case .heading(let level, _): .heading(level: clampedHeading(level))
        case .bulletItem: .bulletItem
        case .numberedItem: .numberedItem
        case .todo(let checked, _): .todo(checked: checked)
        case .quote: .quote
        case .callout: .callout
        case .toggle: .toggle
        case .code: .code
        case .math: .math
        case .divider: .divider
        case .image: .image
        case .file: .file
        case .ink: .ink
        case .embed: .embed
        case .table: .table
        }
    }

    /// 是否为列表或待办块（按回车时连续新建同类型块，空行按回车退回普通段落；可以缩进）。
    public var isListLike: Bool {
        switch self {
        case .bulletItem, .numberedItem, .todo: true
        default: false
        }
    }

    /// 按行首退格时是否应先降级为普通段落。
    public var resetsToParagraphOnLeadingBackspace: Bool {
        switch self {
        case .heading, .bulletItem, .numberedItem, .todo, .quote: true
        default: false
        }
    }

    /// 能用“格式”菜单在这几种之间转换的块（代码块、公式这些 M2 的块不转，转了会丢语言这类信息）。
    public var acceptsBlockFormatting: Bool {
        switch self {
        case .paragraph, .heading, .bulletItem, .numberedItem, .todo, .quote, .callout, .toggle: true
        default: false
        }
    }

    /// 块是否包含可编辑文本内容。
    public var isTextEditable: Bool {
        switch self {
        case .divider, .image, .file, .ink, .embed, .table: false
        default: true
        }
    }

    /// 供界面显示的中文名称。
    public var displayName: String {
        switch self {
        case .paragraph: "正文"
        case .heading(let level): "标题 \(Self.clampedHeading(level))"
        case .bulletItem: "无序列表"
        case .numberedItem: "有序列表"
        case .todo: "待办"
        case .quote: "引用"
        case .callout: "提示"
        case .toggle: "折叠"
        case .code: "代码"
        case .math: "公式"
        case .divider: "分隔线"
        case .image: "图片"
        case .file: "文件"
        case .ink: "手写"
        case .embed: "嵌入"
        case .table: "表格"
        }
    }
}

// MARK: - 排版尺寸

/// 编辑器的排版尺寸（docs/04 第 3.5、3.6、5.1 节）。是布局尺寸，按 docs/02 第 2 节可以直接写数字。
public enum EditorMetrics {
    /// 块和块之间（段落、列表项、待办之间也是）
    public static let blockGap: CGFloat = NoteSpacing.md
    /// 标题 1、2 上方再加
    public static let majorHeadingExtraGap: CGFloat = 14
    /// 标题 3～6 上方再加
    public static let minorHeadingExtraGap: CGFloat = 6
    /// 分隔线上下各留
    public static let dividerPadding: CGFloat = NoteSpacing.sm
    /// 列表、待办的文字缩进；列表每多一级再缩进这么多
    public static let listIndent: CGFloat = NoteSpacing.xl
    /// 引用竖条宽 3，竖条和文字间距 14
    public static let quoteBarWidth: CGFloat = 3
    public static let quoteTextIndent: CGFloat = 17
    /// 列表最多缩进几级（0 是顶格）
    public static let maxIndentLevel = 5
}

// MARK: - 预缓存样式表（避免加载长文档时重复分配 NSParagraphStyle / NSFont）

/// 编辑器排版样式表：预构建并缓存每种块类型的字体、段落样式与基础属性字典，并负责行内标记和属性之间的换算。
/// 字体和颜色都取自 `NoteDesign`（`NoteFont`、`NoteColor`），颜色是动态的，浅色/深色模式自动切换。
///
/// 固定行高：TextKit 2 里行高固定时，多出来的高度全在文字上方（`baselineOffset` 只会把行压矮，挪不动字，
/// macOS 27.2 实测）。设计稿的块间距（`EditorMetrics.blockGap`）是两块文字之间的距离，
/// 所以段落上方只留 `块间距 − 行里文字上方多出来的高度`，相邻两块文字之间正好是块间距。
@MainActor
public final class EditorStylePalette {
    public static let shared = EditorStylePalette()

    public let bodyFont: NSFont
    public let headingFonts: [NSFont]
    public let codeFont: NSFont
    public let mathFont: NSFont
    public let listMarkerFont: NSFont

    public var h1Font: NSFont { headingFonts[0] }
    public var h2Font: NSFont { headingFonts[1] }
    public var h3Font: NSFont { headingFonts[2] }

    private struct StyleKey: Hashable {
        let kind: EditorBlockKind
        let level: Int
    }

    private var cachedAttributes: [StyleKey: [NSAttributedString.Key: Any]] = [:]

    public init() {
        bodyFont = NoteFont.editorBody.nsFont
        headingFonts = Self.headingTokens.map(\.nsFont)
        codeFont = NoteFont.editorCode.nsFont
        // 公式块（M2 前的临时样子）：和正文同字号的衬线斜体
        let serifDescriptor = NSFontDescriptor(fontAttributes: [.family: "Georgia"])
        mathFont =
            NSFont(descriptor: serifDescriptor.withSymbolicTraits(.italic), size: bodyFont.pointSize)
            ?? bodyFont
        listMarkerFont = NoteFont.listMarker.nsFont

        let allKinds: [EditorBlockKind] =
            [.paragraph] + EditorBlockKind.headingLevels.map { .heading(level: $0) } + [
                .bulletItem, .numberedItem, .todo(checked: false), .todo(checked: true), .quote, .callout, .toggle,
                .code, .math, .divider, .image, .file, .ink, .embed, .table,
            ]
        for kind in allKinds {
            let key = StyleKey(kind: kind, level: 0)
            cachedAttributes[key] = buildBaseAttributes(for: kind, level: 0)
        }
    }

    private static let headingTokens: [NoteFont] = [.heading1, .heading2, .heading3, .heading4, .heading5, .heading6]

    /// 块的基础属性：字体、段落样式、文字色、块类型；列表缩进时带上级别。不含块 ID 和序号。
    public func baseAttributes(for kind: EditorBlockKind, level: Int = 0) -> [NSAttributedString.Key: Any] {
        let level = kind.isListLike ? min(max(level, 0), EditorMetrics.maxIndentLevel) : 0
        let key = StyleKey(kind: kind, level: level)
        if let cached = cachedAttributes[key] { return cached }
        let built = buildBaseAttributes(for: kind, level: level)
        cachedAttributes[key] = built
        return built
    }

    public func baseFont(for kind: EditorBlockKind) -> NSFont {
        switch kind {
        case .heading(let level): headingFonts[min(max(level, 1), headingFonts.count) - 1]
        case .code: codeFont
        case .math: mathFont
        default: bodyFont
        }
    }

    /// 块的固定行高；图片、文件这类不按行排的块是 nil。
    public func lineHeight(for kind: EditorBlockKind) -> CGFloat? {
        switch kind {
        case .heading(let level): Self.headingTokens[min(max(level, 1), Self.headingTokens.count) - 1].lineHeight
        case .code: NoteFont.editorCode.lineHeight
        case .divider: EditorMetrics.dividerPadding * 2 + 1
        case .image, .file, .ink, .embed, .table: nil
        default: NoteFont.editorBody.lineHeight
        }
    }

    // MARK: 行内标记 ↔ 属性

    /// 在块的基础属性上加行内标记的样子和标记属性。
    public func applyMarks(
        _ marks: Set<Mark>, kind: EditorBlockKind, to attrs: inout [NSAttributedString.Key: Any]
    ) {
        for key in Self.inlineMarkKeys { attrs[key] = nil }
        attrs[.underlineStyle] = nil
        attrs[.link] = nil
        attrs[.noteRoundedBackground] = nil
        attrs[.noteItalicFont] = nil
        if case .todo(checked: true) = kind {
            // 勾上的待办自带删除线
        } else {
            attrs[.strikethroughStyle] = nil
            attrs[.strikethroughColor] = nil
        }
        attrs[.foregroundColor] = foregroundColor(for: kind)

        var font = inlineFont(base: baseFont(for: kind), marks: marks)
        if marks.contains(.code) {
            attrs[.noteInlineCode] = true
            attrs[.noteRoundedBackground] = NoteColor.codeBackground.nsColor
        }
        if marks.contains(.bold) { attrs[.noteBold] = true }
        if marks.contains(.italic) { attrs[.noteItalic] = true }
        if marks.contains(.underline) {
            attrs[.noteUnderline] = true
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        if marks.contains(.strikethrough) {
            attrs[.noteInlineStrikethrough] = true
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        for mark in marks {
            switch mark {
            case .highlight(let colorName):
                attrs[.noteHighlightColor] = colorName
                attrs[.noteRoundedBackground] = Self.highlightColor(named: colorName).nsColor
            case .link(let url):
                // 网址：accent 加下划线（docs/04 第 5.1 节）
                attrs[.link] = url
                attrs[.foregroundColor] = NoteColor.link.nsColor
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            case .noteLink(let targetNoteID, let targetBlockID):
                // 笔记链接：accent 中等粗细，不带下划线
                attrs[.noteLinkTarget] = EditorNoteLinkCodec.encodeTarget(noteID: targetNoteID, blockID: targetBlockID)
                if let url = EditorNoteLinkCodec.url(for: targetNoteID, blockID: targetBlockID) {
                    attrs[.link] = url
                }
                attrs[.foregroundColor] = NoteColor.accent.nsColor
                if !marks.contains(.code) { font = NoteFont.editorNoteLink(font) }
            case .tag(let name):
                attrs[.noteTag] = name
                attrs[.foregroundColor] = NoteColor.accent.nsColor
            case .bold, .italic, .underline, .strikethrough, .code:
                break
            }
        }
        attrs[.font] = font
    }

    /// 行内标记对应的字体：行内代码用等宽字体，粗体是中粗，斜体用系统斜体，中文落到倾斜的回退字体（见
    /// `NoteFont.editorInline`）。
    public func inlineFont(base: NSFont, marks: Set<Mark>) -> NSFont {
        if marks.contains(.code) { return codeFont }
        let bold = marks.contains(.bold)
        let italic = marks.contains(.italic)
        guard bold || italic else { return base }
        // 斜体要按文字挑回退字体，结果缓存起来，长文档里每段都有斜体时不用每次重算
        let key = InlineFontKey(base: base, bold: bold, italic: italic)
        if let cached = inlineFontCache[key] { return cached }
        let font = NoteFont.editorInline(base, bold: bold, italic: italic)
        inlineFontCache[key] = font
        return font
    }

    private struct InlineFontKey: Hashable {
        let base: NSFont
        let bold: Bool
        let italic: Bool
    }

    private var inlineFontCache: [InlineFontKey: NSFont] = [:]

    /// 一段文字带着的行内标记：只看标记属性（见 `noteBold` 上面的说明）。
    public static func marks(from attrs: [NSAttributedString.Key: Any]) -> Set<Mark> {
        var marks: Set<Mark> = []
        if (attrs[.noteBold] as? Bool) == true { marks.insert(.bold) }
        if (attrs[.noteItalic] as? Bool) == true { marks.insert(.italic) }
        if (attrs[.noteUnderline] as? Bool) == true { marks.insert(.underline) }
        if (attrs[.noteInlineStrikethrough] as? Bool) == true { marks.insert(.strikethrough) }
        if (attrs[.noteInlineCode] as? Bool) == true { marks.insert(.code) }
        if let highlight = attrs[.noteHighlightColor] as? String { marks.insert(.highlight(color: highlight)) }
        if let link = linkMark(from: attrs) { marks.insert(link) }
        if let tag = attrs[.noteTag] as? String { marks.insert(.tag(tag)) }
        return marks
    }

    /// 从别处粘贴进来的文字没有标记属性，按样子认：粗细比块本来的字体粗、斜体、等宽字体、下划线、删除线、链接。
    public static func inferredMarks(fromForeign attrs: [NSAttributedString.Key: Any], baseFont: NSFont) -> Set<Mark> {
        var marks = marks(from: attrs)
        if let font = attrs[.font] as? NSFont {
            if font.isFixedPitch && !baseFont.isFixedPitch {
                marks.insert(.code)
            } else {
                if NoteFont.weight(of: font) >= max(
                    NSFont.Weight.semibold.rawValue, NoteFont.weight(of: baseFont) + 0.05)
                    - 0.01
                {
                    marks.insert(.bold)
                }
                if font.fontDescriptor.symbolicTraits.contains(.italic) { marks.insert(.italic) }
            }
        }
        let isLink = marks.contains { if case .link = $0 { true } else if case .noteLink = $0 { true } else { false } }
        if let underline = attrs[.underlineStyle] as? Int, underline != 0, !isLink { marks.insert(.underline) }
        if let strike = attrs[.strikethroughStyle] as? Int, strike != 0 { marks.insert(.strikethrough) }
        return marks
    }

    private static func linkMark(from attrs: [NSAttributedString.Key: Any]) -> Mark? {
        if let targetRaw = attrs[.noteLinkTarget] as? String, let decoded = EditorNoteLinkCodec.decodeTarget(targetRaw)
        {
            return .noteLink(decoded.noteID, blockID: decoded.blockID)
        }
        let url: URL? =
            if let url = attrs[.link] as? URL {
                url
            } else if let string = attrs[.link] as? String {
                URL(string: string)
            } else {
                nil
            }
        guard let url else { return nil }
        if let noteID = EditorNoteLinkCodec.noteID(from: url) { return .noteLink(noteID, blockID: nil) }
        return .link(url)
    }

    /// 行内标记各自的属性（换块类型、重新套样式时先清掉再按标记加回来）。
    static let inlineMarkKeys: [NSAttributedString.Key] = [
        .noteBold, .noteItalic, .noteUnderline, .noteInlineStrikethrough, .noteInlineCode, .noteHighlightColor,
        .noteLinkTarget, .noteTag,
    ]

    /// 数据里的高亮颜色名（`Mark.highlight(color:)`，用户数据，原样存回去）对应的界面颜色。认不出来的名字按黄色显示。
    static func highlightColor(named name: String) -> NoteColor {
        switch name.lowercased() {
        case "green": .highlightGreen
        case "blue": .highlightBlue
        case "pink", "red": .highlightPink
        default: .highlight
        }
    }

    // MARK: 块样式

    private func buildBaseAttributes(for kind: EditorBlockKind, level: Int) -> [NSAttributedString.Key: Any] {
        var attrs: [NSAttributedString.Key: Any] = [
            .font: baseFont(for: kind),
            .paragraphStyle: makeParagraphStyle(for: kind, level: level),
            .foregroundColor: foregroundColor(for: kind),
            .noteBlockKind: kind.encodedValue,
        ]
        if level > 0 { attrs[.noteIndentLevel] = level }
        switch kind {
        case .todo(checked: true):
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            attrs[.strikethroughColor] = NoteColor.tertiaryText.nsColor
        case .code:
            attrs[.backgroundColor] = NoteColor.codeBackground.nsColor
        case .callout:
            attrs[.backgroundColor] = NoteColor.blockBackground.nsColor
        default:
            break
        }
        return attrs
    }

    private func foregroundColor(for kind: EditorBlockKind) -> NSColor {
        switch kind {
        case .todo(checked: true):
            NoteColor.tertiaryText.nsColor
        case .heading(6), .quote, .divider, .file, .ink, .embed, .table:
            NoteColor.secondaryText.nsColor
        default:
            NoteColor.primaryText.nsColor
        }
    }

    /// 块上方额外多留的距离（docs/04 第 3.6 节）
    private func extraGapAbove(_ kind: EditorBlockKind) -> CGFloat {
        switch kind {
        case .heading(let level): level <= 2 ? EditorMetrics.majorHeadingExtraGap : EditorMetrics.minorHeadingExtraGap
        default: 0
        }
    }

    private func makeParagraphStyle(for kind: EditorBlockKind, level: Int) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        var spaceAbove = EditorMetrics.blockGap + extraGapAbove(kind)
        if let lineHeight = lineHeight(for: kind) {
            style.minimumLineHeight = lineHeight
            style.maximumLineHeight = lineHeight
            if kind != .divider {
                // 固定行高多出来的部分在文字上方，算进块间距里（见类的说明）
                let font = baseFont(for: kind)
                let natural = font.ascender - font.descender + font.leading
                spaceAbove -= max(0, lineHeight - natural)
            }
        }
        style.paragraphSpacingBefore = max(0, spaceAbove.rounded())

        let indent: CGFloat =
            switch kind {
            case .bulletItem, .numberedItem, .todo: EditorMetrics.listIndent * CGFloat(level + 1)
            case .quote: EditorMetrics.quoteTextIndent
            case .callout: 28
            case .code, .math: 10
            default: 0
            }
        style.firstLineHeadIndent = indent
        style.headIndent = indent
        return style.copy() as? NSParagraphStyle ?? style
    }
}
