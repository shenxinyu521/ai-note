import AppKit
import Foundation
import NoteCore
import NoteDesign
import NoteEditor
import NoteInk
import Testing

@testable import NotesApp

@MainActor
private func makeModel(_ repository: InMemoryRepository) -> AppShellModel {
    AppShellModel(
        dependencies: AppDependencies(
            repository: repository, search: InMemorySearchService(repository: repository),
            attachments: InMemoryAttachmentStore(), ink: InMemoryInkStore()),
        titleDebounceDuration: .milliseconds(10))
}

/// 每个测试用自己的 UserDefaults，不碰 App 真正的设置
private func makeDefaults() -> UserDefaults {
    let name = "MainWindowTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

private func headers(_ rows: [NoteListRow]) -> [String] {
    rows.compactMap { if case .header(let title) = $0 { title } else { nil } }
}

private func noteIDs(_ rows: [NoteListRow]) -> [NoteID] {
    rows.compactMap(\.noteID)
}

@Suite("笔记列表的分组")
@MainActor
struct NoteListRowsTests {
    let notebook = Notebook(name: "工作", sortKey: "M")
    // 2026-12-17 星期四中午
    let now = Date(timeIntervalSinceReferenceDate: 819_172_800)
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        calendar.firstWeekday = 2
        return calendar
    }

    private func note(_ title: String, hoursAgo: Double, pinned: Bool = false) -> Note {
        let date = now.addingTimeInterval(-hoursAgo * 3600)
        return Note(notebookID: notebook.id, title: title, isPinned: pinned, createdAt: date, updatedAt: date)
    }

    @Test("按修改时间排：置顶 / 今天 / 本周 / 更早，卡片带笔记本名和摘要")
    func groupsByDate() throws {
        let model = makeModel(InMemoryRepository())
        model.notebooks = [notebook]
        let pinned = note("置顶的", hoursAgo: 500, pinned: true)
        let today = note("今天的", hoursAgo: 1)
        let thisWeek = note("本周的", hoursAgo: 40)
        let earlier = note("更早的", hoursAgo: 400)
        var ink = note("手写的", hoursAgo: 600)
        ink.kind = .handwriting
        model.notes = [pinned, today, thisWeek, earlier, ink]

        let rows = model.listRows(now: now, calendar: calendar)
        #expect(headers(rows) == ["置顶", "今天", "本周", "更早"])
        #expect(noteIDs(rows) == [pinned.id, today.id, thisWeek.id, earlier.id, ink.id])
        guard case .note(let card) = rows[1] else { throw CardMissing() }
        #expect(card.notebookName == "工作")
        guard case .note(let inkCard) = rows.last else { throw CardMissing() }
        #expect(inkCard.snippet == "手写")
    }

    @Test("按标题排时只分“置顶”和“笔记”；没有置顶时不要标题")
    func titleSortGroups() {
        let model = makeModel(InMemoryRepository())
        model.sort = .titleAscending
        model.notes = [note("甲", hoursAgo: 1, pinned: true), note("乙", hoursAgo: 900)]
        #expect(headers(model.listRows(now: now, calendar: calendar)) == ["置顶", "笔记"])
        model.notes = [note("乙", hoursAgo: 900), note("丙", hoursAgo: 1)]
        #expect(headers(model.listRows(now: now, calendar: calendar)).isEmpty)
    }

    @Test("废纸篓、搜索结果不分组；“置顶”里不再分出置顶组")
    func ungroupedScopes() {
        let model = makeModel(InMemoryRepository())
        model.notes = [note("甲", hoursAgo: 1, pinned: true), note("乙", hoursAgo: 900)]
        model.selection = .trash
        #expect(headers(model.listRows(now: now, calendar: calendar)).isEmpty)
        model.selection = .all
        model.searchText = "甲"
        #expect(headers(model.listRows(now: now, calendar: calendar)).isEmpty)
        model.searchText = ""
        model.selection = .pinned
        #expect(headers(model.listRows(now: now, calendar: calendar)) == ["今天", "更早"])
    }

    @Test("卡片上的时间：刚刚、几分钟前、几小时前、昨天、今年、往年")
    func relativeDates() {
        func text(_ seconds: TimeInterval) -> String {
            NoteDateText.relative(now.addingTimeInterval(-seconds), now: now, calendar: calendar)
        }
        #expect(text(30) == "刚刚")
        #expect(text(18 * 60) == "18 分钟前")
        #expect(text(3 * 3600) == "3 小时前")
        #expect(text(20 * 3600).hasPrefix("昨天 "))
        #expect(text(4 * 86400) == "12 月 13 日")
        #expect(text(400 * 86400).hasSuffix(" 日") && text(400 * 86400).contains("年"))
    }

    struct CardMissing: Error {}
}

