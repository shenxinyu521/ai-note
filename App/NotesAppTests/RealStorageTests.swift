import Foundation
import NoteCore
import NoteStore
import PencilKit
import Testing

@testable import NotesApp

/// 更新时抛错的仓库，模拟“写失败”（磁盘满、文件被锁）。
private actor FailingUpdateRepository: NoteRepository {
    private let base = InMemoryRepository()
    private struct UpdateFailed: Error {}

    func notebooks() async throws -> [Notebook] { try await base.notebooks() }
    func notes(in query: NoteQuery) async throws -> [Note] { try await base.notes(in: query) }
    func note(_ id: NoteID) async throws -> Note? { try await base.note(id) }
    func blocks(of note: NoteID) async throws -> [Block] { try await base.blocks(of: note) }
    func backlinks(to note: NoteID) async throws -> [LinkHit] { try await base.backlinks(to: note) }
    func save(_ notebook: Notebook) async throws { try await base.save(notebook) }
    func create(_ note: Note, blocks: [Block]) async throws { try await base.create(note, blocks: blocks) }
    func update(_ note: Note) async throws { throw UpdateFailed() }
    func apply(_ changes: BlockChangeSet, to note: NoteID) async throws { try await base.apply(changes, to: note) }
    func moveToTrash(_ id: NoteID) async throws { try await base.moveToTrash(id) }
    func restore(_ id: NoteID) async throws { try await base.restore(id) }
    func deletePermanently(_ id: NoteID) async throws { try await base.deletePermanently(id) }
    nonisolated func observeNotes(_ query: NoteQuery) -> AsyncStream<[Note]> { base.observeNotes(query) }
    nonisolated func observeBlocks(of note: NoteID) -> AsyncStream<[Block]> { base.observeBlocks(of: note) }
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
                let library = try NoteLibrary.open(at: directory)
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
            let reopened = try NoteLibrary.open(at: directory)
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
        let repo = FailingUpdateRepository()
        let deps = AppDependencies(
            repository: repo, search: InMemorySearchService(repository: repo),
            attachments: InMemoryAttachmentStore(), ink: InMemoryInkStore())
        let model = AppShellModel(dependencies: deps, titleDebounceDuration: .seconds(60))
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
