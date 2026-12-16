import AppKit
import NoteDesign
import SwiftUI
import Testing

/// 选中的列表行里，系统把前景色换成浅色并把 `backgroundProminence` 设成 `.increased`。
/// 这里用一个红色前景模拟：强调背景上 `NoteColor` 应该跟随上层前景色（偏红），普通背景上用它自己的颜色。
@MainActor
@Suite("NoteColor 在选中行里跟随系统前景色")
struct NoteColorProminenceTests {
    private func renderedPixel(_ token: NoteColor, prominence: BackgroundProminence) throws -> (red: Int, green: Int) {
        let view = Rectangle()
            .fill(token)
            .frame(width: 8, height: 8)
            .foregroundStyle(Color(red: 1, green: 0, blue: 0))
            .environment(\.backgroundProminence, prominence)
            .background(Color(red: 0, green: 0, blue: 0))
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        let bitmap = NSBitmapImageRep(cgImage: image)
        let color = try #require(bitmap.colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
        return (Int(color.redComponent * 255), Int(color.greenComponent * 255))
    }

    @Test("文字色：强调背景上跟随前景色，普通背景上用自己的颜色", arguments: [NoteColor.primaryText, .secondaryText, .accent])
    func textFollowsForegroundOnProminentBackground(token: NoteColor) throws {
        let prominent = try renderedPixel(token, prominence: .increased)
        #expect(prominent.red - prominent.green > 80, "\(token) 强调背景上是 \(prominent)")
        let standard = try renderedPixel(token, prominence: .standard)
        #expect(standard.red - standard.green < 40, "\(token) 普通背景上不该跟随前景红色：\(standard)")
    }

    @Test("背景色不受强调背景影响")
    func backgroundIgnoresProminence() throws {
        let prominent = try renderedPixel(.placeholderBackground, prominence: .increased)
        let standard = try renderedPixel(.placeholderBackground, prominence: .standard)
        #expect(abs(prominent.red - standard.red) <= 2 && abs(prominent.green - standard.green) <= 2)
    }
}
