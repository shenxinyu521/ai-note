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

public struct SearchQuery: Hashable, Sendable {
    public var text: String
    /// 在哪些笔记里搜；废纸篓（.trash）也可以搜
    public var scope: NoteQuery.Scope
    public var kinds: Set<NoteKind>?
    public var limit: Int

    public init(_ text: String, scope: NoteQuery.Scope = .all, kinds: Set<NoteKind>? = nil, limit: Int = 50) {
        self.text = text
        self.scope = scope
        self.kinds = kinds
        self.limit = limit
    }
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
    /// 越大越相关
    public var score: Double

    public init(
        noteID: NoteID,
        blockID: BlockID?,
        source: Source,
        snippet: String,
        highlights: [Range<String.Index>],
        score: Double
    ) {
        self.noteID = noteID
        self.blockID = blockID
        self.source = source
        self.snippet = snippet
        self.highlights = highlights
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
