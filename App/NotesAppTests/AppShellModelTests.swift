import AppKit
import Foundation
import NoteCore
import NoteEditor
import SwiftUI
import Testing

@testable import NotesApp

// MARK: - 确定性异步测试桩

private actor AsyncGate {
    private var reached = false
    private var opened = false
    private var reachedWaiters: [CheckedContinuation<Void, Never>] = []
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        reached = true
        for waiter in reachedWaiters { waiter.resume() }
        reachedWaiters.removeAll()
        if !opened {
            await withCheckedContinuation { openWaiters.append($0) }
        }
    }

    func waitUntilEntered() async {
        if !reached {
            await withCheckedContinuation { reachedWaiters.append($0) }
        }
    }

    func open() {
        opened = true
        for waiter in openWaiters { waiter.resume() }
        openWaiters.removeAll()
    }
}

private actor ControlledRepository: NoteRepository {
    private let base: InMemoryRepository
    private var blockStreamGates: [NoteID: AsyncGate] = [:]
    private var backlinkGates: [NoteID: AsyncGate] = [:]
    private var updateGate: AsyncGate?
    private var nextUpdateError: Error?

    init(base: InMemoryRepository) {
        self.base = base
    }

    func gateBlocks(of noteID: NoteID, gate: AsyncGate) {
        blockStreamGates[noteID] = gate
    }

    func gateBacklinks(to noteID: NoteID, gate: AsyncGate) {
        backlinkGates[noteID] = gate
    }

    func gateNextUpdate(_ gate: AsyncGate?) {
        updateGate = gate
    }

    func failNextUpdate(with error: Error) {
        nextUpdateError = error
    }

    func notebooks() async throws -> [Notebook] { try await base.notebooks() }
    func notes(in query: NoteQuery) async throws -> [Note] { try await base.notes(in: query) }
    func note(_ id: NoteID) async throws -> Note? { try await base.note(id) }
    func blocks(of note: NoteID) async throws -> [Block] { try await base.blocks(of: note) }

    func backlinks(to note: NoteID) async throws -> [LinkHit] {
        if let gate = backlinkGates[note] {
            await gate.enterAndWait()
        }
        return try await base.backlinks(to: note)
    }

    func listItems(in query: NoteQuery, offset: Int, limit: Int?) async throws -> [NoteListItem] {
        try await base.listItems(in: query, offset: offset, limit: limit)
    }

    func noteCounts() async throws -> NoteCounts { try await base.noteCounts() }

    func save(_ notebook: Notebook) async throws { try await base.save(notebook) }
    func create(_ note: Note, blocks: [Block]) async throws { try await base.create(note, blocks: blocks) }

    func update(_ note: Note) async throws {
        if let gate = updateGate {
            updateGate = nil
            await gate.enterAndWait()
        }
        if let error = nextUpdateError {
            nextUpdateError = nil
            throw error
        }
        try await base.update(note)
    }

    func apply(_ changes: BlockChangeSet, to note: NoteID) async throws {
        try await base.apply(changes, to: note)
    }

    func moveToTrash(_ id: NoteID) async throws { try await base.moveToTrash(id) }
    func restore(_ id: NoteID) async throws { try await base.restore(id) }
    func deletePermanently(_ id: NoteID) async throws { try await base.deletePermanently(id) }

    nonisolated func observeNotes(_ query: NoteQuery) -> AsyncStream<[Note]> {
        base.observeNotes(query)
    }

    nonisolated func observeListItems(_ query: NoteQuery) -> AsyncStream<[NoteListItem]> {
        base.observeListItems(query)
    }

    nonisolated func observeNoteCounts() -> AsyncStream<NoteCounts> {
        base.observeNoteCounts()
    }

    nonisolated func observeBlocks(of note: NoteID) -> AsyncStream<[Block]> {
        let baseStream = base.observeBlocks(of: note)
        return AsyncStream { continuation in
            let task = Task {
                if let gate = await self.blockStreamGate(for: note) {
                    await gate.enterAndWait()
                }
                for await blocks in baseStream {
                    continuation.yield(blocks)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func blockStreamGate(for note: NoteID) -> AsyncGate? {
        blockStreamGates[note]
    }
}

private actor ControlledSearchService: SearchService {
    private let base: InMemorySearchService
    private var gates: [String: AsyncGate] = [:]
    private var errors: [String: Error] = [:]
    /// 收到过的查询词，按顺序
    private(set) var queries: [String] = []

    init(repository: any NoteRepository) {
        self.base = InMemorySearchService(repository: repository)
    }

    func gate(query: String, with gate: AsyncGate, error: Error? = nil) {
        gates[query] = gate
        errors[query] = error
    }

    func search(_ query: SearchQuery) async throws -> [SearchHit] {
        queries.append(query.text)
        if let gate = gates[query.text] {
            await gate.enterAndWait()
        }
        if let error = errors[query.text] {
            throw error
        }
        return try await base.search(query)
    }
}

private struct DummySearchError: Error {}
private struct DummyUpdateError: Error {}

// MARK: - 回归测试

@Suite("AppShellModel 审阅回归测试")
@MainActor
struct AppShellModelTests {
    private func makeFixture() async throws -> (
        repo: InMemoryRepository,
        controlled: ControlledRepository,
        search: ControlledSearchService,
        model: AppShellModel,
        noteA: Note,
        noteB: Note,
        todoA: Block
    ) {
        let repo = InMemoryRepository()
        let notebook = Notebook(name: "测试笔记本", sortKey: SortKey.between(nil, nil))
        try await repo.save(notebook)

        let noteA = Note(notebookID: notebook.id, title: "笔记甲", isPinned: false)
        let noteB = Note(notebookID: notebook.id, title: "笔记乙", isPinned: false)
        let todoA = Block(
            noteID: noteA.id,
            sortKey: SortKey.between(nil, nil),
            content: .todo(checked: false, text: "甲的待办")
        )
        let linkFromBToA = Block(
            noteID: noteB.id,
            sortKey: SortKey.between(nil, nil),
            content: .paragraph(
                RichText(runs: [
                    TextRun("引用 "),
                    TextRun("笔记甲", marks: [.noteLink(noteA.id, blockID: nil)]),
                ]))
        )
        try await repo.create(noteA, blocks: [todoA])
        try await repo.create(noteB, blocks: [linkFromBToA])

        let controlled = ControlledRepository(base: repo)
        let search = ControlledSearchService(repository: controlled)
        let deps = AppDependencies(
            repository: controlled,
            search: search,
            attachments: InMemoryAttachmentStore(),
            ink: InMemoryInkStore()
        )
        let model = AppShellModel(dependencies: deps, titleDebounceDuration: .milliseconds(300))
        model.selectedNoteID = noteA.id
        return (repo, controlled, search, model, noteA, noteB, todoA)
    }

    @Test("1. 中文选词上屏后在防抖窗口内立即切换再返回，标题保留且落库")
    func quickSwitchAfterChineseCommitPreservesTitle() async throws {
        let (repo, _, _, model, noteA, noteB, _) = try await makeFixture()

        // 用真实 AppKit NSWindow + NSTextField + Field Editor 模拟中文输入法组合态与选词上屏
        let field = NSTextField(string: noteA.title)
        let coordinator = TitleTextField.Coordinator(
            noteID: noteA.id,
            onConfirmedChange: { noteID, text in model.editTitle(of: noteID, to: text) },
            onCommit: { noteID, text in Task { await model.commitTitle(of: noteID, to: text) } }
        )
        field.delegate = coordinator

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 80),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)

        let editor = try #require(field.currentEditor() as? NSTextView)

        // 拼音/五笔/手写组合态期间（hasMarkedText == true）：不写入草稿、不截断回车
        editor.setMarkedText(
            "zhongwen",
            selectedRange: NSRange(location: 8, length: 0),
            replacementRange: NSRange(location: 0, length: editor.string.utf16.count)
        )
        #expect(editor.hasMarkedText())
        #expect(
            coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))) == false
        )
        #expect(model.pendingTitleDrafts[noteA.id] == nil)
        #expect(try await repo.note(noteA.id)?.title == "笔记甲")

        // 中文选词上屏（insertText 结束组合态），不按回车，在 300ms 内立即切到乙再切回甲
        editor.insertText("中文标题", replacementRange: editor.markedRange())
        #expect(!editor.hasMarkedText())
        #expect(field.stringValue == "中文标题")
        #expect(model.pendingTitleDrafts[noteA.id] == "中文标题")

        model.selectedNoteID = noteB.id
        model.selectedNoteID = noteA.id

        // 切回甲时立刻显示新标题，等待异步落库后仓库也保留新标题
        #expect(model.displayTitle(for: noteA) == "中文标题")
        await model.waitForPendingMutations(of: noteA.id)
        #expect(try await repo.note(noteA.id)?.title == "中文标题")
    }

    @Test("2. 延迟改名与置顶按序合并到最新状态，两者都保留")
    func delayedRenameAndPinBothPreserved() async throws {
        let (repo, controlled, _, model, noteA, _, _) = try await makeFixture()

        // 阻塞第一次 update，制造改名与置顶并发重叠
        let updateGate = AsyncGate()
        await controlled.gateNextUpdate(updateGate)

        model.editTitle(of: noteA.id, to: "改名后标题")
        let pinTask = Task { await model.togglePin(noteA.id) }
        await updateGate.waitUntilEntered()

        // 在置顶写入尚未完成时触发标题立即提交
        model.scheduleCommitPendingTitle(for: noteA.id)
        await updateGate.open()
        await pinTask.value
        await model.waitForPendingMutations(of: noteA.id)

        let saved = try await repo.note(noteA.id)
        #expect(saved?.title == "改名后标题")
        #expect(saved?.isPinned == true)
    }

    @Test("3. 切换笔记时延迟首批数据：不能勾改旧笔记待办，迟到的旧反向链接不覆盖新笔记")
    func switchingNoteBlocksStaleTodoAndBacklinks() async throws {
        let (repo, controlled, _, model, noteA, noteB, todoA) = try await makeFixture()

        // 先加载甲的详情与反向链接
        let detailATask = Task { await model.observeSelectedNoteDetail() }
        while model.selectedBlocks.isEmpty || model.selectedBacklinks.isEmpty { await Task.yield() }
        #expect(model.selectedBlocks.map(\.id) == [todoA.id])
        #expect(model.selectedBacklinks.count == 1)
        detailATask.cancel()

        // 阻塞乙的首批块推送，同时让甲的一次反向链接读取迟到
        let blockBGate = AsyncGate()
        let lateBacklinkAGate = AsyncGate()
        await controlled.gateBlocks(of: noteB.id, gate: blockBGate)
        await controlled.gateBacklinks(to: noteA.id, gate: lateBacklinkAGate)

        let lateBacklinkTask = Task { await model.refreshBacklinks(for: noteA.id) }
        await lateBacklinkAGate.waitUntilEntered()

        // 切到乙，启动乙的订阅（首批数据仍未到达）
        model.selectedNoteID = noteB.id
        let detailBTask = Task { await model.observeSelectedNoteDetail() }
        await blockBGate.waitUntilEntered()

        // 此时不应展示甲的块，也不应允许勾改甲的待办
        #expect(model.isLoadingSelectedDetail)
        #expect(model.selectedBlocks.isEmpty)
        await model.toggleTodo(todoA)

        let blocksOfA = try await repo.blocks(of: noteA.id)
        if case .todo(let checked, _) = blocksOfA.first?.content {
            #expect(checked == false)
        } else {
            Issue.record("未找到甲的待办块")
        }

        // 放行迟到的甲反向链接，不能覆盖乙的反向链接
        await lateBacklinkAGate.open()
        await lateBacklinkTask.value
        #expect(model.selectedBacklinks.isEmpty)

        // 放行乙的首批数据后正常展示乙的块
        await blockBGate.open()
        while model.isLoadingSelectedDetail { await Task.yield() }
        #expect(model.selectedBlocks.allSatisfy { $0.noteID == noteB.id })
        detailBTask.cancel()
    }

    @Test("4. 搜索乱序返回时，已取消的旧查询不覆盖新结果、选中项或错误提示")
    func cancelledSearchCannotOverwriteNewerResults() async throws {
        let (_, _, search, model, noteA, noteB, _) = try await makeFixture()

        let gateA = AsyncGate()
        await search.gate(query: "笔记甲", with: gateA)

        model.searchText = "笔记甲"
        let taskA = Task { await model.observeCurrentList() }
        await gateA.waitUntilEntered()

        // 切换查询为“笔记乙”，取消旧查询并让“乙”先完成
        model.searchText = "笔记乙"
        taskA.cancel()
        let taskB = Task { await model.observeCurrentList() }
        while model.notes.map(\.id) != [noteB.id] { await Task.yield() }
        #expect(model.selectedNoteID == noteB.id)

        // 放行已取消的“笔记甲”，不得覆盖列表、摘要和选中项
        await gateA.open()
        await taskA.value
        #expect(model.notes.map(\.id) == [noteB.id])
        #expect(model.selectedNoteID == noteB.id)
        #expect(model.searchSnippets[noteA.id] == nil)
        #expect(model.errorMessage == nil)

        // 验证已取消的失败查询也不会污染错误提示
        let gateErr = AsyncGate()
        await search.gate(query: "出错查询", with: gateErr, error: DummySearchError())
        model.searchText = "出错查询"
        let taskErr = Task { await model.observeCurrentList() }
        await gateErr.waitUntilEntered()

        model.searchText = "笔记乙"
        taskErr.cancel()
        let taskB2 = Task { await model.observeCurrentList() }
        while model.notes.map(\.id) != [noteB.id] { await Task.yield() }

        await gateErr.open()
        await taskErr.value
        #expect(model.errorMessage == nil)
        #expect(model.notes.map(\.id) == [noteB.id])

        taskB.cancel()
        taskB2.cancel()
    }

    /// 等到条件成立或者超时，返回最后条件是不是成立
    private func eventually(within timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    @Test("4b. 搜索词不变、只切换范围时直接搜，不等防抖（防抖期间列表会是上一个范围的结果）")
    func switchingScopeWithSameSearchTextSkipsDebounce() async throws {
        let (repo, _, search, model, noteA, _, _) = try await makeFixture()
        model.searchDebounce = .zero
        // 只有甲的正文里有（乙的正文里有指向甲的链接，搜“笔记甲”会把乙也搜出来）
        model.searchText = "甲的待办"
        let allTask = Task { await model.observeCurrentList() }
        #expect(await eventually { model.notes.map(\.id) == [noteA.id] })
        try await repo.moveToTrash(noteA.id)
        #expect(await eventually { model.notes.isEmpty })

        // 防抖设得很长：切范围要是也等防抖，一分钟内都出不了结果
        model.searchDebounce = .seconds(60)
        allTask.cancel()
        model.selection = .trash
        let trashTask = Task { await model.observeCurrentList() }
        #expect(await eventually(within: .seconds(2)) { model.notes.map(\.id) == [noteA.id] }, "切到废纸篓后马上出结果")
        #expect(await search.queries.last == "甲的待办")

        // 改搜索词照样要等防抖
        trashTask.cancel()
        model.searchText = "笔记"
        let typingTask = Task { await model.observeCurrentList() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await search.queries.last == "甲的待办", "搜索词改了要先等防抖")
        typingTask.cancel()
    }

    @Test("4c. 连续打字时只搜最后一次")
    func typingQuicklyOnlySearchesTheLastText() async throws {
        let (_, _, search, model, _, noteB, _) = try await makeFixture()
        model.searchDebounce = .milliseconds(300)
        var task: Task<Void, Never>?
        for text in ["笔", "笔记", "笔记乙"] {
            task?.cancel()
            model.searchText = text
            task = Task { await model.observeCurrentList() }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await eventually { model.notes.map(\.id) == [noteB.id] })
        #expect(await search.queries == ["笔记乙"])
        task?.cancel()
    }

    @Test("5. 同段落内多个笔记链接各自绑定独立跳转目标")
    func multipleNoteLinksInSameParagraphHaveDistinctTargets() {
        let idA = UUID()
        let idB = UUID()
        let richText = RichText(runs: [
            TextRun("同时参考 "),
            TextRun("笔记甲", marks: [.noteLink(idA, blockID: nil)]),
            TextRun(" 与 "),
            TextRun("笔记乙", marks: [.noteLink(idB, blockID: nil)]),
        ])

        let attributed = RichTextRenderer.attributed(richText)
        let linkedIDs = attributed.runs.compactMap { run -> NoteID? in
            guard let url = run.link else { return nil }
            return NoteLinkURL.noteID(from: url)
        }
        #expect(linkedIDs == [idA, idB])
    }

    @Test("6. 重复排队的旧标题保存任务不会把最终稿回写成第一稿")
    func repeatedQueuedTitleSavesNeverRevertFinalDraft() async throws {
        let (repo, controlled, _, model, noteA, noteB, _) = try await makeFixture()

        let updateGate = AsyncGate()
        await controlled.gateNextUpdate(updateGate)

        let pinTask = Task { await model.togglePin(noteA.id) }
        await updateGate.waitUntilEntered()

        // 阻塞置顶期间输入第一稿并多次切离切回，再输入最终稿
        model.editTitle(of: noteA.id, to: "第一稿")
        model.selectedNoteID = noteB.id
        model.selectedNoteID = noteA.id
        model.selectedNoteID = noteB.id
        model.selectedNoteID = noteA.id
        model.editTitle(of: noteA.id, to: "最终稿")

        // 放行置顶，等待防抖与整条队列彻底排空后回读仓库
        await updateGate.open()
        await pinTask.value
        await model.waitForPendingMutations(of: noteA.id)

        let saved = try await repo.note(noteA.id)
        #expect(saved?.title == "最终稿")
        #expect(saved?.isPinned == true)
        #expect(model.pendingTitleDrafts[noteA.id] == nil)
    }

    @Test("7. 标题保存失败时中止移入废纸篓并保留草稿；外部移入后恢复仍保留并落库草稿")
    func failedTitleSaveBeforeMoveToTrashAbortsAndPreservesDraft() async throws {
        let (repo, controlled, _, model, noteA, noteB, _) = try await makeFixture()

        // 场景 A：一次性 update 失败时，移入废纸篓应中止且保留已确认草稿
        model.editTitle(of: noteA.id, to: "已确认的新标题")
        await controlled.failNextUpdate(with: DummyUpdateError())
        await model.moveToTrash(noteA.id)

        #expect(model.errorMessage != nil)
        #expect(try await repo.note(noteA.id)?.isTrashed == false)
        #expect(model.pendingTitleDrafts[noteA.id] == "已确认的新标题")
        #expect(model.displayTitle(for: noteA) == "已确认的新标题")

        // 切走重试保存成功后，新标题正常落库
        model.selectedNoteID = noteB.id
        await model.waitForPendingMutations(of: noteA.id)
        #expect(try await repo.note(noteA.id)?.title == "已确认的新标题")

        // 场景 B：若笔记在存在未落库草稿时被移入废纸篓，切走不清空草稿，恢复后自动落库
        model.selectedNoteID = noteA.id
        model.editTitle(of: noteA.id, to: "恢复后仍保留的新标题")
        try await repo.moveToTrash(noteA.id)
        model.selectedNoteID = noteB.id
        await model.waitForPendingMutations(of: noteA.id)
        #expect(model.pendingTitleDrafts[noteA.id] == "恢复后仍保留的新标题")

        await model.restore(noteA.id)
        await model.waitForPendingMutations(of: noteA.id)
        let restored = try #require(await repo.note(noteA.id))
        #expect(restored.isTrashed == false)
        #expect(restored.title == "恢复后仍保留的新标题")
        #expect(model.displayTitle(for: restored) == "恢复后仍保留的新标题")
        #expect(model.pendingTitleDrafts[noteA.id] == nil)
    }

    @Test("8. 编辑器增量块变更在快速切换笔记后正常落库，并支持创建 5000 段压测笔记")
    func editorBlockChangesPersistAcrossSwitchAndStressNoteCreates5000Blocks() async throws {
        let (repo, _, _, model, noteA, noteB, todoA) = try await makeFixture()

        var updatedTodo = todoA
        updatedTodo.content = .todo(checked: true, text: "已通过 TextKit 2 编辑器更新")
        let newParagraph = Block(
            noteID: noteA.id,
            sortKey: SortKey.between(todoA.sortKey, nil),
            content: .paragraph("新增段落")
        )

        model.applyBlockChanges(BlockChangeSet(upserts: [updatedTodo, newParagraph]), to: noteA.id)
        model.selectedNoteID = noteB.id
        await model.waitForPendingMutations(of: noteA.id)

        let savedBlocks = try await repo.blocks(of: noteA.id)
        #expect(savedBlocks.count == 2)
        #expect(savedBlocks[0].content == .todo(checked: true, text: "已通过 TextKit 2 编辑器更新"))
        #expect(savedBlocks[1].content == .paragraph("新增段落"))

        await model.createStressTestNote(paragraphCount: 5000)
        let stressNoteID = try #require(model.selectedNoteID)
        let stressBlocks = try await repo.blocks(of: stressNoteID)
        #expect(stressBlocks.count == 5000)
    }

    @Test("9. 实机视图树：NoteDetailView 切换笔记、输入、插图、撤销重做、5000 段与深色模式无崩溃")
    func liveDetailViewHierarchySwitchesEditsAndRendersDarkMode() async throws {
        let repo = await InMemoryRepository.withSampleData()
        let deps = AppDependencies(
            repository: repo,
            search: InMemorySearchService(repository: repo),
            attachments: InMemoryAttachmentStore(),
            ink: InMemoryInkStore()
        )
        let model = AppShellModel(dependencies: deps)
        await model.loadNotebooks()
        let allNotes = try await repo.notes(in: NoteQuery(scope: .all))
        let trashed = try await repo.notes(in: NoteQuery(scope: .trash))
        model.allActiveNotes = allNotes
        model.notes = allNotes
        model.trashedNotes = trashed

        let firstDoc = try #require(allNotes.first { $0.kind == .document })
        model.selectedNoteID = firstDoc.id
        let detailTask = Task { await model.observeSelectedNoteDetail() }
        while model.isLoadingSelectedDetail { await Task.yield() }

        let hosting = NSHostingView(rootView: NoteDetailView(model: model))
        hosting.frame = NSRect(x: 0, y: 0, width: 820, height: 680)
        let window = NSWindow(
            contentRect: hosting.frame,
            styleMask: [.titled, .resizable],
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
        #expect(textView.isUsingTextKit2)
        window.makeFirstResponder(textView)

        // 将光标移至文档末尾后回车并输入 Markdown 一级标题，验证落库与撤销/重做
        let endLocation = (textView.string as NSString).length
        textView.setSelectedRange(NSRange(location: endLocation, length: 0))
        textView.insertNewline(nil)
        textView.insertText("# ", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.insertText("实机测试标题", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.flushPendingConfirmedChange()
        await model.waitForPendingMutations(of: firstDoc.id)
        #expect(try await repo.blocks(of: firstDoc.id).contains { $0.content == .heading(level: 1, text: "实机测试标题") })

        textView.undoManager?.undo()
        textView.undoManager?.redo()

        // 切换手写、白板、废纸篓与 5000 段压测笔记，均不越界不崩溃
        for note in allNotes + trashed {
            model.selectedNoteID = note.id
            hosting.layoutSubtreeIfNeeded()
        }

        await model.createStressTestNote(paragraphCount: 5000)
        hosting.layoutSubtreeIfNeeded()

        // 验证浅色与深色模式渲染
        for appearanceName in [NSAppearance.Name.aqua, NSAppearance.Name.darkAqua] {
            let appearance = try #require(NSAppearance(named: appearanceName))
            window.appearance = appearance
            hosting.appearance = appearance
            hosting.layoutSubtreeIfNeeded()
            let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            #expect(rep.pixelsWide > 0)
        }

        detailTask.cancel()
    }
}
