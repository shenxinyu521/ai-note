import AppKit
import SwiftUI

/// 字体变量。全部基于系统字体（不带字体文件，不写死“PingFang SC”），中文自动回退到苹方（docs/04 第 3.4 节）。
///
/// SwiftUI 用 `.font`，AppKit 用 `.nsFont`；两边字号和粗细一致。中文最小 11pt，系统的 caption（10pt）不再用。
/// 编辑器里的字体（`heading1`～`heading3`、`editorBody`、`editorCode`、`listMarker`）是固定字号，不跟系统文字样式走。
/// 临时调整粗细、数字等宽可以在 SwiftUI 版上接修饰，比如 `NoteFont.caption.font.monospacedDigit()`。
public enum NoteFont: String, CaseIterable, Sendable {
    // MARK: 编辑器

    /// 编辑器的标题 1。
    case heading1
    /// 编辑器的标题 2。
    case heading2
    /// 编辑器的标题 3。
    case heading3
    /// 编辑器的正文：段落、列表、待办、引用。
    case editorBody
    /// 编辑器里的代码：行内代码、代码块。等宽。
    case editorCode
    /// 编辑器里块左边的文字标记：有序列表的序号（数字等宽）、提示块的图标。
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
        case .heading1: .system(size: 26, weight: .bold)
        case .heading2: .system(size: 21, weight: .semibold)
        case .heading3: .system(size: 17, weight: .semibold)
        case .editorBody: .system(size: 15, weight: .regular)
        case .editorCode: .system(size: 13.5, weight: .regular, design: .monospaced)
        case .listMarker: .system(size: 14, weight: .regular).monospacedDigit()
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
        case .heading1: .systemFont(ofSize: 26, weight: .bold)
        case .heading2: .systemFont(ofSize: 21, weight: .semibold)
        case .heading3: .systemFont(ofSize: 17, weight: .semibold)
        case .editorBody: .systemFont(ofSize: 15, weight: .regular)
        case .editorCode: .monospacedSystemFont(ofSize: 13.5, weight: .regular)
        case .listMarker: .monospacedDigitSystemFont(ofSize: 14, weight: .regular)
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
