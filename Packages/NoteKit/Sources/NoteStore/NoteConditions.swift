import Foundation
import GRDB
import NoteCore

/// 挑笔记的条件写成 SQL，只写这一处（C-14）：`notes(in:)`、列表卡片和全文搜索（NoteSearch 的 `FTSSearchService`）
/// 都用它。笔记本含子笔记本、标签含子标签的算法和侧栏篇数（`noteCounts`）一致。
///
/// 内存实现的同样条件在 NoteCore（`InMemoryRepository`、`SearchFilter.matcher`），两边由契约测试对齐。
package struct NoteConditions: Sendable {
    /// true 只要废纸篓里的，false 只要不在废纸篓里的
    var inTrash = false
    var pinnedOnly = false
    var notebook: NotebookID?
    /// 笔记本条件包不包括子笔记本（只有 `NoteQuery` 能选不包括）
    var includesSubnotebooks = true
    var tag: String?
    var kinds: Set<NoteKind>?
    var modified: Range<Date>?

    init(_ query: NoteQuery) {
        kinds = query.kinds
        switch query.scope {
        case .all: break
        case .trash: inTrash = true
        case .pinned: pinnedOnly = true
        case .notebook(let id, let includeDescendants):
            notebook = id
            includesSubnotebooks = includeDescendants
        case .tag(let raw): tag = raw
        }
    }

    package init(_ filter: SearchFilter) {
        inTrash = filter.inTrash
        notebook = filter.notebook
        tag = filter.tag
        kinds = filter.kinds
        modified = filter.modified
    }

    /// `notes` 表上的条件，不带 `WHERE`，可以直接接在 `WHERE` 或 `AND` 后面。列都写成 `notes.<列名>`，
    /// 所以查询里 notes 表不能起别名。返回 nil 表示一篇都查不到（标签不合法）。
    package var sql: SQL? {
        var parts: [SQL] = [inTrash ? "notes.deletedAt IS NOT NULL" : "notes.deletedAt IS NULL"]
        if pinnedOnly { parts.append("notes.isPinned") }
        if let notebook {
            if includesSubnotebooks {
                // 子笔记本只算没删除的；UNION 去重，父链成环也会停
                parts.append(
                    """
                    notes.notebookID IN (
                        WITH RECURSIVE tree(id) AS (
                            SELECT \(notebook) UNION
                            SELECT nb.id FROM notebooks nb JOIN tree t ON nb.parentID = t.id WHERE nb.deletedAt IS NULL
                        ) SELECT id FROM tree
                    )
                    """)
            } else {
                parts.append("notes.notebookID = \(notebook)")
            }
        }
        if let tag {
            guard let tag = Tag.normalize(tag)?.precomposedStringWithCanonicalMapping else { return nil }
            // 在二进制排序中，所有以「tag/」开头的子标签都在 [tag/, tag0) 内
            parts.append(
                """
                notes.id IN (
                    SELECT noteID FROM note_tags WHERE tag = \(tag) OR (tag >= \(tag + "/") AND tag < \(tag + "0"))
                )
                """)
        }
        if let kinds {
            parts.append("notes.kind IN \(kinds.map(\.rawValue))")
        }
        if let modified {
            let lower = modified.lowerBound.timeIntervalSinceReferenceDate
            let upper = modified.upperBound.timeIntervalSinceReferenceDate
            parts.append("notes.updatedAt >= \(lower) AND notes.updatedAt < \(upper)")
        }
        return parts.map { "(" + $0 + ")" }.joined(separator: " AND ")
    }
}
