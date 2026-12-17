import GRDB

/// 数据库里有 App 不认识的迁移：多半是更新版本的 App 写过这个库。
/// 这时不能接着用：新版本可能改了表结构的含义，旧代码写进去的数据新版本不一定认。
public struct UnknownMigrationsError: Error, CustomStringConvertible {
    /// 不认识的迁移名字，按名字排序
    public let identifiers: [String]
    public var description: String { "数据库里有不认识的迁移：\(identifiers.joined(separator: "、"))" }
}

enum StoreSchema {
    /// 迁移到最新的表结构：先是 NoteStore 自己的迁移，再按顺序是各个扩展的迁移（`NoteStoreExtension`）。
    /// 库里有不认识的迁移时抛 `UnknownMigrationsError`，什么都不改。
    static func migrate(_ writer: any DatabaseWriter, extensions: [NoteStoreExtension] = []) throws {
        var migrator = makeMigrator()
        for migration in extensions.flatMap(\.migrations) {
            migrator.registerMigration(migration.identifier, foreignKeyChecks: .immediate, migrate: migration.migrate)
        }
        // GRDB 遇到不认识的迁移会跳过、照常迁移，所以要先自己检查。
        let unknown = try writer.read { db in
            try migrator.appliedIdentifiers(db).subtracting(migrator.migrations)
        }
        guard unknown.isEmpty else { throw UnknownMigrationsError(identifiers: unknown.sorted()) }
        try migrator.migrate(writer)
    }

    private static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            // UUID 用 16 字节 BLOB。日期以 Foundation 参考日期为原点，保留 Date 的完整精度。
            // 笔记本、父块和链接目标可以晚于引用它们的记录到达。
            try db.execute(
                sql: """
                    CREATE TABLE notebooks (
                        id BLOB PRIMARY KEY NOT NULL, parentID BLOB, name TEXT NOT NULL, sortKey TEXT NOT NULL,
                        updatedAt REAL NOT NULL, deletedAt REAL
                    );
                    CREATE INDEX notebooks_parent ON notebooks(parentID) WHERE deletedAt IS NULL;

                    CREATE TABLE notes (
                        id BLOB PRIMARY KEY NOT NULL, notebookID BLOB NOT NULL, kind TEXT NOT NULL,
                        title TEXT NOT NULL, isPinned BOOLEAN NOT NULL, isLocked BOOLEAN NOT NULL,
                        createdAt REAL NOT NULL, updatedAt REAL NOT NULL, deletedAt REAL
                    );
                    CREATE INDEX notes_notebook ON notes(notebookID);
                    CREATE INDEX notes_list ON notes(isPinned DESC, updatedAt DESC, id) WHERE deletedAt IS NULL;

                    CREATE TABLE note_tags (
                        noteID BLOB NOT NULL REFERENCES notes(id) ON DELETE CASCADE, tag TEXT NOT NULL,
                        PRIMARY KEY (noteID, tag)
                    ) WITHOUT ROWID;
                    CREATE INDEX note_tags_tag ON note_tags(tag, noteID);

                    CREATE TABLE blocks (
                        id BLOB PRIMARY KEY NOT NULL, noteID BLOB NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
                        parentID BLOB, sortKey TEXT NOT NULL, content BLOB NOT NULL,
                        version INTEGER NOT NULL, updatedAt REAL NOT NULL, deletedAt REAL
                    );
                    CREATE INDEX blocks_note_sort ON blocks(noteID, sortKey, id);
                    CREATE INDEX blocks_parent ON blocks(noteID, parentID);

                    CREATE TABLE links (
                        sourceBlock BLOB NOT NULL REFERENCES blocks(id) ON DELETE CASCADE,
                        targetNote BLOB NOT NULL, targetBlock BLOB
                    );
                    CREATE INDEX links_source ON links(sourceBlock);
                    CREATE INDEX links_target ON links(targetNote);
                    """)
        }
        return migrator
    }
}
