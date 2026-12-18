import Foundation
import GRDB
import NoteCore
import NoteSearch
import NoteStore
import Testing

/// C-22 的 `note-list-preview` 迁移和 C-12 的全文索引放在一起：已经跑过 `fts-index` 的库升级以后，
/// 全文索引的触发器还在、照样更新，迁移本身不会把全部笔记排进索引队列。
@Suite("列表卡片预览：已有全文索引的库升级")
struct ListPreviewMigrationTests {
    @Test func upgradeKeepsFullTextIndexWorking() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(component: "C22-fts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let book = Notebook(name: "收件箱", sortKey: "V")
        let note = Note(notebookID: book.id, title: "升级之前")
        let block = Block(noteID: note.id, sortKey: "V", content: .paragraph("离线优先的同步"))

        // 1. 旧库：v1 + fts-index，索引已经建好，没有 note-list-preview
        do {
            let library = try NoteLibrary.open(at: directory, extensions: [FTSSearchService.storeExtension])
            try await library.repository.save(book)
            try await library.repository.create(note, blocks: [block])
            try await FTSSearchService(repository: library.repository, indexingDelay: .seconds(3600))
                .waitUntilIndexed()
            try await library.repository.writer.write { db in
                try db.execute(sql: "DROP TABLE note_previews")
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'note-list-preview'")
            }
        }

        // 2. 升级：note-list-preview 在 fts-index 之后跑
        let library = try NoteLibrary.open(at: directory, extensions: [FTSSearchService.storeExtension])
        let repo = library.repository
        let (migrations, triggers, pending) = try await repo.writer.read { db in
            (
                try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"),
                try String.fetchAll(
                    db, sql: "SELECT name FROM sqlite_schema WHERE type = 'trigger' AND name LIKE 'search_pending_%'"),
                try Int.fetchOne(db, sql: "SELECT count(*) FROM search_pending")
            )
        }
        #expect(migrations == ["v1", "fts-index", "note-list-preview"])
        #expect(triggers.count == 6, "全文索引的触发器一个都不能少：\(triggers)")
        #expect(pending == 0, "迁移只建新表、写预览，不应把笔记排进全文索引队列")
        #expect(try await repo.listItems(in: NoteQuery()).first?.preview.summary == "离线优先的同步", "已有笔记回填了摘要")

        // 3. 升级以后改正文、改标题：全文索引照样更新，预览也跟着变
        let search = FTSSearchService(repository: repo, indexingDelay: .seconds(3600))
        var edited = block
        edited.content = .paragraph("块级同步和冲突副本")
        try await repo.apply(BlockChangeSet(upserts: [edited]), to: note.id)
        var renamed = try #require(try await repo.note(note.id))
        renamed.title = "升级之后"
        try await repo.update(renamed)
        #expect(
            try await repo.writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM search_pending") } == 1)
        #expect(try await search.search(SearchQuery("冲突副本")).hits.map(\.noteID) == [note.id])
        #expect(try await search.search(SearchQuery("升级之后")).hits.map(\.noteID) == [note.id])
        #expect(try await search.search(SearchQuery("离线优先")).hits.isEmpty, "旧正文应从索引里去掉")
        #expect(try await repo.listItems(in: NoteQuery()).first?.preview.summary == "块级同步和冲突副本")
    }

    /// 写预览只动 note_previews：改正文、加解密时，全文索引的队列和以前一样只排这一篇。
    @Test func previewWritesDoNotTouchSearchQueueOfOtherNotes() async throws {
        let f = try await SearchFixture()
        let (a, aBlocks) = try await f.add("甲", ["第一段"])
        try await f.add("乙", ["第二篇"])
        try await f.search.waitUntilIndexed()
        var edited = aBlocks[0]
        edited.content = .paragraph("改过的第一段")
        try await f.repository.apply(BlockChangeSet(upserts: [edited]), to: a.id)
        var locked = a
        locked.isLocked = true
        try await f.repository.update(locked)
        let queued = try await f.repository.writer.read { db in
            try NoteID.fetchAll(db, sql: "SELECT noteID FROM search_pending")
        }
        #expect(queued == [a.id])
    }
}
