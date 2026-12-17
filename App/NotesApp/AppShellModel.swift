import Foundation
import NoteCore
import NoteEditor
import NoteInk
import Observation
import SwiftUI

enum SidebarDestination: Hashable {
    case all
    case pinned
    case trash
    case notebook(NotebookID)
    case tag(String)

    var queryScope: NoteQuery.Scope {
        switch self {
        case .all: .all
        case .pinned: .pinned
        case .trash: .trash
        case .notebook(let id): .notebook(id, includeDescendants: true)
        case .tag(let name): .tag(name)
        }
    }
}

struct NotebookNode: Identifiable {
    let notebook: Notebook
    let children: [NotebookNode]?
    var id: NotebookID { notebook.id }
}

struct TagNode: Identifiable {
    let id: String
    let name: String
    let count: Int
    let children: [TagNode]?
}

struct NoteBlocksState: Equatable {
    let noteID: NoteID
    let blocks: [Block]
}

struct NoteBacklinksState: Equatable {
    let noteID: NoteID
    let backlinks: [LinkHit]
}

@MainActor
@Observable
final class AppShellModel {
    let dependencies: AppDependencies
    let titleDebounceDuration: Duration
    /// 所有手写画布共用的读写入口：保存串行执行，切回笔记时先读还没写完的数据
    let inkLibrary: InkLibrary

    var selection: SidebarDestination? = .all
    var selectedNoteID: NoteID? {
        didSet {
            if let oldValue, oldValue != selectedNoteID {
                scheduleCommitPendingTitle(for: oldValue)
            }
        }
    }
    var sort: NoteQuery.Sort = .updatedDescending
    var kindFilter: NoteKind?
    var searchText: String = ""
    var isSearchPresented: Bool = false

    var notebooks: [Notebook] = []
    var notes: [Note] = []
    var searchSnippets: [NoteID: String] = [:]
    var allActiveNotes: [Note] = []
    var trashedNotes: [Note] = []
    var pendingTitleDrafts: [NoteID: String] = [:]

    private(set) var blocksState: NoteBlocksState?
    private(set) var backlinksState: NoteBacklinksState?

    var pendingPermanentDelete: Note?
    var isPresentingNewNotebook: Bool = false
    var newNotebookParentID: NotebookID?
    var errorMessage: String?

