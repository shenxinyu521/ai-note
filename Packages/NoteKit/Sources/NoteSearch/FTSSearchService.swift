import Foundation
import GRDB
import NoteCore
import NoteStore
import OSLog

/// 全文搜索：SQLite FTS5 + 中文 1+2-gram 分词器（G-02 方案 A，ADR-09），索引和笔记在同一个 `library.sqlite` 里。
///
/// 用法：打开笔记库时带上 `storeExtension`（注册分词器、建索引的迁移），再用这个库建搜索服务。
/// ```swift
/// let library = try NoteLibrary.open(at: directory, extensions: [FTSSearchService.storeExtension])
/// let search = FTSSearchService(library: library)
/// ```
///
/// - **索引什么**：标题和各个块的纯文本（`BlockContent.plainText`）。加密笔记不进索引，加密时删掉它的索引。
///   废纸篓里的笔记留在索引里，只有在 `.trash` 范围里搜得到。
/// - **什么时候更新**：改笔记的同一个事务里，触发器把笔记记进待更新队列；后台低优先级任务稍等一下
///   （`indexingDelay`，合并连续几次保存）再分批写进索引，不占用编辑器的主线程。搜索前也会先把队列排空，
///   所以刚改完的内容马上搜得到。
/// - **出问题时**：打开时索引表不在、或者和笔记对不上，就整个重建；查询或写索引时 SQLite 报索引损坏，
///   也整个重建再查一次。一次运行里只自动重建一次，再坏就把错误抛给调用方。
/// - **结果**：每篇笔记最多一条，按相关程度（BM25，标题权重是正文的 5 倍）降序。正文里有命中时给正文的摘要
///   （从第一个命中的地方截取）和命中的块；只有标题命中时给标题。
public final class FTSSearchService: SearchService, Sendable {
    /// 打开笔记库时要带上的扩展：注册分词器、`fts-index` 迁移。
    public static var storeExtension: NoteStoreExtension { SearchIndexSchema.extensionValue }

    private let writer: any DatabaseWriter
    private let maintenance: SearchIndexMaintenance
    private let backgroundIndexing: Task<Void, Never>

    public convenience init(library: NoteLibrary) {
        self.init(repository: library.repository)
    }

    /// - Parameters:
    ///   - repository: 打开时带上了 `storeExtension` 的库。
    ///   - indexingDelay: 笔记改了以后等多久再写索引，期间的改动合并成一次。
    public init(repository: GRDBNoteRepository, indexingDelay: Duration = .milliseconds(200)) {
        let writer = repository.writer
        let maintenance = SearchIndexMaintenance(writer: writer)
        self.writer = writer
        self.maintenance = maintenance
        backgroundIndexing = Task(priority: .utility) {
            await maintenance.runBackgroundIndexing(delay: indexingDelay)
        }
    }

    deinit {
        backgroundIndexing.cancel()
    }

    public func search(_ query: SearchQuery) async throws -> [SearchHit] {
        guard query.limit > 0, let match = FTS5QueryBuilder.buildMatchExpression(from: query.text) else { return [] }
        let singleCharacters = SingleCharacterHits(query: query.text)
        let run = { [writer] in
            try await writer.read { db in try Self.hits(db, query: query, match: match, singles: singleCharacters) }
        }
        do {
            try await maintenance.catchUp()
        } catch {
            // 写不进索引（比如磁盘满了）时照样用现有的索引搜，最近的改动可能搜不到
            SearchIndexMaintenance.logger.error("搜索前更新全文索引失败：\(error.localizedDescription, privacy: .public)")
        }
        do {
            return try await run()
        } catch let error where SearchIndexMaintenance.isCorruption(error) {
            try await maintenance.rebuild(because: "搜索时发现全文索引损坏", error: error)
            return try await run()
        }
    }

    /// 把待更新的笔记都写进索引。平时不用调：搜索前会自动做。
    public func waitUntilIndexed() async throws {
        try await maintenance.catchUp()
    }

    // MARK: 查询

