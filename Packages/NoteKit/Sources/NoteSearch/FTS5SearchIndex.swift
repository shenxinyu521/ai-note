import Foundation
import GRDB
import NoteCore

/// 基于 SQLite FTS5 的全文检索索引原型。
///
/// 使用独立的 `search_doc_meta` + `search_fts` 表，不改动 `NoteStore` 已发布的 v1 迁移；
/// 既支持独立内存/文件库，也支持挂载到已有的笔记库文件上实测索引体积增量。
public struct FTSSearchIndex: Sendable {
    private static let highlightStartMarker = "\u{E000}"
    private static let highlightEndMarker = "\u{E001}"

    private let writer: any DatabaseWriter
    public let strategy: SearchTokenizerStrategy
    public let tokenizerDescriptor: FTS5TokenizerDescriptor

    /// 在指定磁盘 SQLite 文件上打开或创建 FTS5 索引（WAL 模式）。
    public init(
        databaseURL: URL,
        strategy: SearchTokenizerStrategy,
        tokenizerArguments: [String] = []
    ) throws {
        let pool = try DatabasePool(path: databaseURL.path, configuration: Self.makeConfiguration())
        try self.init(writer: pool, strategy: strategy, tokenizerArguments: tokenizerArguments)
    }

    /// 在内存中创建 FTS5 索引，适用于单元测试。
    public static func inMemory(
        strategy: SearchTokenizerStrategy,
        tokenizerArguments: [String] = []
    ) throws -> Self {
        let queue = try DatabaseQueue(configuration: Self.makeConfiguration())
        return try Self(writer: queue, strategy: strategy, tokenizerArguments: tokenizerArguments)
    }

    private init(
        writer: any DatabaseWriter,
        strategy: SearchTokenizerStrategy,
        tokenizerArguments: [String]
    ) throws {
        self.writer = writer
        self.strategy = strategy
        let descriptor: FTS5TokenizerDescriptor =
            switch strategy {
            case .cjkNGram:
                CJKNGramTokenizer.tokenizerDescriptor(arguments: tokenizerArguments)
            case .nlWord:
                NLWordTokenizer.tokenizerDescriptor(arguments: tokenizerArguments)
            }
        self.tokenizerDescriptor = descriptor
        try Self.ensureSchema(writer, tokenizer: descriptor)
    }

    private static func makeConfiguration() -> Configuration {
        var config = Configuration()
        config.prepareDatabase { db in
            db.add(tokenizer: CJKNGramTokenizer.self)
            db.add(tokenizer: NLWordTokenizer.self)
        }
        return config
    }

    private static func ensureSchema(_ writer: any DatabaseWriter, tokenizer: FTS5TokenizerDescriptor) throws {
        try writer.write { db in
            try db.execute(
                sql: """
                    CREATE TABLE IF NOT EXISTS search_doc_meta (
                        docID INTEGER PRIMARY KEY AUTOINCREMENT,
                        noteID BLOB UNIQUE NOT NULL,
                        isTrashed BOOLEAN NOT NULL DEFAULT 0
                    );
                    CREATE INDEX IF NOT EXISTS search_doc_meta_trashed ON search_doc_meta(isTrashed, docID);
                    """)
            if try !db.tableExists("search_fts") {
                try db.create(virtualTable: "search_fts", using: FTS5()) { t in
                    t.tokenizer = tokenizer
                    t.column("title")
                    t.column("body")
                }
            }
        }
    }

    // MARK: - 写入与维护

    /// 新增或更新单篇笔记的搜索索引。加密笔记永远不进入索引（若此前存在会被移除）。
    public func upsert(_ document: IndexedDocument) async throws {
        try await writer.write { db in
            try Self.upsertDocument(db, document)
        }
    }

    /// 在单个事务内批量写入多篇笔记，适用于全量建索引与基准测试。
    public func upsertBatch(_ documents: [IndexedDocument]) async throws {
        try await writer.write { db in
            for document in documents {
                try Self.upsertDocument(db, document)
            }
        }
    }

    /// 从搜索索引中移除指定笔记。
    public func remove(noteID: NoteID) async throws {
        try await writer.write { db in
            try Self.removeDocument(db, noteID: noteID)
        }
    }

    /// 合并 FTS5 内部段并将 WAL 截断回主数据库文件，便于精确测量落盘体积。
    public func optimizeAndCheckpoint() async throws {
        try await writer.write { db in
            try db.execute(sql: "INSERT INTO search_fts(search_fts) VALUES('optimize')")
        }
        try await writer.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }

    /// 当前已建立索引的文档总数。
    public func indexedDocumentCount() async throws -> Int {
        try await writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM search_doc_meta") ?? 0
        }
    }

    private static func upsertDocument(_ db: Database, _ document: IndexedDocument) throws {
        if document.isLocked {
            try removeDocument(db, noteID: document.noteID)
            return
        }

        let cleanTitle = sanitizeForHighlightMarkers(document.title)
        let cleanBody = sanitizeForHighlightMarkers(document.body)

        if let existingDocID = try Int64.fetchOne(
            db, sql: "SELECT docID FROM search_doc_meta WHERE noteID = ?", arguments: [document.noteID]
        ) {
            try db.execute(
                sql: "UPDATE search_doc_meta SET isTrashed = ? WHERE docID = ?",
                arguments: [document.isTrashed, existingDocID]
            )
            try db.execute(sql: "DELETE FROM search_fts WHERE rowid = ?", arguments: [existingDocID])
            try db.execute(
                sql: "INSERT INTO search_fts (rowid, title, body) VALUES (?, ?, ?)",
                arguments: [existingDocID, cleanTitle, cleanBody]
            )
        } else {
            try db.execute(
                sql: "INSERT INTO search_doc_meta (noteID, isTrashed) VALUES (?, ?)",
                arguments: [document.noteID, document.isTrashed]
            )
            let docID = db.lastInsertedRowID
            try db.execute(
                sql: "INSERT INTO search_fts (rowid, title, body) VALUES (?, ?, ?)",
                arguments: [docID, cleanTitle, cleanBody]
            )
        }
    }

    private static func removeDocument(_ db: Database, noteID: NoteID) throws {
        if let existingDocID = try Int64.fetchOne(
            db, sql: "SELECT docID FROM search_doc_meta WHERE noteID = ?", arguments: [noteID]
        ) {
            try db.execute(sql: "DELETE FROM search_fts WHERE rowid = ?", arguments: [existingDocID])
            try db.execute(sql: "DELETE FROM search_doc_meta WHERE docID = ?", arguments: [existingDocID])
        }
    }

    private static func sanitizeForHighlightMarkers(_ text: String) -> String {
        guard text.contains(highlightStartMarker) || text.contains(highlightEndMarker) else {
            return text
        }
        return
            text
            .replacingOccurrences(of: highlightStartMarker, with: " ")
            .replacingOccurrences(of: highlightEndMarker, with: " ")
    }

    // MARK: - 检索

    /// 执行全文检索，按 BM25 相关性降序返回结果及高亮片段。
    ///
    /// 标题权重设为正文的 5 倍（`bm25(search_fts, 5.0, 1.0)`）。
    public func search(
        _ queryText: String,
        includeTrashed: Bool = false,
        limit: Int = 50,
        includeSnippets: Bool = true
    ) async throws -> [FTSSearchResult] {
        guard limit > 0, let matchExpr = FTS5QueryBuilder.buildMatchExpression(from: queryText) else {
            return []
        }

        let startMarker = Self.highlightStartMarker
        let endMarker = Self.highlightEndMarker
        let singleCharTerms = Self.extractSingleCharCJKRefinementTerms(from: queryText)

        return try await writer.read { db in
            let trashFilter = includeTrashed ? "" : "AND m.isTrashed = 0"
            if includeSnippets {
                let sql = """
                    SELECT
                        m.noteID AS noteID,
                        search_fts.title AS title,
                        snippet(search_fts, 0, ?, ?, '…', 16) AS titleSnippet,
                        snippet(search_fts, 1, ?, ?, '…', 24) AS bodySnippet,
                        -bm25(search_fts, 5.0, 1.0) AS score
                    FROM search_fts
                    JOIN search_doc_meta m ON m.docID = search_fts.rowid
                    WHERE search_fts MATCH ? \(trashFilter)
                    ORDER BY score DESC, m.docID ASC
                    LIMIT ?
                    """
                let rows = try Row.fetchAll(
                    db,
                    sql: sql,
                    arguments: [startMarker, endMarker, startMarker, endMarker, matchExpr, limit]
                )
                return rows.map { row in
                    let noteID: NoteID = row["noteID"]
                    let title: String = row["title"]
                    let rawTitleSnippet: String = row["titleSnippet"]
                    let rawBodySnippet: String = row["bodySnippet"]
                    let score: Double = row["score"]

                    let titleParsed = Self.parseMarkedSnippet(
                        rawTitleSnippet,
                        singleCharRefinement: strategy == .cjkNGram ? singleCharTerms : nil
                    )
                    let bodyParsed = Self.parseMarkedSnippet(
                        rawBodySnippet,
                        singleCharRefinement: strategy == .cjkNGram ? singleCharTerms : nil
                    )
                    if !titleParsed.highlights.isEmpty {
                        return FTSSearchResult(
                            noteID: noteID,
                            title: title,
                            source: .title,
                            snippet: titleParsed.text,
                            highlights: titleParsed.highlights,
                            score: score
                        )
                    } else {
                        return FTSSearchResult(
                            noteID: noteID,
                            title: title,
                            source: .body,
                            snippet: bodyParsed.text,
                            highlights: bodyParsed.highlights,
                            score: score
                        )
                    }
                }
            } else {
                let sql = """
                    SELECT
                        m.noteID AS noteID,
                        search_fts.title AS title,
                        -bm25(search_fts, 5.0, 1.0) AS score
                    FROM search_fts
                    JOIN search_doc_meta m ON m.docID = search_fts.rowid
                    WHERE search_fts MATCH ? \(trashFilter)
                    ORDER BY score DESC, m.docID ASC
                    LIMIT ?
                    """
                let rows = try Row.fetchAll(db, sql: sql, arguments: [matchExpr, limit])
                return rows.map { row in
                    FTSSearchResult(
                        noteID: row["noteID"],
                        title: row["title"],
                        source: .body,
                        snippet: "",
                        highlights: [],
                        score: row["score"]
                    )
                }
            }
        }
    }

    /// 供测试直接调用分词器检查切词输出（含 token 与 flags）。
    public func debugTokenize(_ text: String, forQuery: Bool = false) async throws -> [String] {
        let descriptor = tokenizerDescriptor
        return try await writer.read { db in
            let tokenizer = try db.makeTokenizer(descriptor)
            let pairs =
                forQuery
                ? try tokenizer.tokenize(query: text)
                : try tokenizer.tokenize(document: text)
            return pairs.map(\.token)
        }
    }

    /// 当采用 `cjkNGram`（双字为主词元 + 单字同位）时，单字 CJK 查询的原生 `snippet()` 会落到同位双字范围；
    /// 此处记录查询中的独立单字 CJK 子句与多字子句，用于将单字命中精准收敛回 1 个字符。
    private struct SingleCharRefinement: Sendable {
        let singleChars: Set<Unicode.Scalar>
        let multiCharClauses: Set<String>
    }

    private static func extractSingleCharCJKRefinementTerms(from queryText: String) -> SingleCharRefinement? {
        var singles: Set<Unicode.Scalar> = []
        var multis: Set<String> = []
        for rawClause in queryText.split(whereSeparator: \.isWhitespace) {
            let trimmed = rawClause.trimmingCharacters(in: CharacterSet(charactersIn: "*\""))
            let scalars = Array(trimmed.unicodeScalars)
            if scalars.count == 1, TextNormalizer.isCJK(scalars[0]) {
                singles.insert(scalars[0])
            } else if scalars.count >= 2 {
                multis.insert(trimmed)
            }
        }
        guard !singles.isEmpty else { return nil }
        return SingleCharRefinement(singleChars: singles, multiCharClauses: multis)
    }

    /// 解析带私用区标记的 `snippet()` 输出，返回纯文本与高亮区间。
    private static func parseMarkedSnippet(
        _ raw: String,
        singleCharRefinement: SingleCharRefinement? = nil
    ) -> (text: String, highlights: [Range<String.Index>]) {
        var clean = String()
        clean.reserveCapacity(raw.utf8.count)
        var highlights: [Range<String.Index>] = []
        var activeStart: String.Index?

        let startChar = Character(highlightStartMarker)
        let endChar = Character(highlightEndMarker)

        for ch in raw {
            if ch == startChar {
                activeStart = clean.endIndex
            } else if ch == endChar {
                if let start = activeStart, start < clean.endIndex {
                    var range = start..<clean.endIndex
                    if let refinement = singleCharRefinement {
                        let sub = clean[range]
                        let scalars = Array(sub.unicodeScalars)
                        if scalars.count == 2,
                            TextNormalizer.isCJK(scalars[0]),
                            TextNormalizer.isCJK(scalars[1]),
                            refinement.singleChars.contains(scalars[0]),
                            !refinement.multiCharClauses.contains(String(sub))
                        {
                            let firstEnd = clean.unicodeScalars.index(after: start)
                            range = start..<firstEnd
                        }
                    }
                    highlights.append(range)
                }
                activeStart = nil
            } else {
                clean.append(ch)
            }
        }
        return (clean, highlights)
    }
}
