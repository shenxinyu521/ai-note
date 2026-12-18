import AppKit
import SwiftUI

/// 颜色变量，按用途命名。一套固定的纸面暖色（docs/04 第 3.1 节），不跟随系统强调色。
///
/// 每个颜色有四个值：浅色、深色、浅色增强对比度、深色增强对比度（docs/04 第 3.2、10 节），
/// 用 `NSColor(name:dynamicProvider:)` 做成动态颜色，切换外观、打开“增强对比度”时自动跟着变。
/// 颜色值只在这个文件里写一次。
///
/// - SwiftUI：`NoteColor` 本身就是 `ShapeStyle`，直接写 `.foregroundStyle(NoteColor.secondaryText)`；
///   需要 `Color` 类型的地方（比如 `.tint`、`AttributedString`）用 `.color`。
///   根视图加 `.tint(NoteColor.accent.color)`；突出按钮、勾选框、开关、分段控件再加 `noteFillTint()`。
/// - AppKit：用 `.nsColor`；`CALayer` 这类只认 `CGColor` 的地方用 `cgColor(in:)`。
///
/// 不要把颜色解析成固定色值存起来（比如 `cgColor`），否则切换外观后不会跟着变；要在绘制时取。
/// 带“半透明”的颜色叠在下面的背景上，同一个颜色在不同背景上看起来略有不同。
public enum NoteColor: String, CaseIterable, Sendable {
    // MARK: 背景

    /// 侧栏背景。三层底色里浅色下最深、深色下最暗。
    case sidebarBackground
    /// 笔记列表背景。
    case listBackground
    /// 内容区背景（纸）：编辑区、手写画布、快速记录窗口。
    case contentBackground
    /// 卡片背景（不透明）：选中的笔记卡片、弹层、反向链接条目。
    case cardBackground
    /// 编辑器里块的浅底：提示块、图片卡片。半透明，叠在内容区背景上。
    case blockBackground
    /// 代码的底色：行内代码、错误页的错误信息、M2 的代码块。半透明，叠在内容区背景上。
    case codeBackground
    /// 图片占位的底色：图片加载出来之前、本地没有的图片。上面的文字用 `tertiaryText`。
    case placeholderBackground

    // MARK: 文字

    /// 主要文字（墨）：标题、正文。
    case primaryText
    /// 次要文字：摘要、引用、数量。
    case secondaryText
    /// 第三级文字：时间、日期行、分组标题。对比度 ≥ 3，可以放次要信息，不放正文。
    case tertiaryText
    /// 输入框里的占位文字。
    case placeholderText
    /// 强调色填充上的文字：突出按钮、计数角标、勾上的待办里的勾。
    case textOnAccent

    // MARK: 线

    /// 分隔线、没焦点的选中卡片描边。只是装饰，不承载信息（和背景只有约 1.3:1）。
    case separator

    // MARK: 强调

    /// 强调色（赭红），当文字、图标、线条用：标签、链接、图标、插入线、普通按钮的文字。根视图的 `.tint`。
    case accent
    /// 强调色当填充用：突出按钮底、勾选框和开关的填充、计数角标。上面的文字用 `textOnAccent`。
    /// 深色下比 `accent` 深，保证上面的白字够 4.5:1；填充类控件用 `noteFillTint()`。
    case accentFill
    /// 强调色淡底：生效中的筛选条件、空状态图标的圆底。半透明。
    case accentBackground
    /// 外部链接（加下划线和笔记链接区分）。和 `accent` 同色。
    case link

    // MARK: 选中和交互

    /// 编辑器、输入框里选中的文字的底色。半透明。
    case textSelection
    /// 选中行的底色（这一栏有焦点）：侧栏选中行、标签联想的当前行。半透明。
    case selectedBackground
    /// 选中行的底色（焦点在别处、窗口在后台）。半透明。
    case selectedBackgroundUnfocused
    /// 笔记列表选中卡片的描边（列表有焦点）。半透明；增强对比度时不透明。
    case selectedBorder
    /// 鼠标悬停的行和卡片的底色。半透明。
    case hoverBackground
    /// 拖放目标的笔记本行的底色。半透明。
    case dropTargetBackground
    /// 选中卡片的阴影色。
    case cardShadow

    // MARK: 正文里的标记

