import Foundation
import GRDB
import NoteCore
import OSLog

/// 复用 NoteCore 的 Codable 字段映射，将 GRDB 的解码策略限定在存储模块内。
private struct Stored<Model: Decodable>: FetchableRecord, Decodable {
    let model: Model
    init(from decoder: any Decoder) throws { model = try Model(from: decoder) }

    static func databaseDateDecodingStrategy(for column: String) -> DatabaseDateDecodingStrategy {
        .timeIntervalSinceReferenceDate
    }
}

extension GRDBNoteRepository {
    public func notebooks() async throws -> [Notebook] {
        try await writer.read { db in
            try Stored<Notebook>.fetchAll(
                db, sql: "SELECT * FROM notebooks WHERE deletedAt IS NULL ORDER BY sortKey, id"
            )
            .map(\.model)
        }
    }

    // 每条笔记一行。没有标签时 json_group_array 返回 []。
    private static let noteSelection: SQL = """
        SELECT notes.*, (SELECT json_group_array(tag) FROM note_tags WHERE noteID = notes.id) AS tags FROM notes
        """

    public func note(_ id: NoteID) async throws -> Note? {
        try await writer.read { db in
            let request = SQLRequest<Stored<Note>>(literal: Self.noteSelection + " WHERE id = \(id)")
            return try request.fetchOne(db)?.model
        }
    }

    public func notes(in query: NoteQuery) async throws -> [Note] {
        try await writer.read { db in try Self.notes(db, query) }
    }

    private static func notes(_ db: Database, _ query: NoteQuery) throws -> [Note] {
        guard let filter = filter(query) else { return [] }
        return try SQLRequest<Stored<Note>>(literal: noteSelection + filter).fetchAll(db).map(\.model)
    }

    /// 查询条件和排序：`WHERE … ORDER BY …`，接在 `FROM notes` 后面，列名都指 notes 表。
    /// nil 表示一篇都查不到（标签无效）。
    private static func filter(_ query: NoteQuery) -> SQL? {
        var sql: SQL = query.scope == .trash ? " WHERE deletedAt IS NOT NULL" : " WHERE deletedAt IS NULL"
        switch query.scope {
        case .all, .trash: break
        case .pinned: sql += " AND isPinned"
        case .notebook(let root, false): sql += " AND notebookID = \(root)"
        case .notebook(let root, true):
            sql += """
                 AND notebookID IN (
                    WITH RECURSIVE tree(id) AS (
                        SELECT \(root) UNION
                        SELECT n.id FROM notebooks n JOIN tree t ON n.parentID = t.id WHERE n.deletedAt IS NULL
                    ) SELECT id FROM tree
                )
                """
        case .tag(let raw):
            guard let tag = Tag.normalize(raw)?.precomposedStringWithCanonicalMapping else { return nil }
            // 在二进制排序中，所有以「tag/」开头的子标签都在 [tag/, tag0) 内。
            sql += """
                 AND id IN (SELECT noteID FROM note_tags WHERE tag = \(tag) OR (tag >= \(tag + "/") AND tag < \(tag + "0")))
                """
        }
        if let kinds = query.kinds {
            sql += " AND kind IN \(kinds.map(\.rawValue))"
        }
        sql += " ORDER BY "
        if query.pinnedFirst && query.scope != .trash { sql += "isPinned DESC, " }
        switch query.sort {
        case .updatedDescending: sql += "updatedAt DESC"
        case .createdDescending: sql += "createdAt DESC"
        case .titleAscending: sql += "title COLLATE swiftLocalizedStandardCompare"
        }
        sql += ", id"
        return sql
    }

    // MARK: 列表卡片和篇数

    public func listItems(in query: NoteQuery, offset: Int, limit: Int?) async throws -> [NoteListItem] {
        guard offset >= 0, (limit ?? 0) >= 0 else {
            throw NoteCoreError.invalid("分页参数不能是负数：offset \(offset)，limit \(String(describing: limit))")
        }
        return try await writer.read { db in try Self.listItems(db, query, offset: offset, limit: limit) }
    }