    @ObservationIgnored private var titleDebounceTasks: [NoteID: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var titleDraftRevisions: [NoteID: UInt64] = [:]
    @ObservationIgnored private var noteMutationTails: [NoteID: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var listQueryGeneration: UInt64 = 0
    @ObservationIgnored private var backlinksGeneration: UInt64 = 0
    /// 排队写入失败的次数（退出前据此判断有没有没存上的修改）
    @ObservationIgnored private var failedWriteCount: UInt64 = 0
    /// 排队的写入失败时调用（`ShellModelRegistry` 用它记下关掉的窗口里没存上的修改）
    @ObservationIgnored var onWriteFailed: (@MainActor (AppShellModel) -> Void)?

    /// `flushPendingWrites` 报告没存上的内容时用的名字
    static let unsavedNoteChanges = "笔记的修改"
    static let unsavedInk = "手写的内容"

    init(dependencies: AppDependencies, titleDebounceDuration: Duration = .milliseconds(300)) {
        self.dependencies = dependencies
        self.titleDebounceDuration = titleDebounceDuration
        self.inkLibrary = InkLibrary(store: dependencies.ink)
    }

    var activeDestination: SidebarDestination { selection ?? .all }

    var currentQuery: NoteQuery {
        NoteQuery(
            scope: activeDestination.queryScope,
            kinds: kindFilter.map { [$0] },
            sort: sort,
            pinnedFirst: activeDestination != .trash
        )
    }

    var scopeTaskKey: String {
        "\(activeDestination)|\(sort)|\(String(describing: kindFilter))|\(searchText)"
    }

    var selectedNote: Note? {
        guard let selectedNoteID else { return nil }
        return notes.first { $0.id == selectedNoteID }
            ?? allActiveNotes.first { $0.id == selectedNoteID }
            ?? trashedNotes.first { $0.id == selectedNoteID }
    }

    var selectedBlocks: [Block] {
        guard let selectedNoteID, let blocksState, blocksState.noteID == selectedNoteID else { return [] }
        return blocksState.blocks
    }

    var selectedBacklinks: [LinkHit] {
        guard let selectedNoteID, let backlinksState, backlinksState.noteID == selectedNoteID else { return [] }
        return backlinksState.backlinks
    }

    var isLoadingSelectedDetail: Bool {
        guard let selectedNoteID else { return false }
        return blocksState?.noteID != selectedNoteID
    }

    var pinnedCount: Int { allActiveNotes.count { $0.isPinned } }

    var navigationTitle: String {
        switch activeDestination {
        case .all: "全部笔记"
        case .pinned: "置顶"
        case .trash: "废纸篓"
        case .notebook(let id): notebookName(for: id) ?? "笔记本"
        case .tag(let tag): "#\(tag)"
        }
    }

    var notebookTree: [NotebookNode] {
        let grouped = Dictionary(grouping: notebooks, by: \.parentID)
        func build(parentID: NotebookID?) -> [NotebookNode] {
            (grouped[parentID] ?? []).map { notebook in
                let sub = build(parentID: notebook.id)
                return NotebookNode(notebook: notebook, children: sub.isEmpty ? nil : sub)
            }
        }
        return build(parentID: nil)
    }

    var tagTree: [TagNode] {
        var allPaths: Set<String> = []
        for note in allActiveNotes {
            for tag in note.tags {
                let parts = tag.split(separator: "/").map(String.init)
                for index in parts.indices {
                    allPaths.insert(parts[0...index].joined(separator: "/"))
                }
            }
        }
        func build(prefix: String?) -> [TagNode] {
            let candidates = allPaths.filter { path in
                if let prefix {
                    guard path.hasPrefix(prefix + "/") else { return false }
                    return !path.dropFirst(prefix.count + 1).contains("/")
                }
                return !path.contains("/")
            }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }

            return candidates.map { path in
                let name = path.split(separator: "/").last.map(String.init) ?? path
                let count = allActiveNotes.count { note in
                    note.tags.contains { Tag.tag($0, isWithin: path) }
                }
                let sub = build(prefix: path)
                return TagNode(id: path, name: name, count: count, children: sub.isEmpty ? nil : sub)
            }
        }
        return build(prefix: nil)
    }

    /// 侧栏要显示的全部内容。篇数先按内存里的笔记算，C-22 合并后改用存储层的篇数接口。
    var sidebarSnapshot: SidebarSnapshot {
        func notebookNodes(_ nodes: [NotebookNode]) -> [SidebarSnapshot.Node] {
            nodes.map { node in
                let isInbox = node.notebook.parentID == nil && node.notebook.name == DefaultNotebook.inboxName
                return SidebarSnapshot.Node(
                    destination: .notebook(node.id),
                    title: node.notebook.name,
                    symbol: isInbox ? "tray" : "folder",
                    count: noteCount(in: node.id),
                    children: notebookNodes(node.children ?? [])
                )
            }
        }
        func tagNodes(_ nodes: [TagNode]) -> [SidebarSnapshot.Node] {
            nodes.map { node in
                SidebarSnapshot.Node(
                    destination: .tag(node.id), title: node.name, symbol: nil, count: node.count,
                    children: tagNodes(node.children ?? []))
            }
        }
        return SidebarSnapshot(
            allCount: allActiveNotes.count,
            pinnedCount: pinnedCount,
            trashCount: trashedNotes.count,
            notebooks: notebookNodes(notebookTree),
            tags: tagNodes(tagTree)
        )
    }

    func displayTitle(for note: Note) -> String {
        pendingTitleDrafts[note.id] ?? note.title
    }

    func notebookName(for id: NotebookID) -> String? {
        notebooks.first { $0.id == id }?.name
    }

    func noteTitle(for id: NoteID) -> String {
        let title =
            pendingTitleDrafts[id]
            ?? allActiveNotes.first { $0.id == id }?.title
            ?? trashedNotes.first { $0.id == id }?.title
            ?? ""
        return title.isEmpty ? "未命名笔记" : title
    }

    func noteCount(in notebookID: NotebookID) -> Int {
        var ids: Set<NotebookID> = [notebookID]
        var frontier: Set<NotebookID> = [notebookID]
        while !frontier.isEmpty {
            let children = notebooks.filter { $0.parentID.map(frontier.contains) == true }.map(\.id)
            frontier = Set(children).subtracting(ids)
            ids.formUnion(frontier)
        }
        return allActiveNotes.count { ids.contains($0.notebookID) }
    }

    // MARK: 数据加载与订阅

    func loadNotebooks() async {
        await perform("加载笔记本") {
            notebooks = try await dependencies.repository.notebooks()
        }
    }

    func observeAllActive() async {
        for await latest in dependencies.repository.observeNotes(NoteQuery(scope: .all)) {
            guard !Task.isCancelled else { return }
            allActiveNotes = latest
            if let noteID = selectedNoteID {
                Task { [weak self] in
                    await self?.refreshBacklinks(for: noteID)
                }
            }
        }
    }

    func observeTrash() async {
        for await latest in dependencies.repository.observeNotes(NoteQuery(scope: .trash)) {
            guard !Task.isCancelled else { return }
            trashedNotes = latest
        }
    }

    func observeCurrentList() async {
        listQueryGeneration &+= 1
        let generation = listQueryGeneration
        let expectedKey = scopeTaskKey
        let query = currentQuery
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)

        func isCurrent() -> Bool {
            !Task.isCancelled && listQueryGeneration == generation && scopeTaskKey == expectedKey
        }

        for await latest in dependencies.repository.observeNotes(query) {
            guard isCurrent() else { return }
            if trimmed.isEmpty {
                applyListResult(notes: latest, snippets: [:], error: nil)
            } else {
                do {
                    let searchQuery = SearchQuery(trimmed, scope: query.scope, kinds: query.kinds)
                    let hits = try await dependencies.search.search(searchQuery)
                    guard isCurrent() else { return }
                    var snippets: [NoteID: String] = [:]
                    var orderedIDs: [NoteID] = []
                    for hit in hits where snippets[hit.noteID] == nil {
                        snippets[hit.noteID] = hit.snippet
                        orderedIDs.append(hit.noteID)
                    }
                    let byID = Dictionary(uniqueKeysWithValues: latest.map { ($0.id, $0) })
                    applyListResult(notes: orderedIDs.compactMap { byID[$0] }, snippets: snippets, error: nil)
                } catch {
                    guard isCurrent() else { return }
                    applyListResult(notes: [], snippets: [:], error: "搜索失败：\(error.localizedDescription)")
                }
            }
        }
    }