    /// 高亮标记、搜索命中的底色。数据里存的颜色名是 yellow，或者是认不出来的名字时用。半透明，叠在内容区背景上。
    case highlight
    /// 高亮标记的底色：数据里的颜色名是 green。
    case highlightGreen
    /// 高亮标记的底色：数据里的颜色名是 blue。
    case highlightBlue
    /// 高亮标记的底色：数据里的颜色名是 pink 或 red。
    case highlightPink
    /// 引用左边的竖条：强调色 55%（docs/04 第 5.1 节）。半透明，叠在内容区背景上。
    case quoteBar

    // MARK: 状态

    /// 警告：废纸篓剩余天数、提示条的文字。
    case warning
    /// 警告提示条的底色。半透明。
    case warningBackground
    /// 危险操作、错误。
    case danger
    /// 出错横幅的底色。半透明。
    case dangerBackground

    /// AppKit 版：按外观取值的动态颜色。
    public var nsColor: NSColor {
        let token = self
        return NSColor(name: NSColor.Name(rawValue)) { appearance in
            token.swatch(in: Variant(appearance)).nsColor
        }
    }

    /// SwiftUI 的 `Color` 版。当 `ShapeStyle` 用时直接写 `NoteColor.xxx`。
    public var color: Color { Color(nsColor: nsColor) }

    /// 按指定外观解析出的 `CGColor`，给 `CALayer` 这类只认 `CGColor` 的地方用。
    /// 解析出来的是固定色值，外观变了（`viewDidChangeEffectiveAppearance`）要重新取。
    @MainActor
    public func cgColor(in appearance: NSAppearance) -> CGColor {
        var resolved: CGColor?
        appearance.performAsCurrentDrawingAppearance {
            resolved = nsColor.cgColor
        }
        return resolved ?? nsColor.cgColor
    }

    /// 在系统画的选中行这类强调背景上改用的系统层级样式；不需要换的颜色为 `nil`。
    /// 侧栏和笔记列表的选中态是自己画的（docs/04 第 4 节），那里 `backgroundProminence` 保持 `.standard`，用不到这些。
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
    /// 系统画的选中行这类强调背景上（`backgroundProminence == .increased`），文字和强调色改用系统的层级样式，
    /// 由系统换成浅色；否则会出现蓝底蓝字、灰字看不清。其他情况（包括自己画的选中行）就是 `color`。
    public func resolve(in environment: EnvironmentValues) -> AnyShapeStyle {
        if environment.backgroundProminence == .increased, let prominentStyle {
            return prominentStyle
        }
        return AnyShapeStyle(color)
    }
}

extension View {
    /// 突出按钮、勾选框、开关、分段控件用：这些控件把 tint 当填充色，上面放白字或白勾。
    /// 深色下用更深的 `accentFill`，白字才够 4.5:1（docs/04 第 3.2 节）。
    public func noteFillTint() -> some View { tint(NoteColor.accentFill.color) }
}

// MARK: - 取值

extension NoteColor {
    /// 四种外观。增强对比度的值只在 docs/04 第 10 节列出的几个颜色上不同，其余和普通的一样。
    enum Variant: CaseIterable, Sendable {
        case light
        case dark
        case lightHighContrast
        case darkHighContrast

        /// 按外观选值。打开“增强对比度”时，系统外观的 `bestMatch` 会返回高对比度的名字。
        init(_ appearance: NSAppearance) {
            let names: [NSAppearance.Name] = [
                .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
            ]
            switch appearance.bestMatch(from: names) {
            case .darkAqua?: self = .dark
            case .accessibilityHighContrastAqua?: self = .lightHighContrast
            case .accessibilityHighContrastDarkAqua?: self = .darkHighContrast
            default: self = .light
            }
        }

        var isDark: Bool { self == .dark || self == .darkHighContrast }
        var isHighContrast: Bool { self == .lightHighContrast || self == .darkHighContrast }
    }

    /// sRGB 色值。
    struct Swatch: Equatable, Sendable {
        var red: Double
        var green: Double
        var blue: Double
        var alpha: Double

        init(_ hex: UInt32, alpha: Double = 1) {
            red = Double((hex >> 16) & 0xFF) / 255
            green = Double((hex >> 8) & 0xFF) / 255
            blue = Double(hex & 0xFF) / 255
            self.alpha = alpha
        }

        func opacity(_ alpha: Double) -> Swatch {
            var copy = self
            copy.alpha = alpha
            return copy
        }

        var nsColor: NSColor {
            NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
        }
    }

