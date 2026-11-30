import Foundation
import NoteCore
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

    @ObservationIgnored private var titleDebounceTasks: [NoteID: Task<Void, Never>] = [:]
    @ObservationIgnored private var noteMutationTails: [NoteID: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var listQueryGeneration: UInt64 = 0
    @ObservationIgnored private var backlinksGeneration: UInt64 = 0

    init(dependencies: AppDependencies, titleDebounceDuration: Duration = .milliseconds(300)) {
        self.dependencies = dependencies
        self.titleDebounceDuration = titleDebounceDuration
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
        pendingTitleDrafts[noteID] = newTitle
        titleDebounceTasks[noteID]?.cancel()
        titleDebounceTasks[noteID] = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.titleDebounceDuration)
            guard !Task.isCancelled else { return }
            await self.scheduleCommitPendingTitle(for: noteID)?.value
        }
    }

    /// 立即提交已确认的标题（例如按下回车或失焦结束编辑时）。
    func commitTitle(of noteID: NoteID, to newTitle: String) async {
        guard !trashedNotes.contains(where: { $0.id == noteID }) else { return }
        if pendingTitleDrafts[noteID] == nil,
            allActiveNotes.first(where: { $0.id == noteID })?.title == newTitle
        {
            return
        }
        pendingTitleDrafts[noteID] = newTitle
        await scheduleCommitPendingTitle(for: noteID)?.value
    }

    /// 立即将指定笔记的待写标题草稿排入该笔记的串行写入队列。
    @discardableResult
    func scheduleCommitPendingTitle(for noteID: NoteID) -> Task<Void, Never>? {
        titleDebounceTasks.removeValue(forKey: noteID)?.cancel()
        guard let snapshotDraft = pendingTitleDrafts[noteID] else { return nil }
        return enqueueNoteMutationTask(
            for: noteID,
            label: "更新标题",
            transform: { [weak self] latest in
                let targetTitle = self?.pendingTitleDrafts[noteID] ?? snapshotDraft
                guard latest.title != targetTitle else {
                    if self?.pendingTitleDrafts[noteID] == targetTitle {
                        self?.pendingTitleDrafts[noteID] = nil
                    }
                    return false
                }
                latest.title = targetTitle
                return true
            },
            onSaved: { [weak self] saved in
                if self?.pendingTitleDrafts[noteID] == saved.title {
                    self?.pendingTitleDrafts[noteID] = nil
                }
            }
        )
    }

    func flushAllPendingTitles() {
        for noteID in Array(pendingTitleDrafts.keys) {
            scheduleCommitPendingTitle(for: noteID)
        }
    }

    func waitForPendingMutations(of noteID: NoteID) async {
        if let debounce = titleDebounceTasks[noteID] {
            await debounce.value
        }
        while let tail = noteMutationTails[noteID]?.task {
            await tail.value
            if noteMutationTails[noteID]?.task == tail { break }
        }
    }

    func togglePin(_ noteID: NoteID) async {
        await enqueueNoteMutationTask(for: noteID, label: "切换置顶") { latest in
            latest.isPinned.toggle()
            return true
        }.value
    }

    func moveToTrash(_ noteID: NoteID) async {
        scheduleCommitPendingTitle(for: noteID)
        await enqueueNoteActionTask(for: noteID, label: "移至废纸篓") { [dependencies] in
            try await dependencies.repository.moveToTrash(noteID)
        }.value
    }

    func restore(_ noteID: NoteID) async {
        await enqueueNoteActionTask(for: noteID, label: "恢复笔记") { [dependencies] in
            try await dependencies.repository.restore(noteID)
        }.value
    }

    func deletePermanently(_ noteID: NoteID) async {
        titleDebounceTasks.removeValue(forKey: noteID)?.cancel()
        pendingTitleDrafts[noteID] = nil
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

    func navigateToNote(_ id: NoteID) {
        if !notes.contains(where: { $0.id == id }) {
            selection = .all
            kindFilter = nil
            searchText = ""
        }
        selectedNoteID = id
    }

    // MARK: 内部串行写入队列

    @discardableResult
    private func enqueueNoteMutationTask(
        for noteID: NoteID,
        label: String,
        transform: @escaping @MainActor (inout Note) -> Bool,
        onSaved: (@MainActor (Note) -> Void)? = nil
    ) -> Task<Void, Never> {
        enqueueNoteActionTask(for: noteID, label: label) { [self] in
            guard var latest = try await dependencies.repository.note(noteID),
                !latest.isTrashed
            else {
                pendingTitleDrafts[noteID] = nil
                return
            }
            guard transform(&latest) else { return }
            try await dependencies.repository.update(latest)
            onSaved?(latest)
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
            await self.perform(label, action)
            if self.noteMutationTails[noteID]?.id == token {
                self.noteMutationTails[noteID] = nil
            }
        }
        noteMutationTails[noteID] = (token, task)
        return task
    }

    private func perform(_ label: String, _ work: () async throws -> Void) async {
        do {
            try await work()
        } catch {
            errorMessage = "\(label)失败：\(error.localizedDescription)"
        }
    }

    private func resolveTargetNotebookID() async throws -> NotebookID {
        if case .notebook(let id) = activeDestination { return id }
        if let first = notebooks.first { return first.id }
        let inbox = Notebook(name: "收件箱", sortKey: SortKey.between(nil, nil))
        try await dependencies.repository.save(inbox)
        await loadNotebooks()
        return inbox.id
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
