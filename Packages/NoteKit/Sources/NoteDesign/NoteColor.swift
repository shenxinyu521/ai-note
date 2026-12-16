import AppKit
import SwiftUI

/// 颜色变量，按用途命名。底层全是系统的动态颜色，浅色/深色外观自动切换，也会跟着“增强对比度”等辅助功能设置变。
///
/// - SwiftUI：`NoteColor` 本身就是 `ShapeStyle`，直接写 `.foregroundStyle(NoteColor.secondaryText)`；
///   需要 `Color` 类型的地方（比如 `AttributedString`）用 `.color`。
/// - AppKit：用 `.nsColor`。
///
/// 不要把颜色解析成固定色值存起来（比如 `cgColor`），否则切换外观后不会跟着变；要在绘制时取。
public enum NoteColor: String, CaseIterable, Sendable {
    // MARK: 背景

    /// 窗口背景。
    case windowBackground
    /// 内容区背景：编辑区、列表这类承载内容的区域。
    case contentBackground
    /// 比内容区低一层的背景，比如页面以外的留白。
    case secondaryBackground
    /// 卡片背景：叠在其他背景上的半透明填充，比如反向链接条目。
    case cardBackground
    /// 占位图背景：示例图片、图片加载出来之前的占位块。上面的文字用 `textOnAccent`，并且只用大号或粗体字。
    case placeholderBackground

    // MARK: 文字

    /// 主要文字：标题、正文。
    case primaryText
    /// 次要文字：摘要、元信息。
    case secondaryText
    /// 第三级文字：不重要的附注。对比度很低，不要用来显示用户需要读的内容。
    case tertiaryText
    /// 输入框里的占位文字。
    case placeholderText
    /// 强调色、占位图这类深色底上的文字。
    case textOnAccent

    // MARK: 线

    /// 分隔线。
    case separator

    // MARK: 强调和状态

    /// 强调色：跟随用户在系统设置里选的强调色。笔记链接、置顶标记。
    case accent
    /// 外部链接。
    case link
    /// 选中内容的背景。
    case selection
    /// 警告。
    case warning
    /// 危险操作、错误。
    case danger

    /// AppKit 版。
    public var nsColor: NSColor {
        switch self {
        case .windowBackground: .windowBackgroundColor
        case .contentBackground: .textBackgroundColor
        case .secondaryBackground: .underPageBackgroundColor
        case .cardBackground: .tertiarySystemFill
        case .placeholderBackground: .systemIndigo
        case .primaryText: .labelColor
        case .secondaryText: .secondaryLabelColor
        case .tertiaryText: .tertiaryLabelColor
        case .placeholderText: .placeholderTextColor
        case .textOnAccent: .alternateSelectedControlTextColor
        case .separator: .separatorColor
        case .accent: .controlAccentColor
        case .link: .linkColor
        case .selection: .selectedContentBackgroundColor
        case .warning: .systemOrange
        case .danger: .systemRed
        }
    }

    /// SwiftUI 的 `Color` 版。当 `ShapeStyle` 用时直接写 `NoteColor.xxx` 更好：选中行里会自动变浅色。
    public var color: Color { Color(nsColor: nsColor) }

    /// 在选中的列表行这类强调背景上改用的系统层级样式；不需要换的颜色为 `nil`。
    var prominentStyle: AnyShapeStyle? {
        switch self {
        case .primaryText, .accent, .link: AnyShapeStyle(.primary)
        case .secondaryText: AnyShapeStyle(.secondary)
        case .tertiaryText, .placeholderText: AnyShapeStyle(.tertiary)
        default: nil
        }
    }
}

extension NoteColor: ShapeStyle {
    /// 选中的列表行这类强调背景上（`backgroundProminence == .increased`），文字和强调色改用系统的层级样式，
    /// 由系统换成浅色；否则选中行里会出现蓝底蓝字、灰字看不清。其他情况就是 `color`。
    public func resolve(in environment: EnvironmentValues) -> AnyShapeStyle {
        if environment.backgroundProminence == .increased, let prominentStyle {
            return prominentStyle
        }
        return AnyShapeStyle(color)
    }
}