    /// 浅色 / 深色的值；增强对比度时不同的，另给 `lightHC` / `darkHC`。
    private static func pick(
        _ variant: Variant, _ light: UInt32, _ dark: UInt32, lightHC: UInt32? = nil, darkHC: UInt32? = nil
    ) -> Swatch {
        switch variant {
        case .light: Swatch(light)
        case .dark: Swatch(dark)
        case .lightHighContrast: Swatch(lightHC ?? light)
        case .darkHighContrast: Swatch(darkHC ?? dark)
        }
    }

    /// 某种外观下的色值（docs/04 第 3.1 节和第 10 节的表）。
    func swatch(in variant: Variant) -> Swatch {
        let dark = variant.isDark
        switch self {
        case .sidebarBackground: return Self.pick(variant, 0xEFE8DD, 0x191714)
        case .listBackground: return Self.pick(variant, 0xF7F3EC, 0x1E1B18)
        case .contentBackground: return Self.pick(variant, 0xFFFDF9, 0x25221E)
        case .cardBackground: return Self.pick(variant, 0xFFFFFF, 0x2E2A26)
        case .blockBackground: return Self.primaryText.swatch(in: variant).opacity(dark ? 0.06 : 0.04)
        case .codeBackground: return Self.primaryText.swatch(in: variant).opacity(dark ? 0.08 : 0.06)
        case .placeholderBackground: return Self.pick(variant, 0xEDE6DA, 0x34302B)

        case .primaryText: return Self.pick(variant, 0x2B2622, 0xEDE6DB)
        case .secondaryText: return Self.pick(variant, 0x645950, 0xB3A89B, lightHC: 0x4F453D, darkHC: 0xCDC3B6)
        case .tertiaryText: return Self.pick(variant, 0x7E7266, 0x8F8478, lightHC: 0x5F554C, darkHC: 0xABA093)
        case .placeholderText: return Self.pick(variant, 0x958A7F, 0x7D7369)
        case .textOnAccent: return Self.pick(variant, 0xFFFDF9, 0xFFFFFF)

        case .separator: return Self.pick(variant, 0xE5DCCF, 0x3A342E, lightHC: 0xB9AB98, darkHC: 0x6A6056)

        case .accent, .link: return Self.pick(variant, 0x9C4119, 0xE8865A, lightHC: 0x82340F, darkHC: 0xF09A70)
        case .accentFill: return Self.pick(variant, 0x9C4119, 0xB85730, lightHC: 0x82340F)
        case .accentBackground: return Self.accent.swatch(in: variant).opacity(dark ? 0.16 : 0.10)

        case .textSelection: return Self.accent.swatch(in: variant).opacity(dark ? 0.32 : 0.22)
        case .selectedBackground: return Self.accent.swatch(in: variant).opacity(dark ? 0.20 : 0.12)
        case .selectedBackgroundUnfocused: return Self.primaryText.swatch(in: variant).opacity(dark ? 0.09 : 0.07)
        case .selectedBorder: return Self.accent.swatch(in: variant).opacity(variant.isHighContrast ? 1 : 0.6)
        case .hoverBackground: return Self.primaryText.swatch(in: variant).opacity(dark ? 0.05 : 0.04)
        case .dropTargetBackground: return Self.accent.swatch(in: variant).opacity(dark ? 0.22 : 0.14)
        case .cardShadow: return Swatch(0x000000, alpha: dark ? 0.20 : 0.07)

        case .highlight: return dark ? Swatch(0xC9A227, alpha: 0.40) : Swatch(0xF2C94C, alpha: 0.45)
        case .highlightGreen: return dark ? Swatch(0x5E9E6E, alpha: 0.40) : Swatch(0x8FD19E, alpha: 0.45)
        case .highlightBlue: return dark ? Swatch(0x5B86B5, alpha: 0.40) : Swatch(0x9CC3EB, alpha: 0.45)
        case .highlightPink: return dark ? Swatch(0xB86A82, alpha: 0.40) : Swatch(0xF2A7BC, alpha: 0.45)
        case .quoteBar: return Self.accent.swatch(in: variant).opacity(0.55)

        case .warning: return Self.pick(variant, 0x8A5A00, 0xE0B050)
        case .warningBackground: return Self.warning.swatch(in: variant).opacity(dark ? 0.12 : 0.09)
        case .danger: return Self.pick(variant, 0xB3261E, 0xFF8A80)
        case .dangerBackground: return Self.danger.swatch(in: variant).opacity(dark ? 0.12 : 0.08)
        }
    }
}
