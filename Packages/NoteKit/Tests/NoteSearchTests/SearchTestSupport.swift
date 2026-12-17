import Foundation
import GRDB
import NoteCore
import NoteSearch
import NoteStore

/// 内存里的笔记库 + 搜索服务。后台写索引默认等很久，测试里的搜索靠“搜索前先排空队列”拿到最新结果；
/// 要测后台写索引时把 `indexingDelay` 调短。
struct SearchFixture {
    let repository: GRDBNoteRepository
    let search: FTSSearchService
    let notebook = Notebook(name: "收件箱", sortKey: "V")

    init(indexingDelay: Duration = .seconds(3600)) async throws {
        repository = try GRDBNoteRepository.inMemory(extensions: [FTSSearchService.storeExtension])
        search = FTSSearchService(repository: repository, indexingDelay: indexingDelay)
        try await repository.save(notebook)
    }

    /// 新建一篇笔记，正文一段一个块
    @discardableResult
    func add(
        _ title: String, _ paragraphs: [String] = [], kind: NoteKind = .document, notebookID: NotebookID? = nil,
        tags: Set<String> = [], isPinned: Bool = false, isLocked: Bool = false, id: NoteID = UUID()
    ) async throws -> (note: Note, blocks: [Block]) {
        let note = Note(
            id: id, notebookID: notebookID ?? notebook.id, kind: kind, title: title, tags: tags, isPinned: isPinned,
            isLocked: isLocked)
        let blocks = zip(paragraphs, SortKey.sequence(count: paragraphs.count)).map { text, key in
            Block(noteID: note.id, sortKey: key, content: .paragraph(RichText(text)))
        }
        try await repository.create(note, blocks: blocks)
        return (note, blocks)
    }

    func ids(_ text: String, scope: NoteQuery.Scope = .all, kinds: Set<NoteKind>? = nil) async throws -> Set<NoteID> {
        Set(try await search.search(SearchQuery(text, scope: scope, kinds: kinds)).map(\.noteID))
    }

    func hit(_ text: String, scope: NoteQuery.Scope = .all) async throws -> SearchHit? {
        try await search.search(SearchQuery(text, scope: scope)).first
    }
}

extension GRDBNoteRepository {
    /// 待更新队列里有几篇
    func pendingIndexCount() async throws -> Int {
        try await writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM search_pending") ?? 0 }
    }

    /// 直接查 FTS5 表（不经过搜索服务，不会顺手排空队列），用来检查后台有没有写进去
    func indexedNoteIDs(matching match: String) async throws -> Set<NoteID> {
        try await writer.read { db in
            Set(
                try NoteID.fetchAll(
                    db,
                    sql: """
                        SELECT d.noteID FROM search_fts JOIN search_docs d ON d.docID = search_fts.rowid
                        WHERE search_fts MATCH ?
                        """, arguments: [match]))
        }
    }

    func indexedDocumentCount() async throws -> Int {
        try await writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM search_docs") ?? 0 }
    }

    /// 一个事务里写入很多篇语料（1 万篇时比逐篇 `create` 快得多）。走真实的表和触发器。
    func insertCorpus(_ documents: [CorpusDocument], notebookID: NotebookID) async throws {
        let notes = documents.map { Note(id: $0.noteID, notebookID: notebookID, title: $0.title) }
        let blocks = documents.map { document in
            zip(document.paragraphs, SortKey.sequence(count: document.paragraphs.count)).map { text, key in
                Block(noteID: document.noteID, sortKey: key, content: .paragraph(RichText(text)))
            }
        }
        let encoder = JSONEncoder()
        try await writer.write { db in
            let now = Date.now.timeIntervalSinceReferenceDate
            for (note, noteBlocks) in zip(notes, blocks) {
                try db.execute(
                    literal: """
                        INSERT INTO notes (id, notebookID, kind, title, isPinned, isLocked, createdAt, updatedAt)
                        VALUES (\(note.id), \(note.notebookID), \(note.kind.rawValue), \(note.title), 0, 0, \(now), \(now))
                        """)
                for block in noteBlocks {
                    try db.execute(
                        literal: """
                            INSERT INTO blocks (id, noteID, sortKey, content, version, updatedAt)
                            VALUES (\(block.id), \(note.id), \(block.sortKey), \(try encoder.encode(block.content)), 1, \(now))
                            """)
                }
            }
        }
    }
}

/// 等到条件成立，最多等 `timeout`。返回用了多久；超时返回 nil。
func waitUntil(timeout: Duration, _ condition: () async throws -> Bool) async throws -> Duration? {
    let clock = ContinuousClock()
    let start = clock.now
    while clock.now - start < timeout {
        if try await condition() { return clock.now - start }
        try await Task.sleep(for: .milliseconds(10))
    }
    return nil
}
