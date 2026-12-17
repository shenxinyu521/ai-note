import GRDB
import NoteStore

/// 全文索引在 `library.sqlite` 里的表结构（G-02 方案 A，ADR-09）。
///
/// NoteStore 不能 import NoteSearch，所以分词器和这里的迁移通过 `NoteStoreExtension` 挂到笔记库上：
/// App 打开笔记库时传 `FTSSearchService.storeExtension`，NoteStore 在每个连接上注册分词器，
/// 并把 `fts-index` 迁移排在自己的迁移后面执行。
///
/// - `search_fts`：FTS5 表，一篇笔记一行，两列：标题、正文。正文是各个有文字的块的纯文本，一块一行。
/// - `search_docs`：FTS5 的行号 → 笔记 id，外加正文每一行是哪个块。笔记的过滤条件（废纸篓、笔记本、
///   标签、类型、加密）都在查询时和 `notes` 表联查，不复制到索引里，所以移进废纸篓、恢复、置顶、
///   挪笔记本都不用重建索引。
/// - `search_pending`：索引过期了的笔记。`notes`、`blocks` 上的触发器在改动的同一个事务里记下来，
///   `SearchIndexWriter` 在后台排空。退出、崩溃都不会漏：下次打开接着排。
enum SearchIndexSchema {
    static let extensionValue = NoteStoreExtension(
        prepareDatabase: registerTokenizer,
        migrations: [NoteStoreExtension.Migration("fts-index", migrate: createIndex)]
    )

    /// 每个连接打开时注册分词器。
    ///
    /// GRDB 注册分词器时要预编译一条语句，预编译要先读表结构；库正被别的连接锁着（比如同一个库的另一个连接池
    /// 正在关闭、做最后一次检查点）时读不了，GRDB 在那里直接 `fatalError`。所以先用会抛错的语句读一次表结构：
    /// 锁着就抛出 `database is locked`，打开库的人会收到错误，而不是整个 App 崩溃。
    private static func registerTokenizer(_ db: Database) throws {
        _ = try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_schema")
        db.add(tokenizer: CJKNGramTokenizer.self)
    }

    /// 当前的 FTS5 表定义。重建索引时用；以后有迁移改了表定义，这里跟着改成最新的。
    static let createFTSTableSQL = """
        CREATE VIRTUAL TABLE search_fts USING fts5(title, body, tokenize = 'note_cjk_ngram')
        """

    /// `fts-index` 迁移。发布以后不能再改，要改表结构就加新的迁移。
    private static func createIndex(_ db: Database) throws {
        try db.execute(
            sql: """
                CREATE TABLE search_docs (
                    docID INTEGER PRIMARY KEY,
                    noteID BLOB NOT NULL UNIQUE,
                    -- 正文第 n 行对应的块 id：16 字节一个，按行的顺序拼在一起
                    blockIDs BLOB NOT NULL
                );
                CREATE VIRTUAL TABLE search_fts USING fts5(title, body, tokenize = 'note_cjk_ngram');

                -- 不能建成 WITHOUT ROWID 表：GRDB 靠 sqlite3_update_hook 发现改动，这种表的改动它收不到，
                -- 后台任务就等不到新排进来的笔记。
                -- 触发器里不用 INSERT OR IGNORE：外层语句是 upsert（ON CONFLICT DO UPDATE）时，SQLite 会用外层的
                -- 冲突策略覆盖触发器里的，重复的笔记 id 照样报错。所以先查一下在不在。
                CREATE TABLE search_pending (noteID BLOB PRIMARY KEY NOT NULL);
                CREATE TRIGGER search_pending_note_insert AFTER INSERT ON notes BEGIN
                    INSERT INTO search_pending (noteID) SELECT NEW.id
                    WHERE NOT EXISTS (SELECT 1 FROM search_pending WHERE noteID = NEW.id);
                END;
                CREATE TRIGGER search_pending_note_update AFTER UPDATE OF title, isLocked ON notes
                WHEN OLD.title IS NOT NEW.title OR OLD.isLocked IS NOT NEW.isLocked BEGIN
                    INSERT INTO search_pending (noteID) SELECT NEW.id
                    WHERE NOT EXISTS (SELECT 1 FROM search_pending WHERE noteID = NEW.id);
                END;
                CREATE TRIGGER search_pending_note_delete AFTER DELETE ON notes BEGIN
                    INSERT INTO search_pending (noteID) SELECT OLD.id
                    WHERE NOT EXISTS (SELECT 1 FROM search_pending WHERE noteID = OLD.id);
                END;
                CREATE TRIGGER search_pending_block_insert AFTER INSERT ON blocks BEGIN
                    INSERT INTO search_pending (noteID) SELECT NEW.noteID
                    WHERE NOT EXISTS (SELECT 1 FROM search_pending WHERE noteID = NEW.noteID);
                END;
                CREATE TRIGGER search_pending_block_update AFTER UPDATE OF noteID, sortKey, content, deletedAt ON blocks
                WHEN OLD.noteID IS NOT NEW.noteID OR OLD.sortKey IS NOT NEW.sortKey
                    OR OLD.content IS NOT NEW.content OR OLD.deletedAt IS NOT NEW.deletedAt BEGIN
                    INSERT INTO search_pending (noteID) SELECT NEW.noteID
                    WHERE NOT EXISTS (SELECT 1 FROM search_pending WHERE noteID = NEW.noteID);
                    INSERT INTO search_pending (noteID) SELECT OLD.noteID
                    WHERE NOT EXISTS (SELECT 1 FROM search_pending WHERE noteID = OLD.noteID);
                END;
                CREATE TRIGGER search_pending_block_delete AFTER DELETE ON blocks BEGIN
                    INSERT INTO search_pending (noteID) SELECT OLD.noteID
                    WHERE NOT EXISTS (SELECT 1 FROM search_pending WHERE noteID = OLD.noteID);
                END;

                -- 已有的笔记都排进去，打开库以后在后台建索引，不拖慢启动
                INSERT INTO search_pending (noteID) SELECT id FROM notes;
                """)
    }
}
