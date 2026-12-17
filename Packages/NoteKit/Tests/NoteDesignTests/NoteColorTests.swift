import AppKit
import Testing

@testable import NoteDesign

/// 解析出来的 sRGB 颜色，分量都在 0...1。
private struct RGBA: Equatable, CustomStringConvertible {
    var red: Double
    var green: Double
    var blue: Double
    var alpha: Double

    init(red: Double, green: Double, blue: Double, alpha: Double) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    init(_ swatch: NoteColor.Swatch) {
        self.init(red: swatch.red, green: swatch.green, blue: swatch.blue, alpha: swatch.alpha)
    }

    var description: String {
        String(format: "(%.0f, %.0f, %.0f, α%.2f)", red * 255, green * 255, blue * 255, alpha)
    }

    /// 叠在不透明的背景上之后的颜色。
    func composited(over background: RGBA) -> RGBA {
        RGBA(
            red: red * alpha + background.red * (1 - alpha),
            green: green * alpha + background.green * (1 - alpha),
            blue: blue * alpha + background.blue * (1 - alpha),
            alpha: 1
        )
    }

    /// WCAG 2.x 相对亮度。
    var luminance: Double {
        func linear(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// WCAG 对比度：先把自己叠到背景上再算。
    func contrast(on background: RGBA) -> Double {
        let lighter = max(composited(over: background).luminance, background.luminance)
        let darker = min(composited(over: background).luminance, background.luminance)
        return (lighter + 0.05) / (darker + 0.05)
    }

    func differs(from other: RGBA) -> Bool {
        let threshold = 1.0 / 255
        return abs(red - other.red) > threshold || abs(green - other.green) > threshold
            || abs(blue - other.blue) > threshold || abs(alpha - other.alpha) > threshold
    }
}

/// 能用 `NSAppearance(named:)` 建出来的两种外观。增强对比度的外观建不出来（`NSAppearance(named:
/// .accessibilityHighContrastAqua)` 得到的是普通的 Aqua），那两套值直接按 `NoteColor.Variant` 取。
enum Appearance: String, CaseIterable, Sendable {
    case light
    case dark

    @MainActor var nsAppearance: NSAppearance {
        switch self {
        case .light: NSAppearance(named: .aqua)!
        case .dark: NSAppearance(named: .darkAqua)!
        }
    }

    var variant: NoteColor.Variant {
        switch self {
        case .light: .light
        case .dark: .dark
        }
    }
}

/// 把动态颜色在某个外观下解析出来。
@MainActor
private func resolve(_ token: NoteColor, in appearance: Appearance) -> RGBA? {
    var result: RGBA?
    appearance.nsAppearance.performAsCurrentDrawingAppearance {
        guard let color = token.nsColor.usingColorSpace(.sRGB) else { return }
        result = RGBA(
            red: Double(color.redComponent),
            green: Double(color.greenComponent),
            blue: Double(color.blueComponent),
            alpha: Double(color.alphaComponent)
        )
    }
    return result
}

/// 第 3.3 节对比度表的一行：`foreground` 叠在 `background` 上（`background` 从下往上叠，第一个是不透明的底）。
struct ContrastRow: CustomTestStringConvertible, Sendable {
    let name: String
    let foreground: NoteColor
    let background: [NoteColor]
    let minimum: Double
    /// docs/04 第 3.3 节写的值（浅色、深色）
    let documented: (light: Double, dark: Double)

    var testDescription: String { name }

    init(
        _ name: String, _ foreground: NoteColor, on background: [NoteColor], min minimum: Double,
        _ light: Double, _ dark: Double
    ) {
        self.name = name
        self.foreground = foreground
        self.background = background
        self.minimum = minimum
        self.documented = (light, dark)
    }

    func ratio(in variant: NoteColor.Variant) -> Double {
        var base = RGBA(background[0].swatch(in: variant))
        for layer in background.dropFirst() {
            base = RGBA(layer.swatch(in: variant)).composited(over: base)
        }
        return RGBA(foreground.swatch(in: variant)).contrast(on: base)
    }
}

/// docs/04 第 3.3 节的表。“普通按钮的文字”那一行的底是系统画的，算不出来，不在这里（靠实机看）。
let contrastTable: [ContrastRow] = [
    ContrastRow("正文", .primaryText, on: [.contentBackground], min: 4.5, 14.7, 12.8),
    ContrastRow("选中卡片的标题", .primaryText, on: [.cardBackground], min: 4.5, 15.0, 11.5),
    ContrastRow("侧栏选中行文字（有焦点）", .primaryText, on: [.sidebarBackground, .selectedBackground], min: 4.5, 10.4, 10.4),
    ContrastRow(
        "侧栏选中行文字（没焦点）", .primaryText, on: [.sidebarBackground, .selectedBackgroundUnfocused], min: 4.5, 10.8, 11.6),
    ContrastRow("选中的正文", .primaryText, on: [.contentBackground, .textSelection], min: 4.5, 10.5, 7.2),
    ContrastRow("高亮标记里的正文", .primaryText, on: [.contentBackground, .highlight], min: 4.5, 12.0, 5.8),
    ContrastRow("行内代码", .primaryText, on: [.contentBackground, .codeBackground], min: 4.5, 13.2, 10.3),
    ContrastRow("错误页的路径和错误信息", .secondaryText, on: [.contentBackground, .codeBackground], min: 4.5, 6.0, 5.5),
    ContrastRow("侧栏数量", .secondaryText, on: [.sidebarBackground], min: 4.5, 5.6, 7.7),
    ContrastRow("列表摘要", .secondaryText, on: [.listBackground], min: 4.5, 6.2, 7.3),
    ContrastRow("引用、图片说明", .secondaryText, on: [.contentBackground], min: 4.5, 6.7, 6.8),
    ContrastRow("选中行上的数量", .secondaryText, on: [.sidebarBackground, .selectedBackground], min: 3, 4.7, 5.5),
    ContrastRow("分组标题", .tertiaryText, on: [.sidebarBackground], min: 3, 3.8, 4.9),
    ContrastRow("列表里的时间", .tertiaryText, on: [.listBackground], min: 3, 4.2, 4.7),
    ContrastRow("选中卡片里的时间", .tertiaryText, on: [.cardBackground], min: 3, 4.7, 3.9),
    ContrastRow("日期行、没勾的待办圆圈", .tertiaryText, on: [.contentBackground], min: 3, 4.6, 4.3),
    ContrastRow("选中行上的第三级文字", .tertiaryText, on: [.sidebarBackground, .selectedBackground], min: 3, 3.2, 3.5),
    ContrastRow("占位文字", .placeholderText, on: [.contentBackground], min: 3, 3.3, 3.4),
    ContrastRow("链接、标签", .accent, on: [.contentBackground], min: 4.5, 6.5, 6.0),
    ContrastRow("选中卡片上的标签", .accent, on: [.cardBackground], min: 4.5, 6.6, 5.4),
    ContrastRow("列表里的标签", .accent, on: [.listBackground], min: 4.5, 6.0, 6.5),
    ContrastRow("侧栏标签的 #、选中行图标", .accent, on: [.sidebarBackground], min: 3, 5.4, 6.8),
    ContrastRow("选中行上的图标", .accent, on: [.sidebarBackground, .selectedBackground], min: 3, 4.6, 4.9),
    ContrastRow("没焦点的选中行上的图标", .accent, on: [.sidebarBackground, .selectedBackgroundUnfocused], min: 3, 4.8, 5.5),
    ContrastRow(
        "没焦点的选中行上的数量", .secondaryText, on: [.sidebarBackground, .selectedBackgroundUnfocused], min: 3, 4.9, 6.2),
    ContrastRow("拖放目标上的图标", .accent, on: [.sidebarBackground, .dropTargetBackground], min: 3, 4.4, 4.7),
    ContrastRow("突出按钮的文字", .textOnAccent, on: [.accentFill], min: 4.5, 6.5, 4.7),
    ContrastRow("勾上的待办、勾选框、开关的填充", .accentFill, on: [.contentBackground], min: 3, 6.5, 3.4),
    ContrastRow("错误文字", .danger, on: [.contentBackground], min: 4.5, 6.4, 6.9),
    ContrastRow("错误横幅的文字", .danger, on: [.contentBackground, .dangerBackground], min: 4.5, 5.7, 5.6),
    ContrastRow("废纸篓提示条的文字", .warning, on: [.listBackground, .warningBackground], min: 4.5, 4.7, 6.8),
    ContrastRow("图片占位里的说明", .tertiaryText, on: [.placeholderBackground], min: 3, 3.8, 3.6),
]

/// 高亮标记的底色，正文叠在上面。
private let highlightColors: [NoteColor] = [.highlight, .highlightGreen, .highlightBlue, .highlightPink]

@MainActor
@Suite("NoteColor 深浅色与对比度")
struct NoteColorTests {

    @Test("每个颜色在浅色和深色下都能解析成 sRGB", arguments: NoteColor.allCases)
    func resolvesInBothAppearances(token: NoteColor) {
        for appearance in Appearance.allCases {
            let color = resolve(token, in: appearance)
            #expect(color != nil, "\(token) 在 \(appearance) 下解析失败")
        }
    }

    @Test("动态颜色在浅色、深色外观下取的是对应那一套值", arguments: NoteColor.allCases)
    func dynamicColorPicksVariant(token: NoteColor) throws {
        for appearance in Appearance.allCases {
            let resolved = try #require(resolve(token, in: appearance))
            let expected = RGBA(token.swatch(in: appearance.variant))
            #expect(!resolved.differs(from: expected), "\(token) 在 \(appearance) 下是 \(resolved)，应为 \(expected)")
        }
    }

    @Test("外观名字对应到四套值")
    func variantFromAppearance() throws {
        #expect(NoteColor.Variant(try #require(NSAppearance(named: .aqua))) == .light)
        #expect(NoteColor.Variant(try #require(NSAppearance(named: .darkAqua))) == .dark)
        #expect(NoteColor.Variant(try #require(NSAppearance(named: .vibrantDark))) == .dark)
        #expect(NoteColor.Variant(try #require(NSAppearance(named: .vibrantLight))) == .light)
    }

    @Test("每个颜色浅色和深色下都不同", arguments: NoteColor.allCases)
    func followsAppearance(token: NoteColor) throws {
        let light = try #require(resolve(token, in: .light))
        let dark = try #require(resolve(token, in: .dark))
        #expect(light.differs(from: dark), "\(token) 浅色 \(light) 和深色 \(dark) 一样")
    }

    @Test("docs/04 第 3.1 节的固定色值", arguments: Appearance.allCases)
    func fixedValues(appearance: Appearance) {
        let expected: [NoteColor: (light: UInt32, dark: UInt32)] = [
            .sidebarBackground: (0xEFE8DD, 0x191714),
            .listBackground: (0xF7F3EC, 0x1E1B18),
            .contentBackground: (0xFFFDF9, 0x25221E),
            .cardBackground: (0xFFFFFF, 0x2E2A26),
            .primaryText: (0x2B2622, 0xEDE6DB),
            .secondaryText: (0x645950, 0xB3A89B),
            .tertiaryText: (0x7E7266, 0x8F8478),
            .placeholderText: (0x958A7F, 0x7D7369),
            .accent: (0x9C4119, 0xE8865A),
            .accentFill: (0x9C4119, 0xB85730),
            .textOnAccent: (0xFFFDF9, 0xFFFFFF),
            .separator: (0xE5DCCF, 0x3A342E),
            .placeholderBackground: (0xEDE6DA, 0x34302B),
            .danger: (0xB3261E, 0xFF8A80),
            .warning: (0x8A5A00, 0xE0B050),
        ]
        for (token, hex) in expected {
            let swatch = token.swatch(in: appearance.variant)
            let want = NoteColor.Swatch(appearance == .light ? hex.light : hex.dark)
            #expect(swatch == want, "\(token) 在 \(appearance) 下是 \(RGBA(swatch))，应为 \(RGBA(want))")
        }
        #expect(NoteColor.link.swatch(in: appearance.variant) == NoteColor.accent.swatch(in: appearance.variant))
    }

    @Test("增强对比度：次要、第三级文字、强调色、分隔线换成第 10 节的值，选中卡片描边不透明")
    func highContrastValues() {
        let expected: [NoteColor: (light: UInt32, dark: UInt32)] = [
            .secondaryText: (0x4F453D, 0xCDC3B6),
            .tertiaryText: (0x5F554C, 0xABA093),
            .accent: (0x82340F, 0xF09A70),
            .separator: (0xB9AB98, 0x6A6056),
        ]
        for (token, hex) in expected {
            #expect(token.swatch(in: .lightHighContrast) == NoteColor.Swatch(hex.light), "\(token)")
            #expect(token.swatch(in: .darkHighContrast) == NoteColor.Swatch(hex.dark), "\(token)")
        }
        #expect(NoteColor.selectedBorder.swatch(in: .lightHighContrast).alpha == 1)
        #expect(NoteColor.selectedBorder.swatch(in: .darkHighContrast).alpha == 1)
        #expect(NoteColor.selectedBorder.swatch(in: .light).alpha == 0.6)
        // 没列在第 10 节里的颜色，增强对比度时不变
        #expect(NoteColor.primaryText.swatch(in: .lightHighContrast) == NoteColor.primaryText.swatch(in: .light))
        #expect(
            NoteColor.contentBackground.swatch(in: .darkHighContrast) == NoteColor.contentBackground.swatch(in: .dark))
    }

    @Test("第 3.3 节对比度表：四种外观下都达标", arguments: contrastTable)
    func contrastMeetsRequirement(row: ContrastRow) {
        for variant in NoteColor.Variant.allCases {
            let ratio = row.ratio(in: variant)
            #expect(
                ratio >= row.minimum, "\(row.name)（\(variant)）只有 \(String(format: "%.2f", ratio))，要求 ≥ \(row.minimum)")
        }
    }