@Suite("列表多选和一起操作")
@MainActor
struct MultiSelectionTests {
    private func fixture() async throws -> (InMemoryRepository, AppShellModel, [Note]) {
        let repo = InMemoryRepository()
        let notebook = Notebook(name: "工作", sortKey: "M")
        try await repo.save(notebook)
        var notes: [Note] = []
        for index in 0..<4 {
            let note = Note(notebookID: notebook.id, title: "笔记\(index)")
            try await repo.create(note, blocks: [])
            notes.append(note)
        }
        let model = makeModel(repo)
        model.notes = notes
        return (repo, model, notes)
    }

    @Test("从别处改编辑区的笔记时多选跟着变成只选这一篇")
    func primarySelectionSyncsSet() async throws {
        let (_, model, notes) = try await fixture()
        model.selectNotes([notes[0].id, notes[1].id], primary: notes[1].id)
        #expect(model.selectedNoteID == notes[1].id)
        #expect(model.selectedNoteIDs.count == 2)
        model.selectedNoteID = notes[3].id
        #expect(model.selectedNoteIDs == [notes[3].id])
        model.selectedNoteID = nil
        #expect(model.selectedNoteIDs.isEmpty)
    }

    @Test("置顶：选中的里有没置顶的就全部置顶，全都置顶了就全部取消")
    func togglePinForSelection() async throws {
        let (repo, model, notes) = try await fixture()
        model.selectNotes([notes[0].id, notes[1].id], primary: notes[0].id)
        await model.togglePinForSelection()
        #expect(try await repo.note(notes[0].id)?.isPinned == true)
        #expect(try await repo.note(notes[1].id)?.isPinned == true)
        #expect(try await repo.note(notes[2].id)?.isPinned == false)

        model.notes = try await repo.notes(in: NoteQuery(scope: .all, pinnedFirst: false))
        #expect(model.shouldPin([notes[0].id, notes[1].id]) == false)
        await model.togglePinForSelection()
        #expect(try await repo.note(notes[0].id)?.isPinned == false)
        #expect(try await repo.note(notes[1].id)?.isPinned == false)
    }

    @Test("移到废纸篓：选中的几篇都进废纸篓，选中挪到后面那篇")
    func moveSelectionToTrashSelectsNext() async throws {
        let (repo, model, notes) = try await fixture()
        model.selectNotes([notes[1].id, notes[2].id], primary: notes[2].id)
        await model.moveSelectionToTrash()
        #expect(try await repo.note(notes[1].id)?.isTrashed == true)
        #expect(try await repo.note(notes[2].id)?.isTrashed == true)
        #expect(try await repo.note(notes[3].id)?.isTrashed == false)
        #expect(model.selectedNoteID == notes[3].id)
        #expect(model.selectedNoteIDs == [notes[3].id])
    }

    @Test("右键没选中的那篇只动它，不改选中")
    func contextMenuOnUnselectedNote() async throws {
        let (repo, model, notes) = try await fixture()
        model.selectNotes([notes[0].id], primary: notes[0].id)
        await model.moveToTrashFromList([notes[3].id])
        #expect(try await repo.note(notes[3].id)?.isTrashed == true)
        #expect(model.selectedNoteID == notes[0].id)
    }

    @Test("恢复和永久删除对选中的几篇一起做；永久删除后选中挪到前面那篇")
    func restoreAndDeleteFromTrash() async throws {
        let (repo, model, notes) = try await fixture()
        for note in notes { try await repo.moveToTrash(note.id) }
        model.selection = .trash
        model.notes = try await repo.notes(in: NoteQuery(scope: .trash))
        let ordered = model.notes.map(\.id)

        model.selectNotes([ordered[0]], primary: ordered[0])
        await model.restoreSelection()
        #expect(try await repo.note(ordered[0])?.isTrashed == false)

        model.notes = try await repo.notes(in: NoteQuery(scope: .trash))
        let remaining = model.notes.map(\.id)
        let last = try #require(remaining.last)
        model.selectNotes([last], primary: last)
        model.requestPermanentDelete([last])
        #expect(model.pendingPermanentDelete.map(\.id) == [last])
        await model.deletePermanentlyFromList([last])
        #expect(try await repo.note(last) == nil)
        #expect(model.pendingPermanentDelete.isEmpty)
        #expect(model.selectedNoteID == remaining[remaining.count - 2])
    }
}

