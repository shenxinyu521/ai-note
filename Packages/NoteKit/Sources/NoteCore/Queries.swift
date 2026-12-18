import Foundation

// 查询条件、变更集和结果类型。修改本文件需要 Claude 审批。

// MARK: - 笔记查询

public struct NoteQuery: Hashable, Sendable {
    public enum Scope: Hashable, Sendable {
        /// 所有未删除的笔记
        case all
        /// 某个笔记本；includeDescendants 为 true 时包含子笔记本里的笔记
        case notebook(NotebookID, includeDescendants: Bool)
        /// 带某个标签（包含子标签）的笔记
        case tag(String)
        case pinned
        /// 废纸篓
        case trash
    }

    public enum Sort: Hashable, Sendable {
        case updatedDescending
        case createdDescending
        case titleAscending
    }

    public var scope: Scope
    /// nil 表示所有类型
    public var kinds: Set<NoteKind>?
    public var sort: Sort
    /// 置顶的笔记排在最前面（废纸篓里忽略）
    public var pinnedFirst: Bool

    public init(
        scope: Scope = .all,
        kinds: Set<NoteKind>? = nil,
        sort: Sort = .updatedDescending,
        pinnedFirst: Bool = true
    ) {
        self.scope = scope
        self.kinds = kinds
        self.sort = sort
        self.pinnedFirst = pinnedFirst
    }
}

// MARK: - 块变更

/// 一次编辑产生的全部块变更，存储层在同一个事务里提交。
public struct BlockChangeSet: Hashable, Sendable {
    /// 新增或修改的块（按 id 判断）。version 和 updatedAt 由存储层改写。
    public var upserts: [Block]
    /// 要删除的块；它们的子块也会一起删除
    public var deletions: Set<BlockID>

    public init(upserts: [Block] = [], deletions: Set<BlockID> = []) {
        self.upserts = upserts
        self.deletions = deletions
    }

    public var isEmpty: Bool { upserts.isEmpty && deletions.isEmpty }
}

// MARK: - 反向链接

public struct LinkHit: Hashable, Sendable {
    /// 链接所在的笔记
    public var sourceNote: NoteID
    /// 链接所在的块
    public var sourceBlock: BlockID
    /// 被链接的块；nil 表示链接的是整篇笔记
    public var targetBlock: BlockID?
    /// 链接所在块的纯文本，用于显示上下文
    public var context: String

    public init(sourceNote: NoteID, sourceBlock: BlockID, targetBlock: BlockID?, context: String) {
        self.sourceNote = sourceNote
        self.sourceBlock = sourceBlock
        self.targetBlock = targetBlock
        self.context = context
    }
}

// MARK: - 搜索

/// 搜索的筛选条件（C-14）。各项之间是“并且”，nil 表示这一项不限。
///
/// 笔记本和标签的算法和侧栏篇数（`NoteCounts`）一样：笔记本包括它没删除的各级子笔记本，标签包括各级子标签。
public struct SearchFilter: Hashable, Sendable {
    /// true 只搜废纸篓里的笔记，false 只搜不在废纸篓里的：废纸篓里的笔记只在废纸篓里搜得到
    public var inTrash: Bool
    /// 在这个笔记本和它的子笔记本里
    public var notebook: NotebookID?
    /// 带这个标签或它的子标签；按 `Tag.normalize` 规范化后再比，不是有效标签时什么都搜不到
    public var tag: String?
    /// 笔记类型；空集合什么都搜不到
    public var kinds: Set<NoteKind>?
    /// 修改时间（`Note.updatedAt`）在这个范围里：含开头，不含结尾。界面上的“今天”“最近 7 天”由 App 换算成范围
    public var modified: Range<Date>?

    public init(
        inTrash: Bool = false, notebook: NotebookID? = nil, tag: String? = nil, kinds: Set<NoteKind>? = nil,
        modified: Range<Date>? = nil
    ) {
        self.inTrash = inTrash
        self.notebook = notebook
        self.tag = tag
        self.kinds = kinds
        self.modified = modified
    }
}

public struct SearchQuery: Hashable, Sendable {
    public var text: String
    public var filter: SearchFilter
    /// 最多返回几条结果；`SearchResults.totalCount` 不受它限制
    public var limit: Int

    public init(_ text: String, filter: SearchFilter = SearchFilter(), limit: Int = 50) {
        self.text = text
        self.filter = filter
        self.limit = limit
    }
}

public struct SearchResults: Hashable, Sendable {
    /// 按 score 降序，最多 `SearchQuery.limit` 条，每篇笔记最多一条
    public var hits: [SearchHit]
    /// 满足条件的笔记一共几篇，不受 `limit` 限制（列表头部的“找到 N 篇”）
    public var totalCount: Int

    public init(hits: [SearchHit], totalCount: Int) {
        self.hits = hits
        self.totalCount = totalCount
    }

    public static let empty = SearchResults(hits: [], totalCount: 0)
}

public struct SearchHit: Hashable, Sendable {
    public enum Source: Hashable, Sendable {
        case title, body, ocr, handwriting, semantic
    }

    public var noteID: NoteID
    /// 命中的块；标题命中时为 nil
    public var blockID: BlockID?
    public var source: Source
    /// 命中处附近的文字
    public var snippet: String
    /// 命中词在 snippet 里的位置，用于高亮
    public var highlights: [Range<String.Index>]
    /// 笔记的标题。不管命中在哪里都给，卡片标题的高亮用
    public var title: String
    /// 命中词在 `title` 里的位置；标题里没有命中时是空的
    public var titleHighlights: [Range<String.Index>]
    /// 越大越相关
    public var score: Double

    public init(
        noteID: NoteID,
        blockID: BlockID?,
        source: Source,
        snippet: String,
        highlights: [Range<String.Index>],
        title: String = "",
        titleHighlights: [Range<String.Index>] = [],
        score: Double
    ) {
        self.noteID = noteID
        self.blockID = blockID
        self.source = source
        self.snippet = snippet
        self.highlights = highlights
        self.title = title
        self.titleHighlights = titleHighlights
        self.score = score
    }
}

// MARK: - 同步与 AI

public enum SyncStatus: Hashable, Sendable {
    case disabled
    case idle(lastSynced: Date?)
    case syncing(pendingChanges: Int)
    case offline(pendingChanges: Int)
    case error(message: String)
}

public enum AITextAction: Hashable, Sendable {
    case summarize
    case rewrite(tone: String?)
    case continueWriting
    case translate(to: String)
}

public struct AIAnswerChunk: Hashable, Sendable {
    public var text: String
    /// 答案引用的来源笔记（通常只在最后一段给出）
    public var citations: [NoteID]

    public init(text: String, citations: [NoteID] = []) {
        self.text = text
        self.citations = citations
    }
}

// MARK: - 错误

public enum NoteCoreError: Error, Hashable, Sendable {
    case notFound(UUID)
    /// 本地没有这份附件。附件还没同步下来是正常情况，界面应显示占位，而不是报错。
    case attachmentNotFound(sha256: String)
    /// 块不属于这篇笔记
    case blockNoteMismatch(block: BlockID, expected: NoteID)
    case invalid(String)
}