    func observeSelectedNoteDetail() async {
        guard let targetID = selectedNoteID else {
            blocksState = nil
            backlinksState = nil
            return
        }
        for await latest in dependencies.repository.observeBlocks(of: targetID) {
            guard !Task.isCancelled, selectedNoteID == targetID else { return }
            blocksState = NoteBlocksState(noteID: targetID, blocks: latest)
            await refreshBacklinks(for: targetID)
        }
    }

    func refreshBacklinks(for targetID: NoteID) async {
        backlinksGeneration &+= 1
        let generation = backlinksGeneration
        guard let hits = try? await dependencies.repository.backlinks(to: targetID) else { return }
        guard !Task.isCancelled, selectedNoteID == targetID, backlinksGeneration == generation else { return }
        backlinksState = NoteBacklinksState(noteID: targetID, backlinks: hits)
    }

    private func applyListResult(notes newNotes: [Note], snippets: [NoteID: String], error: String?) {
        searchSnippets = snippets
        notes = newNotes
        if let error { errorMessage = error }
        if let current = selectedNoteID, newNotes.contains(where: { $0.id == current }) {
            return
        }
        selectedNoteID = newNotes.first?.id
    }

    // MARK: 用户操作

    func createNote(kind: NoteKind = .document) async {
        await perform("新建笔记") {
            let notebookID = try await resolveTargetNotebookID()
            var tags: Set<String> = []
            if case .tag(let tag) = activeDestination { tags.insert(tag) }
            let defaultTitle: String =
                switch kind {
                case .document: "未命名笔记"
                case .handwriting: "未命名手写"
                case .whiteboard: "未命名白板"
                }
            let note = Note(
                notebookID: notebookID,
                kind: kind,
                title: defaultTitle,
                tags: tags,
                isPinned: activeDestination == .pinned
            )
            let initialBlocks: [Block] =
                switch kind {
                case .document:
                    [Block(noteID: note.id, sortKey: SortKey.between(nil, nil), content: .paragraph(""))]
                case .handwriting:
                    [
                        Block(
                            noteID: note.id,
                            sortKey: SortKey.between(nil, nil),
                            content: .ink(InkRef(width: 800, height: 1100, paper: .lined))
                        )
                    ]
                case .whiteboard:
                    []
                }
            try await dependencies.repository.create(note, blocks: initialBlocks)
            if activeDestination == .trash { selection = .all }
            if !searchText.isEmpty { searchText = "" }
            if let filter = kindFilter, filter != kind { kindFilter = nil }
            selectedNoteID = note.id
        }
    }