@Suite("首次启动")
@MainActor
struct FirstLaunchTests {
    @Test("空的笔记库：建好收件箱和欢迎笔记并选中")
    func createsInboxAndWelcomeNote() async throws {
        let repo = InMemoryRepository()
        let model = makeModel(repo)
        let defaults = makeDefaults()
        await model.prepareFirstLaunchIfNeeded(defaults: defaults)

        let notebooks = try await repo.notebooks()
        #expect(notebooks.map(\.name) == [DefaultNotebook.inboxName])
        let notes = try await repo.notes(in: NoteQuery(scope: .all))
        let welcome = try #require(notes.first)
        #expect(notes.count == 1)
        #expect(welcome.title == FirstLaunch.welcomeTitle)
        #expect(welcome.notebookID == notebooks.first?.id)
        #expect(model.selectedNoteID == welcome.id)
        let blocks = try await repo.blocks(of: welcome.id)
        #expect(blocks.filter { if case .todo = $0.content { true } else { false } }.count == 2)
        #expect(defaults.bool(forKey: FirstLaunch.defaultsKey))
    }

    @Test("删掉欢迎笔记后再启动不再出现")
    func doesNotComeBackAfterDeletion() async throws {
        let repo = InMemoryRepository()
        let defaults = makeDefaults()
        await makeModel(repo).prepareFirstLaunchIfNeeded(defaults: defaults)
        let welcome = try #require(try await repo.notes(in: NoteQuery(scope: .all)).first)
        try await repo.moveToTrash(welcome.id)
        try await repo.deletePermanently(welcome.id)

        let relaunched = makeModel(repo)
        await relaunched.prepareFirstLaunchIfNeeded(defaults: defaults)
        #expect(try await repo.notes(in: NoteQuery(scope: .all)).isEmpty)
        #expect(relaunched.selectedNoteID == nil)
    }

    @Test("没有标记但笔记库里已经有东西：只补标记，不插欢迎笔记")
    func existingLibraryOnlySetsFlag() async throws {
        let repo = InMemoryRepository()
        let notebook = Notebook(name: "工作", sortKey: "M")
        try await repo.save(notebook)
        let defaults = makeDefaults()
        await makeModel(repo).prepareFirstLaunchIfNeeded(defaults: defaults)
        #expect(try await repo.notes(in: NoteQuery(scope: .all)).isEmpty)
        #expect(try await repo.notebooks().count == 1)
        #expect(defaults.bool(forKey: FirstLaunch.defaultsKey))
    }
}

@Suite("保存失败横幅")
@MainActor
struct SaveFailureTests {
    @Test("正文没存上时提醒先留一份，不给重试；只有标题没存上时可以重试")
    func messages() {
        let title = SaveFailure(label: SaveFailure.titleLabel, reason: "磁盘空间不足。", existing: nil)
        #expect(title.canRetry)
        #expect(title.message(currentNoteID: nil).contains("磁盘空间不足"))
        #expect(!title.message(currentNoteID: nil).contains("。。"))
        let body = SaveFailure(label: SaveFailure.bodyLabel, reason: "磁盘空间不足", existing: title)
        #expect(body.bodyFailed && body.titleFailed)
        #expect(!body.canRetry)
        #expect(body.message(currentNoteID: nil).contains("先复制一份"))
        #expect(SaveFailure.isBackgroundSave(SaveFailure.bodyLabel))
        #expect(!SaveFailure.isBackgroundSave("移到废纸篓"))
    }

    @Test("没存上的不是编辑区现在这篇时，说清楚是哪篇，不说“窗口里还看得到”")
    func messageNamesOtherNote() {
        let meeting = SaveFailure.FailedNote(id: NoteID(), title: "周会纪要")
        let body = SaveFailure(label: SaveFailure.bodyLabel, reason: "磁盘空间不足", note: meeting, existing: nil)
        #expect(body.message(currentNoteID: meeting.id).contains("窗口里还看得到"))
        let onOther = body.message(currentNoteID: NoteID())
        #expect(!onOther.contains("还看得到"))
        #expect(onOther.contains("“周会纪要”"))

        let plan = SaveFailure.FailedNote(id: NoteID(), title: "下周计划")
        let untitled = SaveFailure.FailedNote(id: NoteID(), title: "")
        let three = [plan, untitled].reduce(body) {
            SaveFailure(label: SaveFailure.bodyLabel, reason: "磁盘空间不足", note: $1, existing: $0)
        }
        #expect(three.message(currentNoteID: nil).hasPrefix("“周会纪要”“下周计划”等 3 篇笔记"))

        let titleOnly = SaveFailure(label: SaveFailure.titleLabel, reason: "磁盘空间不足", note: plan, existing: nil)
        #expect(titleOnly.message(currentNoteID: plan.id).hasPrefix("标题的修改还没存上"))
        #expect(titleOnly.message(currentNoteID: nil).hasPrefix("笔记“下周计划”的标题还没存上"))
    }
}