    /// 和 `notes` 同样的条件和排序，多读预览的三列（`ListPreviewStore`）。预览表的列名和 notes 表的不重名，
    /// `filter` 里不带表名的列照样指 notes 表。
    private static func listItems(_ db: Database, _ query: NoteQuery, offset: Int, limit: Int?) throws
        -> [NoteListItem]
    {
        guard let filter = filter(query) else { return [] }
        let sql: SQL = """
            SELECT notes.*, (SELECT json_group_array(tag) FROM note_tags WHERE noteID = notes.id) AS tags,
                p.summary, p.firstImage, p.ink
            FROM notes LEFT JOIN note_previews p ON p.noteID = notes.id
            """ + filter + " LIMIT \(limit ?? -1) OFFSET \(offset)"  // SQLite 里 LIMIT -1 表示不限
        var items: [NoteListItem] = []
        let rows = try Row.fetchCursor(db, SQLRequest<Row>(literal: sql))
        while let row = try rows.next() {
            let note = try Stored<Note>(row: row).model
            let summary: String? = row["summary"]
            let firstImage: Data? = row["firstImage"]
            let ink: Data? = row["ink"]
            let preview = ListPreviewStore.decode(summary: summary, firstImage: firstImage, ink: ink)
            items.append(NoteListItem(note: note, preview: preview))
        }
        return items
    }

    public func noteCounts() async throws -> NoteCounts {
        try await writer.read { db in try Self.noteCounts(db) }
    }

    /// 三条查询，条件都和 `notes(in:)` 对应：
    /// - 全部、置顶、废纸篓：扫一遍 notes。
    /// - 笔记本：每个未删除的笔记本连同它未删除的子孙（同 `.notebook(_, includeDescendants: true)`），
    ///   把各笔记本直接装着的篇数加起来。UNION 去重，父链成环也会停。
    /// - 标签：先把用到的标签拆出各级（“a/b/c” → “a”“a/b”“a/b/c”），再按每一级数不重复的笔记。
    ///   标签都是 `Tag.normalize` 过的，没有空的层级。
    private static func noteCounts(_ db: Database) throws -> NoteCounts {
        var counts = NoteCounts()
        let totals = try Row.fetchOne(
            db,
            sql: """
                SELECT count(*) FILTER (WHERE deletedAt IS NULL) AS live,
                    count(*) FILTER (WHERE deletedAt IS NULL AND isPinned) AS pinned,
                    count(*) FILTER (WHERE deletedAt IS NOT NULL) AS trash
                FROM notes
                """)
        if let totals {
            let live: Int = totals["live"]
            let pinned: Int = totals["pinned"]
            let trash: Int = totals["trash"]
            counts.all = live
            counts.pinned = pinned
            counts.trash = trash
        }

        let notebookRows = try Row.fetchCursor(
            db,
            sql: """
                WITH RECURSIVE tree(root, id) AS (
                    SELECT id, id FROM notebooks WHERE deletedAt IS NULL
                    UNION
                    SELECT t.root, n.id FROM notebooks n JOIN tree t ON n.parentID = t.id WHERE n.deletedAt IS NULL
                ),
                direct(notebookID, total) AS (
                    SELECT notebookID, count(*) FROM notes WHERE deletedAt IS NULL GROUP BY notebookID
                )
                SELECT t.root AS notebookID, sum(d.total) AS total FROM tree t JOIN direct d ON d.notebookID = t.id
                GROUP BY t.root
                """)
        while let row = try notebookRows.next() {
            let id: NotebookID = row["notebookID"]
            let total: Int = row["total"]
            counts.notebooks[id] = total
        }

        // levels 先按所有用到的标签拆（只在废纸篓里用到的标签也拆，后面联查不到未删除的笔记，自然没有结果），
        // 这样只扫一遍 note_tags 联查 notes。
        let tagRows = try Row.fetchCursor(
            db,
            sql: """
                WITH RECURSIVE levels(tag, prefix, rest) AS (
                    SELECT tag, '', tag FROM (SELECT DISTINCT tag FROM note_tags)
                    UNION ALL
                    SELECT tag,
                        prefix || iif(prefix = '', '', '/')
                            || iif(instr(rest, '/') > 0, substr(rest, 1, instr(rest, '/') - 1), rest),
                        iif(instr(rest, '/') > 0, substr(rest, instr(rest, '/') + 1), '')
                    FROM levels WHERE rest != ''
                )
                SELECT l.prefix AS tag, count(DISTINCT t.noteID) AS total
                FROM levels l JOIN note_tags t ON t.tag = l.tag JOIN notes n ON n.id = t.noteID
                WHERE n.deletedAt IS NULL AND l.prefix != ''
                GROUP BY l.prefix
                """)
        while let row = try tagRows.next() {
            let tag: String = row["tag"]
            let total: Int = row["total"]
            counts.tags[tag] = total
        }
        return counts
    }

