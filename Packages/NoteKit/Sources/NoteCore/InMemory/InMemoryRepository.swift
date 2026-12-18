import Foundation

/// 内存版仓库：数据不落盘，App 重启即丢失。
///
/// 用途：
/// - 前端在后端完成之前开发界面、写 SwiftUI 预览；
/// - 作为 `NoteRepository` 契约的参考实现（G 老师的 GRDB 实现要和它行为一致）；
/// - 单元测试。
public actor InMemoryRepository: NoteRepository {
    private var notebooksByID: [NotebookID: Notebook] = [:]
    private var notesByID: [NoteID: Note] = [:]
    private var blocksByID: [BlockID: Block] = [:]
    /// 列表卡片的预览：和存储层一样，保存块、加解密时算好存着
    private var previewsByNote: [NoteID: NoteListPreview] = [:]

    private var noteObservers: [UUID: (query: NoteQuery, continuation: AsyncStream<[Note]>.Continuation)] = [:]
    private var blockObservers: [UUID: (note: NoteID, continuation: AsyncStream<[Block]>.Continuation)] = [:]
    private var listObservers: [UUID: (query: NoteQuery, continuation: AsyncStream<[NoteListItem]>.Continuation)] =
        [:]
    private var countObservers: [UUID: AsyncStream<NoteCounts>.Continuation] = [:]

    private let now: @Sendable () -> Date

    /// - Parameter now: 时钟，测试时可以注入固定时间
    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    // MARK: 读取

    public func notebooks() async throws -> [Notebook] {
        notebooksByID.values
            .filter { $0.deletedAt == nil }
            .sorted { ($0.sortKey, $0.id.uuidString) < ($1.sortKey, $1.id.uuidString) }
    }

    public func notes(in query: NoteQuery) async throws -> [Note] {
        filteredNotes(query)
    }

    public func note(_ id: NoteID) async throws -> Note? {
        notesByID[id]
    }

    public func blocks(of note: NoteID) async throws -> [Block] {
        guard notesByID[note] != nil else { throw NoteCoreError.notFound(note) }
        return liveBlocks(of: note)
    }

    public func backlinks(to target: NoteID) async throws -> [LinkHit] {
        var hits: [LinkHit] = []
        for block in blocksByID.values where block.deletedAt == nil && block.noteID != target {
            guard let source = notesByID[block.noteID], !source.isTrashed,
                let text = block.content.richText
            else { continue }
            for link in text.noteLinks where link.note == target {
                hits.append(
                    LinkHit(
                        sourceNote: block.noteID,
                        sourceBlock: block.id,
                        targetBlock: link.block,
                        context: text.plainText
                    ))
            }
        }
        return hits.sorted {
            ($0.sourceNote.uuidString, $0.sourceBlock.uuidString) < (
                $1.sourceNote.uuidString, $1.sourceBlock.uuidString
            )
        }
    }

    public func listItems(in query: NoteQuery, offset: Int, limit: Int?) async throws -> [NoteListItem] {
        guard offset >= 0, (limit ?? 0) >= 0 else {
            throw NoteCoreError.invalid("分页参数不能是负数：offset \(offset)，limit \(String(describing: limit))")
        }
        return listItems(query, offset: offset, limit: limit)
    }

    public func noteCounts() async throws -> NoteCounts {
        counts()
    }

    // MARK: 写入

    public func save(_ notebook: Notebook) async throws {
        var notebook = notebook
        notebook.updatedAt = now()
        notebooksByID[notebook.id] = notebook
        notifyObservers()
    }

    public func create(_ note: Note, blocks: [Block]) async throws {
        guard notesByID[note.id] == nil else {
            throw NoteCoreError.invalid("笔记已存在：\(note.id)")
        }
        if let wrong = blocks.first(where: { $0.noteID != note.id }) {
            throw NoteCoreError.blockNoteMismatch(block: wrong.id, expected: note.id)
        }
        try checkParents(of: blocks, in: note.id)
        let t = now()
        var note = note
        note.tags = Self.normalizedTags(note.tags)
        note.updatedAt = t
        notesByID[note.id] = note
        for var block in blocks {
            block.version = 1
            block.updatedAt = t
            block.deletedAt = nil
            blocksByID[block.id] = block
        }
        refreshPreview(of: note.id)
        notifyObservers()
    }

    public func update(_ note: Note) async throws {
        guard let existing = notesByID[note.id] else { throw NoteCoreError.notFound(note.id) }
        var note = note
        note.createdAt = existing.createdAt
        note.deletedAt = existing.deletedAt
        note.tags = Self.normalizedTags(note.tags)
        note.updatedAt = now()
        notesByID[note.id] = note
        if note.isLocked != existing.isLocked { refreshPreview(of: note.id) }
        notifyObservers()
    }

    public func apply(_ changes: BlockChangeSet, to noteID: NoteID) async throws {
        guard var note = notesByID[noteID] else { throw NoteCoreError.notFound(noteID) }
        // 先全部校验，再写入，保证“全部成功或全部不生效”
        for block in changes.upserts {
            if block.noteID != noteID || (blocksByID[block.id].map { $0.noteID != noteID } ?? false) {
                throw NoteCoreError.blockNoteMismatch(block: block.id, expected: noteID)
            }
        }
        try checkParents(of: changes.upserts, in: noteID)
        guard !changes.isEmpty else { return }

        let t = now()
        for var block in changes.upserts {
            block.version = (blocksByID[block.id]?.version ?? 0) + 1
            block.updatedAt = t
            block.deletedAt = nil
            blocksByID[block.id] = block
        }
        for id in descendants(of: changes.deletions, in: noteID) {
            guard var block = blocksByID[id], block.deletedAt == nil else { continue }
            block.deletedAt = t
            block.version += 1
            block.updatedAt = t
            blocksByID[id] = block
        }
        note.updatedAt = t
        notesByID[noteID] = note
        refreshPreview(of: noteID)
        notifyObservers()
    }

    public func moveToTrash(_ id: NoteID) async throws {
        guard var note = notesByID[id] else { throw NoteCoreError.notFound(id) }
        guard note.deletedAt == nil else { return }
        note.deletedAt = now()
        notesByID[id] = note
        notifyObservers()
    }

    public func restore(_ id: NoteID) async throws {
        guard var note = notesByID[id] else { throw NoteCoreError.notFound(id) }
        guard note.deletedAt != nil else { return }
        note.deletedAt = nil
        note.updatedAt = now()
        notesByID[id] = note
        notifyObservers()
    }

    public func deletePermanently(_ id: NoteID) async throws {
        guard notesByID.removeValue(forKey: id) != nil else { throw NoteCoreError.notFound(id) }
        blocksByID = blocksByID.filter { $0.value.noteID != id }
        previewsByNote[id] = nil
        notifyObservers()
    }

    // MARK: 订阅

    public nonisolated func observeNotes(_ query: NoteQuery) -> AsyncStream<[Note]> {
        let (stream, continuation) = AsyncStream<[Note]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let token = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(token) }
        }
        Task { await self.addNoteObserver(token, query: query, continuation: continuation) }
        return stream
    }

    public nonisolated func observeBlocks(of note: NoteID) -> AsyncStream<[Block]> {
        let (stream, continuation) = AsyncStream<[Block]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let token = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(token) }
        }
        Task { await self.addBlockObserver(token, note: note, continuation: continuation) }
        return stream
    }

    public nonisolated func observeListItems(_ query: NoteQuery) -> AsyncStream<[NoteListItem]> {
        let (stream, continuation) = AsyncStream<[NoteListItem]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let token = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(token) }
        }
        Task { await self.addListObserver(token, query: query, continuation: continuation) }
        return stream
    }

    public nonisolated func observeNoteCounts() -> AsyncStream<NoteCounts> {
        let (stream, continuation) = AsyncStream<NoteCounts>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let token = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(token) }
        }
        Task { await self.addCountObserver(token, continuation: continuation) }
        return stream
    }

    private func addNoteObserver(_ token: UUID, query: NoteQuery, continuation: AsyncStream<[Note]>.Continuation) {
        noteObservers[token] = (query, continuation)
        continuation.yield(filteredNotes(query))
    }

    private func addBlockObserver(_ token: UUID, note: NoteID, continuation: AsyncStream<[Block]>.Continuation) {
        blockObservers[token] = (note, continuation)
        continuation.yield(liveBlocks(of: note))
    }

    private func addListObserver(
        _ token: UUID, query: NoteQuery, continuation: AsyncStream<[NoteListItem]>.Continuation
    ) {
        listObservers[token] = (query, continuation)
        continuation.yield(listItems(query, offset: 0, limit: nil))
    }

    private func addCountObserver(_ token: UUID, continuation: AsyncStream<NoteCounts>.Continuation) {
        countObservers[token] = continuation
        continuation.yield(counts())
    }

    private func removeObserver(_ token: UUID) {
        noteObservers[token] = nil
        blockObservers[token] = nil
        listObservers[token] = nil
        countObservers[token] = nil
    }

    private func notifyObservers() {
        for observer in noteObservers.values {
            observer.continuation.yield(filteredNotes(observer.query))
        }
        for observer in blockObservers.values {
            observer.continuation.yield(liveBlocks(of: observer.note))
        }
        for observer in listObservers.values {
            observer.continuation.yield(listItems(observer.query, offset: 0, limit: nil))
        }
        if !countObservers.isEmpty {
            let current = counts()
            for continuation in countObservers.values { continuation.yield(current) }
        }
    }

    // MARK: 内部工具

    /// 父块已存在但属于其它笔记时拒绝；父块还不存在时允许。
    private func checkParents(of blocks: [Block], in note: NoteID) throws {
        for block in blocks {
            if let parentID = block.parentID, let parent = blocksByID[parentID], parent.noteID != note {
                throw NoteCoreError.invalid("块 \(block.id) 的父块 \(parentID) 属于其它笔记")
            }
        }
    }

    private func liveBlocks(of note: NoteID) -> [Block] {
        blocksByID.values
            .filter { $0.noteID == note && $0.deletedAt == nil }
            .sorted { ($0.sortKey, $0.id.uuidString) < ($1.sortKey, $1.id.uuidString) }
    }

    /// ids 以及它们在这篇笔记里的所有子孙块
    private func descendants(of ids: Set<BlockID>, in note: NoteID) -> Set<BlockID> {
        var result = ids.filter { blocksByID[$0]?.noteID == note }
        var frontier = result
        while !frontier.isEmpty {
            let children = blocksByID.values
                .filter { $0.noteID == note && $0.parentID.map(frontier.contains) == true }
                .map(\.id)
            frontier = Set(children).subtracting(result)
            result.formUnion(frontier)
        }
        return result
    }

    private func notebookAndDescendants(_ root: NotebookID) -> Set<NotebookID> {
        var result: Set<NotebookID> = [root]
        var frontier: Set<NotebookID> = [root]
        while !frontier.isEmpty {
            let children = notebooksByID.values
                .filter { $0.deletedAt == nil && $0.parentID.map(frontier.contains) == true }
                .map(\.id)
            frontier = Set(children).subtracting(result)
            result.formUnion(frontier)
        }
        return result
    }

    private func filteredNotes(_ query: NoteQuery) -> [Note] {
        let notebookFilter: Set<NotebookID>? =
            switch query.scope {
            case .notebook(let id, let includeDescendants):
                includeDescendants ? notebookAndDescendants(id) : [id]
            default:
                nil
            }
        let tagFilter: String? =
            if case .tag(let raw) = query.scope { Tag.normalize(raw) ?? "" } else { nil }

        let matches = notesByID.values.filter { note in
            if let kinds = query.kinds, !kinds.contains(note.kind) { return false }
            switch query.scope {
            case .trash:
                return note.isTrashed
            case .all:
                return !note.isTrashed
            case .pinned:
                return !note.isTrashed && note.isPinned
            case .notebook:
                return !note.isTrashed && notebookFilter!.contains(note.notebookID)
            case .tag:
                return !note.isTrashed && note.tags.contains { Tag.tag($0, isWithin: tagFilter!) }
            }
        }

        let pinnedFirst = query.pinnedFirst && query.scope != .trash
        return matches.sorted { a, b in
            if pinnedFirst, a.isPinned != b.isPinned { return a.isPinned }
            switch query.sort {
            case .updatedDescending where a.updatedAt != b.updatedAt:
                return a.updatedAt > b.updatedAt
            case .createdDescending where a.createdAt != b.createdAt:
                return a.createdAt > b.createdAt
            case .titleAscending:
                let order = a.title.localizedStandardCompare(b.title)
                if order != .orderedSame { return order == .orderedAscending }
            default:
                break
            }
            return a.id.uuidString < b.id.uuidString
        }
    }

    private static func normalizedTags(_ tags: Set<String>) -> Set<String> {
        Set(tags.compactMap(Tag.normalize))
    }

    // MARK: 列表卡片和篇数

    /// 按笔记现在的块重算预览。加密笔记不存预览。
    private func refreshPreview(of id: NoteID) {
        guard let note = notesByID[id] else { return }
        previewsByNote[id] = note.isLocked ? nil : NoteListPreview(blocks: liveBlocks(of: id))
    }

    private func listItems(_ query: NoteQuery, offset: Int, limit: Int?) -> [NoteListItem] {
        filteredNotes(query).dropFirst(offset).prefix(limit ?? .max).map {
            NoteListItem(note: $0, preview: previewsByNote[$0.id] ?? .empty)
        }
    }

    private func counts() -> NoteCounts {
        let live = notesByID.values.filter { !$0.isTrashed }
        var counts = NoteCounts(
            all: live.count, pinned: live.count(where: \.isPinned), trash: notesByID.count - live.count)

        var direct: [NotebookID: Int] = [:]
        for note in live { direct[note.notebookID, default: 0] += 1 }
        for notebook in notebooksByID.values where notebook.deletedAt == nil {
            let total = notebookAndDescendants(notebook.id).reduce(0) { $0 + direct[$1, default: 0] }
            if total > 0 { counts.notebooks[notebook.id] = total }
        }

        // 每篇笔记的每个标签连同它的各级上级（“工作/项目a” → “工作”“工作/项目a”），按笔记去重
        var notesByTag: [String: Set<NoteID>] = [:]
        for note in live {
            for tag in note.tags {
                var prefix = ""
                for part in tag.split(separator: "/") {
                    prefix = prefix.isEmpty ? String(part) : prefix + "/" + part
                    notesByTag[prefix, default: []].insert(note.id)
                }
            }
        }
        counts.tags = notesByTag.mapValues(\.count)
        return counts
    }
}
