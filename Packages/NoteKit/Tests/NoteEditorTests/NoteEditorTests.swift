import AppKit
import Foundation
import NoteCore
import NoteEditor
import Observation
import SwiftUI
import Testing

@MainActor
@Observable
private final class EditorHostHarnessModel {
    var noteID: NoteID
    var blocks: [Block]

    init(noteID: NoteID, blocks: [Block]) {
        self.noteID = noteID
        self.blocks = blocks
    }
}

private struct EditorHostHarnessView: View {
    @Bindable var model: EditorHostHarnessModel
    let controller: NoteEditorController
    let onConfirmedChange: (NoteID, BlockChangeSet, [Block]) -> Void

    var body: some View {
        NoteEditorView(
            noteID: model.noteID,
            blocks: model.blocks,
            isEditable: true,
            controller: controller,
            onConfirmedChange: onConfirmedChange
        )
    }
}

@Suite("NoteEditor TextKit 2 编辑器 Spike 测试")
@MainActor
struct NoteEditorTests {
    // MARK: - 辅助工具

    private func makeHostedEditor(size: NSSize = NSSize(width: 760, height: 600)) -> (
        window: NSWindow,
        scrollView: NSScrollView,
        textView: BlockTextView
    ) {
        let scrollView = NSScrollView(frame: NSRect(origin: .zero, size: size))
        scrollView.hasVerticalScroller = true
        let textView = BlockTextView.makeTextKit2View(frame: NSRect(origin: .zero, size: size))
        scrollView.documentView = textView

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentView = scrollView
        window.makeFirstResponder(textView)
        return (window, scrollView, textView)
    }

    private func makeSampleImage(size: NSSize = NSSize(width: 320, height: 180)) -> NSImage {
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(origin: .zero, size: size).fill()
        image.unlockFocus()
        return image
    }

