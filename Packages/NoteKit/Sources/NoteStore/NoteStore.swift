import Foundation
import GRDB
import NoteCore

/// 使用文件库时请为每个笔记库复用一个实例，订阅和读写共享同一个连接池。
public struct GRDBNoteRepository: NoteRepository {
    /// 本包的其它后端模块（比如 NoteSearch）直接读写同一个库用；App 看不到，写操作只能走 Repository。
    package let writer: any DatabaseWriter

    /// - Parameter extensions: 其它后端模块挂到这个库上的分词器和迁移，见 `NoteStoreExtension`。
    /// - Throws: 库写不进去时抛 `DatabaseError`（`resultCode` 是 `SQLITE_READONLY`），不会打开成一个只能读的库。
    public init(databaseURL: URL, extensions: [NoteStoreExtension] = []) throws {
        let pool = try DatabasePool(path: databaseURL.path, configuration: Self.configuration(extensions))
        try Self.requireWritable(pool)
        // DatabasePool 使用 WAL。每次提交都同步日志，包括尚未 checkpoint 的最近一次编辑。
        try pool.writeWithoutTransaction { try $0.execute(sql: "PRAGMA synchronous = FULL") }
        try self.init(writer: pool, extensions: extensions)
    }

    public static func inMemory(extensions: [NoteStoreExtension] = []) throws -> Self {
        try Self(writer: DatabaseQueue(configuration: configuration(extensions)), extensions: extensions)
    }

    private init(writer: any DatabaseWriter, extensions: [NoteStoreExtension]) throws {
        try StoreSchema.migrate(writer, extensions: extensions)
        self.writer = writer
    }

    /// 确认库真的写得进去，写不进去抛 `SQLITE_READONLY`（C-24）。
    ///
    /// 文件写不进去时（文件或磁盘只读、系统不让这个进程写），SQLite 会悄悄退成只读打开，要等第一次写才报错，
    /// 用户在这之前写的都存不上。只开写事务试不出来：主文件只读、`-wal` 还在时 `BEGIN IMMEDIATE` 照样成功。
    /// 所以真写一次：把 `user_version` 原样写回去，内容不变，但会往 `-wal` 里提交一页。
    /// 放在迁移前面，旧库要升级时也报只读，而不是迁移失败。
    private static func requireWritable(_ writer: any DatabaseWriter) throws {
        try writer.writeWithoutTransaction { db in
            let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            try db.execute(sql: "PRAGMA user_version = \(version)")
        }
    }

    private static func configuration(_ extensions: [NoteStoreExtension]) -> Configuration {
        var configuration = Configuration()
        // 库被别的连接短暂锁住时等一会儿，不立刻报错：比如退出后马上重开 App，上一个进程还在做最后一次检查点；
        // 扩展在连接打开时就要读表结构（注册分词器），也会碰到这种锁。
        configuration.busyMode = .timeout(5)
        if !extensions.isEmpty {
            configuration.prepareDatabase { db in
                for item in extensions { try item.prepareDatabase(db) }
            }
        }
        return configuration
    }

    public func save(_ notebook: Notebook) async throws {
        try await writer.write { db in
            try db.execute(
                literal: """
                    INSERT INTO notebooks (id, parentID, name, sortKey, updatedAt, deletedAt)
                    VALUES (\(notebook.id), \(notebook.parentID), \(notebook.name), \(notebook.sortKey),
                        \(Date.now.timeIntervalSinceReferenceDate), \(notebook.deletedAt?.timeIntervalSinceReferenceDate))
                    ON CONFLICT(id) DO UPDATE SET parentID = excluded.parentID, name = excluded.name,
                        sortKey = excluded.sortKey, updatedAt = excluded.updatedAt, deletedAt = excluded.deletedAt
                    """)
        }
    }

    public func create(_ note: Note, blocks: [Block]) async throws {
        try await writer.write { db in
            let now = Date.now.timeIntervalSinceReferenceDate
            try db.execute(
                literal: """
                    INSERT INTO notes (id, notebookID, kind, title, isPinned, isLocked, createdAt, updatedAt, deletedAt)
                    VALUES (\(note.id), \(note.notebookID), \(note.kind.rawValue), \(note.title), \(note.isPinned),
                        \(note.isLocked), \(note.createdAt.timeIntervalSinceReferenceDate), \(now),
                        \(note.deletedAt?.timeIntervalSinceReferenceDate))
                    ON CONFLICT(id) DO NOTHING
                    """)
            guard db.changesCount == 1 else { throw NoteCoreError.invalid("笔记已存在：\(note.id)") }
            try Self.insertTags(db, note)
            for block in blocks {
                try Self.saveBlock(db, block, to: note.id, at: now, inserting: true)
            }
            // 新建时块就是传进来的这些，不用再从库里读
            try ListPreviewStore.save(db, note.isLocked ? .empty : NoteListPreview(blocks: blocks), for: note.id)
        }
    }

