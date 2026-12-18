import Foundation

// 前后端之间唯一的接口。修改本文件需要 Claude 审批（CODEOWNERS）。
//
// 文档注释里写的行为都是契约的一部分：NoteCoreTesting 里的 RepositoryContract
// 会逐条检查，任何实现（InMemoryRepository、NoteStore 的 GRDB 实现）都必须通过。

// MARK: - 笔记仓库

public protocol NoteRepository: Sendable {
    // MARK: 读取

    /// 所有未删除的笔记本，按 sortKey 升序。
    func notebooks() async throws -> [Notebook]

    /// 满足条件的笔记。除 `.trash` 外，结果都不含废纸篓里的笔记。
    func notes(in query: NoteQuery) async throws -> [Note]

    /// 按 id 取笔记，废纸篓里的也能取到；不存在时返回 nil。
    func note(_ id: NoteID) async throws -> Note?

    /// 笔记的所有未删除块（包括子块），按 sortKey 升序的扁平列表。
    /// 调用方用 parentID 自行组装成树。笔记不存在时抛出 `NoteCoreError.notFound`。
    func blocks(of note: NoteID) async throws -> [Block]

    /// 链接到这篇笔记（或其中某个块）的位置。
    /// 不包括笔记自己链接自己，也不包括废纸篓里的笔记和已删除的块。
    func backlinks(to note: NoteID) async throws -> [LinkHit]

    /// 笔记列表的卡片：和 `notes(in:)` 同样的笔记、同样的顺序，每篇带上预览（摘要、第一张图片、手写画布）。
    /// - 预览按 `NoteListPreview(blocks:)` 的规则，用笔记现在的未删除块算；加密笔记是 `NoteListPreview.empty`。
    ///   存储层在保存块（`create`、`apply`）和加密、解密（`update` 改了 `isLocked`）时算好存着，查询时不读块。
    /// - 分页：跳过前 `offset` 篇，最多返回 `limit` 篇；`limit` 为 nil 表示一直取到最后。
    ///   `offset` 超出范围时返回空数组；`offset` 或 `limit` 是负数时抛出 `NoteCoreError.invalid`。
    func listItems(in query: NoteQuery, offset: Int, limit: Int?) async throws -> [NoteListItem]

    /// 侧栏每一行的篇数，见 `NoteCounts`。
    func noteCounts() async throws -> NoteCounts

    // MARK: 写入

    /// 新建或修改笔记本（按 id 判断）。
    func save(_ notebook: Notebook) async throws

    /// 新建笔记及其初始块。
    /// - 标签会被规范化（见 `Tag.normalize`），无效标签被丢弃。
    /// - 块的 version 设为 1，笔记和块的 updatedAt 设为当前时间；笔记的 createdAt 保留传入值。
    /// - 有块的 noteID 不等于 note.id 时抛出 `NoteCoreError.blockNoteMismatch`，什么都不写入。
    /// - id 已存在时抛出 `NoteCoreError.invalid`。
    /// - 父块规则同 `apply`。
    func create(_ note: Note, blocks: [Block]) async throws

    /// 修改笔记的元数据（标题、标签、置顶、所属笔记本等），不涉及块。
    /// createdAt、deletedAt 以存储中的为准，传入的值被忽略；updatedAt 设为当前时间。
    /// 笔记不存在时抛出 `NoteCoreError.notFound`。
    func update(_ note: Note) async throws

    /// 在一个事务里提交一次编辑的所有块变更：全部成功或全部不生效。
    /// - 新块 version 设为 1；已有块 version 加 1。updatedAt 设为当前时间。
    /// - 删除是软删除，子块一并删除；不存在的 id 被忽略。
    /// - 笔记的 updatedAt 同时更新。
    /// - 笔记不存在时抛出 `notFound`；有块的 noteID 不匹配时抛出 `blockNoteMismatch`。
    /// - 块的 parentID 指向一个已存在、但属于其它笔记的块时，抛出 `NoteCoreError.invalid`。
    ///   父块还不存在是允许的（同步时子块可能比父块先到）。
    func apply(_ changes: BlockChangeSet, to note: NoteID) async throws

    /// 移到废纸篓（设置 deletedAt）。
    func moveToTrash(_ id: NoteID) async throws

    /// 从废纸篓恢复。
    func restore(_ id: NoteID) async throws

    /// 永久删除笔记和它的全部块。之后 `note(id)` 返回 nil。
    func deletePermanently(_ id: NoteID) async throws

    // MARK: 订阅

    /// 订阅查询结果：先立即推送一次当前结果，之后每次数据变化都推送新结果；结果没有变化时可以不推送。
    /// 调用方取消迭代（或丢弃 stream）后停止推送。
    func observeNotes(_ query: NoteQuery) -> AsyncStream<[Note]>