    private func makeSampleImagePNGData(size: NSSize = NSSize(width: 160, height: 90)) throws -> Data {
        let image = makeSampleImage(size: size)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    // MARK: - 1. TextKit 2 管线验证

    @Test("1. 编辑器始终运行在 TextKit 2 管线")
    func usesTextKit2Pipeline() {
        let (_, _, textView) = makeHostedEditor()
        #expect(textView.isUsingTextKit2)
        #expect(textView.textLayoutManager === textView.blockLayoutManager)
        #expect(textView.textContentStorage === textView.blockContentStorage)
        #expect(textView.textStorage != nil)
    }

    // MARK: - 2. Block 双向映射与仓库契约往返

    @Test("2. 多种块类型与行内样式往返映射无损，空变更集不触发写库")
    func blocksRoundTripAndMinimalChangeSet() async throws {
        let repo = InMemoryRepository()
        let notebook = Notebook(name: "测试本", sortKey: SortKey.between(nil, nil))
        try await repo.save(notebook)
        let targetNoteID = UUID()
        let note = Note(notebookID: notebook.id, title: "往返测试")

        let imageRef = AttachmentRef(sha256: "abc123", mimeType: "image/png", fileName: "diagram.png", byteCount: 2048)
        let keys = SortKey.sequence(count: 11)
        let initialBlocks: [Block] = [
            Block(noteID: note.id, sortKey: keys[0], content: .heading(level: 1, text: "一级标题")),
            Block(noteID: note.id, sortKey: keys[1], content: .heading(level: 2, text: "二级标题")),
            Block(noteID: note.id, sortKey: keys[2], content: .heading(level: 3, text: "三级标题")),
            Block(
                noteID: note.id,
                sortKey: keys[3],
                content: .paragraph(
                    RichText(runs: [
                        TextRun("普通 "),
                        TextRun("加粗", marks: [.bold]),
                        TextRun(" 斜体", marks: [.italic]),
                        TextRun(" 代码", marks: [.code]),
                        TextRun(" 删除", marks: [.strikethrough]),
                        TextRun(" 链接", marks: [.noteLink(targetNoteID, blockID: nil)]),
                    ])
                )
            ),
            Block(noteID: note.id, sortKey: keys[4], content: .bulletItem("无序条目")),
            Block(noteID: note.id, sortKey: keys[5], content: .numberedItem("有序条目一")),
            Block(noteID: note.id, sortKey: keys[6], content: .numberedItem("有序条目二")),
            Block(noteID: note.id, sortKey: keys[7], content: .todo(checked: false, text: "未完成待办")),
            Block(noteID: note.id, sortKey: keys[8], content: .todo(checked: true, text: "已完成待办")),
            Block(noteID: note.id, sortKey: keys[9], content: .image(imageRef, width: 380)),
            Block(noteID: note.id, sortKey: keys[10], content: .code(language: "swift", text: "let a = 1\nlet b = 2")),
        ]
        try await repo.create(note, blocks: initialBlocks)

        let (_, _, textView) = makeHostedEditor()
        textView.load(
            blocks: initialBlocks,
            noteID: note.id,
            resolvedImages: [imageRef.sha256: makeSampleImage()]
        )

        let (extracted, changeSet) = textView.currentBlocksAndChangeSet()
        #expect(changeSet.isEmpty)
        #expect(extracted.count == initialBlocks.count)
        #expect(extracted.map(\.id) == initialBlocks.map(\.id))
        #expect(extracted.map(\.sortKey) == initialBlocks.map(\.sortKey))
        #expect(extracted.map(\.content) == initialBlocks.map(\.content))

        // 修改第 8 个待办为已勾选并同步到 InMemoryRepository，确认仅产生 1 条 upsert
        let toggled = textView.toggleTodo(blockID: initialBlocks[7].id)
        #expect(toggled)
        let (afterToggle, diffAfterToggle) = textView.currentBlocksAndChangeSet()
        #expect(diffAfterToggle.deletions.isEmpty)
        #expect(diffAfterToggle.upserts.count == 1)
        #expect(diffAfterToggle.upserts.first?.id == initialBlocks[7].id)

        try await repo.apply(diffAfterToggle, to: note.id)
        let persisted = try await repo.blocks(of: note.id)
        #expect(persisted.map(\.content) == afterToggle.map(\.content))
    }

    // MARK: - 3. Markdown 快捷输入与中文输入法组合态保护

    @Test("3. 行首 Markdown 快捷输入在非组合态下准确转换")
    func markdownShortcutsConvertBlockKinds() {
        let cases: [(trigger: String, expected: EditorBlockKind)] = [
            ("# ", .heading(level: 1)),
            ("## ", .heading(level: 2)),
            ("### ", .heading(level: 3)),
            ("- ", .bulletItem),
            ("1. ", .numberedItem),
            ("[] ", .todo(checked: false)),
            ("[ ] ", .todo(checked: false)),
        ]

        for (trigger, expected) in cases {
            let noteID = UUID()
            let (_, _, textView) = makeHostedEditor()
            textView.load(
                blocks: [Block(noteID: noteID, sortKey: SortKey.between(nil, nil), content: .paragraph(""))],
                noteID: noteID
            )

            textView.insertText(trigger, replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(textView.currentParagraphKind == expected, "触发串 \(trigger) 应转换为 \(expected)")
            #expect(textView.string.isEmpty, "触发串 \(trigger) 转换后应移除前缀")

            textView.insertText("内容", replacementRange: NSRange(location: NSNotFound, length: 0))
            let (blocks, _) = textView.currentBlocksAndChangeSet()
            #expect(blocks.count == 1)
            #expect(EditorBlockKind.from(blocks[0].content) == expected)
            #expect(blocks[0].content.plainText == "内容")
        }
    }

    @Test("4. 中文输入法组合态（hasMarkedText）期间绝不触发 Markdown 转换、绝不截断回车或提前上报变更")
    func chineseIMECompositionIsStrictlyProtected() {
        let noteID = UUID()
        let (_, _, textView) = makeHostedEditor()
        var confirmedEvents: [(BlockChangeSet, [Block])] = []
        textView.onConfirmedChange = { _, changeSet, blocks in
            confirmedEvents.append((changeSet, blocks))
        }

        let initialBlock = Block(noteID: noteID, sortKey: SortKey.between(nil, nil), content: .paragraph(""))
        textView.load(blocks: [initialBlock], noteID: noteID)

        // 模拟拼音/五笔在组合态输入 "# "（markedText 尚未上屏）
        textView.setMarkedText(
            "# ",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: 0, length: 0)
        )
        #expect(textView.hasMarkedText())
        textView.handlePostTextChange()
        #expect(textView.currentParagraphKind == .paragraph)
        #expect(textView.string == "# ")
        #expect(confirmedEvents.isEmpty)

        // 组合态继续输入拼音 "nihao" 期间，同样不上报草稿、不篡改文本
        textView.setMarkedText(
            "nihao",
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: textView.markedRange()
        )
        #expect(textView.hasMarkedText())
        textView.handlePostTextChange()
        #expect(confirmedEvents.isEmpty)

        // 模拟中文选词上屏（insertText 结束组合态）
        textView.insertText("你好世界", replacementRange: textView.markedRange())
        #expect(!textView.hasMarkedText())
        #expect(textView.string == "你好世界")
        #expect(confirmedEvents.count == 1)
        #expect(confirmedEvents.last?.1.first?.content == .paragraph("你好世界"))

        // 换行后输入 "# " 并上屏中文标题：组合态期间保留 H1 样式且不误伤
        textView.insertNewline(nil)
        textView.insertText("# ", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(textView.currentParagraphKind == .heading(level: 1))

        textView.setMarkedText(
            "biaoti",
            selectedRange: NSRange(location: 6, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        #expect(textView.hasMarkedText())
        let eventsBeforeCommit = confirmedEvents.count
        textView.handlePostTextChange()
        #expect(confirmedEvents.count == eventsBeforeCommit)

        textView.insertText("中文标题", replacementRange: textView.markedRange())
        #expect(!textView.hasMarkedText())
        let (finalBlocks, _) = textView.currentBlocksAndChangeSet()
        #expect(finalBlocks.count == 2)
        #expect(finalBlocks[0].content == .paragraph("你好世界"))
        #expect(finalBlocks[1].content == .heading(level: 1, text: "中文标题"))
    }

    // MARK: - 4. 待办勾选交互（自定义 NSTextLayoutFragment 命中测试）

    @Test("5. 待办自定义 NSTextLayoutFragment 勾选框点击切换，且不把视觉删除线污染进 RichText")
    func todoCheckboxFragmentHitTestAndToggle() throws {
        let noteID = UUID()
        let todoBlock = Block(
            noteID: noteID,
            sortKey: SortKey.between(nil, nil),
            content: .todo(checked: false, text: "验证自定义 Fragment 勾选框")
        )
        let (_, _, textView) = makeHostedEditor()
        textView.load(blocks: [todoBlock], noteID: noteID)

        // 获取第一段自定义布局片段并验证勾选框命中区
        let firstFragment = try #require(
            textView.blockLayoutManager.textLayoutFragment(for: CGPoint(x: 10, y: 10)) as? BlockTextLayoutFragment
        )
        #expect(firstFragment.decoration == .todo(checked: false))
        let hitRect = try #require(firstFragment.checkboxHitRect())

        // 点击正文区域（勾选框右侧）不应误触勾选
        let textAreaClick = CGPoint(x: hitRect.maxX + 40, y: hitRect.midY)
        #expect(textView.handleClick(atContainerPoint: textAreaClick) == false)
        #expect(textView.paragraphKind(atUTF16Location: 0) == .todo(checked: false))

        // 点击勾选框区域应切换为已勾选，且 RichText 不包含行内 .strikethrough
        let boxClick = CGPoint(x: hitRect.midX, y: hitRect.midY)
        #expect(textView.handleClick(atContainerPoint: boxClick) == true)
        #expect(textView.paragraphKind(atUTF16Location: 0) == .todo(checked: true))

        let (blocks, _) = textView.currentBlocksAndChangeSet()
        #expect(blocks.first?.content == .todo(checked: true, text: "验证自定义 Fragment 勾选框"))

        // 刷新视口布局后，新的 BlockTextLayoutFragment 装饰状态同步变为 checked: true
        textView.blockLayoutManager.textViewportLayoutController.layoutViewport()
        let updatedFragment = try #require(
            textView.blockLayoutManager.textLayoutFragment(for: boxClick) as? BlockTextLayoutFragment
        )
        #expect(updatedFragment.decoration == .todo(checked: true))
    }

    // MARK: - 5. 图片附件视图（NSTextAttachment + NSTextAttachmentViewProvider）

    @Test("6. 图片附件通过 NSTextAttachmentViewProvider 渲染并支持异步加载与往返")
    func imageAttachmentViewProviderAndRoundTrip() async throws {
        let store = InMemoryAttachmentStore()
        let pngData = try makeSampleImagePNGData()
        let ref = try await store.importData(pngData, fileName: "architecture.png", mimeType: "image/png")

        let noteID = UUID()
        let initial = Block(noteID: noteID, sortKey: SortKey.between(nil, nil), content: .paragraph("图解如下"))
        let (_, _, textView) = makeHostedEditor()
        textView.load(blocks: [initial], noteID: noteID, attachmentStore: store)

        let insertedID = try #require(textView.insertImageBlock(ref: ref, image: nil, width: 360))
        let (blocks, changeSet) = textView.currentBlocksAndChangeSet()
        #expect(blocks.contains(where: { $0.id == insertedID && $0.content == .image(ref, width: 360) }))
        #expect(changeSet.upserts.contains(where: { $0.id == insertedID }))

        // 验证 NSTextAttachmentViewProvider 创建和布局边界
        let storage = try #require(textView.textStorage)
        var foundAttachment: NoteImageTextAttachment?
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, _, stop in
            if let img = value as? NoteImageTextAttachment {
                foundAttachment = img
                stop.pointee = true
            }
        }
        let attachment = try #require(foundAttachment)
        let provider = try #require(
            attachment.viewProvider(
                for: textView,
                location: textView.blockContentStorage.documentRange.location,
                textContainer: textView.textContainer
            ) as? NoteImageAttachmentViewProvider
        )
        let bounds = provider.attachmentBounds(
            for: [:],
            location: textView.blockContentStorage.documentRange.location,
            textContainer: textView.textContainer,
            proposedLineFragment: CGRect(x: 0, y: 0, width: 680, height: 40),
            position: .zero
        )
        #expect(bounds.width == 360)
        #expect(bounds.height > 100)

        let attachmentView = try #require(provider.view as? NoteImageAttachmentView)
        #expect(attachmentView.attachmentRef == ref)
    }

