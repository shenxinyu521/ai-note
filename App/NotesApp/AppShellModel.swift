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
    /// 列表卡片的缩略图
    let thumbnails: NoteThumbnailCache

    var selection: SidebarDestination? = .all {
        didSet {
            fallBackFromMissingTag()
            // 搜索中换了侧栏：笔记本、标签条件跟着侧栏换（docs/04 第 5.2 节）
            if selection != oldValue, isSearching { fillSearchFilterFromSidebar() }
        }
    }
    /// 编辑区显示的笔记（多选时是最后点的那篇）
    var selectedNoteID: NoteID? {
        didSet {
            if let oldValue, oldValue != selectedNoteID {
                scheduleCommitPendingTitle(for: oldValue)
                // 手写数据保存时笔记的修改时间不变，离开这篇时让它的缩略图重画
                if let ink = previews[oldValue]?.ink { thumbnails.invalidate(ink.drawingID) }
            }
            // 从别处改了编辑区的笔记（新建、跳转、列表刷新）时，多选跟着变成只选这一篇
            if let selectedNoteID {
                if !selectedNoteIDs.contains(selectedNoteID) { selectedNoteIDs = [selectedNoteID] }
            } else if !selectedNoteIDs.isEmpty {
                selectedNoteIDs = []
            }
        }
    }
    /// 列表里选中的全部笔记（⌘ 点、⇧ 点多选）。右键菜单、置顶、移到废纸篓对它们一起操作
    var selectedNoteIDs: Set<NoteID> = []
    /// 列表是不是第一响应者：“移到废纸篓”（⌘⌫）只在这时可用，编辑区里 ⌘⌫ 要交回文字系统（docs/04 第 7.2 节）
    var isListFocused = false
    /// 交给编辑区去做的事（菜单、列表按键触发，编辑区收到后执行）
    private(set) var editorCommand: EditorCommandRequest?
    /// 后台保存失败时编辑区顶上的横幅（docs/04 第 5.11 节）
    var saveFailure: SaveFailure?
    /// 调试菜单：手写画布显示测量工具
    var showsInkDebugTools = false

    func send(_ command: EditorCommand) {
        editorCommand = EditorCommandRequest(id: (editorCommand?.id ?? 0) &+ 1, command: command)
    }

    /// 横幅上的“重试”：标题草稿还在，重新排进写入队列
    func retryFailedSaves() {
        saveFailure = nil
        flushAllPendingTitles()
    }
    var sort: NoteQuery.Sort = .updatedDescending
    var kindFilter: NoteKind?
    var searchText: String = "" {
        didSet {
            let wasSearching = !oldValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if !wasSearching, isSearching { searchDidBegin() } else if wasSearching, !isSearching { searchDidEnd() }
        }
    }
    var isSearchPresented: Bool = false
    /// 筛选条的条件，只在搜索时用；开始搜索时按侧栏填上笔记本或标签，搜索结束时清空
    var searchFilter = SearchFilterState()
    /// 一共搜到几篇（不受结果条数限制，列表头部的“找到 N 篇”）
    private(set) var searchTotalCount = 0

    var notebooks: [Notebook] = []
    /// 列表里的笔记（`observeListItems`）。笔记多时限制刷新频率，最多比数据库晚 `listRefreshInterval`，
    /// 所以只用它的顺序和“在不在列表里”；某篇笔记现在是什么状态（标题、置顶、在不在废纸篓）用 `latestNote(_:)`
    var notes: [Note] = [] {
        didSet {
            listNotesByID = Dictionary(notes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            leavingList = leavingList.filter { listNotesByID[$0] != nil }
            pruneSavedTitles()
        }
    }
    /// 列表卡片的摘要、第一张图片、手写画布（C-22 的 `observeListItems`），按笔记 ID
    var previews: [NoteID: NoteListPreview] = [:]
    /// 搜索结果在卡片上要标出的摘要和标题，按笔记 ID
    private(set) var searchHits: [NoteID: SearchCardHighlight] = [:]
    /// 侧栏篇数（C-22 的 `observeNoteCounts`）
    var counts = NoteCounts()
    /// 全部笔记和废纸篓（`observeNotes`，不限制刷新频率）。某篇笔记现在的状态从这里取，见 `latestNote(_:)`
    var allActiveNotes: [Note] = [] {
        didSet {
            activeByID = Dictionary(allActiveNotes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            pruneSavedTitles()
        }
    }
    var trashedNotes: [Note] = [] {
        didSet {
            trashedByID = Dictionary(trashedNotes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            pruneSavedTitles()
        }
    }
    private(set) var listNotesByID: [NoteID: Note] = [:]
    private(set) var activeByID: [NoteID: Note] = [:]
    private(set) var trashedByID: [NoteID: Note] = [:]
    var pendingTitleDrafts: [NoteID: String] = [:]
    /// 刚存好的标题。存好以后列表最多晚 `listRefreshInterval` 才推来新标题，全部笔记也要晚一点；
    /// 这期间卡片和标题框显示这里的，不退回旧标题。列表和全部笔记都跟上了再清掉（`pruneSavedTitles`）。
    /// 和 `pendingTitleDrafts` 分开：那里只放还没存上的，`flushPendingWrites` 靠它判断有没有没存上的修改
    private(set) var savedTitles: [NoteID: SavedTitle] = [:]

    private(set) var blocksState: NoteBlocksState?
    private(set) var backlinksState: NoteBacklinksState?

    /// 等用户确认永久删除的笔记（多选时是几篇）
    var pendingPermanentDelete: [Note] = []
    var isPresentingNewNotebook: Bool = false
    var newNotebookParentID: NotebookID?
    var errorMessage: String?

    @ObservationIgnored private var titleDebounceTasks: [NoteID: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var titleDraftRevisions: [NoteID: UInt64] = [:]
    @ObservationIgnored private var noteMutationTails: [NoteID: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var listQueryGeneration: UInt64 = 0
    /// 正在移出列表的笔记（移到废纸篓、恢复、永久删除）：列表有限频，它们可能还留在列表里，选相邻的那篇时跳过。
    /// 列表里没有它了、或者操作失败了，就从这里拿掉
    @ObservationIgnored private var leavingList: Set<NoteID> = []
    /// 存储层推来过篇数（之前侧栏还没有标签，不能据此判断选中的标签在不在）
    @ObservationIgnored private var hasCounts = false
    /// 搜索词停顿多久后才搜（docs/04 第 5.2 节）
    @ObservationIgnored var searchDebounce: Duration = .milliseconds(150)
    /// 列表篇数到了 `listRefreshThrottleCount`，两次刷新之间至少隔这么久（见 `observeCurrentList`）
    @ObservationIgnored var listRefreshInterval: Duration = .seconds(1)
    @ObservationIgnored var listRefreshThrottleCount = 2_000
    /// 上一次真正查询时的搜索词（去掉首尾空白）：搜索词没变时不用再等防抖
    @ObservationIgnored private var lastQueriedSearchText: String?
    /// 开始搜索前编辑区显示的笔记，esc 时回到这里（见 `searchDidEnd`）
    @ObservationIgnored private var selectionBeforeSearch: NoteID?
    /// 搜索中用户自己在列表里选过笔记（点击、上下键）：结束搜索时留在选的这篇，不回到搜索前的那篇
    @ObservationIgnored private var pickedNoteDuringSearch = false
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
        self.thumbnails = NoteThumbnailCache(attachments: dependencies.attachments, inkLibrary: inkLibrary)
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
        let filter = isSearching ? "\(searchFilter)" : ""
        return "\(activeDestination)|\(sort)|\(String(describing: kindFilter))|\(searchText)|\(filter)"
    }

    var selectedNote: Note? {
        selectedNoteID.flatMap(latestNote)
    }

    /// 某篇笔记现在的状态：先看不限频的全部笔记和废纸篓，都没有（比如刚新建、推送还没到）再看列表。
    ///
    /// 两边都有时是刚移进或移出废纸篓、另一边还没推来：恢复会更新修改时间，所以取修改时间新的；
    /// 移到废纸篓不改修改时间，一样新时取废纸篓里的
    func latestNote(_ id: NoteID) -> Note? {
        switch (activeByID[id], trashedByID[id]) {
        case let (active?, trashed?): active.updatedAt > trashed.updatedAt ? active : trashed
        case let (active?, nil): active
        case let (nil, trashed?): trashed
        case (nil, nil): listNotesByID[id]
        }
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

    var pinnedCount: Int { counts.pinned }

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

    /// 标签树：存储层的篇数里每个标签都有键，包括只作为上级出现的（只有“工作/项目a”时也有“工作”）
    var tagTree: [TagNode] {
        let children = Dictionary(grouping: counts.tags.keys) { path -> String? in
            path.lastIndex(of: "/").map { String(path[..<$0]) }
        }
        func build(prefix: String?) -> [TagNode] {
            (children[prefix] ?? [])
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                .map { path in
                    let name = path.split(separator: "/").last.map(String.init) ?? path
                    let sub = build(prefix: path)
                    return TagNode(
                        id: path, name: name, count: counts.tags[path, default: 0], children: sub.isEmpty ? nil : sub)
                }
        }
        return build(prefix: nil)
    }

    /// 侧栏要显示的全部内容。篇数用存储层算好的（`counts`）。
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
            allCount: counts.all,
            pinnedCount: counts.pinned,
            trashCount: counts.trash,
            notebooks: notebookNodes(notebookTree),
            tags: tagNodes(tagTree)
        )
    }

    /// 卡片和标题框显示的标题：还没存上的草稿、刚存好的标题，都没有时是 `note` 自己的
    func displayTitle(for note: Note) -> String {
        pendingTitleDrafts[note.id] ?? savedTitles[note.id]?.title ?? note.title
    }

    func notebookName(for id: NotebookID) -> String? {
        notebooks.first { $0.id == id }?.name
    }

    /// 笔记本的完整路径：“工作 / 项目 A”
    func notebookPath(for id: NotebookID) -> String {
        let byID = Dictionary(notebooks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var names: [String] = []
        var visited: Set<NotebookID> = []
        var current: NotebookID? = id
        while let currentID = current, visited.insert(currentID).inserted, let notebook = byID[currentID] {
            names.append(notebook.name)
            current = notebook.parentID
        }
        return names.reversed().joined(separator: " / ")
    }

    func noteTitle(for id: NoteID) -> String {
        let title = pendingTitleDrafts[id] ?? savedTitles[id]?.title ?? latestNote(id)?.title ?? ""
        return title.isEmpty ? "未命名笔记" : title
    }

    /// 笔记本的篇数，含子笔记本里的
    func noteCount(in notebookID: NotebookID) -> Int {
        counts.notebooks[notebookID, default: 0]
    }

    // MARK: 数据加载与订阅

    /// 首次启动：建好收件箱和欢迎笔记并选中（docs/04 第 5.10 节）
    func prepareFirstLaunchIfNeeded(defaults: UserDefaults = .standard) async {
        do {
            guard
                let welcome = try await FirstLaunch.prepareIfNeeded(
                    repository: dependencies.repository, defaults: defaults)
            else { return }
            await loadNotebooks()
            selection = .all
            selectedNoteID = welcome.id
        } catch {
            errorMessage = "欢迎笔记没建成：\(error.localizedDescription)。不影响使用，按 ⌘N 可以新建笔记。"
        }
    }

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

    func observeCounts() async {
        for await latest in dependencies.repository.observeNoteCounts() {
            guard !Task.isCancelled else { return }
            hasCounts = true
            if counts != latest {
                counts = latest
                fallBackFromMissingTag()
            }
        }
    }

    /// 侧栏选中的标签已经没有笔记了（比如唯一带它的笔记移到了废纸篓），侧栏里就没有这一行，
    /// 高亮和列表会对不上：退到还在的上级标签，都不在就退到全部笔记
    private func fallBackFromMissingTag() {
        guard hasCounts, case .tag(var tag) = selection, counts.tags[tag] == nil else { return }
        while let slash = tag.lastIndex(of: "/") {
            tag = String(tag[..<slash])
            if counts.tags[tag] != nil {
                selection = .tag(tag)
                return
            }
        }
        selection = .all
    }

    /// 刚存好的标题，列表和全部笔记都跟上了就清掉：那边的标题一样了，或者修改时间不早于存的时候
    /// （存好以后别处又改了）。哪边没有这篇也算跟上了（不在这个范围里、已经永久删除）
    private func pruneSavedTitles() {
        guard !savedTitles.isEmpty else { return }
        for (id, saved) in savedTitles {
            func caughtUp(_ note: Note?) -> Bool {
                note.map { $0.title == saved.title || $0.updatedAt >= saved.savedAt } ?? true
            }
            let stored = activeByID[id] ?? trashedByID[id]
            if caughtUp(listNotesByID[id]), caughtUp(stored) { savedTitles[id] = nil }
        }
    }

    func observeCurrentList() async {
        listQueryGeneration &+= 1
        let generation = listQueryGeneration
        let expectedKey = scopeTaskKey
        let trimmed = trimmedSearchText
        // 搜索时订阅的列表要包含筛选条件可能搜到的全部笔记，结果按笔记 ID 从里面取卡片（见 `searchListQuery`）
        let query = trimmed.isEmpty ? currentQuery : searchListQuery

        func isCurrent() -> Bool {
            !Task.isCancelled && listQueryGeneration == generation && scopeTaskKey == expectedKey
        }

        // 搜索词改了先停一下再搜，连续打字时只搜最后一次（改搜索词会取消这个任务重新开始）。
        // 只切了范围、排序或筛选条件时搜索词没变，直接搜：等的这段时间列表里还是上一个范围的结果
        if !trimmed.isEmpty, trimmed != lastQueriedSearchText {
            try? await Task.sleep(for: searchDebounce)
            guard isCurrent() else { return }
        }
        lastQueriedSearchText = trimmed

        var selectionChangedWhileWaiting = false
        for await latest in dependencies.repository.observeListItems(query) {
            guard isCurrent() else { return }
            let keepsSelection = selectionChangedWhileWaiting
            selectionChangedWhileWaiting = false
            if trimmed.isEmpty {
                applyListResult(items: latest, keepsSelection: keepsSelection)
            } else {
                do {
                    // 每次都按现在的时间换算日期条件：开着 App 过了零点，“今天”也跟着变
                    let results = try await dependencies.search.search(searchQuery(text: trimmed, now: .now))
                    guard isCurrent() else { return }
                    // 按结果的顺序排，每篇一条
                    var highlights: [NoteID: SearchCardHighlight] = [:]
                    var orderedIDs: [NoteID] = []
                    for hit in results.hits where highlights[hit.noteID] == nil {
                        orderedIDs.append(hit.noteID)
                        highlights[hit.noteID] = SearchCardHighlight(hit)
                    }
                    let byID = Dictionary(latest.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    applyListResult(
                        items: orderedIDs.compactMap { byID[$0] },
                        search: (highlights, results.totalCount), keepsSelection: keepsSelection)
                } catch {
                    guard isCurrent() else { return }
                    applyListResult(
                        items: [], search: ([:], 0), error: "搜索失败：\(error.localizedDescription)",
                        keepsSelection: keepsSelection)
                }
            }
            // 笔记多的时候限制刷新频率。存储层每次保存都重查全部卡片，编辑器自动保存会一直触发；
            // 主线程每次要重算全部卡片、和表格里的逐行比对（1 万篇 Debug 约 40 ms）。刷完等一会儿再取下一个，
            // 这期间的变化 AsyncStream 只留最新的一次，所以不会漏，最多晚 `listRefreshInterval` 显示
            if latest.count >= listRefreshThrottleCount {
                let selectedBefore = selectedNoteID
                try? await Task.sleep(for: listRefreshInterval)
                // 等的时候选中变了（比如新建了一篇）：AsyncStream 里留着的可能是那之前的结果，还没有这篇
                // （存储层的推送是异步的，写完返回时新结果不一定已经到了）。下一次刷新不要因为列表里找不到它
                // 就把选中挪走，再下一次就是新结果了
                selectionChangedWhileWaiting = selectedNoteID != selectedBefore
            }
        }
    }

    /// 开始搜索（搜索词从空变成不空）：记下编辑区的笔记，按侧栏填筛选条
    private func searchDidBegin() {
        selectionBeforeSearch = selectedNoteID
        pickedNoteDuringSearch = false
        searchFilter = SearchFilterState()
        fillSearchFilterFromSidebar()
    }

    /// 结束搜索（esc、点搜索框的 ×、删光搜索词）：清空筛选条，回到搜索前的位置。
    /// 搜索中自己选过笔记的，留在选的那篇（找到了要找的笔记）；没选过的，回到搜索前编辑区的那篇。
    /// 列表回到侧栏的范围，选中的笔记在里面时会滚到它（`NoteListTable` 按选中滚动）
    private func searchDidEnd() {
        searchFilter = SearchFilterState()
        searchHits = [:]
        searchTotalCount = 0
        if !pickedNoteDuringSearch, let previous = selectionBeforeSearch, latestNote(previous) != nil {
            selectedNoteID = previous
        }
        selectionBeforeSearch = nil
        pickedNoteDuringSearch = false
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

    /// - Parameters:
    ///   - search: 搜索时的卡片高亮和一共搜到几篇；不在搜索时是 nil
    ///   - keepsSelection: 列表里找不到选中的笔记时也不挪走选中（这次的结果可能比选中旧）
    private func applyListResult(
        items: [NoteListItem], search: (highlights: [NoteID: SearchCardHighlight], total: Int)? = nil,
        error: String? = nil, keepsSelection: Bool = false
    ) {
        let newNotes = items.map(\.note)
        searchHits = search?.highlights ?? [:]
        searchTotalCount = search?.total ?? 0
        previews = Dictionary(items.map { ($0.id, $0.preview) }, uniquingKeysWith: { first, _ in first })
        notes = newNotes
        if let error { errorMessage = error }
        let visible = Set(newNotes.map(\.id))
        if !selectedNoteIDs.isSubset(of: visible) { selectedNoteIDs.formIntersection(visible) }
        if let current = selectedNoteID, visible.contains(current) {
            selectedNoteIDs.insert(current)
            return
        }
        if keepsSelection, selectedNoteID != nil { return }
        selectedNoteID = newNotes.first?.id
    }

    // MARK: 列表

    /// 列表里选中变了（点击、⌘ 点、⇧ 点、上下键）
    func selectNotes(_ ids: Set<NoteID>, primary: NoteID?) {
        if isSearching { pickedNoteDuringSearch = true }
        selectedNoteIDs = ids
        let primary = primary.flatMap { ids.contains($0) ? $0 : nil } ?? notes.first { ids.contains($0.id) }?.id
        if selectedNoteID != primary { selectedNoteID = primary }
    }

    /// 选中的笔记，按列表里的顺序；状态是现在的（`latestNote`）。列表还没跟上的（刚新建的）排在最后
    var selectedNotes: [Note] {
        guard !selectedNoteIDs.isEmpty else { return [] }
        var remaining = selectedNoteIDs
        var result: [Note] = []
        for note in notes where remaining.remove(note.id) != nil {
            result.append(latestNote(note.id) ?? note)
        }
        result += remaining.compactMap(latestNote)
        return result
    }

    /// 有没有选中的笔记（“更多”菜单可不可以点）。不用排顺序，比 `selectedNotes` 快
    var hasSelectedNotes: Bool {
        selectedNoteIDs.contains { latestNote($0) != nil }
    }

    /// 列表的行：分组标题和卡片（docs/04 第 2 节）。
    ///
    /// - 按修改时间、创建时间排：“置顶 / 今天 / 本周 / 更早”。
    /// - 按标题排：有置顶时分“置顶”和“笔记”两组。
    /// - 搜索结果按相关程度排、废纸篓按删除时间排，都不分组。
    func listRows(now: Date, calendar: Calendar = .current) -> [NoteListRow] {
        let inTrash = activeDestination == .trash
        let notebookNames = Dictionary(notebooks.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let startOfToday = calendar.startOfDay(for: now)
        let startOfWeek = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? startOfToday
        let showsPinnedGroup = !inTrash && activeDestination != .pinned

        var rows: [NoteListRow] = []
        rows.reserveCapacity(notes.count + 4)
        var currentGroup: String?
        for note in notes {
            let date: Date =
                if inTrash { note.deletedAt ?? note.updatedAt } else if sort == .createdDescending {
                    note.createdAt
                } else { note.updatedAt }
            if !isSearching, !inTrash {
                let group: String
                if showsPinnedGroup, note.isPinned {
                    group = "置顶"
                } else if sort == .titleAscending {
                    group = "笔记"
                } else if date >= startOfToday {
                    group = "今天"
                } else if date >= startOfWeek {
                    group = "本周"
                } else {
                    group = "更早"
                }
                if group != currentGroup {
                    // 按标题排又没有置顶时不需要“笔记”这个标题
                    if !(group == "笔记" && currentGroup == nil) { rows.append(.header(group)) }
                    currentGroup = group
                }
            }
            let preview = previews[note.id] ?? .empty
            let title = displayTitle(for: note)
            // 搜索命中：摘要换成命中处的片段，标题和摘要里命中的词标出来（docs/04 第 5.2 节）
            let hit = isSearching ? searchHits[note.id] : nil
            let titleHighlights = hit.flatMap { $0.title.text == title ? $0.title.ranges : nil } ?? []
            rows.append(
                .note(
                    NoteCardContent(
                        note: note, title: title, notebookName: notebookNames[note.notebookID],
                        snippet: hit?.snippet?.text ?? Self.cardSnippet(note: note, preview: preview),
                        thumbnail: Self.cardThumbnail(note: note, preview: preview), date: date,
                        titleHighlights: titleHighlights, snippetHighlights: hit?.snippet?.ranges ?? [])))
        }
        return rows
    }

    /// 卡片上的摘要（docs/04 第 2 节）：文字笔记是正文开头；手写、白板只写类型；加密笔记看不到正文，写“已加密”
    static func cardSnippet(note: Note, preview: NoteListPreview) -> String? {
        if note.isLocked { return "已加密" }
        switch note.kind {
        case .document: return preview.summary.isEmpty ? nil : preview.summary
        case .handwriting: return "手写"
        case .whiteboard: return "白板"
        }
    }

    /// 卡片右边的缩略图：第一张图片，没有图片时是手写画布。加密笔记的预览是空的，没有缩略图
    static func cardThumbnail(note: Note, preview: NoteListPreview) -> NoteThumbnail? {
        guard !note.isLocked, note.kind != .whiteboard else { return nil }
        return preview.firstImage.map(NoteThumbnail.image) ?? preview.ink.map(NoteThumbnail.ink)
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
        guard latestNote(noteID)?.isTrashed != true else { return }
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
        guard latestNote(noteID)?.isTrashed != true else { return }
        if pendingTitleDrafts[noteID] == nil, (savedTitles[noteID]?.title ?? latestNote(noteID)?.title) == newTitle {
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
        await moveToTrash([noteID])
    }

    func restore(_ noteID: NoteID) async {
        await restore([noteID])
    }

    func deletePermanently(_ noteID: NoteID) async {
        await deletePermanently([noteID])
    }

    // MARK: 对选中的几篇笔记一起操作

    /// 置顶 / 取消置顶选中的笔记
    func togglePinForSelection() async {
        await togglePin(selectedNotes.map(\.id))
    }

    /// 置顶 / 取消置顶：里面有没置顶的就全部置顶，否则全部取消
    func togglePin(_ ids: [NoteID]) async {
        let targets = notes(withIDs: ids).filter { !$0.isTrashed }
        guard !targets.isEmpty else { return }
        await setPinned(targets.map(\.id), pinned: !targets.allSatisfy(\.isPinned))
    }

    /// 这几篇里有没有没置顶的（菜单写“置顶”还是“取消置顶”）
    func shouldPin(_ ids: [NoteID]) -> Bool {
        !notes(withIDs: ids).allSatisfy(\.isPinned)
    }

    /// 这几篇笔记现在的状态
    private func notes(withIDs ids: [NoteID]) -> [Note] {
        ids.compactMap(latestNote)
    }

    func setPinned(_ ids: [NoteID], pinned: Bool) async {
        let tasks = ids.map { id in
            enqueueNoteMutationTask(for: id, label: pinned ? "置顶" : "取消置顶") { latest in
                guard latest.isPinned != pinned else { return false }
                latest.isPinned = pinned
                return true
            }
        }
        for task in tasks { await task.value }
    }

    func moveSelectionToTrash() async {
        await moveToTrashFromList(selectedNotes.filter { !$0.isTrashed }.map(\.id))
    }

    /// 从列表移到废纸篓。动到选中的笔记时先把选中挪到下一篇（像访达、备忘录那样），列表刷新时不会跳回第一篇
    func moveToTrashFromList(_ ids: [NoteID]) async {
        guard !ids.isEmpty else { return }
        selectNeighborIfNeeded(excluding: Set(ids))
        await moveToTrash(ids)
    }

    func moveToTrash(_ ids: [NoteID]) async {
        let tasks = ids.map { id in
            cancelTitleDebounce(for: id)
            leavingList.insert(id)
            return enqueueNoteActionTask(for: id, label: "移到废纸篓") { [self] in
                try await leavingListUnlessFailed(id) {
                    // 若有待写标题草稿，先保存标题；保存失败则中止移入废纸篓并保留草稿
                    try await persistPendingTitleIfNeeded(for: id)
                    try await dependencies.repository.moveToTrash(id)
                }
            }
        }
        for task in tasks { await task.value }
    }

    func restoreSelection() async {
        await restoreFromList(selectedNotes.filter(\.isTrashed).map(\.id))
    }

    func restoreFromList(_ ids: [NoteID]) async {
        guard !ids.isEmpty else { return }
        selectNeighborIfNeeded(excluding: Set(ids))
        await restore(ids)
    }

    /// 弹窗确认永久删除（废纸篓里的笔记）
    func requestPermanentDelete(_ ids: [NoteID]) {
        pendingPermanentDelete = notes(withIDs: ids).filter(\.isTrashed)
    }

    func restore(_ ids: [NoteID]) async {
        let tasks = ids.map { id in
            leavingList.insert(id)
            return enqueueNoteActionTask(for: id, label: "恢复笔记") { [self] in
                try await leavingListUnlessFailed(id) { try await dependencies.repository.restore(id) }
                try await persistPendingTitleIfNeeded(for: id)
            }
        }
        for task in tasks { await task.value }
    }

    /// 弹窗确认后永久删除（废纸篓里的笔记）
    func deletePermanentlyFromList(_ ids: [NoteID]) async {
        pendingPermanentDelete = []
        guard !ids.isEmpty else { return }
        selectNeighborIfNeeded(excluding: Set(ids))
        await deletePermanently(ids)
    }

    func deletePermanently(_ ids: [NoteID]) async {
        let tasks = ids.map { id in
            cancelTitleDebounce(for: id)
            leavingList.insert(id)
            return enqueueNoteActionTask(for: id, label: "永久删除") { [self] in
                try await leavingListUnlessFailed(id) {
                    // 唯一不能撤销的操作：真正删之前再读一次，已经不在废纸篓里（比如排队时被恢复了）就不删
                    guard let latest = try await dependencies.repository.note(id), latest.isTrashed else {
                        leavingList.remove(id)
                        return
                    }
                    try await dependencies.repository.deletePermanently(id)
                    pendingTitleDrafts[id] = nil
                    titleDraftRevisions[id] = nil
                    savedTitles[id] = nil
                }
            }
        }
        for task in tasks { await task.value }
    }

    /// 把笔记移出列表的操作：失败时笔记还在列表里，不再当成“正在移出”
    private func leavingListUnlessFailed(_ id: NoteID, _ work: () async throws -> Void) async throws {
        do {
            try await work()
        } catch {
            leavingList.remove(id)
            throw error
        }
    }

    /// 要动的笔记里有选中的：改选列表里它们之后的第一篇，后面没有就选前面最近的一篇。
    ///
    /// 列表有限频，可能还留着刚移走的笔记（连按 ⌫ 时上一篇还在列表里）：正在移出列表的、
    /// 现在已经不属于这个范围的（不在废纸篓里却在废纸篓列表里，或者反过来）都跳过
    private func selectNeighborIfNeeded(excluding excluded: Set<NoteID>) {
        guard !selectedNoteIDs.isDisjoint(with: excluded),
            let lastIndex = notes.lastIndex(where: { excluded.contains($0.id) })
        else { return }
        let inTrash = activeDestination == .trash
        func canSelect(_ note: Note) -> Bool {
            !excluded.contains(note.id) && !leavingList.contains(note.id) && latestNote(note.id)?.isTrashed == inTrash
        }
        let next = notes[(lastIndex + 1)...].first(where: canSelect) ?? notes[..<lastIndex].last(where: canSelect)
        selectedNoteIDs = next.map { [$0.id] } ?? []
        selectedNoteID = next?.id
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
        guard !changeSet.isEmpty, latestNote(noteID)?.isTrashed != true else { return }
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
        if listNotesByID[id] == nil {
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
        // 在写之前取时间：存储层写进去的修改时间不会早于它，`pruneSavedTitles` 据此判断列表跟上了没有
        let savedAt = Date.now
        guard var latest = try await dependencies.repository.note(noteID) else {
            if titleDraftRevisions[noteID] == targetRevision {
                pendingTitleDrafts[noteID] = nil
                titleDraftRevisions[noteID] = nil
            }
            return
        }
        guard !latest.isTrashed else { return }
        if latest.title != targetTitle {
            latest.title = targetTitle
            try await dependencies.repository.update(latest)
        }
        if titleDraftRevisions[noteID] == targetRevision {
            // 草稿清掉以后标题框和卡片显示刚存好的，不退回列表里的旧标题（列表可能还没跟上）
            savedTitles[noteID] = SavedTitle(title: targetTitle, savedAt: savedAt)
            pendingTitleDrafts[noteID] = nil
            pruneSavedTitles()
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
            if await !self.perform(label, reportsAsAlert: !SaveFailure.isBackgroundSave(label), noteID: noteID, action)
            {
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

    /// - Parameters:
    ///   - reportsAsAlert: false 表示后台保存，失败时显示横幅（`saveFailure`），不弹窗打断打字。
    ///   - noteID: 后台保存的是哪篇笔记，横幅上要说清楚（失败时可能已经切到别的笔记了）
    /// - Returns: 成功时为 true；失败时设置 `errorMessage` 或 `saveFailure` 并返回 false。
    @discardableResult
    private func perform(
        _ label: String, reportsAsAlert: Bool = true, noteID: NoteID? = nil, _ work: () async throws -> Void
    ) async -> Bool {
        do {
            try await work()
            return true
        } catch {
            if reportsAsAlert {
                errorMessage = "\(label)失败：\(error.localizedDescription)"
            } else {
                let note = noteID.map { SaveFailure.FailedNote(id: $0, title: noteTitle(for: $0)) }
                saveFailure = SaveFailure(
                    label: label, reason: error.localizedDescription, note: note, existing: saveFailure)
            }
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

/// 交给编辑区去做的事
enum EditorCommand: Equatable {
    /// 键盘焦点交给正文（列表里按 ↩）
    case focus
    /// 在当前笔记里查找（⌘F）
    case find
    /// 选文件插入图片（⇧⌘I、工具栏“插入图片”）
    case insertImage
    /// 调试菜单：插入一张生成的示例图片
    case insertSampleImage
}

/// 刚存好的标题和存的时间（见 `AppShellModel.savedTitles`）
struct SavedTitle: Equatable {
    let title: String
    let savedAt: Date
}

struct EditorCommandRequest: Equatable {
    let id: UInt64
    let command: EditorCommand
}

/// 后台保存失败（正文、标题），编辑区顶上横幅显示。只写确实成立的：
/// 标题草稿还在内存里，点“重试”会再存一次；正文写失败后要等 C-17 才能补写，所以只提醒用户先留一份。
struct SaveFailure: Equatable {
    struct FailedNote: Equatable {
        let id: NoteID
        /// 出错时的标题
        let title: String
    }

    /// 有没有正文没存上
    var bodyFailed: Bool
    /// 有没有标题没存上
    var titleFailed: Bool
    var reason: String
    /// 正文没存上的笔记，按出错先后
    var bodyNotes: [FailedNote] = []
    /// 标题没存上的笔记，按出错先后
    var titleNotes: [FailedNote] = []

    static let bodyLabel = "保存正文"
    static let titleLabel = "更新标题"

    static func isBackgroundSave(_ label: String) -> Bool {
        label == bodyLabel || label == titleLabel
    }

    init(label: String, reason: String, note: FailedNote? = nil, existing: SaveFailure?) {
        bodyFailed = (existing?.bodyFailed ?? false) || label == Self.bodyLabel
        titleFailed = (existing?.titleFailed ?? false) || label == Self.titleLabel
        self.reason = reason
        bodyNotes = existing?.bodyNotes ?? []
        titleNotes = existing?.titleNotes ?? []
        if let note {
            if label == Self.bodyLabel, !bodyNotes.contains(where: { $0.id == note.id }) { bodyNotes.append(note) }
            if label == Self.titleLabel, !titleNotes.contains(where: { $0.id == note.id }) { titleNotes.append(note) }
        }
    }

    /// 横幅上的话。`currentNoteID` 是编辑区现在显示的笔记：正文没存上的只有它时，改动还在编辑器里，
    /// 提醒先复制一份；没存上的是别的笔记时，切走以后编辑器已经换成库里的内容，那些改动看不到了，不能说“还看得到”
    func message(currentNoteID: NoteID?) -> String {
        let reason = reason.trimmingCharacters(in: CharacterSet(charactersIn: "。. "))
        if bodyFailed {
            let others = bodyNotes.filter { $0.id != currentNoteID }
            if others.isEmpty {
                return "最近的修改没存上：\(reason)。窗口里还看得到，先复制一份留着，不要关掉这篇笔记。"
            }
            return "\(Self.names(others))最近的修改没存上：\(reason)。切回去看看少了哪些，需要的话重新写一下。"
        }
        let others = titleNotes.filter { $0.id != currentNoteID }
        let what = others.isEmpty ? "标题的修改" : "\(Self.names(others))的标题"
        return "\(what)还没存上：\(reason)。内容还在，可以点“重试”再存一次。"
    }

    /// “周会纪要”“下周计划”等 3 篇笔记
    private static func names(_ notes: [FailedNote]) -> String {
        let quoted = notes.prefix(2).map { "“\($0.title.isEmpty ? "未命名笔记" : $0.title)”" }.joined()
        return notes.count > 2 ? "\(quoted)等 \(notes.count) 篇笔记" : "笔记\(quoted)"
    }

    /// 只有标题没存上时能重试（草稿还在）
    var canRetry: Bool { !bodyFailed }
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