@Suite("自己画的选中态")
@MainActor
struct SelectionDrawingTests {
    @Test("选中行不让 AppKit 把文字换成白色（docs/04 第 4.1 节）")
    func rowsKeepInkText() {
        let card = NoteCardRowView()
        card.isSelected = true
        #expect(card.interiorBackgroundStyle == .normal)
        let sidebar = SidebarRowView()
        sidebar.isSelected = true
        #expect(sidebar.interiorBackgroundStyle == .normal)
    }

    @Test("单元格放进表格前就配好内容，排出来的字也都在卡片里（摘要行数不能按单元格自己的宽度量）")
    func cardContentStaysInsideRow() {
        let notebook = NotebookID()
        let content = NoteCardContent(
            note: Note(notebookID: notebook, title: "周会纪要 2", tags: ["旅行"]), title: "周会纪要 2",
            notebookName: "周会", snippet: "周会纪要 2", date: .now)
        let measurer = NoteCardMeasurer()
        let lines = measurer.snippetLines(for: content, tableWidth: 330, compact: false)
        #expect(lines == 1)
        let cell = NoteCardCellView(frame: .zero)
        cell.configure(content, now: .now, snippetLines: lines, thumbnail: nil, thumbnailImage: nil)
        cell.frame = NSRect(
            x: 0, y: 0, width: 330, height: measurer.rowHeight(for: content, tableWidth: 330, compact: false))
        cell.layoutSubtreeIfNeeded()
        for view in cell.subviews where !view.isHidden {
            #expect(view.frame.minY >= NoteCardLayout.verticalInset)
            #expect(view.frame.maxY <= cell.bounds.height - NoteCardLayout.verticalInset)
        }
    }

    @Test("卡片高度：有摘要的比没有的高，窄的时候摘要最多两行")
    func cardHeights() {
        let notebook = NotebookID()
        let plain = NoteCardContent(
            note: Note(notebookID: notebook, title: "甲"), title: "甲", notebookName: nil, snippet: nil, date: .now)
        let long = String(repeating: "很长的摘要", count: 40)
        let withSnippet = NoteCardContent(
            note: Note(notebookID: notebook, title: "乙"), title: "乙", notebookName: nil, snippet: long, date: .now)
        let measurer = NoteCardMeasurer()
        #expect(
            measurer.rowHeight(for: withSnippet, tableWidth: 330, compact: false)
                > measurer.rowHeight(for: plain, tableWidth: 330, compact: false))
        #expect(measurer.snippetLines(for: withSnippet, tableWidth: 330, compact: false) == 3)
        #expect(measurer.snippetLines(for: withSnippet, tableWidth: 260, compact: true) == 2)
    }
}

@Suite("列表和模型的选中同步")
@MainActor
struct NoteListSelectionSyncTests {
    private final class Recorder {
        var changes: [(Set<NoteID>, NoteID?)] = []
    }

    private func makeTable() -> (NoteTableView, NoteListTable.Coordinator) {
        let table = NoteTableView(frame: NSRect(x: 0, y: 0, width: 330, height: 2000))
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.addTableColumn(NSTableColumn(identifier: NoteCardCellView.identifier))
        let coordinator = NoteListTable.Coordinator()
        table.dataSource = coordinator
        table.delegate = coordinator
        coordinator.table = table
        return (table, coordinator)
    }

    private func list(
        _ rows: [NoteListRow], selection: Set<NoteID>, primary: NoteID?, recorder: Recorder
    ) -> NoteListTable {
        NoteListTable(
            rows: rows, selection: selection, primary: primary, now: .now,
            onSelectionChange: { recorder.changes.append(($0, $1)) }, onFocusChange: { _ in },
            onDeleteKey: {}, onReturnKey: {}, onFindKey: {}, menuItems: { _ in [] },
            thumbnails: NoteThumbnailCache(
                attachments: InMemoryAttachmentStore(), inkLibrary: InkLibrary(store: InMemoryInkStore())))
    }

