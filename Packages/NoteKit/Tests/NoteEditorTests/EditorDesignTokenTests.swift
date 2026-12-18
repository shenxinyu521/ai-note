import AppKit
import Foundation
import NoteCore
import NoteDesign
import NoteEditor
import Testing

/// 编辑器的字体和颜色都取自 `NoteDesign`：以后按设计稿改变量的值，编辑器跟着变。
@Suite("NoteEditor 的样式取自设计变量")
@MainActor
struct EditorDesignTokenTests {
    private static let appearances: [NSAppearance.Name] = [.aqua, .darkAqua]

    /// 在指定外观下解析成 sRGB 分量。动态颜色每次取可能是新对象，只能比解析出来的值。
    private func components(_ value: Any?, in name: NSAppearance.Name) -> [Double]? {
        guard let color = value as? NSColor, let appearance = NSAppearance(named: name) else { return nil }
        var result: [Double]?
        appearance.performAsCurrentDrawingAppearance {
            guard let srgb = color.usingColorSpace(.sRGB) else { return }
            result = [srgb.redComponent, srgb.greenComponent, srgb.blueComponent, srgb.alphaComponent].map(Double.init)
        }
        return result
    }

    private func expectColor(
        _ value: Any?, is token: NoteColor, _ what: String, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        for name in Self.appearances {
            let actual = components(value, in: name)
            let expected = components(token.nsColor, in: name)
            let matches =
                if let actual, let expected {
                    zip(actual, expected).allSatisfy { abs($0 - $1) < 0.5 / 255 }
                } else {
                    false
                }
            #expect(
                matches, "\(what) 在 \(name.rawValue) 下是 \(String(describing: actual))，应为 \(token)",
                sourceLocation: sourceLocation)
        }
    }

    private func expectFont(_ font: NSFont, is token: NoteFont, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(font.fontName == token.nsFont.fontName, "\(token)", sourceLocation: sourceLocation)
        #expect(font.pointSize == token.nsFont.pointSize, "\(token)", sourceLocation: sourceLocation)
    }

    private func makeTextView(blocks: [Block], noteID: NoteID) -> BlockTextView {
        let size = NSSize(width: 720, height: 600)
        let textView = BlockTextView.makeTextKit2View(frame: NSRect(origin: .zero, size: size))
        textView.load(blocks: blocks, noteID: noteID)
        return textView
    }

    /// 文字 `text` 第一次出现处的属性。
    private func attributes(of text: String, in textView: BlockTextView) throws -> [NSAttributedString.Key: Any] {
        let storage = try #require(textView.textStorage)
        let range = (storage.string as NSString).range(of: text)
        try #require(range.location != NSNotFound, "找不到“\(text)”")
        return storage.attributes(at: range.location, effectiveRange: nil)
    }

    @Test("块的字体取自 NoteFont")
    func blockFonts() {
        let palette = EditorStylePalette()
        expectFont(palette.bodyFont, is: .editorBody)
        expectFont(palette.h1Font, is: .heading1)
        expectFont(palette.h2Font, is: .heading2)
        expectFont(palette.h3Font, is: .heading3)
        expectFont(palette.baseFont(for: .heading(level: 4)), is: .heading4)
        expectFont(palette.baseFont(for: .heading(level: 5)), is: .heading5)
        expectFont(palette.baseFont(for: .heading(level: 6)), is: .heading6)
        expectFont(palette.codeFont, is: .editorCode)
        expectFont(palette.listMarkerFont, is: .listMarker)
        #expect(palette.mathFont.pointSize == NoteFont.editorBody.nsFont.pointSize)
        expectFont(palette.baseFont(for: .heading(level: 2)), is: .heading2)
        expectFont(palette.baseFont(for: .quote), is: .editorBody)
        expectFont(palette.inlineFont(base: palette.bodyFont, marks: [.code]), is: .editorCode)
    }

    @Test("块的文字色、删除线和底色取自 NoteColor")
    func blockColors() {
        let palette = EditorStylePalette()
        expectColor(palette.baseAttributes(for: .paragraph)[.foregroundColor], is: .primaryText, "正文")
        expectColor(palette.baseAttributes(for: .heading(level: 1))[.foregroundColor], is: .primaryText, "标题")
        expectColor(palette.baseAttributes(for: .quote)[.foregroundColor], is: .secondaryText, "引用")
        let checked = palette.baseAttributes(for: .todo(checked: true))
        expectColor(checked[.foregroundColor], is: .tertiaryText, "勾上的待办")
        expectColor(checked[.strikethroughColor], is: .tertiaryText, "勾上的待办的删除线")
        expectColor(palette.baseAttributes(for: .heading(level: 6))[.foregroundColor], is: .secondaryText, "标题 6")
        expectColor(palette.baseAttributes(for: .code)[.backgroundColor], is: .codeBackground, "代码块底色")
        expectColor(palette.baseAttributes(for: .callout)[.backgroundColor], is: .blockBackground, "提示块底色")
    }

    @Test("编辑器的背景和插入点取自 NoteColor")
    func textViewColors() {
        let textView = makeTextView(blocks: [], noteID: UUID())
        expectColor(textView.backgroundColor, is: .contentBackground, "编辑器背景")
        expectColor(textView.insertionPointColor, is: .accent, "插入点")
    }

    @Test("行内样式的颜色取自 NoteColor，高亮的颜色名原样存回数据")
    func inlineColors() throws {
        let noteID = UUID()
        let target = UUID()
        let keys = SortKey.sequence(count: 2)
        let runs: [TextRun] = [
            TextRun("代码", marks: [.code]),
            TextRun("网址", marks: [.link(try #require(URL(string: "https://example.com")))]),
            TextRun("笔记链接", marks: [.noteLink(target, blockID: nil)]),
            TextRun("某标签", marks: [.tag("某标签")]),
            TextRun("黄高亮", marks: [.highlight(color: "yellow")]),
            TextRun("绿高亮", marks: [.highlight(color: "green")]),
            TextRun("蓝高亮", marks: [.highlight(color: "blue")]),
            TextRun("粉高亮", marks: [.highlight(color: "pink")]),
            TextRun("红高亮", marks: [.highlight(color: "red")]),
            TextRun("紫高亮", marks: [.highlight(color: "purple")]),
        ]
        let blocks = [
            Block(noteID: noteID, sortKey: keys[0], content: .paragraph(RichText(runs: runs))),
            Block(noteID: noteID, sortKey: keys[1], content: .todo(checked: false, text: "待办")),
        ]
        let textView = makeTextView(blocks: blocks, noteID: noteID)

        // 行内代码、高亮的底色由片段画成圆角（`.noteRoundedBackground`），不用系统的直角 `.backgroundColor`
        expectColor(
            try attributes(of: "代码", in: textView)[.noteRoundedBackground], is: .codeBackground, "行内代码底色")
        expectFont(try #require(try attributes(of: "代码", in: textView)[.font] as? NSFont), is: .editorCode)
        expectColor(try attributes(of: "网址", in: textView)[.foregroundColor], is: .link, "网址")
        expectColor(try attributes(of: "笔记链接", in: textView)[.foregroundColor], is: .accent, "笔记链接")
        expectColor(try attributes(of: "某标签", in: textView)[.foregroundColor], is: .accent, "标签")
        let highlights: [(String, NoteColor)] = [
            ("黄高亮", .highlight), ("绿高亮", .highlightGreen), ("蓝高亮", .highlightBlue),
            ("粉高亮", .highlightPink), ("红高亮", .highlightPink), ("紫高亮", .highlight),
        ]
        for (text, token) in highlights {
            expectColor(try attributes(of: text, in: textView)[.noteRoundedBackground], is: token, text)
        }

        // 颜色名是用户数据：认不出来的 purple 也原样存回去，不会变成 yellow
        let (current, _) = textView.currentBlocksAndChangeSet()
        let savedRuns = try #require(current.first?.content.richText?.runs)
        let savedColors = savedRuns.flatMap { run in
            run.marks.compactMap { mark -> String? in
                if case .highlight(let color) = mark { return color }
                return nil
            }
        }
        #expect(savedColors == ["yellow", "green", "blue", "pink", "red", "purple"])

        // 勾上待办：删除线颜色取自 NoteColor
        #expect(textView.toggleTodo(blockID: blocks[1].id))
        expectColor(try attributes(of: "待办", in: textView)[.strikethroughColor], is: .tertiaryText, "勾上后的删除线")
    }
}