    public func update(_ note: Note) async throws {
        try await writer.write { db in
            let wasLocked = try Bool.fetchOne(db, sql: "SELECT isLocked FROM notes WHERE id = ?", arguments: [note.id])
            try db.execute(
                literal: """
                    UPDATE notes SET notebookID = \(note.notebookID), kind = \(note.kind.rawValue), title = \(note.title),
                        isPinned = \(note.isPinned), isLocked = \(note.isLocked), updatedAt = \(Date.now.timeIntervalSinceReferenceDate)
                    WHERE id = \(note.id)
                    """)
            guard db.changesCount == 1 else { throw NoteCoreError.notFound(note.id) }
            try db.execute(literal: "DELETE FROM note_tags WHERE noteID = \(note.id)")
            try Self.insertTags(db, note)
            // 加密时清掉预览，解密时按现在的块重算
            if wasLocked != note.isLocked { try ListPreviewStore.refresh(db, note.id) }
        }
    }

    private static func insertTags(_ db: Database, _ note: Note) throws {
        for tag in Set(note.tags.compactMap(Tag.normalize)) {
            try db.execute(
                literal: """
                    INSERT INTO note_tags (noteID, tag) VALUES (\(note.id), \(tag.precomposedStringWithCanonicalMapping))
                    """)
        }
    }

    public func apply(_ changes: BlockChangeSet, to note: NoteID) async throws {
        try await writer.write { db in
            try Self.requireNote(db, note)
            guard !changes.isEmpty else { return }
            let now = Date.now.timeIntervalSinceReferenceDate
            for block in changes.upserts {
                try Self.saveBlock(db, block, to: note, at: now, inserting: false)
            }
            for id in changes.deletions {
                // UNION 去重，祖先和子孙同时被删或父链成环时，每个活块只递增一次。
                try db.execute(
                    literal: """
                        WITH RECURSIVE subtree(id) AS (
                            SELECT id FROM blocks WHERE id = \(id) AND noteID = \(note)
                            UNION
                            SELECT b.id FROM blocks b JOIN subtree s ON b.parentID = s.id WHERE b.noteID = \(note)
                        )
                        UPDATE blocks SET deletedAt = \(now), updatedAt = \(now), version = version + 1
                        WHERE id IN subtree AND deletedAt IS NULL
                        """)
            }
            try db.execute(literal: "UPDATE notes SET updatedAt = \(now) WHERE id = \(note)")
            try ListPreviewStore.refresh(db, note)
        }
    }

    private static func saveBlock(_ db: Database, _ block: Block, to note: NoteID, at time: Double, inserting: Bool)
        throws
    {
        guard block.noteID == note else { throw NoteCoreError.blockNoteMismatch(block: block.id, expected: note) }
        // 父块已存在但属于其它笔记时拒绝；父块还没到（同步乱序、同一批里靠后）时允许。
        if let parentID = block.parentID,
            let parentNote = try NoteID.fetchOne(
                db, sql: "SELECT noteID FROM blocks WHERE id = ?", arguments: [parentID]),
            parentNote != note
        {
            throw NoteCoreError.invalid("块 \(block.id) 的父块 \(parentID) 属于其它笔记")
        }
        let content = try JSONEncoder().encode(block.content)
        var sql: SQL = """
            INSERT INTO blocks (id, noteID, parentID, sortKey, content, updatedAt, version)
            VALUES (\(block.id), \(note), \(block.parentID), \(block.sortKey), \(content), \(time), 1)
            ON CONFLICT(id)
            """
        if inserting {
            sql += " DO NOTHING"
        } else {
            sql += """
                 DO UPDATE SET parentID = excluded.parentID, sortKey = excluded.sortKey, content = excluded.content,
                    updatedAt = excluded.updatedAt, version = blocks.version + 1, deletedAt = NULL
                WHERE blocks.noteID = excluded.noteID
                """
        }
        try db.execute(literal: sql)
        guard db.changesCount == 1 else {
            if inserting { throw NoteCoreError.invalid("块已存在：\(block.id)") }
            throw NoteCoreError.blockNoteMismatch(block: block.id, expected: note)
        }
        if !inserting { try db.execute(literal: "DELETE FROM links WHERE sourceBlock = \(block.id)") }
        for link in block.content.richText?.noteLinks ?? [] {
            try db.execute(
                literal: """
                    INSERT INTO links (sourceBlock, targetNote, targetBlock) VALUES (\(block.id), \(link.note), \(link.block))
                    """)
        }
    }

    static func requireNote(_ db: Database, _ id: NoteID) throws {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM notes WHERE id = ?)", arguments: [id]) == true
        else {
            throw NoteCoreError.notFound(id)
        }
    }

    public func moveToTrash(_ id: NoteID) async throws {
        try await writer.write { db in
            try Self.requireNote(db, id)
            try db.execute(
                literal: """
                    UPDATE notes SET deletedAt = \(Date.now.timeIntervalSinceReferenceDate) WHERE id = \(id) AND deletedAt IS NULL
                    """)
        }
    }

    public func restore(_ id: NoteID) async throws {
        try await writer.write { db in
            try Self.requireNote(db, id)
            try db.execute(
                literal: """
                    UPDATE notes SET deletedAt = NULL, updatedAt = \(Date.now.timeIntervalSinceReferenceDate)
                    WHERE id = \(id) AND deletedAt IS NOT NULL
                    """)
        }
    }

    public func deletePermanently(_ id: NoteID) async throws {
        try await writer.write { db in
            try db.execute(literal: "DELETE FROM notes WHERE id = \(id)")
            guard db.changesCount == 1 else { throw NoteCoreError.notFound(id) }
        }
    }
}
