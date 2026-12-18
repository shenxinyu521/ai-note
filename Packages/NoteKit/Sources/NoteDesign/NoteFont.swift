import AppKit
import SwiftUI

/// 字体变量。全部基于系统字体（不带字体文件，不写死“PingFang SC”），中文自动回退到苹方（docs/04 第 3.4 节）。
///
/// SwiftUI 用 `.font`，AppKit 用 `.nsFont`；两边字号和粗细一致。中文最小 11pt，系统的 caption（10pt）不再用。
/// 编辑器里的字体（`heading1`～`heading6`、`editorBody`、`editorCode`、`listMarker`）是固定字号，不跟系统文字样式走，
/// 正文和标题还有固定行高（`lineHeight`）。
/// 临时调整粗细、数字等宽可以在 SwiftUI 版上接修饰，比如 `NoteFont.caption.font.monospacedDigit()`。
public enum NoteFont: String, CaseIterable, Sendable {
    // MARK: 编辑器

    /// 编辑器的标题 1：25 中粗，行高 34。
    case heading1
    /// 编辑器的标题 2：21 中粗，行高 30。
    case heading2
    /// 编辑器的标题 3：18 中粗，行高 27。
    case heading3
    /// 编辑器的标题 4：16.5 中粗，行高 26。
    case heading4
    /// 编辑器的标题 5：16 中粗，行高 28。字号和正文一样，靠中粗和更大的上间距区分。
    case heading5
    /// 编辑器的标题 6：15 中粗，行高 24，文字用次要文字色。
    case heading6
    /// 编辑器的正文：段落、列表、待办、引用。16，行高 28。
    case editorBody
    /// 编辑器里的代码：行内代码、代码块。14.5 等宽，行高 22。
    case editorCode
    /// 编辑器里块左边的文字标记：有序列表的序号（15，数字等宽）、提示块的图标。
    case listMarker

    // MARK: 界面

    /// 笔记标题：30 中粗（行高 40）。
    case title
    /// 整页提示的标题：笔记库打不开。20 中粗。
    case pageTitle
    /// 小标题：区块标题、示例图片上的说明。
    case sectionTitle
    /// 列表卡片标题、空状态标题：14 中粗。
    case headline
    /// 正文：侧栏行（13）、界面里的说明文字。
    case body
    /// 提示：横幅、提示条、编辑区日期行、空状态说明（12）。
    case callout
    /// 比正文小一号的文字：反向链接条目的标题、编辑器里图片下面的文件名。
    case subheadline
    /// 列表卡片摘要：12.5，行距 3（`snippetLineSpacing`）。
    case snippet
    /// 分组标题（侧栏“笔记本”、列表“今天”）：11 中粗，字距 1（`tracking`）。
    case groupLabel
    /// 说明文字：元信息、日期、数量（11）。数量用 `.monospacedDigit()`。
    case caption
    /// 等宽：代码、需要对齐的数字。
    case monospaced

    /// 字距。只有分组标题有（docs/04 第 3.4 节）：SwiftUI 用 `.tracking(NoteFont.groupLabel.tracking)`，
    /// AppKit 用 `.kern` 属性。
    public var tracking: CGFloat { self == .groupLabel ? 1 : 0 }

    /// 列表卡片摘要的行距。
    public static let snippetLineSpacing: CGFloat = 3

    /// SwiftUI 版。
    public var font: Font {
        switch self {
        case .heading1: .system(size: 25, weight: .semibold)
        case .heading2: .system(size: 21, weight: .semibold)
        case .heading3: .system(size: 18, weight: .semibold)
        case .heading4: .system(size: 16.5, weight: .semibold)
        case .heading5: .system(size: 16, weight: .semibold)
        case .heading6: .system(size: 15, weight: .semibold)
        case .editorBody: .system(size: 16, weight: .regular)
        case .editorCode: .system(size: 14.5, weight: .regular, design: .monospaced)
        case .listMarker: .system(size: 15, weight: .regular).monospacedDigit()
        case .title: .system(size: 30, weight: .semibold)
        case .pageTitle: .system(size: 20, weight: .semibold)
        case .sectionTitle: .system(.title3, weight: .semibold)
        case .headline: .system(size: 14, weight: .semibold)
        case .body: .body
        case .callout: .callout
        case .subheadline: .subheadline
        case .snippet: .system(size: 12.5, weight: .regular)
        case .groupLabel: .system(size: 11, weight: .semibold)
        case .caption: .system(size: 11, weight: .regular)
        case .monospaced: .system(.body, design: .monospaced)
        }
    }