    private static func hits(
        _ db: Database, query: SearchQuery, match: String, singles: SingleCharacterHits?
    ) throws -> [SearchHit] {
        guard let scope = scopeCondition(query.scope) else { return [] }
        // 第一步只排序，不算高亮：常用字可能命中上千篇，高亮要重新切词，只给要返回的这几篇算
        var sql: SQL = """
            SELECT d.docID, d.noteID, d.blockIDs, -bm25(search_fts, 5.0, 1.0) AS score
            FROM search_fts
            JOIN search_docs d ON d.docID = search_fts.rowid
            JOIN notes n ON n.id = d.noteID
            WHERE search_fts MATCH \(match) AND NOT n.isLocked AND \(scope)
            """
        if let kinds = query.kinds {
            sql += " AND n.kind IN \(kinds.map(\.rawValue))"
        }
        sql += " ORDER BY score DESC, d.docID LIMIT \(query.limit)"
        let ranked = try SQLRequest<Row>(literal: sql).fetchAll(db)
        guard !ranked.isEmpty else { return [] }

        let start = String(SearchHighlightMarker.start)
        let end = String(SearchHighlightMarker.end)
        var docIDs: [Int64] = []
        for row in ranked {
            let docID: Int64 = row["docID"]
            docIDs.append(docID)
        }
        let markedRows = try SQLRequest<Row>(
            literal: """
                SELECT rowid, highlight(search_fts, 0, \(start), \(end)) AS title,
                    highlight(search_fts, 1, \(start), \(end)) AS body
                FROM search_fts WHERE search_fts MATCH \(match) AND rowid IN \(docIDs)
                """
        ).fetchAll(db)
        // 类型都写明：CI 上较旧的编译器推断不出 Row 下标的类型
        var marked: [Int64: (title: String, body: String)] = [:]
        for row in markedRows {
            let rowID: Int64 = row["rowid"]
            let title: String = row["title"]
            let body: String = row["body"]
            marked[rowID] = (title, body)
        }

        var hits: [SearchHit] = []
        for row in ranked {
            let docID: Int64 = row["docID"]
            guard let texts = marked[docID] else { continue }
            let noteID: NoteID = row["noteID"]
            let score: Double = row["score"]
            let blockIDs: Data = row["blockIDs"]
            let title = MarkedText(marked: texts.title, singleCharacters: singles)
            let body = MarkedText(marked: texts.body, singleCharacters: singles)
            if !body.hits.isEmpty || (title.hits.isEmpty && !body.text.isEmpty) {
                let excerpt = body.excerpt()
                let hitBlock: BlockID? = excerpt.line.flatMap { Self.blockID(at: $0, in: blockIDs) }
                hits.append(
                    SearchHit(
                        noteID: noteID, blockID: hitBlock, source: .body, snippet: excerpt.text,
                        highlights: excerpt.highlights, score: score))
            } else {
                hits.append(
                    SearchHit(
                        noteID: noteID, blockID: nil, source: .title, snippet: title.text, highlights: title.hits,
                        score: score))
            }
        }
        return hits
    }

    /// 正文第 `line` 行对应的块
    private static func blockID(at line: Int, in blockIDs: Data) -> BlockID? {
        let size = MemoryLayout<uuid_t>.size
        guard line >= 0, (line + 1) * size <= blockIDs.count else { return nil }
        return blockIDs.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(fromByteOffset: line * size, as: uuid_t.self)) }
    }

    /// 搜索范围的过滤条件，和 `GRDBNoteRepository.notes(in:)` 的范围一致（`SearchScopeTests` 逐个对照）。
    /// 标签不合法时返回 nil：什么都搜不到。
    private static func scopeCondition(_ scope: NoteQuery.Scope) -> SQL? {
        switch scope {
        case .all:
            return "n.deletedAt IS NULL"
        case .trash:
            return "n.deletedAt IS NOT NULL"
        case .pinned:
            return "n.deletedAt IS NULL AND n.isPinned"
        case .notebook(let root, false):
            return "n.deletedAt IS NULL AND n.notebookID = \(root)"
        case .notebook(let root, true):
            return """
                n.deletedAt IS NULL AND n.notebookID IN (
                    WITH RECURSIVE tree(id) AS (
                        SELECT \(root) UNION
                        SELECT b.id FROM notebooks b JOIN tree t ON b.parentID = t.id WHERE b.deletedAt IS NULL
                    ) SELECT id FROM tree
                )
                """
        case .tag(let raw):
            guard let tag = Tag.normalize(raw)?.precomposedStringWithCanonicalMapping else { return nil }
            // 子标签“tag/…”在二进制排序里都落在 [tag/, tag0) 之间
            return """
                n.deletedAt IS NULL AND n.id IN (
                    SELECT noteID FROM note_tags WHERE tag = \(tag) OR (tag >= \(tag + "/") AND tag < \(tag + "0"))
                )
                """
        }
    }
}