    private func cards(_ count: Int) -> [NoteListRow] {
        let notebook = NotebookID()
        return (0..<count).map { index in
            let note = Note(notebookID: notebook, title: "笔记\(index)")
            return .note(NoteCardContent(note: note, title: note.title, notebookName: nil, snippet: nil, date: .now))
        }
    }

    @Test("列表变短后按模型里的笔记 ID 重新选中，不往模型回写选中变化")
    func shrinkingListDoesNotEchoTrimmedSelection() {
        let (table, coordinator) = makeTable()
        let recorder = Recorder()
        let long = cards(30)
        let last = long[29].noteID!
        coordinator.update(from: list(long, selection: [last], primary: last, recorder: recorder))
        #expect(table.selectedRow == 29)

        let short = Array(long.prefix(2))
        let first = short[0].noteID!
        coordinator.update(from: list(short, selection: [first], primary: first, recorder: recorder))
        #expect(recorder.changes.isEmpty)
        #expect(table.selectedRowIndexes == IndexSet(integer: 0))
    }

    @Test("点在分组标题上不改选中")
    func clickingHeaderKeepsSelection() {
        let (table, coordinator) = makeTable()
        let recorder = Recorder()
        let rows: [NoteListRow] = [.header("今天")] + cards(3)
        let selected = rows[2].noteID!
        coordinator.update(from: list(rows, selection: [selected], primary: selected, recorder: recorder))
        let result = coordinator.tableView(table, selectionIndexesForProposedSelection: IndexSet(integer: 0))
        #expect(result == IndexSet(integer: 2))
        let extended = coordinator.tableView(table, selectionIndexesForProposedSelection: IndexSet([0, 1, 2]))
        #expect(extended == IndexSet([1, 2]))
        // 点在列表下面的空白处：清空了的话下一次刷新又选回第一篇
        let blank = coordinator.tableView(table, selectionIndexesForProposedSelection: IndexSet())
        #expect(blank == IndexSet(integer: 2))
    }

    @Test("窗口不是 key window 时列表不算有焦点：弹出对话框时 ⌘⌫ 留给对话框里的文字框，不移走笔记")
    func listFocusNeedsKeyWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 300), styleMask: [.titled], backing: .buffered,
            defer: true)
        window.isReleasedWhenClosed = false
        let table = NoteTableView()
        window.contentView = table
        var reports: [Bool] = []
        table.onFocusChange = { reports.append($0) }
        // 测试里的窗口不会成为 key window（像弹出了对话框）：列表是第一响应者也不算有焦点
        #expect(window.makeFirstResponder(table))
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        #expect(!reports.isEmpty)
        #expect(!reports.contains(true))
    }

    @Test("按住 ⌫、↩ 不放时只算一次（列表有限频，连着移走好几篇用户看不出来）")
    func heldKeysDoNotRepeat() throws {
        let table = NoteTableView()
        var deletes = 0
        var returns = 0
        table.onDeleteKey = { deletes += 1 }
        table.onReturnKey = { returns += 1 }
        func key(_ code: UInt16, _ characters: String, isRepeat: Bool) throws -> NSEvent {
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                    characters: characters, charactersIgnoringModifiers: characters, isARepeat: isRepeat,
                    keyCode: code))
        }
        for isRepeat in [false, true, true] { table.keyDown(with: try key(51, "\u{7f}", isRepeat: isRepeat)) }
        for isRepeat in [false, true] { table.keyDown(with: try key(36, "\r", isRepeat: isRepeat)) }
        #expect(deletes == 1)
        #expect(returns == 1)
    }
}

@Suite("编辑区版心")
struct EditorColumnTests {
    @Test("正文最宽 640 居中；编辑区窄于 560 时左右留白从 56 改成 32")
    func column() {
        let wide = NoteEditorLayout.column(forWidth: 1000)
        #expect(wide.horizontalPadding == 56)
        #expect(wide.textLeading(in: 1000) == 180)
        let medium = NoteEditorLayout.column(forWidth: 700)
        #expect(medium.textLeading(in: 700) == 56)
        let narrow = NoteEditorLayout.column(forWidth: 500)
        #expect(narrow.horizontalPadding == 32)
        #expect(narrow.textLeading(in: 500) == 32)
    }
}