    /// AppKit 版。
    ///
    /// 进程里第一次取字体要在主线程上：刚启动时几个线程同时第一次取系统字体，等宽字体（`editorCode`、`monospaced`）
    /// 偶尔是坏的（字号 0、没有名字，macOS 27.2 实测）。主线程先取过，后台线程再取没问题。
    public var nsFont: NSFont {
        switch self {
        case .heading1: .systemFont(ofSize: 25, weight: .semibold)
        case .heading2: .systemFont(ofSize: 21, weight: .semibold)
        case .heading3: .systemFont(ofSize: 18, weight: .semibold)
        case .heading4: .systemFont(ofSize: 16.5, weight: .semibold)
        case .heading5: .systemFont(ofSize: 16, weight: .semibold)
        case .heading6: .systemFont(ofSize: 15, weight: .semibold)
        case .editorBody: .systemFont(ofSize: 16, weight: .regular)
        case .editorCode: .monospacedSystemFont(ofSize: 14.5, weight: .regular)
        case .listMarker: .monospacedDigitSystemFont(ofSize: 15, weight: .regular)
        case .title: .systemFont(ofSize: 30, weight: .semibold)
        case .pageTitle: .systemFont(ofSize: 20, weight: .semibold)
        case .sectionTitle: .systemFont(ofSize: Self.size(of: .title3), weight: .semibold)
        case .headline: .systemFont(ofSize: 14, weight: .semibold)
        case .body: .preferredFont(forTextStyle: .body)
        case .callout: .preferredFont(forTextStyle: .callout)
        case .subheadline: .preferredFont(forTextStyle: .subheadline)
        case .snippet: .systemFont(ofSize: 12.5, weight: .regular)
        case .groupLabel: .systemFont(ofSize: 11, weight: .semibold)
        case .caption: .systemFont(ofSize: 11, weight: .regular)
        case .monospaced: .monospacedSystemFont(ofSize: Self.size(of: .body), weight: .regular)
        }
    }

    private static func size(of style: NSFont.TextStyle) -> CGFloat {
        NSFont.preferredFont(forTextStyle: style).pointSize
    }
}

// MARK: - 编辑器的行高和行内样式

extension NoteFont {
    /// 编辑器正文和标题的固定行高（docs/04 第 3.4 节）。中英混排时每行一样高，不用行高倍数。
    /// 界面文字和列表序号没有固定行高，是 nil。
    public var lineHeight: CGFloat? {
        switch self {
        case .heading1: 34
        case .heading2: 30
        case .heading3: 27
        case .heading4: 26
        case .heading5: 28
        case .heading6: 24
        case .editorBody: 28
        case .editorCode: 22
        default: nil
        }
    }

    /// 斜体里中文的倾斜（字体矩阵的横向错切）。苹方没有斜体，系统不会自动倾斜；英文用 SF Pro 的真斜体，不再加。
    public static let italicObliqueness: CGFloat = 0.2

