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
}

// MARK: - 附件与手写数据

public protocol AttachmentStore: Sendable {
    /// 导入文件；内容相同的文件只存一份，返回同一个 ref（fileName 可以不同）。
    func importFile(at url: URL) async throws -> AttachmentRef
    func importData(_ data: Data, fileName: String, mimeType: String) async throws -> AttachmentRef
    /// 附件在本地的位置；附件不存在（比如还没同步下来）时抛出 `notFound`。
    func url(for ref: AttachmentRef) async throws -> URL
}

public protocol InkStore: Sendable {
    /// PKDrawing.dataRepresentation() 的数据；不存在时抛出 `notFound`。
    func load(_ drawingID: UUID) async throws -> Data
    func save(_ drawingID: UUID, data: Data) async throws
}

// MARK: - 搜索、同步、AI

public protocol SearchService: Sendable {
    /// 结果按 score 降序。加密笔记永远不出现在结果里。
    func search(_ query: SearchQuery) async throws -> [SearchHit]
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
