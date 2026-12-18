import Foundation
import NoteCore
import NoteStore
import PencilKit
import Testing

@testable import NotesApp

/// 测试用的仓库：可以让改标题、改正文失败（模拟磁盘满、文件被锁），也可以让改正文变慢。
/// 新建笔记和笔记本照常成功。
private actor TestRepository: NoteRepository {
    private let base = InMemoryRepository()
    private let failsWrites: Bool
    private let applyDelay: Duration
    private struct WriteFailed: Error {}

    init(failsWrites: Bool = false, applyDelay: Duration = .zero) {
        self.failsWrites = failsWrites
        self.applyDelay = applyDelay
    }

    func notebooks() async throws -> [Notebook] { try await base.notebooks() }
    func notes(in query: NoteQuery) async throws -> [Note] { try await base.notes(in: query) }
    func note(_ id: NoteID) async throws -> Note? { try await base.note(id) }
    func blocks(of note: NoteID) async throws -> [Block] { try await base.blocks(of: note) }
    func backlinks(to note: NoteID) async throws -> [LinkHit] { try await base.backlinks(to: note) }
    func listItems(in query: NoteQuery, offset: Int, limit: Int?) async throws -> [NoteListItem] {
        try await base.listItems(in: query, offset: offset, limit: limit)
    }
    func noteCounts() async throws -> NoteCounts { try await base.noteCounts() }
    func save(_ notebook: Notebook) async throws { try await base.save(notebook) }
    func create(_ note: Note, blocks: [Block]) async throws { try await base.create(note, blocks: blocks) }
    func update(_ note: Note) async throws {
        if failsWrites { throw WriteFailed() }
        try await base.update(note)
    }
    func apply(_ changes: BlockChangeSet, to note: NoteID) async throws {
        try await Task.sleep(for: applyDelay)
        if failsWrites { throw WriteFailed() }
        try await base.apply(changes, to: note)
    }
    func moveToTrash(_ id: NoteID) async throws { try await base.moveToTrash(id) }
    func restore(_ id: NoteID) async throws { try await base.restore(id) }
    func deletePermanently(_ id: NoteID) async throws { try await base.deletePermanently(id) }
    nonisolated func observeNotes(_ query: NoteQuery) -> AsyncStream<[Note]> { base.observeNotes(query) }
    nonisolated func observeBlocks(of note: NoteID) -> AsyncStream<[Block]> { base.observeBlocks(of: note) }
    nonisolated func observeListItems(_ query: NoteQuery) -> AsyncStream<[NoteListItem]> {
        base.observeListItems(query)
    }
    nonisolated func observeNoteCounts() -> AsyncStream<NoteCounts> { base.observeNoteCounts() }
}

private func makeDependencies(_ repository: any NoteRepository) -> AppDependencies {
    AppDependencies(
        repository: repository, search: InMemorySearchService(repository: repository),
        attachments: InMemoryAttachmentStore(), ink: InMemoryInkStore())
}

@Suite("默认笔记本")
@MainActor
struct DefaultNotebookTests {
    @Test("侧栏最上面的顶层笔记本是默认笔记本，子笔记本不算")
    func picksFirstTopLevelNotebook() async throws {
        let repo = InMemoryRepository()
        let parent = Notebook(name: "工作", sortKey: "M")
        let child = Notebook(parentID: parent.id, name: "排在最前的子笔记本", sortKey: "A")
        let later = Notebook(name: "生活", sortKey: "T")
        for notebook in [later, child, parent] { try await repo.save(notebook) }

        #expect(DefaultNotebook.pick(from: try await repo.notebooks())?.id == parent.id)
        let resolved = try await DefaultNotebook.resolve(in: repo)
        #expect(resolved.id == parent.id && !resolved.created)
        #expect(try await repo.notebooks().count == 3)
    }

    @Test("一个顶层笔记本都没有时新建收件箱；同时解析多次也只建一个")
    func createsSingleInboxWhenEmpty() async throws {
        let repo = InMemoryRepository()
        // 8 个任务先全部建好再一起跑，都会在收件箱建好之前开始解析
        let tasks = (0..<8).map { _ in Task { try await DefaultNotebook.resolve(in: repo).id } }
        var results: Set<NotebookID> = []
        for task in tasks { results.insert(try await task.value) }
        let notebooks = try await repo.notebooks()
        #expect(notebooks.count == 1)
        #expect(notebooks.first?.name == DefaultNotebook.inboxName && notebooks.first?.parentID == nil)
        #expect(results == [notebooks[0].id])
    }

