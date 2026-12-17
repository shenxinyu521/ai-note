import AppKit
import Testing

@testable import NoteDesign

/// 解析出来的 sRGB 颜色，分量都在 0...1。
private struct RGBA: Equatable, CustomStringConvertible {
    var red: Double
    var green: Double
    var blue: Double
    var alpha: Double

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

enum Appearance: String, CaseIterable, Sendable {
    case light
    case dark

    @MainActor var nsAppearance: NSAppearance {
        switch self {
        case .light: NSAppearance(named: .aqua)!
        case .dark: NSAppearance(named: .darkAqua)!
        }
    }
}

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

/// 背景层级：文字要在这些背景上都看得清。卡片、块、代码的底色是半透明的，叠在内容区背景上算。
@MainActor
private func textBackgrounds(in appearance: Appearance) throws -> [(String, RGBA)] {
    let content = try #require(resolve(.contentBackground, in: appearance))
    var backgrounds = [
        ("windowBackground", try #require(resolve(.windowBackground, in: appearance))),
        ("contentBackground", content),
    ]
    for token in [NoteColor.cardBackground, .blockBackground, .codeBackground] {
        backgrounds.append((token.rawValue, try #require(resolve(token, in: appearance)).composited(over: content)))
    }
    return backgrounds
}

/// 把实测对比度打到测试输出里：不同系统版本的系统颜色取值不同（比如 macOS 26 和 27），CI 日志里能看到最低系统上的数值。
private func report(_ appearance: Appearance, _ token: NoteColor, on background: String, _ ratio: Double) {
    print("对比度（\(appearance)）\(token) 在 \(background) 上：\(String(format: "%.2f", ratio))")
}

/// 浅色和深色下取值相同的颜色：`textOnAccent` 两种外观都是白色；
/// `accent`、`accentFill` 跟随用户选的系统强调色，实测两种外观下是同一个值。
private let sameInBothAppearances: Set<NoteColor> = [.textOnAccent, .accent, .accentFill]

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

    @Test(
        "该随外观变化的颜色，浅色和深色下确实不同",
        arguments: NoteColor.allCases.filter { !sameInBothAppearances.contains($0) }
    )
    func followsAppearance(token: NoteColor) throws {
        let light = try #require(resolve(token, in: .light))
        let dark = try #require(resolve(token, in: .dark))
        #expect(light.differs(from: dark), "\(token) 浅色 \(light) 和深色 \(dark) 一样")
    }

    @Test("主要文字在所有背景上对比度 ≥ 4.5（WCAG AA）", arguments: Appearance.allCases)
    func primaryTextContrast(appearance: Appearance) throws {
        let text = try #require(resolve(.primaryText, in: appearance))
        for (name, background) in try textBackgrounds(in: appearance) {
            let ratio = text.contrast(on: background)
            report(appearance, .primaryText, on: name, ratio)
            #expect(ratio >= 4.5, "\(appearance) 下 primaryText 在 \(name) 上只有 \(ratio)")
        }
    }

    @Test("次要文字和占位文字在所有背景上对比度 ≥ 3", arguments: Appearance.allCases)
    func secondaryTextContrast(appearance: Appearance) throws {
        for token in [NoteColor.secondaryText, .placeholderText] {
            let text = try #require(resolve(token, in: appearance))
            for (name, background) in try textBackgrounds(in: appearance) {
                let ratio = text.contrast(on: background)
                report(appearance, token, on: name, ratio)
                #expect(ratio >= 3, "\(appearance) 下 \(token) 在 \(name) 上只有 \(ratio)")
            }
        }
    }

    /// 高亮是半透明的底色，先叠到内容区背景上再算。
    @Test("高亮底上的主要文字对比度 ≥ 4.5（WCAG AA）", arguments: Appearance.allCases)
    func textOnHighlightContrast(appearance: Appearance) throws {
        let text = try #require(resolve(.primaryText, in: appearance))
        let content = try #require(resolve(.contentBackground, in: appearance))
        for token in highlightColors {
            let background = try #require(resolve(token, in: appearance)).composited(over: content)
            let ratio = text.contrast(on: background)
            report(appearance, .primaryText, on: token.rawValue, ratio)
            #expect(ratio >= 4.5, "\(appearance) 下 primaryText 在 \(token) 上只有 \(ratio)")
        }
    }

    // `accentFill`（勾选框的填充）跟随系统强调色，对比度随用户的设置变，这里不测；
    // 换成固定的赭红以后按 docs/04 第 3.3 节的表补上。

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

    /// 深色下的系统靛蓝比较亮，白字只有约 3.5，达不到 4.5；所以占位图上只允许大号或粗体字，按 WCAG 大字的 3 来要求。
    @Test("占位图上的文字对比度 ≥ 3（只用大号或粗体字）", arguments: Appearance.allCases)
    func textOnPlaceholderContrast(appearance: Appearance) throws {
        let text = try #require(resolve(.textOnAccent, in: appearance))
        let background = try #require(resolve(.placeholderBackground, in: appearance))
        let ratio = text.contrast(on: background)
        report(appearance, .textOnAccent, on: "placeholderBackground", ratio)
        #expect(ratio >= 3, "\(appearance) 下占位图文字只有 \(ratio)")
    }

    @Test("选中行这类强调背景上，文字和强调色改用系统层级样式，背景色不变")
    func textColorsSwitchStyleOnProminentBackground() {
        let switching: Set<NoteColor> = [.primaryText, .secondaryText, .tertiaryText, .placeholderText, .accent, .link]
        for token in NoteColor.allCases {
            #expect((token.prominentStyle != nil) == switching.contains(token), "\(token)")
        }
    }
}