    func createNotebook(name: String, parentID: NotebookID?) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        await perform("新建笔记本") {
            let lastKey = notebooks.filter { $0.parentID == parentID }.last?.sortKey
            let notebook = Notebook(
                parentID: parentID,
                name: trimmed,
                sortKey: SortKey.between(lastKey, nil)
            )
            try await dependencies.repository.save(notebook)
            await loadNotebooks()
            selection = .notebook(notebook.id)
        }
    }

    /// 记录已确认的标题草稿并启动归属模型的防抖保存；切换笔记不会取消该保存。
    func editTitle(of noteID: NoteID, to newTitle: String) {
        guard !trashedNotes.contains(where: { $0.id == noteID }) else { return }
        recordTitleDraft(newTitle, for: noteID)
        cancelTitleDebounce(for: noteID)
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.titleDebounceDuration)
            guard !Task.isCancelled else { return }
            if self.titleDebounceTasks[noteID]?.id == token {
                self.titleDebounceTasks[noteID] = nil
            }
            await self.scheduleCommitPendingTitle(for: noteID)?.value
        }
        titleDebounceTasks[noteID] = (token, task)
    }

    /// 立即提交已确认的标题（例如按下回车或失焦结束编辑时）。
    func commitTitle(of noteID: NoteID, to newTitle: String) async {
        guard !trashedNotes.contains(where: { $0.id == noteID }) else { return }
        if pendingTitleDrafts[noteID] == nil,
            allActiveNotes.first(where: { $0.id == noteID })?.title == newTitle
        {
            return
        }
        recordTitleDraft(newTitle, for: noteID)
        await scheduleCommitPendingTitle(for: noteID)?.value
    }

    /// 立即将指定笔记的待写标题草稿排入该笔记的串行写入队列。
    @discardableResult
    func scheduleCommitPendingTitle(for noteID: NoteID) -> Task<Void, Never>? {
        cancelTitleDebounce(for: noteID)
        guard pendingTitleDrafts[noteID] != nil, titleDraftRevisions[noteID] != nil else { return nil }
        return enqueueNoteActionTask(for: noteID, label: "更新标题") { [self] in
            try await persistPendingTitleIfNeeded(for: noteID)
        }
    }

    func flushAllPendingTitles() {
        for noteID in Array(pendingTitleDrafts.keys) {
            scheduleCommitPendingTitle(for: noteID)
        }
    }

    /// 把这个窗口还没写完的全部写完（退出 App、关窗口时调用）：防抖中的标题立刻提交，
    /// 再等所有排队的写入（正文、标题、置顶、删除、恢复……）和手写保存完成。
    ///
    /// 正文编辑器的 300 毫秒防抖由调用方先冲刷：让编辑器失去焦点（`window.makeFirstResponder(nil)`），
    /// 它会把变更排进这里的写入队列。见 `ShellModelRegistry.flushAll`。
    /// - Returns: 这次冲刷期间写失败的、冲刷完还留着没写的（标题草稿、手写）内容的名字，空数组表示全部存上了。
    ///   之前就写失败的不算在内：开着的窗口当时已经提示过，关掉的窗口由 `ShellModelRegistry` 记着。
    func flushPendingWrites() async -> [String] {
        let failuresBefore = failedWriteCount
        // 让已经排进主线程的提交先跑，比如标题框失去焦点时的 onCommit
        await Task.yield()
        flushAllPendingTitles()
        // 等待期间可能又排进新的写入（比如窗口拆掉时编辑器冲刷防抖），一直等到队列空了
        repeat {
            while let pending = titleDebounceTasks.values.first?.task ?? noteMutationTails.values.first?.task {
                await pending.value
            }
            await inkLibrary.flush()
        } while !titleDebounceTasks.isEmpty || !noteMutationTails.isEmpty

        var unsaved: [String] = []
        if failedWriteCount != failuresBefore || !pendingTitleDrafts.isEmpty { unsaved.append(Self.unsavedNoteChanges) }
        if inkLibrary.pendingSaveCount > 0 { unsaved.append(Self.unsavedInk) }
        return unsaved
    }

    func waitForPendingMutations(of noteID: NoteID) async {
        while true {
            if let debounce = titleDebounceTasks[noteID]?.task {
                await debounce.value
                continue
            }
            if let tail = noteMutationTails[noteID]?.task {
                await tail.value
                continue
            }
            break
        }
    }

    func togglePin(_ noteID: NoteID) async {
        await enqueueNoteMutationTask(for: noteID, label: "切换置顶") { latest in
            latest.isPinned.toggle()
            return true
        }.value
    }

    func moveToTrash(_ noteID: NoteID) async {
        cancelTitleDebounce(for: noteID)
        await enqueueNoteActionTask(for: noteID, label: "移至废纸篓") { [self] in
            // 若有待写标题草稿，先保存标题；保存失败则中止移入废纸篓并保留草稿
            try await persistPendingTitleIfNeeded(for: noteID)
            try await dependencies.repository.moveToTrash(noteID)
        }.value
    }

    func restore(_ noteID: NoteID) async {
        await enqueueNoteActionTask(for: noteID, label: "恢复笔记") { [self] in
            try await dependencies.repository.restore(noteID)
            try await persistPendingTitleIfNeeded(for: noteID)
        }.value
    }

    func deletePermanently(_ noteID: NoteID) async {
        cancelTitleDebounce(for: noteID)
        pendingTitleDrafts[noteID] = nil
        titleDraftRevisions[noteID] = nil
        await enqueueNoteActionTask(for: noteID, label: "永久删除") { [dependencies] in
            try await dependencies.repository.deletePermanently(noteID)
        }.value
    }

    func toggleTodo(_ block: Block) async {
        guard let currentID = selectedNoteID,
            block.noteID == currentID,
            blocksState?.noteID == currentID,
            selectedNote?.isTrashed != true,
            case .todo(let checked, let text) = block.content
        else { return }
        var updated = block
        updated.content = .todo(checked: !checked, text: text)
        await perform("更新待办") {
            guard let latestNote = try await dependencies.repository.note(currentID),
                !latestNote.isTrashed
            else { return }
            try await dependencies.repository.apply(BlockChangeSet(upserts: [updated]), to: currentID)
        }
    }

    /// 将编辑器产生的增量块变更排入对应笔记的串行写入队列，保证切笔记或并发改标题时不丢内容。
    func applyBlockChanges(_ changeSet: BlockChangeSet, to noteID: NoteID) {
        guard !changeSet.isEmpty,
            !trashedNotes.contains(where: { $0.id == noteID })
        else { return }
        enqueueNoteActionTask(for: noteID, label: "保存正文") { [self] in
            guard let latestNote = try await dependencies.repository.note(noteID),
                !latestNote.isTrashed
            else { return }
            try await dependencies.repository.apply(changeSet, to: noteID)
        }
    }

    /// 新建一篇 5000 段落的中英混合长笔记并立即选中，供实机验证 TextKit 2 视口懒布局性能。
    func createStressTestNote(paragraphCount: Int = 5000) async {
        await perform("创建 5000 段压测笔记") {
            let notebookID = try await resolveTargetNotebookID()
            let note = Note(
                notebookID: notebookID,
                kind: .document,
                title: "\(paragraphCount) 段长文档压测（TextKit 2）",
                tags: ["性能压测"]
            )
            let blocks = NoteEditorModule.makeStressTestBlocks(noteID: note.id, count: paragraphCount)
            try await dependencies.repository.create(note, blocks: blocks)
            if activeDestination == .trash { selection = .all }
            if !searchText.isEmpty { searchText = "" }
            if let filter = kindFilter, filter != .document { kindFilter = nil }
            selectedNoteID = note.id
        }
    }

    func navigateToNote(_ id: NoteID) {
        if !notes.contains(where: { $0.id == id }) {
            selection = .all
            kindFilter = nil
            searchText = ""
        }
        selectedNoteID = id
    }

    // MARK: 内部串行写入队列

    private func recordTitleDraft(_ title: String, for noteID: NoteID) {
        titleDraftRevisions[noteID, default: 0] &+= 1
        pendingTitleDrafts[noteID] = title
    }

    private func cancelTitleDebounce(for noteID: NoteID) {
        titleDebounceTasks.removeValue(forKey: noteID)?.task.cancel()
    }

    /// 合并保存当前仍未落库的最新标题草稿；若已被更早任务保存并清空则直接跳过，绝不回写旧快照。
    /// 若笔记已移入废纸篓则保留草稿（恢复后自动重试），仅当笔记已永久删除时才清理。
    private func persistPendingTitleIfNeeded(for noteID: NoteID) async throws {
        guard let targetTitle = pendingTitleDrafts[noteID],
            let targetRevision = titleDraftRevisions[noteID]
        else {
            return
        }
        guard var latest = try await dependencies.repository.note(noteID) else {
            if titleDraftRevisions[noteID] == targetRevision {
                pendingTitleDrafts[noteID] = nil
                titleDraftRevisions[noteID] = nil
            }
            return
        }
        guard !latest.isTrashed else { return }
        if latest.title == targetTitle {
            if titleDraftRevisions[noteID] == targetRevision {
                pendingTitleDrafts[noteID] = nil
            }
            return
        }
        latest.title = targetTitle
        try await dependencies.repository.update(latest)
        if titleDraftRevisions[noteID] == targetRevision {
            pendingTitleDrafts[noteID] = nil
        }
    }

    @discardableResult
    private func enqueueNoteMutationTask(
        for noteID: NoteID,
        label: String,
        transform: @escaping @MainActor (inout Note) -> Bool
    ) -> Task<Void, Never> {
        enqueueNoteActionTask(for: noteID, label: label) { [self] in
            guard var latest = try await dependencies.repository.note(noteID) else {
                pendingTitleDrafts[noteID] = nil
                titleDraftRevisions[noteID] = nil
                return
            }
            guard !latest.isTrashed else { return }
            guard transform(&latest) else { return }
            try await dependencies.repository.update(latest)
        }
    }

    @discardableResult
    private func enqueueNoteActionTask(
        for noteID: NoteID,
        label: String,
        action: @escaping @MainActor () async throws -> Void
    ) -> Task<Void, Never> {
        let token = UUID()
        let previous = noteMutationTails[noteID]?.task
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            if await !self.perform(label, action) {
                self.failedWriteCount &+= 1
                self.onWriteFailed?(self)
            }
            if self.noteMutationTails[noteID]?.id == token {
                self.noteMutationTails[noteID] = nil
            }
        }
        noteMutationTails[noteID] = (token, task)
        return task
    }

    /// - Returns: 成功时为 true；失败时设置 `errorMessage` 并返回 false。
    @discardableResult
    private func perform(_ label: String, _ work: () async throws -> Void) async -> Bool {
        do {
            try await work()
            return true
        } catch {
            errorMessage = "\(label)失败：\(error.localizedDescription)"
            return false
        }
    }

    /// 新建笔记放进哪个笔记本：侧栏选中了某个笔记本就放进它，否则放进默认笔记本（见 `DefaultNotebook`）。
    private func resolveTargetNotebookID() async throws -> NotebookID {
        if case .notebook(let id) = activeDestination { return id }
        let resolved = try await DefaultNotebook.resolve(in: dependencies.repository)
        if resolved.created { await loadNotebooks() }
        return resolved.id
    }
}