/// 后台写索引、排空队列、发现损坏时重建。
actor SearchIndexMaintenance {
    private let writer: any DatabaseWriter
    private var rebuilding: Task<Void, any Error>?
    /// 这次运行已经自动重建过：再坏就不重建了，免得反复重建
    private var hasRebuilt = false
    static let logger = Logger(subsystem: "NoteSearch", category: "index")

    init(writer: any DatabaseWriter) {
        self.writer = writer
    }

    static func isCorruption(_ error: any Error) -> Bool {
        (error as? DatabaseError)?.resultCode == .SQLITE_CORRUPT
    }

    /// 后台任务：先检查索引，再一直盯着待更新队列，有新的就等 `delay` 后写进索引。任务取消时结束。
    func runBackgroundIndexing(delay: Duration) async {
        await checkIndex()
        let observation = ValueObservation.tracking(SearchIndexWriter.hasPending)
        do {
            for try await hasPending in observation.values(in: writer, bufferingPolicy: .bufferingNewest(1))
            where hasPending {
                try await Task.sleep(for: delay)
                do {
                    try await catchUp()
                } catch {
                    Self.logger.error("更新全文索引失败：\(error.localizedDescription, privacy: .public)")
                }
            }
        } catch is CancellationError {
        } catch {
            Self.logger.error("后台更新全文索引停了：\(error.localizedDescription, privacy: .public)")
        }
    }

    /// 打开时检查一次：索引表不在、或者行数和笔记对不上就重建；漏掉、多出来的笔记排进队列。
    private func checkIndex() async {
        do {
            let intact = try await writer.read { db -> Bool in
                guard try db.tableExists("search_fts") else { return false }
                let docs = try Int.fetchOne(db, sql: "SELECT count(*) FROM search_docs") ?? 0
                let rows = try Int.fetchOne(db, sql: "SELECT count(*) FROM search_fts") ?? 0
                return docs == rows
            }
            if intact {
                try await writer.write(SearchIndexWriter.enqueueMissing)
            } else {
                try await rebuild(because: "全文索引缺失或者和笔记对不上", error: nil)
            }
        } catch {
            if Self.isCorruption(error) {
                try? await rebuild(because: "打开时发现全文索引损坏", error: error)
            } else {
                Self.logger.error("检查全文索引失败：\(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// 把待更新的笔记都写进索引。返回时，调用前已经提交的改动都能搜到。
    func catchUp() async throws {
        do {
            if try await writer.read(SearchIndexWriter.hasPending) {
                try await SearchIndexWriter.drain(writer)
            }
        } catch let error where Self.isCorruption(error) {
            try await rebuild(because: "写全文索引时发现损坏", error: error)
        }
    }

    /// 删掉 FTS5 表重建，所有笔记重新写进去。同时有几处要重建时只做一次。
    func rebuild(because reason: String, error: (any Error)?) async throws {
        if let rebuilding {
            return try await rebuilding.value
        }
        guard !hasRebuilt else {
            if let error { throw error }
            return
        }
        hasRebuilt = true
        Self.logger.error(
            "\(reason, privacy: .public)，重建：\(error?.localizedDescription ?? "", privacy: .public)")
        let task = Task { [writer] in
            try await writer.write(SearchIndexWriter.resetIndex)
            try await SearchIndexWriter.drain(writer)
        }
        rebuilding = task
        defer { rebuilding = nil }
        try await task.value
    }
}
