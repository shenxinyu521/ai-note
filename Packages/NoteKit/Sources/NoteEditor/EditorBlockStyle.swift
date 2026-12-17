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
    /// 提示块图标（如 "💡"）。
    public static let noteCalloutIcon = NSAttributedString.Key("dev.ainote.calloutIcon")

    // MARK: 行内富文本标记（区分视觉装饰与真实 Mark）

    /// 行内代码标记。
    public static let noteInlineCode = NSAttributedString.Key("dev.ainote.inlineCode")
    /// 行内删除线标记（避免把待办已勾选的视觉删除线误回写为 RichText 的 .strikethrough）。
    public static let noteInlineStrikethrough = NSAttributedString.Key("dev.ainote.inlineStrikethrough")
    /// 高亮颜色名。
    public static let noteHighlightColor = NSAttributedString.Key("dev.ainote.highlightColor")
    /// 笔记双向链接目标（`<noteUUID>` 或 `<noteUUID>#<blockUUID>`）。
    public static let noteLinkTarget = NSAttributedString.Key("dev.ainote.noteLinkTarget")
    /// 行内标签文本。
    public static let noteTag = NSAttributedString.Key("dev.ainote.tag")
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

    public var encodedValue: String {
        switch self {
        case .paragraph: "paragraph"
        case .heading(let level): "heading:\(min(max(level, 1), 3))"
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
        switch raw {
        case "paragraph": return .paragraph
        case "heading:1": return .heading(level: 1)
        case "heading:2": return .heading(level: 2)
        case "heading:3": return .heading(level: 3)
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
        case .heading(let level, _): .heading(level: min(max(level, 1), 3))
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

    /// 是否为列表或待办块（按回车时连续新建同类型块，空行按回车退回普通段落）。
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
        case .heading(1): "标题 1"
        case .heading(2): "标题 2"
        case .heading: "标题 3"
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

// MARK: - 预缓存样式表（避免加载长文档时重复分配 NSParagraphStyle / NSFont）

/// 编辑器排版样式表：预构建并缓存每种块类型的字体、段落样式与基础属性字典。
/// 字体和颜色都取自 `NoteDesign`（`NoteFont`、`NoteColor`），颜色是动态的，浅色/深色模式自动切换。
/// 缩进、段落间距、行高倍数是编辑器的排版尺寸，留在这里（C-13 按 docs/04 第 3.4、3.6 节重定）。
@MainActor
public final class EditorStylePalette {
    public static let shared = EditorStylePalette()

    public let bodyFont: NSFont
    public let h1Font: NSFont
    public let h2Font: NSFont
    public let h3Font: NSFont
    public let codeFont: NSFont
    public let mathFont: NSFont
    public let listMarkerFont: NSFont

    private var cachedAttributes: [EditorBlockKind: [NSAttributedString.Key: Any]] = [:]

    public init() {
        bodyFont = NoteFont.editorBody.nsFont
        h1Font = NoteFont.heading1.nsFont
        h2Font = NoteFont.heading2.nsFont
        h3Font = NoteFont.heading3.nsFont
        codeFont = NoteFont.editorCode.nsFont
        // 公式块（M2 前的临时样子）：和正文同字号的衬线斜体
        let serifDescriptor = NSFontDescriptor(fontAttributes: [.family: "Georgia"])
        mathFont =
            NSFont(descriptor: serifDescriptor.withSymbolicTraits(.italic), size: bodyFont.pointSize)
            ?? bodyFont
        listMarkerFont = NoteFont.listMarker.nsFont

        let allKinds: [EditorBlockKind] = [
            .paragraph,
            .heading(level: 1),
            .heading(level: 2),
            .heading(level: 3),
            .bulletItem,
            .numberedItem,
            .todo(checked: false),
            .todo(checked: true),
            .quote,
            .callout,
            .toggle,
            .code,
            .math,
            .divider,
            .image,
            .file,
            .ink,
            .embed,
            .table,
        ]
        for kind in allKinds {
            cachedAttributes[kind] = buildBaseAttributes(for: kind)
        }
    }

    public func baseAttributes(for kind: EditorBlockKind) -> [NSAttributedString.Key: Any] {
        cachedAttributes[kind] ?? buildBaseAttributes(for: kind)
    }

    public func baseFont(for kind: EditorBlockKind) -> NSFont {
        switch kind {
        case .heading(1): h1Font
        case .heading(2): h2Font
        case .heading: h3Font
        case .code: codeFont
        case .math: mathFont
        default: bodyFont
        }
    }

    /// 在基础字体上叠加行内样式（加粗、斜体、行内代码）。
    public func inlineFont(base: NSFont, marks: Set<Mark>) -> NSFont {
        if marks.contains(.code) {
            return codeFont
        }
        var traits: NSFontDescriptor.SymbolicTraits = base.fontDescriptor.symbolicTraits
        if marks.contains(.bold) { traits.insert(.bold) }
        if marks.contains(.italic) { traits.insert(.italic) }
        guard traits != base.fontDescriptor.symbolicTraits else { return base }
        let descriptor = base.fontDescriptor.withSymbolicTraits(traits)
        return NSFont(descriptor: descriptor, size: base.pointSize) ?? base
    }

    private func buildBaseAttributes(for kind: EditorBlockKind) -> [NSAttributedString.Key: Any] {
        let paragraphStyle = makeParagraphStyle(for: kind)
        var attrs: [NSAttributedString.Key: Any] = [
            .font: baseFont(for: kind),
            .paragraphStyle: paragraphStyle,
            .foregroundColor: foregroundColor(for: kind),
            .noteBlockKind: kind.encodedValue,
        ]
        switch kind {
        case .todo(checked: true):
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            attrs[.strikethroughColor] = NoteColor.secondaryText.nsColor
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
        case .todo(checked: true), .quote, .divider, .file, .ink, .embed, .table:
            return NoteColor.secondaryText.nsColor
        default:
            return NoteColor.primaryText.nsColor
        }
    }

    private func makeParagraphStyle(for kind: EditorBlockKind) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineHeightMultiple = 1.32
        switch kind {
        case .paragraph:
            style.paragraphSpacing = 8
        case .heading(1):
            style.lineHeightMultiple = 1.2
            style.paragraphSpacingBefore = 14
            style.paragraphSpacing = 8
        case .heading(2):
            style.lineHeightMultiple = 1.22
            style.paragraphSpacingBefore = 12
            style.paragraphSpacing = 6
        case .heading:
            style.lineHeightMultiple = 1.25
            style.paragraphSpacingBefore = 10
            style.paragraphSpacing = 5
        case .bulletItem, .numberedItem, .todo:
            style.firstLineHeadIndent = 28
            style.headIndent = 28
            style.paragraphSpacing = 5
        case .quote:
            style.firstLineHeadIndent = 16
            style.headIndent = 16
            style.paragraphSpacing = 8
        case .callout:
            style.firstLineHeadIndent = 28
            style.headIndent = 28
            style.paragraphSpacingBefore = 4
            style.paragraphSpacing = 8
        case .code:
            style.lineHeightMultiple = 1.28
            style.firstLineHeadIndent = 10
            style.headIndent = 10
            style.paragraphSpacingBefore = 4
            style.paragraphSpacing = 8
        case .math:
            style.firstLineHeadIndent = 10
            style.headIndent = 10
            style.paragraphSpacing = 8
        case .divider:
            style.paragraphSpacingBefore = 6
            style.paragraphSpacing = 6
        case .image:
            style.paragraphSpacingBefore = 6
            style.paragraphSpacing = 10
        case .toggle, .file, .ink, .embed, .table:
            style.paragraphSpacing = 6
        }
        return style.copy() as? NSParagraphStyle ?? style
    }
}