/// 默认笔记本。新建笔记时侧栏没选笔记本就放进它；以后恢复笔记时原笔记本已经删了（C-16）、
/// 快速记录存的新笔记（C-19）也都放进它。规则（C-09 定下）：
///
/// 1. 侧栏最上面的顶层笔记本：没有上级的笔记本里，按 `NoteRepository.notebooks()` 的顺序（sortKey 升序）
///    排第一的那个。
/// 2. 一个顶层笔记本都没有时（比如第一次启动），在顶层新建“收件箱”，它就是默认笔记本。
///
/// 不单独记“默认笔记本是哪个”：用户把别的笔记本拖到最上面，默认笔记本就跟着变；删掉收件箱后，
/// 下一个顶层笔记本接替它，一个都不剩时再建一个收件箱。
@MainActor
enum DefaultNotebook {
    static let inboxName = "收件箱"

    /// 上一次 `resolve` 还没完成时，下一次等它完成再读笔记本列表，所以同时只会建一个收件箱。
    private static var tail: Task<Void, Never>?

    /// 规则 1。`notebooks` 按 `NoteRepository.notebooks()` 的顺序。
    static func pick(from notebooks: [Notebook]) -> Notebook? {
        notebooks.first { $0.parentID == nil }
    }

    /// 默认笔记本的 id；没有就按规则 2 新建收件箱。每次都从存储读最新的笔记本列表。
    /// - Returns: `created` 为 true 表示收件箱是这次新建的，调用方要刷新笔记本列表。
    static func resolve(in repository: any NoteRepository) async throws -> (id: NotebookID, created: Bool) {
        let previous = tail
        let task = Task<(id: NotebookID, created: Bool), Error> {
            await previous?.value
            if let existing = pick(from: try await repository.notebooks()) { return (existing.id, false) }
            let inbox = Notebook(name: inboxName, sortKey: SortKey.between(nil, nil))
            try await repository.save(inbox)
            return (inbox.id, true)
        }
        tail = Task { _ = try? await task.value }
        return try await task.value
    }
}

extension FocusedValues {
    @Entry var shellModel: AppShellModel? = nil
}

extension NoteKind {
    var displayName: String {
        switch self {
        case .document: "文字"
        case .handwriting: "手写"
        case .whiteboard: "白板"
        }
    }

    var systemImage: String {
        switch self {
        case .document: "doc.text"
        case .handwriting: "pencil.tip"
        case .whiteboard: "rectangle.on.rectangle"
        }
    }
}
