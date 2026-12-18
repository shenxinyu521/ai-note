import Foundation
import NoteCore
import Testing

@testable import NotesApp

/// 搜索筛选条、自动填笔记本、esc 回到原位、命中高亮、搜到的总篇数（C-14，docs/04 第 5.2 节）
@Suite("搜索筛选")
@MainActor
struct SearchFilterTests {
    let repository = InMemoryRepository()
    let work = Notebook(name: "工作", sortKey: "M")
    let project: Notebook
    let personal = Notebook(name: "个人", sortKey: "N")

    init() {
        project = Notebook(parentID: work.id, name: "项目 A", sortKey: "M")
    }

    private func makeModel(titleDebounce: Duration = .seconds(60)) async throws -> AppShellModel {
        for notebook in [work, project, personal] { try await repository.save(notebook) }
        let model = AppShellModel(
            dependencies: AppDependencies(
                repository: repository, search: InMemorySearchService(repository: repository),
                attachments: InMemoryAttachmentStore(), ink: InMemoryInkStore()),
            titleDebounceDuration: titleDebounce)
        model.searchDebounce = .zero
        await model.loadNotebooks()
        return model
    }

    @discardableResult
    private func add(
        _ title: String, _ body: String = "", in notebook: Notebook, kind: NoteKind = .document, tags: Set<String> = []
    ) async throws -> Note {
        let note = Note(notebookID: notebook.id, kind: kind, title: title, tags: tags)
        let blocks = body.isEmpty ? [] : [Block(noteID: note.id, sortKey: "a", content: .paragraph(RichText(body)))]
        try await repository.create(note, blocks: blocks)
        return note
    }