    @Test("没选笔记本时新建的笔记进默认笔记本；连按两次新建只建一个收件箱")
    func createNoteUsesDefaultNotebook() async throws {
        let repo = InMemoryRepository()
        let deps = AppDependencies(
            repository: repo, search: InMemorySearchService(repository: repo),
            attachments: InMemoryAttachmentStore(), ink: InMemoryInkStore())
        let model = AppShellModel(dependencies: deps)
        async let first: Void = model.createNote(kind: .document)
        async let second: Void = model.createNote(kind: .handwriting)
        _ = await (first, second)

        let notebooks = try await repo.notebooks()
        #expect(notebooks.map(\.name) == [DefaultNotebook.inboxName])
        let notes = try await repo.notes(in: NoteQuery())
        #expect(notes.count == 2 && notes.allSatisfy { $0.notebookID == notebooks[0].id })
        #expect(model.notebooks.map(\.id) == [notebooks[0].id])
        #expect(model.errorMessage == nil)
    }
}

@Suite("真实存储与退出存盘")
@MainActor
struct RealStorageTests {
    private func withLibraryDirectory(_ run: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(component: "C09-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try await run(directory)
    }

    @Test("防抖中的标题、排队的正文和手写在退出前全部写完，重开笔记库后都还在")
    func flushPersistsEverythingAcrossReopen() async throws {
        try await withLibraryDirectory { directory in
            let drawingID = UUID()
            var noteID: NoteID?
            do {
                let library = try AppDependencies.openLibrary(at: directory)
                // 防抖设得很长：不冲刷就一定还没写
                let model = AppShellModel(dependencies: .live(library), titleDebounceDuration: .seconds(60))
                await model.createNote(kind: .document)
                let id = try #require(model.selectedNoteID)
                noteID = id
                model.editTitle(of: id, to: "退出前改的标题")
                let block = Block(noteID: id, sortKey: SortKey.between(nil, nil), content: .paragraph("正文"))
                model.applyBlockChanges(BlockChangeSet(upserts: [block]), to: id)
                model.inkLibrary.save(PKDrawing(), for: drawingID)
                await model.togglePin(id)

                #expect(await model.flushPendingWrites().isEmpty)
                #expect(model.pendingTitleDrafts.isEmpty)
            }
            let reopened = try AppDependencies.openLibrary(at: directory)
            let id = try #require(noteID)
            let note = try #require(try await reopened.repository.note(id))
            #expect(note.title == "退出前改的标题")
            #expect(note.isPinned)
            #expect(try await reopened.repository.blocks(of: id).contains { $0.content == .paragraph("正文") })
            #expect(try await reopened.repository.notebooks().map(\.name) == [DefaultNotebook.inboxName])
            #expect(!(try await reopened.ink.load(drawingID)).isEmpty)
        }
    }

    @Test("写失败时退出前报告没存上的修改，草稿留着")
    func flushReportsFailedWrites() async throws {
        let model = AppShellModel(
            dependencies: makeDependencies(TestRepository(failsWrites: true)), titleDebounceDuration: .seconds(60))
        await model.createNote(kind: .document)
        let id = try #require(model.selectedNoteID)
        model.editTitle(of: id, to: "存不上的标题")

        #expect(await model.flushPendingWrites() == ["笔记的修改"])
        #expect(model.pendingTitleDrafts[id] == "存不上的标题")
    }

    @Test("没有要写的东西时退出前什么都不报")
    func flushWithNothingPending() async throws {
        let repo = InMemoryRepository()
        let deps = AppDependencies(
            repository: repo, search: InMemorySearchService(repository: repo),
            attachments: InMemoryAttachmentStore(), ink: InMemoryInkStore())
        let model = AppShellModel(dependencies: deps)
        #expect(await model.flushPendingWrites().isEmpty)
    }
}

@Suite("关窗口和退出时没存上的修改")
@MainActor
struct ShellModelRegistryTests {
    private func makeFailingModel() -> AppShellModel {
        AppShellModel(
            dependencies: makeDependencies(TestRepository(failsWrites: true)), titleDebounceDuration: .seconds(60))
    }

    private func paragraphChange(in noteID: NoteID) -> BlockChangeSet {
        BlockChangeSet(upserts: [Block(noteID: noteID, sortKey: SortKey.between(nil, nil), content: .paragraph("正文"))])
    }

    @Test("关窗口时正文写失败，之后退出时报出来")
    func failureWhileClosingIsReportedOnQuit() async throws {
        let registry = ShellModelRegistry()
        let model = makeFailingModel()
        registry.register(model)
        await model.createNote(kind: .document)
        let id = try #require(model.selectedNoteID)
        model.applyBlockChanges(paragraphChange(in: id), to: id)

        // 关窗口那次冲刷已经把失败计过数了，退出时不能因此漏报
        await registry.windowClosed(model).value
        let result = await registry.flushAll(timeout: .seconds(10))
        #expect(result.unsavedInClosedWindows == ["关掉的窗口里\(AppShellModel.unsavedNoteChanges)"])
        #expect(result.unsavedInOpenWindows.isEmpty && !result.timedOut && !result.isClean)
    }

