import Foundation
import GRDB
import NoteCore

/// 列表卡片的预览（摘要、第一张图片、手写画布）在库里的存取。表是 `note_previews`，迁移 `note-list-preview`。
///
/// 预览是从块算出来的缓存，不是笔记的一部分：保存块（`create`、`apply`）和加密、解密（`update` 改了 `isLocked`）
/// 时在同一个事务里重算，列表查询直接读，不碰块。规则在 NoteCore 的 `NoteListPreview`，和内存实现一样。
/// 加密笔记存一行空的（摘要是空字符串，两个引用是 NULL）。
enum ListPreviewStore {
    /// 按笔记现在的块重算预览并存下。笔记不存在时什么都不做。
    static func refresh(_ db: Database, _ note: NoteID) throws {
        let statement = try db.cachedStatement(sql: "SELECT isLocked FROM notes WHERE id = ?")
        guard let isLocked = try Bool.fetchOne(statement, arguments: [note]) else { return }
        try save(db, isLocked ? .empty : compute(db, note), for: note)
    }

    static func save(_ db: Database, _ preview: NoteListPreview, for note: NoteID) throws {
        let statement = try db.cachedStatement(
            sql: """
                INSERT INTO note_previews (noteID, summary, firstImage, ink) VALUES (?, ?, ?, ?)
                ON CONFLICT(noteID) DO UPDATE SET summary = excluded.summary, firstImage = excluded.firstImage,
                    ink = excluded.ink
                WHERE summary IS NOT excluded.summary OR firstImage IS NOT excluded.firstImage OR ink IS NOT excluded.ink
                """)
        try statement.execute(arguments: [note, preview.summary, encode(preview.firstImage), encode(preview.ink)])
    }

    /// 从库里的块算预览，不管加没加密。结果和 `NoteListPreview(blocks:)` 一样，只是尽量少读、少解码：
    /// 5000 段的长笔记改一段，不用把 5000 个块都读出来解码一遍。
    ///
    /// - 摘要满了以后，只有字节里有 `"image"`、`"ink"` 的块才可能改变结果。`BlockContent` 用自动合成的
    ///   Codable 编码，枚举值的键就是 case 名，所以图片块、手写块一定有；别的块碰巧也有（比如文件名就叫 image）
    ///   只是多解码一次。
    /// - 没有嵌套的笔记（编辑器写的都是这样），`ORDER BY sortKey, id` 就是块在笔记里的顺序：让 SQLite 按顺序给，
    ///   摘要满了就停，再让 SQLite 挑出可能是图片、手写的块。有嵌套时读出全部结构，在内存里排先序。
    /// - 解码不了的块（更新版本的 App 写的新块类型）跳过。
    ///
    /// 迁移 `note-list-preview` 回填时也调它，那时库里可能只有 v1 的表：这里只能读 v1 就有的表和列。
    static func compute(_ db: Database, _ note: NoteID) throws -> NoteListPreview {
        let nested = try Bool.fetchOne(
            db.cachedStatement(
                sql: """
                    SELECT EXISTS(
                        SELECT 1 FROM blocks b JOIN blocks p ON p.id = b.parentID
                        WHERE b.noteID = ? AND b.parentID IS NOT NULL AND b.deletedAt IS NULL
                            AND p.noteID = b.noteID AND p.deletedAt IS NULL
                    )
                    """), arguments: [note])
        return nested == true ? try computeNested(db, note) : try computeFlat(db, note)
    }

    private static func computeFlat(_ db: Database, _ note: NoteID) throws -> NoteListPreview {
        var builder = NoteListPreview.Builder()
        let decoder = JSONDecoder()
        func add(_ data: Data) {
            if let content = try? decoder.decode(BlockContent.self, from: data) { builder.add(content) }
        }

        let inOrder = try Data.fetchCursor(
            db.cachedStatement(
                sql: "SELECT content FROM blocks WHERE noteID = ? AND deletedAt IS NULL ORDER BY sortKey, id"),
            arguments: [note])
        while builder.needsText {
            guard let data = try inOrder.next() else { return builder.preview }  // 所有块都看过了
            add(data)
        }
        guard builder.needsImage || builder.needsInk else { return builder.preview }

        // 摘要满了：从头挑出可能是图片、手写的块。前面已经看过的块再看一次也不会改变结果
        // （摘要满了不再加字，图片、手写只认第一个）。
        let candidates = try Data.fetchCursor(
            db.cachedStatement(
                sql: """
                    SELECT content FROM blocks
                    WHERE noteID = ? AND deletedAt IS NULL AND (instr(content, ?) > 0 OR instr(content, ?) > 0)
                    ORDER BY sortKey, id
                    """), arguments: [note, imageKey, inkKey])
        while !builder.isComplete, let data = try candidates.next() {
            add(data)
        }
        return builder.preview
    }

    private static func computeNested(_ db: Database, _ note: NoteID) throws -> NoteListPreview {
        var stored: [StoredBlock] = []
        let rows = try Row.fetchCursor(
            db.cachedStatement(
                sql: "SELECT id, parentID, sortKey, content FROM blocks WHERE noteID = ? AND deletedAt IS NULL"),
            arguments: [note])
        while let row = try rows.next() {
            let id: BlockID = row["id"]
            let parentID: BlockID? = row["parentID"]
            let sortKey: String = row["sortKey"]
            let content: Data = row["content"]
            stored.append(StoredBlock(id: id, parentID: parentID, sortKey: sortKey, content: content))
        }

        let decoder = JSONDecoder()
        var builder = NoteListPreview.Builder()
        for block in NoteListPreview.documentOrder(stored, id: \.id, parentID: \.parentID, sortKey: \.sortKey) {
            if builder.isComplete { break }
            if !builder.needsText {
                let mayMatter =
                    (builder.needsImage && block.content.range(of: imageKey) != nil)
                    || (builder.needsInk && block.content.range(of: inkKey) != nil)
                guard mayMatter else { continue }
            }
            guard let content = try? decoder.decode(BlockContent.self, from: block.content) else { continue }
            builder.add(content)
        }
        return builder.preview
    }

    /// 列表查询读出来的三列 → 预览。没有预览行（比如绕过 Repository 直接写进库的笔记）时是空的。
    static func decode(summary: String?, firstImage: Data?, ink: Data?) -> NoteListPreview {
        let decoder = JSONDecoder()
        return NoteListPreview(
            summary: summary ?? "",
            firstImage: firstImage.flatMap { try? decoder.decode(AttachmentRef.self, from: $0) },
            ink: ink.flatMap { try? decoder.decode(InkRef.self, from: $0) })
    }

    static func encode<Value: Encodable>(_ value: Value?) throws -> Data? {
        try value.map { try JSONEncoder().encode($0) }
    }

    private struct StoredBlock {
        let id: BlockID
        let parentID: BlockID?
        let sortKey: String
        let content: Data
    }

    private static let imageKey = Data(#""image""#.utf8)
    private static let inkKey = Data(#""ink""#.utf8)
}