    /// 编辑器里的粗体、斜体：在块本来的字体（正文、标题、代码）上改。
    /// 粗体用中粗；本来就是中粗的标题再加一级到粗体。斜体用系统字体的真斜体，中文落到倾斜 `italicObliqueness` 的回退字体。
    public static func editorInline(_ base: NSFont, bold: Bool, italic: Bool) -> NSFont {
        var font = base
        if bold {
            let weight: NSFont.Weight =
                Self.weight(of: base) < NSFont.Weight.semibold.rawValue - 0.01 ? .semibold : .bold
            font = Self.systemFont(like: base, weight: weight)
        }
        if italic {
            let upright = font
            let traits = font.fontDescriptor.symbolicTraits.union(.italic)
            font = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: font.pointSize) ?? font
            font = withObliqueCJKFallback(font, upright: upright)
        }
        return font
    }

    /// 给斜体字体配上倾斜的中日韩回退字体：英文走 SF Pro 的真斜体，中文落到回退字体（苹方等）时按
    /// `italicObliqueness` 倾斜。TextKit 2 不认 `.obliqueness` 属性，只能把倾斜放进字体的矩阵里。
    /// 回退字体由系统按文字挑（`CTFontCreateForString`），不写死字体名。
    /// 只有 macOS 27 起回退时认这里的矩阵（CI 上 macOS 26 实测是正的）；已经打出来的字由编辑器另外直接设成
    /// `editorObliqueFallback` 的字体，这里管的是输入法正在组合的字。
    private static func withObliqueCJKFallback(_ font: NSFont, upright: NSFont) -> NSFont {
        var skew = CGAffineTransform(a: 1, b: 0, c: italicObliqueness, d: 1, tx: 0, ty: 0)
        var cascade: [NSFontDescriptor] = []
        var seen: Set<String> = []
        for sample in ["中", "あ", "한"] {
            let fallback = CTFontCreateForString(
                upright as CTFont, sample as CFString, CFRange(location: 0, length: (sample as NSString).length))
            let name = CTFontCopyPostScriptName(fallback) as String
            guard name != upright.fontName, seen.insert(name).inserted else { continue }
            let skewed = CTFontCreateCopyWithAttributes(fallback, upright.pointSize, &skew, nil)
            cascade.append(CTFontCopyFontDescriptor(skewed) as NSFontDescriptor)
        }
        guard !cascade.isEmpty else { return font }
        let descriptor = font.fontDescriptor.addingAttributes([.cascadeList: cascade])
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }

    /// 斜体里一段中日韩文字实际该用的字体：斜体字体自己没有这些字时系统挑的回退字体（苹方等），按
    /// `italicObliqueness` 倾斜。斜体字体自己就能显示的（英文）返回 `nil`。
    /// macOS 26 的 Core Text 回退时不认 cascadeList 里描述带的矩阵，所以编辑器把这个字体直接设在这些字上。
    public static func editorObliqueFallback(for italic: NSFont, text: String) -> NSFont? {
        let length = (text as NSString).length
        guard length > 0 else { return nil }
        let fallback = CTFontCreateForString(italic as CTFont, text as CFString, CFRange(location: 0, length: length))
        guard CTFontCopyPostScriptName(fallback) as String != italic.fontName else { return nil }
        var skew = CGAffineTransform(a: 1, b: 0, c: italicObliqueness, d: 1, tx: 0, ty: 0)
        return CTFontCreateCopyWithAttributes(fallback, italic.pointSize, &skew, nil) as NSFont
    }

    /// 笔记链接：中等粗细（docs/04 第 5.1 节）。本来就比中等粗的（标题、粗体）不变。
    public static func editorNoteLink(_ base: NSFont) -> NSFont {
        guard Self.weight(of: base) < NSFont.Weight.medium.rawValue - 0.01 else { return base }
        var font = Self.systemFont(like: base, weight: .medium)
        if base.fontDescriptor.symbolicTraits.contains(.italic) {
            let traits = font.fontDescriptor.symbolicTraits.union(.italic)
            font = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: font.pointSize) ?? font
        }
        return font
    }

    /// 字体的粗细（`NSFont.Weight` 的原始值），取不到时当常规。
    public static func weight(of font: NSFont) -> CGFloat {
        let traits = font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any]
        return (traits?[.weight] as? CGFloat) ?? NSFont.Weight.regular.rawValue
    }

    /// 同字号、同种类（等宽或不等宽）的系统字体，换一个粗细。
    private static func systemFont(like base: NSFont, weight: NSFont.Weight) -> NSFont {
        base.isFixedPitch
            ? .monospacedSystemFont(ofSize: base.pointSize, weight: weight)
            : .systemFont(ofSize: base.pointSize, weight: weight)
    }
}