    private func waitUntil(
        _ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool
    ) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            if ContinuousClock.now > deadline {
                Issue.record("等了 5 秒还没有：\(what)", sourceLocation: sourceLocation)
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// 像 RootView 那样：订阅全部笔记和废纸篓，scopeTaskKey 变了就重新订阅列表
    private func followList(_ model: AppShellModel) -> Task<Void, Never> {
        Task { @MainActor in
            let all = Task { await model.observeAllActive() }
            let trash = Task { await model.observeTrash() }
            defer {
                all.cancel()
                trash.cancel()
            }
            var key = ""
            var current: Task<Void, Never>?
            while !Task.isCancelled {
                if model.scopeTaskKey != key {
                    key = model.scopeTaskKey
                    current?.cancel()
                    current = Task { await model.observeCurrentList() }
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
            current?.cancel()
        }
    }

    // MARK: 日期

    @Test("日期预设换算成修改时间的范围：从那天零点起，没有结尾")
    func datePresets() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 15)))
        func start(_ preset: SearchDatePreset) -> DateComponents? {
            preset.range(now: now, calendar: calendar).map {
                calendar.dateComponents([.year, .month, .day, .hour, .minute], from: $0.lowerBound)
            }
        }
        #expect(SearchDatePreset.any.range(now: now, calendar: calendar) == nil)
        #expect(start(.today) == DateComponents(year: 2026, month: 12, day: 17, hour: 0, minute: 0))
        #expect(start(.last7Days) == DateComponents(year: 2026, month: 12, day: 11, hour: 0, minute: 0))
        #expect(start(.last30Days) == DateComponents(year: 2026, month: 11, day: 18, hour: 0, minute: 0))
        #expect(start(.thisYear) == DateComponents(year: 2026, month: 1, day: 1, hour: 0, minute: 0))
        #expect(SearchDatePreset.today.range(now: now, calendar: calendar)?.upperBound == .distantFuture)
    }

    // MARK: 自动填笔记本

    @Test("侧栏选中笔记本时开始搜索，自动填上这个笔记本；去掉它搜全部；搜索结束清空")
    func notebookIsFilledFromSidebar() async throws {
        let model = try await makeModel()
        let inProject = try await add("周报 项目", in: project)
        let inPersonal = try await add("周报 个人", in: personal)
        let list = followList(model)
        defer { list.cancel() }

        model.selection = .notebook(work.id)
        model.searchText = "周报"
        #expect(model.searchFilter == SearchFilterState(notebook: work.id))
        await waitUntil("只搜到“工作”（含子笔记本）里的") { model.notes.map(\.id) == [inProject.id] }

        // 去掉自动填上的笔记本：侧栏还是“工作”，但搜全部
        model.searchFilter.notebook = nil
        await waitUntil("去掉笔记本后搜全部") { Set(model.notes.map(\.id)) == [inProject.id, inPersonal.id] }
        #expect(model.selection == .notebook(work.id))

        // 搜索中换侧栏：笔记本、标签跟着侧栏换，类型和日期不动
        model.searchFilter.kind = .document
        model.selection = .tag("会议")
        #expect(model.searchFilter == SearchFilterState(tag: "会议", kind: .document))
        model.selection = .notebook(personal.id)
        #expect(model.searchFilter == SearchFilterState(notebook: personal.id, kind: .document))
        model.selection = .all
        #expect(model.searchFilter == SearchFilterState(kind: .document))

        model.searchText = ""
        #expect(model.searchFilter.isEmpty, "搜索结束清空筛选条")
        // 不在搜索时换侧栏不碰筛选条
        model.selection = .notebook(work.id)
        #expect(model.searchFilter.isEmpty)
    }

    @Test("侧栏选中标签时开始搜索，自动填上这个标签；全部笔记、置顶时不填")
    func tagIsFilledFromSidebar() async throws {
        let model = try await makeModel()
        model.selection = .tag("工作/项目a")
        model.searchText = "周报"
        #expect(model.searchFilter == SearchFilterState(tag: "工作/项目a"))
        model.searchText = ""
        model.selection = .pinned
        model.searchText = "周报"
        #expect(model.searchFilter.isEmpty, "置顶不是筛选条件，搜全部笔记")
    }

    @Test("筛选条换成契约的条件：类型、日期，废纸篓里只搜废纸篓")
    func searchQueryCarriesFilter() async throws {
        let model = try await makeModel()
        model.selection = .trash
        model.searchText = "周报"
        model.searchFilter = SearchFilterState(notebook: work.id, tag: "会议", kind: .handwriting, date: .today)
        let now = Date.now
        let query = model.searchQuery(text: "周报", now: now)
        #expect(query.text == "周报")
        #expect(query.filter.inTrash)
        #expect(query.filter.notebook == work.id)
        #expect(query.filter.tag == "会议")
        #expect(query.filter.kinds == [.handwriting])
        #expect(query.filter.modified == SearchDatePreset.today.range(now: now))
        #expect(model.searchListQuery.scope == .trash, "搜索时列表订阅整个废纸篓，结果从里面取")
    }

    @Test("每种筛选和组合：列表里是满足全部条件的笔记，没有时显示空状态")
    func filtersCombine() async throws {
        let model = try await makeModel()
        let textMeeting = try await add("会议 文字", in: project, tags: ["会议"])
        let inkMeeting = try await add("会议 手写", in: project, kind: .handwriting, tags: ["会议"])
        let personalMeeting = try await add("会议 个人", in: personal, tags: ["会议/周会"])
        let untagged = try await add("会议 没标签", in: project)
        let list = followList(model)
        defer { list.cancel() }
        model.searchText = "会议"
        await waitUntil("先搜到全部 4 篇") { model.notes.count == 4 }

        let cases: [(SearchFilterState, Set<NoteID>)] = [
            (SearchFilterState(notebook: work.id), [textMeeting.id, inkMeeting.id, untagged.id]),
            (SearchFilterState(tag: "会议"), [textMeeting.id, inkMeeting.id, personalMeeting.id]),
            (SearchFilterState(kind: .handwriting), [inkMeeting.id]),
            (SearchFilterState(date: .today), [textMeeting.id, inkMeeting.id, personalMeeting.id, untagged.id]),
            (SearchFilterState(notebook: work.id, tag: "会议"), [textMeeting.id, inkMeeting.id]),
            (SearchFilterState(notebook: work.id, tag: "会议", kind: .document, date: .last7Days), [textMeeting.id]),
            (SearchFilterState(notebook: personal.id, kind: .handwriting), []),
        ]
        for (filter, expected) in cases {
            model.searchFilter = filter
            await waitUntil("\(filter) 的结果") { Set(model.notes.map(\.id)) == expected }
            #expect(model.searchTotalCount == expected.count)
        }
        model.clearSearchFilter()
        await waitUntil("清除筛选后回到全部 4 篇") { model.notes.count == 4 }
    }

    // MARK: esc

    @Test("esc：清空搜索词，没在结果里选过笔记就回到搜索前的那篇；选过就留在选的那篇")
    func cancelSearchReturnsToPreviousNote() async throws {
        let model = try await makeModel()
        let older = try await add("旧笔记", "没有要找的词", in: work)
        let found = try await add("周报", in: work)
        let alsoFound = try await add("周报草稿", in: work)
        let list = followList(model)
        defer { list.cancel() }
        model.selection = .notebook(work.id)
        await waitUntil("列表出来") { model.notes.count == 3 }
        model.selectedNoteID = older.id

        model.searchText = "周报"
        await waitUntil("搜索结果选中第一篇") { model.notes.count == 2 && model.selectedNoteID != older.id }
        model.cancelSearch()
        #expect(model.searchText.isEmpty)
        #expect(model.selectedNoteID == older.id, "回到搜索前的那篇")
        #expect(model.selection == .notebook(work.id), "侧栏还在原来的地方")
        await waitUntil("列表回到侧栏的范围") { model.notes.count == 3 }
        #expect(model.selectedNoteID == older.id)

        model.searchText = "周报"
        await waitUntil("又搜到两篇") { model.notes.count == 2 }
        let picked = model.selectedNoteID == found.id ? alsoFound.id : found.id
        model.selectNotes([picked], primary: picked)
        model.cancelSearch()
        #expect(model.selectedNoteID == picked, "选过结果就留在选的那篇")
    }

    // MARK: 结果的呈现

    @Test("命中高亮：标题和摘要里命中的词；标题正在改时不标标题")
    func cardsHighlightHits() async throws {
        let model = try await makeModel()
        let note = try await add("周报模板", "这里是很长的一段开头文字，用来把命中的地方推到后面去，然后写到了周报的格式", in: work)
        let list = followList(model)
        defer { list.cancel() }
        model.searchText = "周报"
        await waitUntil("搜到") { model.notes.count == 1 }

        guard case .note(let card)? = model.listRows(now: .now).first else {
            Issue.record("没有卡片")
            return
        }
        let title = card.title as NSString
        #expect(card.titleHighlights.map { title.substring(with: $0) } == ["周报"])
        let snippet = try #require(card.snippet)
        #expect(snippet.hasPrefix("…"), "摘要从命中处截取，前面加“…”：\(snippet)")
        #expect(card.snippetHighlights.map { (snippet as NSString).substring(with: $0) } == ["周报"])

        model.editTitle(of: note.id, to: "周报模板（改）")
        guard case .note(let editing)? = model.listRows(now: .now).first else {
            Issue.record("没有卡片")
            return
        }
        #expect(editing.titleHighlights.isEmpty, "标题和搜索时的不一样，范围对不上，不标")
    }

    @Test("搜到的比列出的多时，总篇数照实给")
    func totalCountIsNotCappedByLimit() async throws {
        let model = try await makeModel()
        for index in 0..<55 { try await add("周报 \(index)", in: work) }
        let list = followList(model)
        defer { list.cancel() }
        model.searchText = "周报"
        await waitUntil("列出 50 篇") { model.notes.count == 50 }
        #expect(model.searchTotalCount == 55)
    }
}
