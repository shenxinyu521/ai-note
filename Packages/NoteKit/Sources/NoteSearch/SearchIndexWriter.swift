import Foundation
import GRDB
import NoteCore

/// 写全文索引：排空 `search_pending`、补漏、重建。表结构见 `SearchIndexSchema`。
///
/// 这里的函数都可以同时被多处调用（后台排空和搜索前补齐）：每一批在一个写事务里读队列、更新索引、
/// 删掉队列里的记录，写事务本来就是一个一个来的，同一篇不会写乱。
enum SearchIndexWriter {
    /// 每个事务最多更新多少篇。批和批之间编辑器的保存可以插进来，重建整个索引时也不会长时间占着写锁。
    static let batchSize = 100

    /// 排空 `search_pending`，返回更新了多少篇。返回时，调用前已经提交的改动都进了索引。
    @discardableResult
    static func drain(_ writer: any DatabaseWriter) async throws -> Int {
        var total = 0
        while true {
            let count = try await writer.write { db in try drainBatch(db) }
            total += count
            if count < batchSize { return total }
        }
    }

    static func hasPending(_ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM search_pending)") ?? false
    }

    private static func drainBatch(_ db: Database) throws -> Int {
        let ids = try NoteID.fetchAll(db, sql: "SELECT noteID FROM search_pending LIMIT ?", arguments: [batchSize])
        let decoder = JSONDecoder()
        for id in ids {
            try reindex(db, id, decoder: decoder)
            try db.execute(sql: "DELETE FROM search_pending WHERE noteID = ?", arguments: [id])
        }
        return ids.count
    }

    /// 按笔记现在的样子更新它的索引行。笔记已经永久删除或者加了密，就把索引行删掉。
    private static func reindex(_ db: Database, _ noteID: NoteID, decoder: JSONDecoder) throws {
        let docID = try Int64.fetchOne(db, sql: "SELECT docID FROM search_docs WHERE noteID = ?", arguments: [noteID])
        let note = try Row.fetchOne(db, sql: "SELECT title, isLocked FROM notes WHERE id = ?", arguments: [noteID])
        var isLocked = true
        if let note { isLocked = note["isLocked"] }
        guard let note, !isLocked else {
            if let docID {
                try db.execute(sql: "DELETE FROM search_fts WHERE rowid = ?", arguments: [docID])
                try db.execute(sql: "DELETE FROM search_docs WHERE docID = ?", arguments: [docID])
            }
            return
        }

        var lines: [String] = []
        var blockIDs = Data()
        let blocks = try Row.fetchCursor(
            db, sql: "SELECT id, content FROM blocks WHERE noteID = ? AND deletedAt IS NULL ORDER BY sortKey, id",
            arguments: [noteID])
        while let block = try blocks.next() {
            // 新版本 App 写的、这个版本不认识的块跳过，不能让整个队列卡住
            let data: Data = block["content"]
            guard let content = try? decoder.decode(BlockContent.self, from: data) else { continue }
            let text = indexable(content.plainText)
            guard !text.isEmpty else { continue }
            lines.append(text)
            let id: BlockID = block["id"]
            withUnsafeBytes(of: id.uuid) { blockIDs.append(contentsOf: $0) }
        }
        let rawTitle: String = note["title"]
        let title = indexable(rawTitle)
        let body = lines.joined(separator: "\n")

        if let docID {
            try db.execute(sql: "DELETE FROM search_fts WHERE rowid = ?", arguments: [docID])
            try db.execute(sql: "UPDATE search_docs SET blockIDs = ? WHERE docID = ?", arguments: [blockIDs, docID])
            try db.execute(
                sql: "INSERT INTO search_fts (rowid, title, body) VALUES (?, ?, ?)", arguments: [docID, title, body])
        } else {
            try db.execute(
                sql: "INSERT INTO search_docs (noteID, blockIDs) VALUES (?, ?)", arguments: [noteID, blockIDs])
            try db.execute(
                sql: "INSERT INTO search_fts (rowid, title, body) VALUES (?, ?, ?)",
                arguments: [db.lastInsertedRowID, title, body])
        }
    }

    /// 进索引的文字：换行变空格（正文一块一行，靠换行找回命中的块），去掉搜索结果里用作高亮标记的字符。
    static func indexable(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isReplaced) else { return text }
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            result.append(isReplaced(scalar) ? " " : scalar)
        }
        return String(result)
    }

    private static func isReplaced(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "\n", "\r", "\u{0B}", "\u{0C}", "\u{85}", "\u{2028}", "\u{2029}",
            SearchHighlightMarker.start, SearchHighlightMarker.end:
            true
        default:
            false
        }
    }

    /// 索引里漏掉的笔记、多出来的笔记排进队列（比如上次在排空前被强制退出、索引被外部改过）。
    static func enqueueMissing(_ db: Database) throws {
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO search_pending (noteID)
                    SELECT id FROM notes WHERE NOT isLocked AND id NOT IN (SELECT noteID FROM search_docs);
                INSERT OR IGNORE INTO search_pending (noteID)
                    SELECT noteID FROM search_docs WHERE noteID NOT IN (SELECT id FROM notes WHERE NOT isLocked);
                """)
    }

    /// 删掉整个 FTS5 表重新建，所有笔记排进队列。之后由 `drain` 分批写回去。
    static func resetIndex(_ db: Database) throws {
        try db.execute(sql: "DROP TABLE IF EXISTS search_fts")
        try db.execute(sql: SearchIndexSchema.createFTSTableSQL)
        try db.execute(sql: "DELETE FROM search_docs")
        try db.execute(sql: "INSERT OR IGNORE INTO search_pending (noteID) SELECT id FROM notes WHERE NOT isLocked")
    }
}

/// `highlight()` 的输出里标出命中的位置。用私用区字符，正文里写 `<b>` 之类不会被当成标记；
/// 进索引前会把文字里本来就有的这两个字符换成空格（`SearchIndexWriter.indexable`）。
enum SearchHighlightMarker {
    static let start: Unicode.Scalar = "\u{E000}"
    static let end: Unicode.Scalar = "\u{E001}"
}
