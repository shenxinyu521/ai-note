import Foundation
import NoteCore
import NoteCoreTesting
import NoteStore
import Testing

@Suite("NoteStore 文件库")
struct StoreFileTests {
    private func withLibrary(_ run: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await run(directory.appending(component: "library.sqlite"))
    }

    @Test(arguments: RepositoryContract.checks)
    func fileContract(_ check: RepositoryContract.Check) async throws {
        try await withLibrary { url in try await check.run(GRDBNoteRepository(databaseURL: url)) }
    }

    @Test func reopenKeepsTombstonesAndLinks() async throws {
        try await withLibrary { url in
            // 从已有的空文件迁移到 v1，再用第二个连接池重开同一库。
            try Data().write(to: url)
            let book = Notebook(name: "测试库", sortKey: "V")
            let source = Note(notebookID: book.id, title: "来源", tags: ["#项目/A"])
            let target = Note(notebookID: book.id, title: "目标")
            let rich = RichText(runs: [TextRun("见目标", marks: [.bold, .noteLink(target.id, blockID: nil)])])
            let block = Block(noteID: source.id, sortKey: "a", content: .heading(level: 2, text: rich))
            do {
                let repo = try GRDBNoteRepository(databaseURL: url)
                try await repo.save(book)
                try await repo.create(source, blocks: [block])
                try await repo.create(target, blocks: [])
                try await repo.apply(BlockChangeSet(deletions: [block.id]), to: source.id)
                try await repo.moveToTrash(source.id)
            }
            let repo = try GRDBNoteRepository(databaseURL: url)
            let stored = try #require(try await repo.note(source.id))
            #expect(stored.isTrashed && stored.tags == ["项目/a"] && stored.createdAt == source.createdAt)
            #expect(try await repo.notebooks().map(\.id) == [book.id])
            #expect(try await repo.blocks(of: source.id).isEmpty)
            try await repo.restore(source.id)
            try await repo.apply(BlockChangeSet(upserts: [block]), to: source.id)
            #expect(try await repo.blocks(of: source.id).first?.version == 3)
            #expect(try await repo.backlinks(to: target.id).first?.context == "见目标")
            try await repo.apply(
                BlockChangeSet(upserts: [Block(id: block.id, noteID: source.id, sortKey: "a", content: .divider)]),
                to: source.id)
            #expect(try await repo.backlinks(to: target.id).isEmpty)
            try await repo.deletePermanently(source.id)
            let reopened = try GRDBNoteRepository(databaseURL: url)
            #expect(try await reopened.note(source.id) == nil)
            #expect(try await reopened.note(target.id) != nil)
        }
    }

    @Test func collisionRollsBackAndConcurrentEditsIncrementVersions() async throws {
        let repo = try GRDBNoteRepository.inMemory()
        let a = Note(notebookID: UUID(), title: "已有")
        let block = Block(noteID: a.id, sortKey: "V", content: .paragraph("原文"))
        try await repo.create(a, blocks: [block])
        let b = Note(notebookID: a.notebookID, title: "碰撞", tags: ["回滚"])
        var collision = block
        collision.noteID = b.id
        await #expect(throws: NoteCoreError.self) { try await repo.create(b, blocks: [collision]) }
        #expect(try await repo.note(b.id) == nil)
        #expect(try await repo.blocks(of: a.id).map(\.content) == [block.content])
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask { try await repo.apply(BlockChangeSet(upserts: [block]), to: a.id) }
            }
            try await group.waitForAll()
        }
        #expect(try await repo.blocks(of: a.id).first?.version == 21)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["NOTE_STORE_BENCHMARK"] == "1"))
    func benchmark10000() async throws {
        try await withLibrary { url in
            let book = Notebook(name: "性能测试", sortKey: "V")
            let repo = try GRDBNoteRepository(databaseURL: url)
            try await repo.save(book)
            let fixtures = (0..<10_000).map { i in
                let note = Note(notebookID: book.id, title: "项目笔记 \(i)", tags: ["工作", "项目/\(i % 10)"])
                let blocks = ["会议纪要 Project \(i)", "待办 Follow up \(i)"].enumerated().map { offset, text in
                    Block(noteID: note.id, sortKey: String(offset), content: .paragraph(RichText(text)))
                }
                return (note, blocks)
            }
            let clock = ContinuousClock()
            let write = try await clock.measure {
                for (note, blocks) in fixtures { try await repo.create(note, blocks: blocks) }
            }
            let list = try await clock.measure {
                let notes = try await repo.notes(in: NoteQuery())
                #expect(notes.count == fixtures.count)
            }
            var blockCount = 0
            let read = try await clock.measure {
                for (note, _) in fixtures { blockCount += try await repo.blocks(of: note.id).count }
            }
            #expect(blockCount == 20_000)
            print("G-01 / 10000 篇 / 20000 块 / 逐篇写入 \(write) / 列表 \(list) / 逐篇读取块 \(read)")
        }
    }
}
