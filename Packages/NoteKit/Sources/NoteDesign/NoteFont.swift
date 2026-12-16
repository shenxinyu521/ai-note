import AppKit
import SwiftUI

/// 字体变量。全部基于系统字体（不带字体文件），中文自动回退到苹方。
///
/// SwiftUI 用 `.font`，AppKit 用 `.nsFont`；两边按同一个系统文字样式取字号，大小和粗细一致。
/// 临时调整粗细、数字等宽可以在 SwiftUI 版上接修饰，比如 `NoteFont.caption.font.monospacedDigit()`。
public enum NoteFont: String, CaseIterable, Sendable {
    /// 标题：笔记标题。大标题字号，粗体。
    case title
    /// 小标题：区块标题、示例图片上的说明。
    case sectionTitle
    /// 加粗正文：列表行标题、分组标题。
    case headline
    /// 正文。
    case body
    /// 提示：横幅、提示条里的说明。
    case callout
    /// 比正文小一号的标题，比如反向链接条目的标题。
    case subheadline
    /// 说明文字：摘要、元信息。
    case caption
    /// 小号说明文字：日期这类最次要的信息。
    case captionSmall
    /// 等宽：代码、需要对齐的数字。
    case monospaced

    /// SwiftUI 版。
    public var font: Font {
        switch self {
        case .title: .system(.largeTitle, weight: .bold)
        case .sectionTitle: .system(.title3, weight: .semibold)
        case .headline: .headline
        case .body: .body
        case .callout: .callout
        case .subheadline: .subheadline
        case .caption: .caption
        case .captionSmall: .caption2
        case .monospaced: .system(.body, design: .monospaced)
        }
    }

    /// AppKit 版。
    public var nsFont: NSFont {
        switch self {
        case .title: .systemFont(ofSize: Self.size(of: .largeTitle), weight: .bold)
        case .sectionTitle: .systemFont(ofSize: Self.size(of: .title3), weight: .semibold)
        case .headline: .preferredFont(forTextStyle: .headline)
        case .body: .preferredFont(forTextStyle: .body)
        case .callout: .preferredFont(forTextStyle: .callout)
        case .subheadline: .preferredFont(forTextStyle: .subheadline)
        case .caption: .preferredFont(forTextStyle: .caption1)
        case .captionSmall: .preferredFont(forTextStyle: .caption2)
        case .monospaced: .monospacedSystemFont(ofSize: Self.size(of: .body), weight: .regular)
        }
    }

    private static func size(of style: NSFont.TextStyle) -> CGFloat {
        NSFont.preferredFont(forTextStyle: style).pointSize
    }
}