    /// 表里的数是按色值算的、保留一位小数；颜色改了而表没跟着改，这里会报出来。
    @Test("第 3.3 节对比度表：浅色、深色的值和文档一致（±0.1）", arguments: contrastTable)
    func contrastMatchesDocument(row: ContrastRow) {
        let light = row.ratio(in: .light)
        let dark = row.ratio(in: .dark)
        #expect(abs(light - row.documented.light) <= 0.1, "\(row.name) 浅色是 \(String(format: "%.2f", light))")
        #expect(abs(dark - row.documented.dark) <= 0.1, "\(row.name) 深色是 \(String(format: "%.2f", dark))")
    }

    @Test("四种高亮底上的正文对比度 ≥ 4.5（WCAG AA）")
    func textOnHighlightContrast() {
        for variant in NoteColor.Variant.allCases {
            for token in highlightColors {
                let row = ContrastRow("\(token)", .primaryText, on: [.contentBackground, token], min: 4.5, 0, 0)
                let ratio = row.ratio(in: variant)
                #expect(ratio >= 4.5, "\(variant) 下 primaryText 在 \(token) 上只有 \(ratio)")
            }
        }
    }

    @Test("各级文字在三层底色和卡片上都看得清")
    func textOnEveryBackground() {
        let backgrounds: [NoteColor] = [.sidebarBackground, .listBackground, .contentBackground, .cardBackground]
        for variant in NoteColor.Variant.allCases {
            for background in backgrounds {
                for (token, minimum) in [(NoteColor.primaryText, 4.5), (.secondaryText, 4.5), (.tertiaryText, 3)] {
                    let row = ContrastRow("", token, on: [background], min: minimum, 0, 0)
                    let ratio = row.ratio(in: variant)
                    #expect(ratio >= minimum, "\(variant) 下 \(token) 在 \(background) 上只有 \(ratio)")
                }
            }
        }
    }

    @Test("cgColor(in:) 按给定的外观解析，和 nsColor 在该外观下的值一样", arguments: NoteColor.allCases)
    func cgColorResolvesInGivenAppearance(token: NoteColor) throws {
        for appearance in Appearance.allCases {
            let expected = try #require(resolve(token, in: appearance))
            let cgColor = token.cgColor(in: appearance.nsAppearance)
            let color = try #require(NSColor(cgColor: cgColor)?.usingColorSpace(.sRGB))
            let actual = RGBA(
                red: Double(color.redComponent),
                green: Double(color.greenComponent),
                blue: Double(color.blueComponent),
                alpha: Double(color.alphaComponent)
            )
            #expect(!actual.differs(from: expected), "\(token) 在 \(appearance) 下是 \(actual)，应为 \(expected)")
        }
    }

    @Test("系统画的选中行这类强调背景上，文字和强调色改用系统层级样式，背景色不变")
    func textColorsSwitchStyleOnProminentBackground() {
        let switching: Set<NoteColor> = [.primaryText, .secondaryText, .tertiaryText, .placeholderText, .accent, .link]
        for token in NoteColor.allCases {
            #expect((token.prominentStyle != nil) == switching.contains(token), "\(token)")
        }
    }
}