    // MARK: - 6. 撤销与重做（NSUndoManager）

    @Test("7. Markdown 转换、待办切换与图片插入均支持撤销/重做")
    func undoRedoCoversMarkdownTodoAndImage() throws {
        let noteID = UUID()
        let (_, _, textView) = makeHostedEditor()
        let undoManager = try #require(textView.undoManager)
        textView.load(
            blocks: [Block(noteID: noteID, sortKey: SortKey.between(nil, nil), content: .paragraph(""))],
            noteID: noteID
        )

        // 1) Markdown 快捷转换撤销/重做
        textView.insertText("# ", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(textView.currentParagraphKind == .heading(level: 1))
        #expect(textView.string.isEmpty)

        undoManager.undo()
        #expect(textView.currentParagraphKind == .paragraph)
        #expect(textView.string == "# ")

        undoManager.redo()
        #expect(textView.currentParagraphKind == .heading(level: 1))
        #expect(textView.string.isEmpty)

        // 2) 待办切换撤销/重做
        textView.setCurrentParagraphKind(.todo(checked: false))
        #expect(textView.currentParagraphKind == .todo(checked: false))
        #expect(textView.toggleTodo(atUTF16Location: 0))
        #expect(textView.currentParagraphKind == .todo(checked: true))

        undoManager.undo()
        #expect(textView.currentParagraphKind == .todo(checked: false))

        undoManager.redo()
        #expect(textView.currentParagraphKind == .todo(checked: true))

        // 3) 图片插入撤销/重做
        let ref = AttachmentRef(sha256: "img-undo", mimeType: "image/png", fileName: "undo.png", byteCount: 512)
        let imgID = try #require(textView.insertImageBlock(ref: ref, image: makeSampleImage(), width: 300))
        #expect(textView.currentBlocksAndChangeSet().blocks.contains(where: { $0.id == imgID }))

        undoManager.undo()
        #expect(!textView.currentBlocksAndChangeSet().blocks.contains(where: { $0.id == imgID }))

        undoManager.redo()
        #expect(textView.currentBlocksAndChangeSet().blocks.contains(where: { $0.id == imgID }))
    }

    // MARK: - 7. 5000 段落性能压测（指标：< 300 毫秒）

    @Test("8. 构造并打开 5000 段落长笔记耗时小于 300 毫秒，且仅对视口做懒布局")
    func fiveThousandParagraphsOpenUnder300ms() {
        let noteID = UUID()
        let (_, _, textView) = makeHostedEditor(size: NSSize(width: 760, height: 800))

        // 预热字体/样式系统（单次轻载），模拟 App 启动后用户打开长笔记
        textView.load(
            blocks: [Block(noteID: UUID(), sortKey: SortKey.between(nil, nil), content: .paragraph("warmup"))],
            noteID: UUID()
        )

        let clock = ContinuousClock()
        let genStart = clock.now
        let stressBlocks = NoteEditorModule.makeStressTestBlocks(noteID: noteID, count: 5000)
        let genDuration = genStart.duration(to: clock.now)
        let genMs =
            (Double(genDuration.components.seconds) + Double(genDuration.components.attoseconds) / 1e18) * 1000.0

        let metrics = textView.load(blocks: stressBlocks, noteID: noteID, performViewportLayout: true)
        let combinedMs = genMs + metrics.totalOpenMs

        print(
            String(
                format:
                    "[A-02 5000段压测] gen=%.1fms buildAttr=%.1fms applyStorage=%.1fms layoutViewport=%.1fms openTotal=%.1fms combined=%.1fms laidOutFragments=%d textKit2=%@",
                genMs,
                metrics.buildAttributedStringMs,
                metrics.applyTextStorageMs,
                metrics.layoutViewportMs,
                metrics.totalOpenMs,
                combinedMs,
                metrics.laidOutFragmentCount,
                metrics.isTextKit2 ? "true" : "false"
            )
        )

        #expect(metrics.isTextKit2)
        #expect(metrics.blockCount == 5000)
        // 验证视口懒布局生效：5000 段文档仅排版视口附近的少量片段
        #expect(metrics.laidOutFragmentCount > 0)
        #expect(metrics.laidOutFragmentCount < 250)
        // 核心质量指标：打开 5000 段长笔记 < 300 毫秒
        #expect(metrics.totalOpenMs < 300.0)

        // 验证 5000 段中仅修改 1 个待办块时，差分只产出 1 条 upsert，并测量差分耗时
        let targetTodo = stressBlocks.first(where: {
            if case .todo = $0.content { return true }
            return false
        })
        if let targetTodo {
            #expect(textView.toggleTodo(blockID: targetTodo.id))
            let diffStart = clock.now
            let (_, diff) = textView.currentBlocksAndChangeSet()
            let diffDur = diffStart.duration(to: clock.now)
            let diffMs = (Double(diffDur.components.seconds) + Double(diffDur.components.attoseconds) / 1e18) * 1000.0
            print(
                String(
                    format: "[A-02 5000段增量差分] diff=%.1fms upserts=%d deletions=%d", diffMs, diff.upserts.count,
                    diff.deletions.count))
            #expect(diff.upserts.count == 1)
            #expect(diff.deletions.isEmpty)
        }
    }

    @Test("9. 列表回车续行、空列表回车退出、标题回车回正文、行首退格降级为正文")
    func enterAndLeadingBackspaceBlockBehaviors() {
        let noteID = UUID()
        let (_, _, textView) = makeHostedEditor()
        textView.load(
            blocks: [Block(noteID: noteID, sortKey: SortKey.between(nil, nil), content: .paragraph(""))],
            noteID: noteID
        )

        // 标题行尾回车后新行回到普通正文
        textView.insertText("# ", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.insertText("第一章", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.insertNewline(nil)
        #expect(textView.currentParagraphKind == .paragraph)

        // 有序列表回车自动续行并递增编号，空行再回车退出列表
        textView.insertText("1. ", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.insertText("步骤一", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.insertNewline(nil)
        #expect(textView.currentParagraphKind == .numberedItem)
        textView.insertText("步骤二", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.insertNewline(nil)
        #expect(textView.currentParagraphKind == .numberedItem)
        textView.insertNewline(nil)
        #expect(textView.currentParagraphKind == .paragraph)

        // 待办已勾选行尾回车续建未勾选待办；行首退格降级为普通段落
        textView.insertText("[x] ", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.insertText("已完成项", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.insertNewline(nil)
        #expect(textView.currentParagraphKind == .todo(checked: false))
        textView.deleteBackward(nil)
        #expect(textView.currentParagraphKind == .paragraph)

        let (blocks, _) = textView.currentBlocksAndChangeSet()
        #expect(blocks.count == 5)
        #expect(blocks[0].content == .heading(level: 1, text: "第一章"))
        #expect(blocks[1].content == .numberedItem("步骤一"))
        #expect(blocks[2].content == .numberedItem("步骤二"))
        #expect(blocks[3].content == .todo(checked: true, text: "已完成项"))
        #expect(blocks[4].content == .paragraph(""))
    }

    @Test("10. 双向链接点击回调与五笔多步组合态保护")
    func noteLinkCallbackAndWubiMultiStepComposition() {
        let noteID = UUID()
        let linkedNoteID = UUID()
        let (_, _, textView) = makeHostedEditor()

        var openedLinks: [NoteID] = []
        textView.onOpenNoteLink = { openedLinks.append($0) }

        let block = Block(
            noteID: noteID,
            sortKey: SortKey.between(nil, nil),
            content: .paragraph(
                RichText(runs: [
                    TextRun("参见 "),
                    TextRun("目标笔记", marks: [.noteLink(linkedNoteID, blockID: nil)]),
                ])
            )
        )
        textView.load(blocks: [block], noteID: noteID)

        if let url = EditorNoteLinkCodec.url(for: linkedNoteID) {
            textView.clicked(onLink: url, at: 3)
        }
        #expect(openedLinks == [linkedNoteID])

        // 模拟五笔四码组合态（w -> wq -> wqiy -> "你"），期间按退格删码不触发段落降级
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.setCurrentParagraphKind(.bulletItem)
        textView.setMarkedText(
            "w", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 0))
        textView.setMarkedText(
            "wq", selectedRange: NSRange(location: 2, length: 0), replacementRange: textView.markedRange())
        #expect(textView.hasMarkedText())
        textView.deleteBackward(nil)
        #expect(textView.paragraphKind(atUTF16Location: 0) == .bulletItem)
        textView.insertText("你", replacementRange: textView.markedRange())
        #expect(!textView.hasMarkedText())
        #expect(textView.paragraphKind(atUTF16Location: 0) == .bulletItem)
    }

    @Test("11. 5000 段优化前/后对比压测：视口懒布局显著快于全量布局")
    func fiveThousandParagraphsViewportVsFullLayoutComparison() {
        let noteID = UUID()
        let blocks = NoteEditorModule.makeStressTestBlocks(noteID: noteID, count: 5000)

        let (_, _, lazyView) = makeHostedEditor(size: NSSize(width: 760, height: 800))
        let lazyMetrics = lazyView.load(blocks: blocks, noteID: noteID, performViewportLayout: true)

        let (_, _, eagerView) = makeHostedEditor(size: NSSize(width: 760, height: 800))
        let clock = ContinuousClock()
        let eagerStart = clock.now
        _ = eagerView.load(blocks: blocks, noteID: noteID, performViewportLayout: false)
        eagerView.forceFullDocumentLayoutForBenchmark()
        let eagerDur = eagerStart.duration(to: clock.now)
        let eagerMs = (Double(eagerDur.components.seconds) + Double(eagerDur.components.attoseconds) / 1e18) * 1000.0

        print(
            String(
                format: "[A-02 5000段方案对比] 视口懒布局=%.1fms（排版片段=%d） vs 全量布局=%.1fms（加速比=%.1fx）",
                lazyMetrics.totalOpenMs,
                lazyMetrics.laidOutFragmentCount,
                eagerMs,
                eagerMs / max(lazyMetrics.totalOpenMs, 0.1)
            )
        )

        #expect(lazyMetrics.totalOpenMs < 300.0)
        #expect(lazyMetrics.totalOpenMs < eagerMs)
    }

    @Test("12. 浅色与深色模式下渲染所有自定义 Fragment 装饰与图片附件无崩溃")
    func lightAndDarkModeRenderingSucceeds() throws {
        let noteID = UUID()
        let imageRef = AttachmentRef(
            sha256: "dark-mode-img", mimeType: "image/png", fileName: "theme.png", byteCount: 1024)
        let keys = SortKey.sequence(count: 8)
        let blocks: [Block] = [
            Block(noteID: noteID, sortKey: keys[0], content: .heading(level: 1, text: "深色模式验证")),
            Block(noteID: noteID, sortKey: keys[1], content: .bulletItem("无序项")),
            Block(noteID: noteID, sortKey: keys[2], content: .numberedItem("有序项")),
            Block(noteID: noteID, sortKey: keys[3], content: .todo(checked: false, text: "未勾选待办")),
            Block(noteID: noteID, sortKey: keys[4], content: .todo(checked: true, text: "已勾选待办")),
            Block(noteID: noteID, sortKey: keys[5], content: .quote("引用内容")),
            Block(noteID: noteID, sortKey: keys[6], content: .divider),
            Block(noteID: noteID, sortKey: keys[7], content: .image(imageRef, width: 320)),
        ]

        let (window, scrollView, textView) = makeHostedEditor(size: NSSize(width: 720, height: 640))
        textView.load(blocks: blocks, noteID: noteID, resolvedImages: [imageRef.sha256: makeSampleImage()])

        for appearanceName in [NSAppearance.Name.aqua, NSAppearance.Name.darkAqua] {
            let appearance = try #require(NSAppearance(named: appearanceName))
            window.appearance = appearance
            scrollView.appearance = appearance
            textView.appearance = appearance
            textView.layoutSubtreeIfNeeded()
            let rep = try #require(textView.bitmapImageRepForCachingDisplay(in: textView.bounds))
            textView.cacheDisplay(in: textView.bounds, to: rep)
            #expect(rep.pixelsWide > 0)
            #expect(rep.pixelsHigh > 0)
        }
    }

    @Test("13. 标题降级为普通正文时，不把标题的基础粗体污染成行内 Mark.bold")
    func headingDowngradeToParagraphDoesNotLeakBoldMark() {
        let noteID = UUID()
        let heading = Block(
            noteID: noteID,
            sortKey: SortKey.between(nil, nil),
            content: .heading(level: 1, text: "纯文本标题")
        )
        let (_, _, textView) = makeHostedEditor()
        textView.load(blocks: [heading], noteID: noteID)

        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.setCurrentParagraphKind(.paragraph)

        let (blocks, _) = textView.currentBlocksAndChangeSet()
        #expect(blocks.count == 1)
        #expect(blocks[0].content == .paragraph(RichText(runs: [TextRun("纯文本标题", marks: [])])))
    }

    @Test("14. 连续本地编辑 S1→S2 后收到滞后回声 S1 不回滚内容也不清空撤销栈，空闲时外部更新 S_ext 正常生效")
    func staleLocalEchoDoesNotRevertNewerEditOrClearUndoStack() throws {
        let noteID = UUID()
        let todo1 = Block(
            noteID: noteID, sortKey: SortKey.between(nil, nil), content: .todo(checked: false, text: "任务一"))
        let todo2 = Block(
            noteID: noteID,
            sortKey: SortKey.between(todo1.sortKey, nil),
            content: .todo(checked: false, text: "任务二")
        )
        let s0 = [todo1, todo2]

        let harness = EditorHostHarnessModel(noteID: noteID, blocks: s0)
        let controller = NoteEditorController()
        var emittedSnapshots: [[Block]] = []

        let hosting = NSHostingView(
            rootView: EditorHostHarnessView(
                model: harness,
                controller: controller,
                onConfirmedChange: { _, _, snapshot in
                    emittedSnapshots.append(snapshot)
                }
            )
        )
        hosting.frame = NSRect(x: 0, y: 0, width: 720, height: 500)
        let window = NSWindow(
            contentRect: hosting.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()

        func findBlockTextView(in view: NSView) -> BlockTextView? {
            if let tv = view as? BlockTextView { return tv }
            for sub in view.subviews {
                if let found = findBlockTextView(in: sub) { return found }
            }
            return nil
        }

        let textView = try #require(findBlockTextView(in: hosting))
        let undoManager = try #require(textView.undoManager)

        // 连续两次同步触发已确认变更：S1（勾选任务一）→ S2（再勾选任务二），均尚未收到仓库回声
        #expect(textView.toggleTodo(blockID: todo1.id))
        #expect(textView.toggleTodo(blockID: todo2.id))
        #expect(emittedSnapshots.count == 2)
        let s1 = emittedSnapshots[0]
        let s2 = emittedSnapshots[1]
        #expect(undoManager.canUndo)

        // 模拟仓库滞后回推第 1 次写库回声 S1：绝不能把编辑器回滚到 S1，也不能清空撤销栈
        harness.blocks = s1
        hosting.layoutSubtreeIfNeeded()
        let (afterS1Echo, _) = textView.currentBlocksAndChangeSet()
        #expect(afterS1Echo.map(\.content) == s2.map(\.content))
        #expect(undoManager.canUndo)

        // 模拟第 2 次写库回声 S2 到达：基线同步完成，差异归零，撤销栈仍完整保留
        harness.blocks = s2
        hosting.layoutSubtreeIfNeeded()
        let (afterS2Echo, diffAfterS2) = textView.currentBlocksAndChangeSet()
        #expect(afterS2Echo.map(\.content) == s2.map(\.content))
        #expect(diffAfterS2.isEmpty)
        #expect(undoManager.canUndo)

        // 在 300ms 防抖窗口内存在未冲刷本地打字时，收到旧快照 S1 同样不得覆盖本地输入
        window.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        textView.insertText("补充", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(textView.string.hasSuffix("补充"))
        harness.blocks = s1
        hosting.layoutSubtreeIfNeeded()
        #expect(textView.string.hasSuffix("补充"))

        // 冲刷并让最新快照 S3 回声落地，编辑器回到空闲已同步态
        textView.flushPendingConfirmedChange()
        let s3 = try #require(emittedSnapshots.last)
        harness.blocks = s3
        hosting.layoutSubtreeIfNeeded()

        // 空闲态下收到真正来自远端/外部的新快照 S_ext，应正常更新编辑器内容
        let sExt = [
            Block(noteID: noteID, sortKey: SortKey.between(nil, nil), content: .paragraph("来自同步的外部更新"))
        ]
        harness.blocks = sExt
        hosting.layoutSubtreeIfNeeded()
        #expect(textView.string == "来自同步的外部更新")
    }
}