    public func blocks(of note: NoteID) async throws -> [Block] {
        try await writer.read { db in
            try Self.requireNote(db, note)
            return try Self.liveBlocks(db, note)
        }
    }

    private static func liveBlocks(_ db: Database, _ note: NoteID) throws -> [Block] {
        try Stored<Block>.fetchAll(
            db,
            sql: "SELECT * FROM blocks WHERE noteID = ? AND deletedAt IS NULL ORDER BY sortKey, id", arguments: [note]
        ).map(\.model)
    }

    public func backlinks(to note: NoteID) async throws -> [LinkHit] {
        try await writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT b.*, l.targetBlock FROM links l
                    JOIN blocks b ON b.id = l.sourceBlock JOIN notes n ON n.id = b.noteID
                    WHERE l.targetNote = ? AND n.id != ? AND n.deletedAt IS NULL AND b.deletedAt IS NULL
                    ORDER BY n.id, b.id, l.rowid
                    """, arguments: [note, note])
            return try rows.map { row in
                let block = try Stored<Block>(row: row).model
                return LinkHit(
                    sourceNote: block.noteID, sourceBlock: block.id,
                    targetBlock: try row.decode(forColumn: "targetBlock"),
                    context: block.content.plainText)
            }
        }
    }

    public func observeNotes(_ query: NoteQuery) -> AsyncStream<[Note]> {
        observe(map: { $0 }) { db in try Self.notes(db, query) }
    }

    public func observeListItems(_ query: NoteQuery) -> AsyncStream<[NoteListItem]> {
        observe(map: { $0 }) { db in try Self.listItems(db, query, offset: 0, limit: nil) }
    }

    public func observeNoteCounts() -> AsyncStream<NoteCounts> {
        observe(map: { $0 }) { db in try Self.noteCounts(db) }
    }

    /// 同时观察笔记是否还存在：永久删除一篇没有块的笔记时，块的结果不变（都是空数组），
    /// 只看 blocks 表会漏掉这次推送。去重以（是否存在，块）为单位，所以这次仍会推送。
    public func observeBlocks(of note: NoteID) -> AsyncStream<[Block]> {
        observe(map: \.blocks) { db in
            let exists = try Bool.fetchOne(
                db, sql: "SELECT EXISTS(SELECT 1 FROM notes WHERE id = ?)", arguments: [note])
            return BlocksSnapshot(noteExists: exists ?? false, blocks: try Self.liveBlocks(db, note))
        }
    }

    private struct BlocksSnapshot: Equatable, Sendable {
        var noteExists: Bool
        var blocks: [Block]
    }

    /// 结果相同时不重复推送：notes 表的任何改动都会让所有订阅重新查询，去重避免界面无谓刷新。
    private func observe<Snapshot: Equatable & Sendable, Value: Sendable>(
        map: @escaping @Sendable (Snapshot) -> Value,
        _ fetch: @escaping @Sendable (Database) throws -> Snapshot
    ) -> AsyncStream<Value> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let observation = ValueObservation.tracking(fetch).removeDuplicates().map(map)
            let token = observation.start(
                in: writer, scheduling: .task,
                onError: { error in
                    Logger(subsystem: "NoteStore", category: "observation").error("订阅结束：\(error.localizedDescription)")
                    continuation.finish()
                },
                onChange: { continuation.yield($0) })
            continuation.onTermination = { _ in token.cancel() }
        }
    }
}
