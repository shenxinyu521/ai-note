import AppKit
import NoteDesign
import SwiftUI
import Testing

/// 系统画的选中行里，系统把前景色换成浅色并把 `backgroundProminence` 设成 `.increased`。
/// 这里用一个绿色前景模拟：强调背景上 `NoteColor` 应该跟随上层前景色（偏绿），普通背景上用它自己的颜色。
/// 侧栏和笔记列表的选中行是自己画的（docs/04 第 4 节），`backgroundProminence` 保持 `.standard`，文字不变色。
@MainActor
@Suite("NoteColor 在选中行里的颜色")
struct NoteColorProminenceTests {
    private func renderedPixel(_ token: NoteColor, prominence: BackgroundProminence) throws -> (
        red: Int, green: Int, blue: Int
    ) {
        let view = Rectangle()
            .fill(token)
            .frame(width: 8, height: 8)
            .foregroundStyle(Color(red: 0, green: 1, blue: 0))
            .environment(\.backgroundProminence, prominence)
            .environment(\.colorScheme, .light)
            .background(Color(red: 0, green: 0, blue: 0))
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        let bitmap = NSBitmapImageRep(cgImage: image)
        let color = try #require(bitmap.colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
        return (Int(color.redComponent * 255), Int(color.greenComponent * 255), Int(color.blueComponent * 255))
    }

    @Test("系统画的选中行里文字色跟随前景色，普通背景上用自己的颜色", arguments: [NoteColor.primaryText, .secondaryText, .accent])
    func textFollowsForegroundOnProminentBackground(token: NoteColor) throws {
        let prominent = try renderedPixel(token, prominence: .increased)
        #expect(prominent.green - prominent.red > 80, "\(token) 强调背景上是 \(prominent)")
        let standard = try renderedPixel(token, prominence: .standard)
        #expect(standard.green - standard.red < 40, "\(token) 普通背景上不该跟随前景绿色：\(standard)")
    }

    /// docs/04 第 4.3 节：自己画的选中行里 `backgroundProminence` 是 `.standard`，`primaryText` 就是墨色，不是白色。
    @Test("自己画的选中行里主要文字是墨色")
    func primaryTextIsInkInCustomSelectedRow() throws {
        let pixel = try renderedPixel(.primaryText, prominence: .standard)
        // 浅色的墨色是 #2B2622；渲染时经过色彩空间转换会偏几个单位，这里只要求是深色、偏暖，不是白色
        #expect(pixel.red < 80 && pixel.green < 80 && pixel.blue < 80, "\(pixel)")
        #expect(pixel.red >= pixel.green && pixel.green >= pixel.blue, "\(pixel)")
    }

    @Test("背景色不受强调背景影响")
    func backgroundIgnoresProminence() throws {
        let prominent = try renderedPixel(.placeholderBackground, prominence: .increased)
        let standard = try renderedPixel(.placeholderBackground, prominence: .standard)
        #expect(abs(prominent.red - standard.red) <= 2 && abs(prominent.green - standard.green) <= 2)
    }
}