    /// 订阅一篇笔记的块，行为同 `observeNotes`。笔记被永久删除后推送空数组，
    /// 即使这篇笔记本来就没有块（订阅方据此知道笔记已不存在）。
    /// 结果没有变化时可以不推送。
    func observeBlocks(of note: NoteID) -> AsyncStream<[Block]>

    /// 订阅列表卡片（全部，不分页），行为同 `observeNotes`。正文改了、预览跟着变了也会推送。
    func observeListItems(_ query: NoteQuery) -> AsyncStream<[NoteListItem]>

    /// 订阅侧栏篇数，行为同 `observeNotes`。
    func observeNoteCounts() -> AsyncStream<NoteCounts>
}

extension NoteRepository {
    /// 全部列表卡片，不分页。
    public func listItems(in query: NoteQuery) async throws -> [NoteListItem] {
        try await listItems(in: query, offset: 0, limit: nil)
    }
}

// MARK: - 附件与手写数据

/// 附件按内容寻址：ref 的 sha256 是内容的 SHA-256（64 位十六进制小写），内容相同的附件只存一份。
/// AttachmentStoreContract 会逐条检查下面写的行为。
public protocol AttachmentStore: Sendable {
    /// 导入文件，返回的 ref 里 fileName 是这个文件的名字，mimeType 按扩展名推断
    /// （推断不出时为 `application/octet-stream`）。
    /// - 内容相同的文件只存一份，返回的 sha256 相同；fileName、mimeType 取这次导入的值。
    /// - 同样的内容并发导入也都成功，存储里仍只有一份完整的内容。
    /// - 读不了文件（不存在、没有权限）时抛错，什么都不写入。
    /// - 沙盒里用户选的文件（安全作用域 URL）由调用方在调用前 `startAccessingSecurityScopedResource()`，
    ///   返回后再 `stopAccessingSecurityScopedResource()`。
    func importFile(at url: URL) async throws -> AttachmentRef
    /// 导入内存里的数据（比如粘贴的图片），去重规则同 `importFile`；fileName、mimeType 原样写进 ref。
    func importData(_ data: Data, fileName: String, mimeType: String) async throws -> AttachmentRef
    /// 附件在本地的位置，读出的字节和导入时完全一致。只看 sha256，不看 fileName 和 mimeType。
    /// - 本地没有这份附件（比如还没同步下来）时抛出 `NoteCoreError.attachmentNotFound`。
    /// - sha256 不是 64 位十六进制小写时抛出 `NoteCoreError.invalid`。
    func url(for ref: AttachmentRef) async throws -> URL
}

/// 手写数据按 drawingID 存取，每份是一个 `PKDrawing.dataRepresentation()`；存储只管字节，不解析内容。
/// InkStoreContract 会逐条检查下面写的行为。
public protocol InkStore: Sendable {
    /// 最后一次保存的数据，字节和保存时完全一致；不存在时抛出 `notFound(drawingID)`。
    func load(_ drawingID: UUID) async throws -> Data
    /// 保存一份数据，已有的直接覆盖。同一份数据并发保存时，之后读出的是其中某一次的完整内容。
    func save(_ drawingID: UUID, data: Data) async throws
}

// MARK: - 搜索、同步、AI

/// SearchServiceContract 会逐条检查下面写的行为。
public protocol SearchService: Sendable {
    /// 在 `query.filter` 选出的笔记里搜 `query.text`。
    /// - 搜标题和正文的文字，不区分大小写。搜索词按空白分成几个词，每个词都要命中（在标题或正文里都行）。
    /// - 结果按 score 降序，每篇笔记最多一条，最多 `query.limit` 条；`totalCount` 是一共命中几篇，不受 limit 限制。
    /// - 加密笔记永远不出现在结果里，也不算进 `totalCount`。
    /// - 正文有命中时 `source` 是 `.body`，`snippet` 从正文里第一个命中处往前留几个字开始截取，前面截掉了文字时以“…”开头；
    ///   只有标题命中时 `source` 是 `.title`，`snippet` 是标题。
    /// - 不管命中在哪里，`title` 都是笔记的标题，`titleHighlights` 标出标题里命中的词。
    /// - 搜索词没有可搜的字（空白、纯标点）或者 `limit` 不大于 0 时，返回 `SearchResults.empty`。
    func search(_ query: SearchQuery) async throws -> SearchResults
}

public protocol SyncService: Sendable {
    func statusUpdates() -> AsyncStream<SyncStatus>
    func syncNow() async
}

public protocol AIService: Sendable {
    /// 向笔记库提问，流式返回答案。
    func ask(_ question: String, scope: NoteQuery.Scope?) -> AsyncThrowingStream<AIAnswerChunk, Error>
    /// 处理一段文字（总结、改写等），流式返回结果。
    func transform(_ text: String, action: AITextAction) -> AsyncThrowingStream<String, Error>
    func relatedNotes(to note: NoteID, limit: Int) async throws -> [Note]
}