    @Test("关窗口冲刷完之后才排进来的写入，失败了退出时也报出来")
    func lateFailureAfterClosingIsReportedOnQuit() async throws {
        let registry = ShellModelRegistry()
        let model = makeFailingModel()
        registry.register(model)
        await model.createNote(kind: .document)
        let id = try #require(model.selectedNoteID)
        await registry.windowClosed(model).value

        // 比如窗口拆掉时编辑器冲刷防抖，排在了关窗口那次冲刷之后
        model.applyBlockChanges(paragraphChange(in: id), to: id)
        await model.waitForPendingMutations(of: id)
        let result = await registry.flushAll(timeout: .seconds(10))
        #expect(result.unsavedInClosedWindows == ["关掉的窗口里\(AppShellModel.unsavedNoteChanges)"])
    }

    @Test("写入任务自己持有模型：排完正文后谁都不再持有模型，正文照样写进去")
    func queuedWriteSurvivesModelRelease() async throws {
        let repo = TestRepository(applyDelay: .milliseconds(100))
        weak var released: AppShellModel?
        let noteID: NoteID
        do {
            let model = AppShellModel(dependencies: makeDependencies(repo))
            released = model
            await model.createNote(kind: .document)
            noteID = try #require(model.selectedNoteID)
            model.applyBlockChanges(paragraphChange(in: noteID), to: noteID)
        }
        // 窗口关掉后 SwiftUI 和登记处都放掉了模型，只剩排队的写入任务持有它
        #expect(released != nil)
        for _ in 0..<300 where released != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(released == nil)
        #expect(try await repo.blocks(of: noteID).contains { $0.content == .paragraph("正文") })
    }

    @Test("关窗口冲刷完之后才到的写入，退出时也等它写完")
    func quitWaitsForLateWriteOfClosedWindow() async throws {
        let repo = TestRepository(applyDelay: .milliseconds(300))
        let registry = ShellModelRegistry()
        let noteID: NoteID
        do {
            let model = AppShellModel(dependencies: makeDependencies(repo))
            registry.register(model)
            await model.createNote(kind: .document)
            noteID = try #require(model.selectedNoteID)
            await registry.windowClosed(model).value
            // 比如窗口拆掉时编辑器冲刷防抖，排在了关窗口那次冲刷之后；之后谁都不再持有模型
            model.applyBlockChanges(paragraphChange(in: noteID), to: noteID)
        }
        #expect(await registry.flushAll(timeout: .seconds(10)).isClean)
        #expect(try await repo.blocks(of: noteID).contains { $0.content == .paragraph("正文") })
    }

    @Test("开着的窗口退出时写失败报在开着的窗口里；之前已经提示过的失败不再报")
    func openWindowFailuresDuringQuitOnly() async throws {
        let registry = ShellModelRegistry()
        let model = makeFailingModel()
        registry.register(model)
        await model.createNote(kind: .document)
        let id = try #require(model.selectedNoteID)
        model.applyBlockChanges(paragraphChange(in: id), to: id)
        await model.waitForPendingMutations(of: id)
        // 正文是后台保存：失败时编辑区顶上显示横幅，不弹窗
        #expect(model.saveFailure?.bodyFailed == true)
        #expect(model.saveFailure?.bodyNotes.map(\.id) == [id], "横幅记着是哪篇没存上")
        #expect(model.errorMessage == nil)

        #expect(await registry.flushAll(timeout: .seconds(10)).isClean)
        model.editTitle(of: id, to: "存不上的标题")
        let result = await registry.flushAll(timeout: .seconds(10))
        #expect(result.unsavedInOpenWindows == [AppShellModel.unsavedNoteChanges])
        #expect(result.unsavedInClosedWindows.isEmpty)
    }

    @Test("关掉的窗口都写完了就不再持有它的模型")
    func closedModelIsReleasedAfterWritesFinish() async throws {
        let registry = ShellModelRegistry()
        weak var released: AppShellModel?
        do {
            let model = AppShellModel(dependencies: makeDependencies(InMemoryRepository()))
            released = model
            registry.register(model)
            await model.createNote(kind: .document)
            await registry.windowClosed(model).value
        }
        #expect(released == nil)
        #expect(await registry.flushAll(timeout: .seconds(10)).isClean)
    }

    @Test("退出确认只写确实成立的话")
    func quitConfirmationText() {
        let open = AppDelegate.quitConfirmationText(
            for: QuitFlushResult(unsavedInOpenWindows: [AppShellModel.unsavedNoteChanges]))
        #expect(open.title == "有修改没能存进笔记库")
        #expect(open.message.contains("窗口里还看得到"))

        let closed = AppDelegate.quitConfirmationText(
            for: QuitFlushResult(unsavedInClosedWindows: ["关掉的窗口里\(AppShellModel.unsavedNoteChanges)"]))
        #expect(closed.message == "关掉的窗口里笔记的修改没能存进笔记库。")

        let slow = AppDelegate.quitConfirmationText(for: QuitFlushResult(timedOut: true))
        #expect(slow.title == "还有修改没写完")
        #expect(slow.message.contains("后台接着写") && !slow.message.contains("没能存进"))
    }
}
