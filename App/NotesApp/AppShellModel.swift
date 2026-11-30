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

@MainActor
@Observable
final class AppShellModel {
    let dependencies: AppDependencies

    var selection: SidebarDestination? = .all
    var selectedNoteID: NoteID?
    var sort: NoteQuery.Sort = .updatedDescending
    var kindFilter: NoteKind?
    var searchText: String = ""
    var isSearchPresented: Bool = false

    var notebooks: [Notebook] = []
    var notes: [Note] = []
    var searchSnippets: [NoteID: String] = [:]
    var allActiveNotes: [Note] = []
    var trashedNotes: [Note] = []
    var selectedBlocks: [Block] = []
    var selectedBacklinks: [LinkHit] = []

    var pendingPermanentDelete: Note?
    var isPresentingNewNotebook: Bool = false
    var newNotebookParentID: NotebookID?
    var errorMessage: String?

    init(dependencies: AppDependencies) {
        self.dependencies = dependencies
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

    func notebookName(for id: NotebookID) -> String? {
        notebooks.first { $0.id == id }?.name
    }

    func noteTitle(for id: NoteID) -> String {
        let title =
            allActiveNotes.first { $0.id == id }?.title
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
        do {
            notebooks = try await dependencies.repository.notebooks()
        } catch {
            errorMessage = "加载笔记本失败：\(error.localizedDescription)"
        }
    }

    func observeAllActive() async {
        for await latest in dependencies.repository.observeNotes(NoteQuery(scope: .all)) {
            allActiveNotes = latest
            if let noteID = selectedNoteID {
                selectedBacklinks = (try? await dependencies.repository.backlinks(to: noteID)) ?? []
            }
        }
    }

    func observeTrash() async {
        for await latest in dependencies.repository.observeNotes(NoteQuery(scope: .trash)) {
            trashedNotes = latest
        }
    }

    func observeCurrentList() async {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        for await latest in dependencies.repository.observeNotes(currentQuery) {
            if trimmed.isEmpty {
                searchSnippets = [:]
                notes = latest
            } else {
                await applySearch(trimmed, fallbackPool: latest)
            }
            if let current = selectedNoteID, notes.contains(where: { $0.id == current }) {
                continue
            }
            selectedNoteID = notes.first?.id
        }
    }

    func observeSelectedNoteDetail() async {
        guard let noteID = selectedNoteID else {
            selectedBlocks = []
            selectedBacklinks = []
            return
        }
        for await latest in dependencies.repository.observeBlocks(of: noteID) {
            selectedBlocks = latest
            selectedBacklinks = (try? await dependencies.repository.backlinks(to: noteID)) ?? []
        }
    }

    private func applySearch(_ queryText: String, fallbackPool: [Note]) async {
        do {
            let query = SearchQuery(
                queryText,
                scope: activeDestination.queryScope,
                kinds: kindFilter.map { [$0] }
            )
            let hits = try await dependencies.search.search(query)
            var snippets: [NoteID: String] = [:]
            var orderedIDs: [NoteID] = []
            for hit in hits {
                if snippets[hit.noteID] == nil {
                    snippets[hit.noteID] = hit.snippet
                    orderedIDs.append(hit.noteID)
                }
            }
            let byID = Dictionary(uniqueKeysWithValues: fallbackPool.map { ($0.id, $0) })
            searchSnippets = snippets
            notes = orderedIDs.compactMap { byID[$0] }
        } catch {
            errorMessage = "搜索失败：\(error.localizedDescription)"
        }
    }

    // MARK: 用户操作

    func createNote(kind: NoteKind = .document) async {
        do {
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
        } catch {
            errorMessage = "新建笔记失败：\(error.localizedDescription)"
        }
    }

    func createNotebook(name: String, parentID: NotebookID?) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let lastKey = notebooks.filter { $0.parentID == parentID }.last?.sortKey
            let notebook = Notebook(
                parentID: parentID,
                name: trimmed,
                sortKey: SortKey.between(lastKey, nil)
            )
            try await dependencies.repository.save(notebook)
            await loadNotebooks()
            selection = .notebook(notebook.id)
        } catch {
            errorMessage = "新建笔记本失败：\(error.localizedDescription)"
        }
    }

    func updateTitle(of note: Note, to newTitle: String) async {
        guard note.title != newTitle, !note.isTrashed else { return }
        var updated = note
        updated.title = newTitle
        await perform("更新标题") { try await dependencies.repository.update(updated) }
    }

    func togglePin(_ note: Note) async {
        guard !note.isTrashed else { return }
        var updated = note
        updated.isPinned.toggle()
        await perform("切换置顶") { try await dependencies.repository.update(updated) }
    }

    func moveToTrash(_ note: Note) async {
        await perform("移至废纸篓") { try await dependencies.repository.moveToTrash(note.id) }
    }

    func restore(_ note: Note) async {
        await perform("恢复笔记") { try await dependencies.repository.restore(note.id) }
    }

    func deletePermanently(_ note: Note) async {
        await perform("永久删除") { try await dependencies.repository.deletePermanently(note.id) }
    }

    func toggleTodo(_ block: Block) async {
        guard case .todo(let checked, let text) = block.content else { return }
        var updated = block
        updated.content = .todo(checked: !checked, text: text)
        await perform("更新待办") {
            try await dependencies.repository.apply(BlockChangeSet(upserts: [updated]), to: block.noteID)
        }
    }

    private func perform(_ label: String, _ work: () async throws -> Void) async {
        do {
            try await work()
        } catch {
            errorMessage = "\(label)失败：\(error.localizedDescription)"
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
