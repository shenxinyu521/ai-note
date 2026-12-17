import AppKit
import NoteDesign
import PencilKit
import XCTest

@testable import NoteInk

/// 画布的纸色取自 `NoteDesign`，跟着外观变；墨水颜色是用户数据，不受影响。
@MainActor
final class InkDesignTokenTests: XCTestCase {
    private func components(_ color: CGColor?) -> [CGFloat]? {
        guard let color, let srgb = NSColor(cgColor: color)?.usingColorSpace(.sRGB) else { return nil }
        return [srgb.redComponent, srgb.greenComponent, srgb.blueComponent, srgb.alphaComponent]
    }

    private func assertSame(
        _ actual: CGColor?, _ token: NoteColor, in appearance: NSAppearance, _ what: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let actual = try XCTUnwrap(components(actual), "\(what) 没有颜色", file: file, line: line)
        let expected = try XCTUnwrap(components(token.cgColor(in: appearance)), file: file, line: line)
        for (a, e) in zip(actual, expected) {
            XCTAssertEqual(
                a, e, accuracy: 0.5 / 255, "\(what) 在 \(appearance.name.rawValue) 下应为 \(token)", file: file, line: line)
        }
    }

    func testPaperColorsFollowDesignTokens() throws {
        let harness = CanvasHarness()
        let canvas = harness.canvas
        canvas.load(PKDrawing(), documentID: UUID(), canvasSize: CGSize(width: 800, height: 1100), paper: .dotted)
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            canvas.appearance = appearance
            canvas.viewDidChangeEffectiveAppearance()
            let paper = canvas.paperColors
            try assertSame(paper.background, .contentBackground, in: appearance, "纸的底色")
            try assertSame(paper.line, .separator, in: appearance, "格线")
            try assertSame(paper.dot, .tertiaryText, in: appearance, "点阵")
        }
        let light = try XCTUnwrap(
            components(NoteColor.contentBackground.cgColor(in: XCTUnwrap(NSAppearance(named: .aqua)))))
        let dark = try XCTUnwrap(
            components(NoteColor.contentBackground.cgColor(in: XCTUnwrap(NSAppearance(named: .darkAqua)))))
        XCTAssertNotEqual(light, dark, "浅色和深色的纸色应该不同")
    }
}
