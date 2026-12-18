import AppKit
import Foundation
import NoteCore
import NoteDesign
import NoteEditor
import Testing

/// C-13：编辑器的块样式、Markdown 快捷输入、行内格式、“格式”命令、缩进，以及存取和撤销。
@Suite("编辑器格式")
@MainActor
struct EditorFormatTests {
    // MARK: 辅助

    private func makeEditor(size: NSSize = NSSize(width: 760, height: 600)) -> (NSWindow, BlockTextView) {
        let scrollView = NSScrollView(frame: NSRect(origin: .zero, size: size))
        scrollView.hasVerticalScroller = true
        let textView = BlockTextView.makeTextKit2View(frame: NSRect(origin: .zero, size: size))
        scrollView.documentView = textView
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered,
            defer: false)
        window.contentView = scrollView
        window.makeFirstResponder(textView)
        return (window, textView)
    }

    private func blocks(_ contents: [BlockContent], noteID: NoteID) -> [Block] {
        zip(SortKey.sequence(count: contents.count), contents).map {
            Block(noteID: noteID, sortKey: $0.0, content: $0.1)
        }
    }

    private func type(_ text: String, into textView: BlockTextView) {
        textView.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    /// 模拟一次按键处理完：系统在每轮事件循环结束时把这一轮的撤销记录收成一组
    private func endEvent() {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
    }

    private func saved(_ textView: BlockTextView) -> [Block] {
        textView.currentBlocksAndChangeSet().blocks
    }

    private func layoutFragments(of textView: BlockTextView) -> [BlockTextLayoutFragment] {
        let manager = textView.blockLayoutManager
        manager.ensureLayout(for: manager.documentRange)
        var result: [BlockTextLayoutFragment] = []
        manager.enumerateTextLayoutFragments(from: manager.documentRange.location, options: [.ensuresLayout]) {
            if let fragment = $0 as? BlockTextLayoutFragment { result.append(fragment) }
            return true
        }
        return result
    }

    /// 存进笔记库，再从笔记库读出来装进新的编辑器（“⌘Q 后重开”）
    private func saveAndReopen(_ textView: BlockTextView, noteID: NoteID, original: [Block]) async throws -> [Block] {
        let repository = InMemoryRepository()
        try await repository.create(Note(id: noteID, notebookID: UUID(), title: "测试"), blocks: original)
        try await repository.apply(textView.currentBlocksAndChangeSet().changeSet, to: noteID)
        let stored = try await repository.blocks(of: noteID)
        let (_, reopened) = makeEditor()
        reopened.load(blocks: stored, noteID: noteID)
        #expect(reopened.currentBlocksAndChangeSet().changeSet.isEmpty, "重开后不应该有改动")
        return saved(reopened)
    }

    // MARK: 父块

    /// 审阅发现：缩进的列表项改回正文后还挂在原来的父块下面，删掉父块那一行，存储层顺着 parentID 把它也软删除了，
    /// 下次打开就没了。只有折叠块、表格这类能装子块的块才保留原来的父块。
    @Test("两级列表改回正文、删掉第一行，第二行重开后还在")
    func unindentedBlockSurvivesParentDeletion() async throws {
        let noteID = UUID()
        var content = blocks([.bulletItem("甲项"), .bulletItem("乙项")], noteID: noteID)
        content[1].parentID = content[0].id
        let repository = InMemoryRepository()
        try await repository.create(Note(id: noteID, notebookID: UUID(), title: "测试"), blocks: content)

        // 全选改回正文，存一次
        let (_, textView) = makeEditor()
        textView.load(blocks: try await repository.blocks(of: noteID), noteID: noteID)
        textView.setSelectedRange(NSRange(location: 0, length: textView.string.utf16.count))
        textView.perform(.bulletList)
        #expect(saved(textView).map(\.content) == [.paragraph("甲项"), .paragraph("乙项")])
        #expect(saved(textView).map(\.parentID) == [nil, nil], "正文不挂在别的块下面")
        try await repository.apply(textView.currentBlocksAndChangeSet().changeSet, to: noteID)

        // 重新载入，删掉第一行，再存
        let (_, second) = makeEditor()
        second.load(blocks: try await repository.blocks(of: noteID), noteID: noteID)
        second.setSelectedRange(NSRange(location: 0, length: 3))
        second.deleteBackward(nil)
        endEvent()
        #expect(second.string == "乙项")
        try await repository.apply(second.currentBlocksAndChangeSet().changeSet, to: noteID)

        let stored = try await repository.blocks(of: noteID)
        #expect(stored.map(\.content) == [.paragraph("乙项")])
    }

    @Test("同一次保存里把子项改回正文、删掉父项，子项也还在")
    func unindentAndDeleteParentInOneSave() async throws {
        let noteID = UUID()
        var content = blocks([.bulletItem("甲项"), .bulletItem("乙项")], noteID: noteID)
        content[1].parentID = content[0].id
        let repository = InMemoryRepository()
        try await repository.create(Note(id: noteID, notebookID: UUID(), title: "测试"), blocks: content)
        let (_, textView) = makeEditor()
        textView.load(blocks: content, noteID: noteID)
        textView.setSelectedRange(NSRange(location: 0, length: textView.string.utf16.count))
        textView.perform(.bulletList)
        endEvent()
        textView.setSelectedRange(NSRange(location: 0, length: 3))
        textView.deleteBackward(nil)
        endEvent()
        let change = textView.currentBlocksAndChangeSet().changeSet
        #expect(change.deletions == [content[0].id])
        try await repository.apply(change, to: noteID)
        #expect(try await repository.blocks(of: noteID).map(\.content) == [.paragraph("乙项")])
    }

    @Test("父块不在文档里、或者成了正文、标题，子块改回顶层；折叠块的子块保留父块")
    func preservedParentOnlyForContainers() throws {
        let noteID = UUID()
        var content = blocks(
            [
                .toggle("折叠"), .paragraph("折叠里的字"), .heading(level: 2, text: "标题"), .paragraph("挂在标题下"),
                .paragraph("父块已经不在"),
            ], noteID: noteID)
        content[1].parentID = content[0].id
        content[3].parentID = content[2].id
        content[4].parentID = UUID()
        let (_, textView) = makeEditor()
        textView.load(blocks: content, noteID: noteID)
        // 随便改一处，触发写入
        textView.setSelectedRange(NSRange(location: textView.string.utf16.count, length: 0))
        type("。", into: textView)
        let parents = Dictionary(uniqueKeysWithValues: saved(textView).map { ($0.id, $0.parentID) })
        #expect(parents[content[1].id] == content[0].id)
        #expect(parents[content[3].id] == .some(nil))
        #expect(parents[content[4].id] == .some(nil))
    }

    // MARK: 遗留问题 (a)：装饰压在文字上

    /// C-08 的片段在 `renderingOrigin.x + 4` 画圆点、序号、勾选框，而片段的原点已经是文字起点（算上了缩进），
    /// 所以装饰正好压在前两个字上，纵向也按行框算、偏上。这里量装饰和文字的相对位置。
    @Test("待办圆圈、列表圆点和序号在文字左边，和第一行文字垂直居中")
    func decorationsSitLeftOfTextAndCenteredOnFirstLine() throws {
        let noteID = UUID()
        var content = blocks(
            [
                .todo(checked: false, text: "待办事项 checkbox"), .bulletItem("列表项"), .bulletItem("子列表项"),
                .numberedItem("有序一"), .numberedItem("有序二"), .todo(checked: true, text: "已完成的待办"),
                .heading(level: 2, text: "标题"), .todo(checked: false, text: "标题后的待办"),
            ], noteID: noteID)
        content[2].parentID = content[1].id
        let (_, textView) = makeEditor()
        textView.load(blocks: content, noteID: noteID)
        let storage = try #require(textView.textStorage)

        var checked = 0
        var containerTextStarts: [CGFloat] = []
        for fragment in layoutFragments(of: textView) {
            guard let decoration = fragment.decoration, decoration != .quote, decoration != .divider else { continue }
            let line = try #require(fragment.textLineFragments.first)
            let textStart = line.typographicBounds.minX + line.locationForCharacter(at: 0).x
            let baseline = line.typographicBounds.minY + line.glyphOrigin.y
            let offset = textView.blockContentStorage.offset(
                from: textView.blockContentStorage.documentRange.location, to: fragment.rangeInElement.location)
            let font = try #require(storage.attribute(.font, at: offset, effectiveRange: nil) as? NSFont)
            let textCenter = baseline - (font.ascender + font.descender) / 2
            let marker = try #require(fragment.markerRect())

            #expect(marker.maxX <= textStart - 4, "\(decoration) 压到了文字：\(marker) 文字起点 \(textStart)")
            #expect(marker.minX >= textStart - 24 - 0.5, "\(decoration) 离文字太远：\(marker)")
            #expect(abs(marker.midY - textCenter) <= 1, "\(decoration) 没和第一行居中：\(marker.midY) vs \(textCenter)")
            containerTextStarts.append(fragment.layoutFragmentFrame.minX + textStart)
            checked += 1
        }
        #expect(checked == 7)
        // 子列表比上一级多缩进 24
        #expect(abs(containerTextStarts[2] - containerTextStarts[1] - EditorMetrics.listIndent) < 0.5)
        #expect(abs(containerTextStarts[1] - containerTextStarts[0]) < 0.5)
    }

    @Test("点勾选框的范围盖住圆圈，点了能勾上")
    func checkboxHitRectCoversCircle() throws {
        let noteID = UUID()
        let content = blocks([.paragraph("前面一段"), .todo(checked: false, text: "要勾的待办")], noteID: noteID)
        let (_, textView) = makeEditor()
        textView.load(blocks: content, noteID: noteID)
        let fragment = try #require(layoutFragments(of: textView).first { $0.decoration == .todo(checked: false) })
        let marker = try #require(fragment.markerRect())
        let center = CGPoint(
            x: fragment.layoutFragmentFrame.minX + marker.midX, y: fragment.layoutFragmentFrame.minY + marker.midY)
        #expect(try #require(fragment.checkboxHitRect()).contains(center))
        #expect(textView.handleClick(atContainerPoint: center))
        #expect(saved(textView)[1].content == .todo(checked: true, text: "要勾的待办"))
    }

    // MARK: 存取

    @Test("每种块和每种行内格式存下、重开后不变")
    func everyBlockAndMarkRoundTrips() async throws {
        let noteID = UUID()
        let target = UUID()
        let url = try #require(URL(string: "https://example.com/a"))
        let marked = RichText(runs: [
            TextRun("粗体", marks: [.bold]), TextRun("斜体", marks: [.italic]), TextRun("下划线", marks: [.underline]),
            TextRun("删除线", marks: [.strikethrough]), TextRun("代码", marks: [.code]),
            TextRun("高亮", marks: [.highlight(color: "yellow")]), TextRun("网址", marks: [.link(url)]),
            TextRun("笔记", marks: [.noteLink(target, blockID: nil)]), TextRun("标签", marks: [.tag("标签")]),
            TextRun("粗斜", marks: [.bold, .italic]), TextRun("粗代码", marks: [.bold, .code]), TextRun("普通"),
        ])
        var content = blocks(
            [
                .paragraph(marked),
                .heading(level: 1, text: "一"), .heading(level: 2, text: "二"), .heading(level: 3, text: "三"),
                .heading(level: 4, text: "四"), .heading(level: 5, text: "五"),
                .heading(level: 6, text: RichText(runs: [TextRun("六"), TextRun("粗", marks: [.bold])])),
                .bulletItem("圆点"), .bulletItem("子圆点"), .numberedItem("一号"), .numberedItem("子一号"),
                .numberedItem("二号"), .todo(checked: false, text: "没勾"),
                .todo(checked: true, text: RichText(runs: [TextRun("勾上"), TextRun("自带删除线", marks: [.strikethrough])])),
                .quote(RichText(runs: [TextRun("引用"), TextRun("斜体", marks: [.italic])])), .divider,
                .paragraph(""),
            ], noteID: noteID)
        content[8].parentID = content[7].id
        content[10].parentID = content[9].id

        let (_, textView) = makeEditor()
        textView.load(blocks: content, noteID: noteID)
        #expect(textView.currentBlocksAndChangeSet().changeSet.isEmpty, "打开就有改动：格式没认对")

        // 随便改一处，触发写入
        textView.setSelectedRange(NSRange(location: textView.textStorage?.length ?? 0, length: 0))
        type("结尾", into: textView)
        let reopened = try await saveAndReopen(textView, noteID: noteID, original: content)
        var expected = content
        expected[expected.count - 1].content = .paragraph("结尾")
        #expect(reopened.map(\.content) == expected.map(\.content))
        #expect(reopened.map(\.parentID) == expected.map(\.parentID))
    }

    @Test("中文斜体加倾斜，英文用真斜体，取消斜体后不倾斜")
    func italicCJKGetsObliqueness() throws {
        let noteID = UUID()
        let (_, textView) = makeEditor()
        textView.load(
            blocks: blocks([.paragraph(RichText(runs: [TextRun("中文abc", marks: [.italic])]))], noteID: noteID),
            noteID: noteID)
        let storage = try #require(textView.textStorage)
        // TextKit 2 不认 `.obliqueness`，倾斜要在实际画中文的那个字体的矩阵里。macOS 26 回退时不认
        // cascadeList 的矩阵，所以中文字上直接设的字体就得是斜的（`fontSkew`），不能只靠回退（`drawingSkew`）
        #expect(fontSkew(of: storage, at: 0) == NoteFont.italicObliqueness)
        #expect(drawingSkew(of: storage, at: 0) == NoteFont.italicObliqueness)
        #expect(drawingSkew(of: storage, at: 2) == 0, "英文是 SF Pro 的真斜体，不再错切")
        let latin = try #require(storage.attribute(.font, at: 2, effectiveRange: nil) as? NSFont)
        #expect(latin.fontDescriptor.symbolicTraits.contains(.italic))

        // 接着打中文：也倾斜
        textView.setSelectedRange(NSRange(location: storage.length, length: 0))
        type("再打", into: textView)
        #expect(fontSkew(of: storage, at: storage.length - 1) == NoteFont.italicObliqueness)
        #expect(drawingSkew(of: storage, at: storage.length - 1) == NoteFont.italicObliqueness)
        // 中文后面接着打英文：换回 SF Pro 的真斜体，不用倾斜的苹方
        type("xyz", into: textView)
        let typedLatin = try #require(storage.attribute(.font, at: storage.length - 1, effectiveRange: nil) as? NSFont)
        #expect(typedLatin == latin)
        #expect(drawingSkew(of: storage, at: storage.length - 1) == 0)
        #expect(saved(textView)[0].content == .paragraph(RichText(runs: [TextRun("中文abc再打xyz", marks: [.italic])])))

        // 不是斜体的中文不倾斜
        textView.setSelectedRange(NSRange(location: 0, length: storage.length))
        textView.perform(.italic)
        #expect(fontSkew(of: storage, at: 0) == 0)
        #expect(drawingSkew(of: storage, at: 0) == 0)
        // 撤销回到斜体，中文又是斜的
        endEvent()
        textView.undoManager?.undo()
        #expect(fontSkew(of: storage, at: 0) == NoteFont.italicObliqueness)
    }

    @Test("在笔记里复制斜体的中文再粘贴，还是斜体")
    func italicCJKSurvivesCopyPaste() throws {
        let noteID = UUID()
        let (_, textView) = makeEditor()
        textView.load(
            blocks: blocks(
                [.paragraph(RichText(runs: [TextRun("中文abc", marks: [.italic])])), .paragraph("")], noteID: noteID),
            noteID: noteID)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("dev.ainote.tests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        textView.setSelectedRange(NSRange(location: 0, length: 5))
        // 和按 ⌘C 一样：类型用编辑器自己报的（系统给的是旧名字）
        #expect(textView.writeSelection(to: pasteboard, types: textView.writablePasteboardTypes))

        textView.setSelectedRange(NSRange(location: 6, length: 0))
        #expect(textView.readSelection(from: pasteboard, type: .rtf))
        #expect(saved(textView)[1].content == .paragraph(RichText(runs: [TextRun("中文abc", marks: [.italic])])))
        let storage = try #require(textView.textStorage)
        #expect(fontSkew(of: storage, at: 6) == NoteFont.italicObliqueness)
    }

    /// 第 `index` 个字上直接设的字体（不算回退）的横向错切
    private func fontSkew(of storage: NSTextStorage, at index: Int) -> CGFloat {
        guard let font = storage.attribute(.font, at: index, effectiveRange: nil) as? NSFont else { return .nan }
        return CTFontGetMatrix(font as CTFont).c
    }

    /// 画第 `index` 个字时 Core Text 实际用的字体（回退之后）的横向错切：按这一个字排一行，看排出来的字体
    private func drawingSkew(of storage: NSTextStorage, at index: Int) -> CGFloat {
        let line = CTLineCreateWithAttributedString(
            storage.attributedSubstring(from: NSRange(location: index, length: 1)) as CFAttributedString)
        guard let run = (CTLineGetGlyphRuns(line) as? [CTRun])?.first,
            let font = (CTRunGetAttributes(run) as? [CFString: Any])?[kCTFontAttributeName]
        else { return .nan }
        return CTFontGetMatrix(font as! CTFont).c
    }

    @Test("菜单栏的撤销、重做（⌘Z / ⇧⌘Z）沿响应链走到正文自己的撤销记录")
    func menuUndoRedoReachEditor() throws {
        let noteID = UUID()
        let (_, textView) = makeEditor()
        textView.load(blocks: blocks([.paragraph("正文")], noteID: noteID), noteID: noteID)
        let undoItem = NSMenuItem(title: "撤销", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "重做", action: NSSelectorFromString("redo:"), keyEquivalent: "Z")
        #expect(!textView.validateUserInterfaceItem(undoItem), "没有改动时撤销是灰的")

        textView.setSelectedRange(NSRange(location: 0, length: 2))
        textView.perform(.bold)
        #expect(textView.validateUserInterfaceItem(undoItem))
        // 菜单项按响应链找接收者：从正文开始，正文自己接住
        #expect(textView.tryToPerform(NSSelectorFromString("undo:"), with: undoItem))
        #expect(saved(textView).map(\.content) == [.paragraph("正文")])
        #expect(textView.validateUserInterfaceItem(redoItem))
        #expect(textView.tryToPerform(NSSelectorFromString("redo:"), with: redoItem))
        #expect(
            saved(textView).map(\.content) == [.paragraph(RichText(runs: [TextRun("正文", marks: [.bold])]))])
    }

    /// 文末空段落的装饰记在最后一段的片段上。实机发现：在文末打 `- `，删掉的是后面那一段，最后一段的字没变，
    /// 片段没重新生成，空列表项就没有圆点（要打了字才出来）。
    @Test("文末的空列表项、空待办也画出圆点和圆圈", arguments: ["markdown", "bulletList", "numberedList", "todo"])
    func trailingEmptyListItemShowsMarker(way: String) throws {
        let noteID = UUID()
        let (_, textView) = makeEditor()
        textView.load(blocks: blocks([.paragraph("上一段")], noteID: noteID), noteID: noteID)
        textView.setSelectedRange(NSRange(location: 3, length: 0))
        textView.insertNewline(nil)
        endEvent()
        _ = layoutFragments(of: textView)
        switch way {
        case "markdown":
            type("-", into: textView)
            endEvent()
            _ = layoutFragments(of: textView)
            type(" ", into: textView)
        case "bulletList": textView.perform(.bulletList)
        case "numberedList": textView.perform(.numberedList)
        default: textView.perform(.todo)
        }
        endEvent()
        #expect(textView.string == "上一段\n")
        let last = try #require(layoutFragments(of: textView).last)
        #expect(last.trailingDecoration != nil, "\(way)：末尾空块的装饰没跟上")
        let marker = try #require(last.markerRect(trailing: true))
        let firstLine = try #require(last.textLineFragments.first)
        #expect(marker.minY > firstLine.typographicBounds.maxY - 1, "装饰画在第二行（空的那一行）")
    }

    /// TextKit 2 排文末空行时按光标处的打字属性，光标不在文末（比如刚打开笔记）时那一行的起点是错的，
    /// 实机看到文末空列表项的圆点跑到正文左边线外面。
    @Test("光标不在文末时，文末空列表项的圆点也和上面的列表项对齐", arguments: [0, 1])
    func trailingMarkerAlignsWhenCaretElsewhere(level: Int) throws {
        let noteID = UUID()
        // 顶格：上一段是正文（实机出问题的情况）；缩进一级：上一段是列表项
        var content = blocks(
            [.bulletItem("一"), level == 0 ? .paragraph("正文") : .bulletItem("二"), .bulletItem("")], noteID: noteID)
        if level == 1 { content[2].parentID = content[1].id }
        let (_, textView) = makeEditor()
        textView.load(blocks: content, noteID: noteID)
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(textView.string == "一\n\(level == 0 ? "正文" : "二")\n")
        let fragments = layoutFragments(of: textView)
        let first = try #require(fragments.first)
        let last = try #require(fragments.last)
        let firstMarker = try #require(first.markerRect())
        let trailingMarker = try #require(last.markerRect(trailing: true))
        let firstX = first.layoutFragmentFrame.minX + firstMarker.minX
        let trailingX = last.layoutFragmentFrame.minX + trailingMarker.minX
        #expect(abs(trailingX - (firstX + EditorMetrics.listIndent * CGFloat(level))) < 0.5)
        #expect(saved(textView).last?.parentID == (level == 1 ? content[1].id : nil))
    }

    // MARK: Markdown 快捷输入

    @Test("行首快捷输入：标题 1～6、- 和 *、1.、[]、[x]、>")
    func markdownShortcuts() {
        let cases: [(String, EditorBlockKind)] = [
            ("# ", .heading(level: 1)), ("#### ", .heading(level: 4)), ("##### ", .heading(level: 5)),
            ("###### ", .heading(level: 6)), ("- ", .bulletItem), ("* ", .bulletItem), ("1. ", .numberedItem),
            ("[] ", .todo(checked: false)), ("[x] ", .todo(checked: true)), ("> ", .quote),
        ]
        for (trigger, kind) in cases {
            let noteID = UUID()
            let (_, textView) = makeEditor()
            textView.load(blocks: blocks([.paragraph("")], noteID: noteID), noteID: noteID)
            for character in trigger { type(String(character), into: textView) }
            #expect(textView.currentParagraphKind == kind, "\(trigger)")
            #expect(textView.string.isEmpty, "\(trigger)")
            #expect(
                MarkdownShortcutRecognizer.match(
                    linePrefixBeforeCaret: "####### ", currentKind: .paragraph, hasMarkedText: false) == nil)
        }
    }

    @Test("单独一行的 --- 回车变成分隔线，撤销回到 ---，重做")
    func dashesBecomeDivider() {
        let noteID = UUID()
        let (_, textView) = makeEditor()
        let content = blocks([.paragraph("前面"), .paragraph("后面")], noteID: noteID)
        textView.load(blocks: content, noteID: noteID)
        textView.setSelectedRange(NSRange(location: 2, length: 0))
        textView.insertNewline(nil)
        type("---", into: textView)
        endEvent()
        textView.insertNewline(nil)
        endEvent()
        #expect(saved(textView).map(\.content) == [.paragraph("前面"), .divider, .paragraph(""), .paragraph("后面")])
        #expect(textView.currentParagraphKind == .paragraph)

        type("新的一段", into: textView)
        endEvent()
        textView.undoManager?.undo()
        textView.undoManager?.undo()
        #expect(saved(textView).map(\.content) == [.paragraph("前面"), .paragraph("---"), .paragraph("后面")])
        textView.undoManager?.redo()
        #expect(saved(textView).map(\.content) == [.paragraph("前面"), .divider, .paragraph(""), .paragraph("后面")])
    }

    @Test("输入法组合中打 #、-、> 不触发，打全角符号也不触发")
    func shortcutsWaitForCommittedHalfWidthText() {
        for trigger in ["# ", "- ", "> "] {
            let noteID = UUID()
            let (_, textView) = makeEditor()
            textView.load(blocks: blocks([.paragraph("")], noteID: noteID), noteID: noteID)
            textView.setMarkedText(
                trigger, selectedRange: NSRange(location: 2, length: 0),
                replacementRange: NSRange(location: 0, length: 0))
            textView.handlePostTextChange()
            #expect(textView.currentParagraphKind == .paragraph, "组合中的 \(trigger)")
            textView.insertText("》 ", replacementRange: textView.markedRange())
            #expect(textView.currentParagraphKind == .paragraph)
            #expect(textView.string == "》 ")
        }
    }

    // MARK: 格式命令

    @Test("块类型命令作用于选中的每一段，再按一次改回正文；能撤销、重做")
    func blockCommandsApplyToSelectionAndToggle() {
        let noteID = UUID()
        let (_, textView) = makeEditor()
        textView.load(
            blocks: blocks([.paragraph("甲"), .paragraph("乙"), .paragraph("丙")], noteID: noteID), noteID: noteID)
        textView.setSelectedRange(NSRange(location: 0, length: 3))
        textView.perform(.bulletList)
        #expect(saved(textView).map(\.content) == [.bulletItem("甲"), .bulletItem("乙"), .paragraph("丙")])
        textView.undoManager?.undo()
        #expect(saved(textView).map(\.content) == [.paragraph("甲"), .paragraph("乙"), .paragraph("丙")])
        textView.undoManager?.redo()
        #expect(saved(textView).map(\.content) == [.bulletItem("甲"), .bulletItem("乙"), .paragraph("丙")])
        textView.perform(.bulletList)
        #expect(saved(textView).map(\.content) == [.paragraph("甲"), .paragraph("乙"), .paragraph("丙")])

        textView.setSelectedRange(NSRange(location: 4, length: 0))
        textView.perform(.heading(5))
        #expect(saved(textView)[2].content == .heading(level: 5, text: "丙"))
        textView.perform(.paragraph)
        textView.perform(.todo)
        textView.perform(.toggleTodoDone)
        #expect(saved(textView)[2].content == .todo(checked: true, text: "丙"))
        textView.perform(.toggleTodoDone)
        textView.perform(.quote)
        #expect(saved(textView)[2].content == .quote("丙"))
        textView.perform(.numberedList)
        #expect(saved(textView)[2].content == .numberedItem("丙"))
    }

    @Test("行内格式命令：选中文字加上、再按去掉；没选中时改接下来打的字；能撤销、重做")
    func inlineCommandsToggleMarks() {
        let commands: [(EditorFormatCommand, Mark)] = [
            (.bold, .bold), (.italic, .italic), (.underline, .underline), (.strikethrough, .strikethrough),
            (.highlight, .highlight(color: EditorFormatCommand.highlightColorName)), (.inlineCode, .code),
        ]
        for (command, mark) in commands {
            let noteID = UUID()
            let (_, textView) = makeEditor()
            textView.load(blocks: blocks([.heading(level: 2, text: "格式测试")], noteID: noteID), noteID: noteID)
            textView.setSelectedRange(NSRange(location: 0, length: 2))
            textView.perform(command)
            let expected = BlockContent.heading(
                level: 2, text: RichText(runs: [TextRun("格式", marks: [mark]), TextRun("测试")]))
            #expect(saved(textView)[0].content == expected, "\(command)")
            textView.undoManager?.undo()
            #expect(saved(textView)[0].content == .heading(level: 2, text: "格式测试"), "\(command)")
            textView.undoManager?.redo()
            #expect(saved(textView)[0].content == expected, "\(command)")

            // 部分有：全部加上；全部有：去掉
            textView.setSelectedRange(NSRange(location: 0, length: 4))
            textView.perform(command)
            #expect(
                saved(textView)[0].content == .heading(level: 2, text: RichText(runs: [TextRun("格式测试", marks: [mark])]))
            )
            textView.perform(command)
            #expect(saved(textView)[0].content == .heading(level: 2, text: "格式测试"))

            textView.setSelectedRange(NSRange(location: 4, length: 0))
            textView.perform(command)
            type("新字", into: textView)
            #expect(saved(textView)[0].content.richText?.runs.last == TextRun("新字", marks: [mark]), "\(command)")
        }
    }

    // MARK: 缩进

    @Test("列表缩进：存成 parentID，子列表序号重新数；第一项不能缩进；能撤销")
    func indentListItems() async throws {
        let noteID = UUID()
        let content = blocks(
            [.numberedItem("一"), .numberedItem("二"), .numberedItem("三"), .bulletItem("圆点")], noteID: noteID)
        let (_, textView) = makeEditor()
        textView.load(blocks: content, noteID: noteID)
        let storage = try #require(textView.textStorage)

        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.perform(.increaseIndent)
        #expect(saved(textView).allSatisfy { $0.parentID == nil }, "第一项只能顶格")

        textView.setSelectedRange(NSRange(location: 2, length: 0))
        textView.perform(.increaseIndent)
        var current = saved(textView)
        #expect(current.map(\.parentID) == [nil, content[0].id, nil, nil])
        #expect(storage.attribute(.noteListNumber, at: 2, effectiveRange: nil) as? Int == 1)
        #expect(storage.attribute(.noteListNumber, at: 4, effectiveRange: nil) as? Int == 2)

        // ⇥ 在列表里也是缩进；“三”缩进后挂在“一”下面，和“二”同级
        textView.setSelectedRange(NSRange(location: 4, length: 0))
        textView.insertTab(nil)
        current = saved(textView)
        #expect(current.map(\.parentID) == [nil, content[0].id, content[0].id, nil])
        #expect(storage.attribute(.noteListNumber, at: 4, effectiveRange: nil) as? Int == 2)

        let reopened = try await saveAndReopen(textView, noteID: noteID, original: content)
        #expect(reopened.map(\.parentID) == [nil, content[0].id, content[0].id, nil])

        textView.undoManager?.undo()
        #expect(saved(textView).map(\.parentID) == [nil, content[0].id, nil, nil])
        textView.setSelectedRange(NSRange(location: 2, length: 0))
        textView.perform(.decreaseIndent)
        #expect(saved(textView).allSatisfy { $0.parentID == nil })
    }

    @Test("空的缩进列表项按回车先往外退一级")
    func enterOnEmptyIndentedItemOutdents() {
        let noteID = UUID()
        var content = blocks([.bulletItem("上一级"), .bulletItem("下一级")], noteID: noteID)
        content[1].parentID = content[0].id
        let (_, textView) = makeEditor()
        textView.load(blocks: content, noteID: noteID)
        textView.setSelectedRange(NSRange(location: textView.string.utf16.count, length: 0))
        textView.insertNewline(nil)
        #expect(textView.currentParagraphKind == .bulletItem)
        textView.insertNewline(nil)
        #expect(textView.currentParagraphKind == .bulletItem)
        type("回到顶格", into: textView)
        let current = saved(textView)
        #expect(current.map(\.content) == [.bulletItem("上一级"), .bulletItem("下一级"), .bulletItem("回到顶格")])
        #expect(current[2].parentID == nil)
    }

    // MARK: 分隔线

    @Test("分隔线：后一段行首退格删掉分隔线；在分隔线上打字另起一段，字不会丢")
    func dividerEditing() {
        let noteID = UUID()
        let content = blocks([.paragraph("前"), .divider, .paragraph("后")], noteID: noteID)
        let (_, textView) = makeEditor()
        textView.load(blocks: content, noteID: noteID)

        // 光标在分隔线上打字
        textView.setSelectedRange(NSRange(location: 2, length: 0))
        type("新", into: textView)
        #expect(saved(textView).map(\.content) == [.paragraph("前"), .divider, .paragraph("新"), .paragraph("后")])
        textView.undoManager?.undo()
        textView.undoManager?.undo()
        #expect(saved(textView).map(\.content) == [.paragraph("前"), .divider, .paragraph("后")])

        // “后”的行首退格：删掉分隔线，不把“后”并进分隔线
        textView.setSelectedRange(NSRange(location: 4, length: 0))
        textView.deleteBackward(nil)
        #expect(saved(textView).map(\.content) == [.paragraph("前"), .paragraph("后")])
        textView.undoManager?.undo()
        #expect(saved(textView).map(\.content) == [.paragraph("前"), .divider, .paragraph("后")])

        // 菜单插入分隔线：插在当前段后面，后面新起一段
        textView.setSelectedRange(NSRange(location: 1, length: 0))
        textView.perform(.divider)
        #expect(
            saved(textView).map(\.content) == [.paragraph("前"), .divider, .paragraph(""), .divider, .paragraph("后")])
    }

    // MARK: 粘贴

    @Test("从别处粘贴的粗体、斜体认成笔记的格式")
    func foreignRichTextPasteKeepsMarks() throws {
        let noteID = UUID()
        let (_, textView) = makeEditor()
        textView.load(blocks: blocks([.paragraph("开头")], noteID: noteID), noteID: noteID)
        textView.setSelectedRange(NSRange(location: 2, length: 0))

        let foreign = NSMutableAttributedString(
            string: "外部粗体", attributes: [.font: NSFont.boldSystemFont(ofSize: 30), .foregroundColor: NSColor.red])
        foreign.append(NSAttributedString(string: "普通", attributes: [.font: NSFont.systemFont(ofSize: 30)]))
        let data = try foreign.data(
            from: NSRange(location: 0, length: foreign.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("dev.ainote.tests.\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.setData(data, forType: .rtf)
        #expect(textView.readSelection(from: pasteboard, type: .rtf))
        pasteboard.releaseGlobally()

        #expect(
            saved(textView)[0].content
                == .paragraph(RichText(runs: [TextRun("开头"), TextRun("外部粗体", marks: [.bold]), TextRun("普通")])))
        let font = try #require(textView.textStorage?.attribute(.font, at: 3, effectiveRange: nil) as? NSFont)
        #expect(font.pointSize == NoteFont.editorBody.nsFont.pointSize)
    }

    /// 审阅发现：原文里有 `\r\n` 或 `\r` 时退回成没有属性的纯文字，粗体、斜体全丢。
    /// RTF 里写成 `\u13` 的回车读进来就是 `\r`。
    @Test("粘贴的文字里带 \\r\\n、\\r 换行，格式也保留", arguments: [#"\u13\u10"#, #"\u13"#])
    func foreignPasteWithCarriageReturnsKeepsMarks(newline: String) throws {
        let noteID = UUID()
        let (_, textView) = makeEditor()
        textView.load(blocks: blocks([.paragraph("")], noteID: noteID), noteID: noteID)
        let rtf = #"{\rtf1\ansi {\b bold}\uc0"# + newline + #"{\i ital}}"#
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("dev.ainote.tests.\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.setData(Data(rtf.utf8), forType: .rtf)
        #expect(textView.readSelection(from: pasteboard, type: .rtf))
        pasteboard.releaseGlobally()

        #expect(textView.string == "bold\nital")
        #expect(
            saved(textView).map(\.content) == [
                .paragraph(RichText(runs: [TextRun("bold", marks: [.bold])])),
                .paragraph(RichText(runs: [TextRun("ital", marks: [.italic])])),
            ])
    }

    // MARK: 遗留问题 (b)、(c)：正文栏和头部

    @Test("正文左边按整个编辑区的宽度算，滚动条始终显示时也不变；头部在正文上面跟着滚")
    func columnUsesScrollViewWidthAndHostsHeader() throws {
        for style in [NSScroller.Style.legacy, .overlay] {
            let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
            scrollView.hasVerticalScroller = true
            scrollView.scrollerStyle = style
            let textView = BlockTextView.makeTextKit2View(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
            scrollView.documentView = textView
            let column = NoteEditorColumn(maxTextWidth: 640, horizontalPadding: 56, verticalPadding: 24)
            textView.column = column
            let header = FixedHeightHeader(height: 100)
            textView.headerView = header

            let padding = try #require(textView.textContainer?.lineFragmentPadding)
            #expect(textView.textContainerInset.width + padding == column.textLeading(in: 1000), "\(style)")
            #expect(textView.textContainer?.size.width == 640 + 2 * padding, "\(style)")
            #expect(header.frame.minX == column.textLeading(in: 1000))
            #expect(header.frame.width == 640)
            #expect(abs(textView.textContainerOrigin.y - 124) < 0.01)
        }
    }
}

private final class FixedHeightHeader: NSView, EditorHeaderSizing {
    let height: CGFloat

    init(height: CGFloat) {
        self.height = height
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func editorHeaderHeight(forWidth width: CGFloat) -> CGFloat { height }
}
