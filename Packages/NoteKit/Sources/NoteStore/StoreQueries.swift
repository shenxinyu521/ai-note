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
        var sql = noteSelection
        sql += query.scope == .trash ? " WHERE deletedAt IS NOT NULL" : " WHERE deletedAt IS NULL"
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
            guard let tag = Tag.normalize(raw)?.precomposedStringWithCanonicalMapping else { return [] }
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
        return try SQLRequest<Stored<Note>>(literal: sql).fetchAll(db).map(\.model)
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
