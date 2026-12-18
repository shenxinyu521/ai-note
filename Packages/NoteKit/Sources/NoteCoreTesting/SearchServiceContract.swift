import Foundation
import NoteCore

/// `SearchService` 的契约检查（C-14）。任何实现都要通过全部检查。
///
/// 用法（Swift Testing）：
///
/// ```swift
/// @Test(arguments: SearchServiceContract.checks)
/// func contract(_ check: SearchServiceContract.Check) async throws {
///     let repository = MyRepository(inMemory: true)          // 每项检查一个全新的空仓库
///     try await check.run(repository, MySearchService(repository: repository))
/// }
/// ```
///
/// 搜索词都用整词（中文词、完整的英文单词），子串匹配和分词匹配在这些词上结果一样。
/// 新增契约条款时，在 Services.swift 写清文档注释，并在这里加一项检查。
public enum SearchServiceContract {
    public struct Check: Sendable, CustomStringConvertible {
        public let name: String
        public let run: @Sendable (any NoteRepository, any SearchService) async throws -> Void
        public var description: String { name }
    }

    public struct Violation: Error, CustomStringConvertible {
        public let description: String
    }

    public static let checks: [Check] = [
        Check(name: "每篇笔记最多一条，按 score 降序；totalCount 不受 limit 限制", run: oneHitPerNoteAndTotalCount),
        Check(name: "搜索词没有可搜的字、limit 不大于 0 时返回空结果", run: emptyQueries),
        Check(name: "不区分大小写；几个词都要命中，在标题或正文里都行", run: termsAreCombined),
        Check(name: "废纸篓里的笔记只在废纸篓里搜得到", run: trashIsSeparate),
        Check(name: "加密笔记不出现，也不算进总篇数", run: lockedNotesAreHidden),
        Check(name: "笔记本含没删除的子笔记本，标签含子标签，和侧栏篇数一致", run: notebookAndTagMatchCounts),
        Check(name: "类型：空集合什么都搜不到；标签不合法时什么都搜不到", run: kindsAndInvalidTag),
        Check(name: "修改日期：含开头，不含结尾", run: modifiedRangeBounds),
        Check(name: "笔记本、标签、类型、修改日期的每种组合，在废纸篓里外都对", run: everyCombination),
        Check(name: "正文命中：摘要从命中处往前留几个字截取，截掉了就以“…”开头", run: bodySnippet),
        Check(name: "标题高亮：只有标题命中、标题和正文都命中时都给", run: titleHighlights),
    ]

    // MARK: - 检查项

    static func oneHitPerNoteAndTotalCount(_ repo: any NoteRepository, _ search: any SearchService) async throws {
        let book = try await makeNotebook(repo, "收件箱")
        for index in 0..<5 {
            // 标题和好几块正文都命中，也只能有一条
            try await makeNote(repo, book, "周报 \(index)", body: ["周报第一段", "又一段周报", "第三段也写周报"])
        }
        let all = try await search.search(SearchQuery("周报"))
        try expect(all.totalCount == 5, "5 篇都命中，totalCount 应为 5，实际 \(all.totalCount)")
        try expect(all.hits.count == 5, "每篇笔记最多一条，应有 5 条，实际 \(all.hits.count)")
        try expect(Set(all.hits.map(\.noteID)).count == 5, "同一篇笔记出现了不止一条")
        try expect(zip(all.hits, all.hits.dropFirst()).allSatisfy { $0.score >= $1.score }, "结果应按 score 降序")

        let limited = try await search.search(SearchQuery("周报", limit: 2))
        try expect(limited.hits.count == 2, "limit 2 时应只返回 2 条，实际 \(limited.hits.count)")
        try expect(limited.totalCount == 5, "totalCount 不受 limit 限制，应为 5，实际 \(limited.totalCount)")
    }

    static func emptyQueries(_ repo: any NoteRepository, _ search: any SearchService) async throws {
        let book = try await makeNotebook(repo, "收件箱")
        try await makeNote(repo, book, "周报", body: ["！？ 周报"])
        for text in ["", "   ", "！？", "…"] {
            try expect(try await search.search(SearchQuery(text)) == .empty, "搜“\(text)”应返回空结果")
        }
        try expect(try await search.search(SearchQuery("周报", limit: 0)) == .empty, "limit 0 应返回空结果")
        try expect(try await search.search(SearchQuery("周报", limit: -1)) == .empty, "limit -1 应返回空结果")
    }

    static func termsAreCombined(_ repo: any NoteRepository, _ search: any SearchService) async throws {
        let book = try await makeNotebook(repo, "收件箱")
        let both = try await makeNote(repo, book, "SwiftUI 列表", body: ["性能优化的记录"])
        try await makeNote(repo, book, "SwiftUI 布局", body: ["没有那个词"])
        try await makeNote(repo, book, "随手记", body: ["性能和内存"])
        try expect(try await ids(search, "swiftui").count == 2, "英文应不区分大小写")
        try expect(try await ids(search, "SWIFTUI 性能") == [both.id], "两个词一个在标题、一个在正文，也算命中")
        try expect(try await ids(search, "性能 不存在的词").isEmpty, "有一个词没命中就不算")
    }

    static func trashIsSeparate(_ repo: any NoteRepository, _ search: any SearchService) async throws {
        let book = try await makeNotebook(repo, "收件箱")
        let live = try await makeNote(repo, book, "设计评审", body: [])
        let trashed = try await makeNote(repo, book, "旧的设计稿", body: [])
        try await repo.moveToTrash(trashed.id)
        try expect(try await ids(search, "设计") == [live.id], "默认只搜废纸篓外的笔记")
        let inTrash = try await search.search(SearchQuery("设计", filter: SearchFilter(inTrash: true)))
        try expect(inTrash.hits.map(\.noteID) == [trashed.id] && inTrash.totalCount == 1, "废纸篓里只搜得到废纸篓里的")
        try await repo.restore(trashed.id)
        try expect(Set(try await ids(search, "设计")) == [live.id, trashed.id], "恢复以后回到废纸篓外")
        try expect(try await ids(search, "设计", SearchFilter(inTrash: true)).isEmpty, "恢复以后废纸篓里就没有了")
    }

    static func lockedNotesAreHidden(_ repo: any NoteRepository, _ search: any SearchService) async throws {
        let book = try await makeNotebook(repo, "收件箱")
        let open = try await makeNote(repo, book, "日记", body: ["今天"])
        var locked = try await makeNote(repo, book, "加密日记", body: ["今天"]).note
        locked.isLocked = true
        try await repo.update(locked)
        let results = try await search.search(SearchQuery("日记"))
        try expect(results.hits.map(\.noteID) == [open.id], "加密笔记不应出现在结果里")
        try expect(results.totalCount == 1, "加密笔记不应算进 totalCount，实际 \(results.totalCount)")
    }

    static func notebookAndTagMatchCounts(_ repo: any NoteRepository, _ search: any SearchService) async throws {
        let work = try await makeNotebook(repo, "工作")
        let project = try await makeNotebook(repo, "项目 A", parent: work.id)
        let deep = try await makeNotebook(repo, "需求", parent: project.id)
        var removed = try await makeNotebook(repo, "已删除", parent: work.id)
        let other = try await makeNotebook(repo, "个人")
        try await makeNote(repo, work, "关键词 一", tags: ["工作"])
        try await makeNote(repo, project, "关键词 二", tags: ["工作/项目a"])
        try await makeNote(repo, deep, "关键词 三", tags: ["工作/项目a/需求"])
        try await makeNote(repo, removed, "关键词 四", tags: ["工作项目"])
        try await makeNote(repo, other, "关键词 五", tags: ["生活"])
        let trashed = try await makeNote(repo, project, "关键词 六", tags: ["工作"])
        try await repo.moveToTrash(trashed.id)
        removed.deletedAt = .now
        try await repo.save(removed)

        let counts = try await repo.noteCounts()
        // 侧栏只有没删除的笔记本
        for notebook in [work, project, deep, other] {
            let found = try await search.search(SearchQuery("关键词", filter: SearchFilter(notebook: notebook.id)))
            let expected = counts.notebooks[notebook.id, default: 0]
            try expect(
                found.totalCount == expected && found.hits.count == expected,
                "笔记本“\(notebook.name)”：侧栏 \(expected) 篇，搜到 \(found.totalCount) 篇")
        }
        try expect(counts.notebooks[work.id] == 3, "前提：“工作”含子笔记本应为 3 篇（已删除的子笔记本不算）")
        for (tag, expected) in counts.tags {
            let found = try await search.search(SearchQuery("关键词", filter: SearchFilter(tag: tag)))
            try expect(found.totalCount == expected, "标签“\(tag)”：侧栏 \(expected) 篇，搜到 \(found.totalCount) 篇")
        }
        try expect(
            try await ids(search, "关键词", SearchFilter(tag: "#工作")).count == 3,
            "标签按 Tag.normalize 规范化后再比，“工作项目”不算“工作”的子标签")
    }

    static func kindsAndInvalidTag(_ repo: any NoteRepository, _ search: any SearchService) async throws {
        let book = try await makeNotebook(repo, "收件箱")
        let text = try await makeNote(repo, book, "会议记录", tags: ["会议"])
        let ink = try await makeNote(repo, book, "会议手写", kind: .handwriting, tags: ["会议"])
        try expect(try await ids(search, "会议", SearchFilter(kinds: [.document])) == [text.id], "只要文字笔记")
        try expect(try await ids(search, "会议", SearchFilter(kinds: [.handwriting])) == [ink.id], "只要手写笔记")
        try expect(
            Set(try await ids(search, "会议", SearchFilter(kinds: [.document, .handwriting]))) == [text.id, ink.id],
            "两种都要")
        try expect(try await ids(search, "会议", SearchFilter(kinds: [])).isEmpty, "类型是空集合时什么都搜不到")
        for tag in ["", "  ", "#", "/"] {
            try expect(try await ids(search, "会议", SearchFilter(tag: tag)).isEmpty, "标签“\(tag)”不合法，应什么都搜不到")
        }
    }

    static func modifiedRangeBounds(_ repo: any NoteRepository, _ search: any SearchService) async throws {
        let book = try await makeNotebook(repo, "收件箱")
        let first = try await makeNote(repo, book, "周报 一")
        try await Task.sleep(for: .milliseconds(5))
        let second = try await makeNote(repo, book, "周报 二")
        let a = try await updatedAt(repo, first.id)
        let b = try await updatedAt(repo, second.id)
        try expect(a < b, "前提：后建的笔记修改时间更晚")
        func found(_ range: Range<Date>) async throws -> [NoteID] {
            try await ids(search, "周报", SearchFilter(modified: range))
        }
        try expect(try await found(a..<b) == [first.id], "含开头、不含结尾：[a, b) 里只有第一篇")
        try expect(Set(try await found(a..<b.addingTimeInterval(0.001))) == [first.id, second.id], "[a, b+) 两篇都在")
        try expect(try await found(b..<Date.distantFuture) == [second.id], "[b, ∞) 只有第二篇")
        try expect(try await found(Date.distantPast..<a).isEmpty, "(−∞, a) 一篇都没有")
    }

    /// 32 篇笔记：笔记本（项目 A，属于“工作” / 个人）× 标签（工作/项目a / 生活）× 类型（文字 / 手写）
    /// × 修改时间（早 / 晚）× 在不在废纸篓，每种一篇。条件四选几都试一遍。
    static func everyCombination(_ repo: any NoteRepository, _ search: any SearchService) async throws {
        let work = try await makeNotebook(repo, "工作")
        let project = try await makeNotebook(repo, "项目 A", parent: work.id)
        let personal = try await makeNotebook(repo, "个人")

        struct Sample {
            let id: NoteID
            let inWork: Bool, workTag: Bool, handwriting: Bool, recent: Bool, trashed: Bool
        }
        var samples: [Sample] = []
        var boundary = Date.now
        for recent in [false, true] {
            if recent {
                try await Task.sleep(for: .milliseconds(5))
                boundary = Date.now
                try await Task.sleep(for: .milliseconds(5))
            }
            for combination in 0..<16 {
                let inWork = combination & 1 != 0
                let workTag = combination & 2 != 0
                let handwriting = combination & 4 != 0
                let trashed = combination & 8 != 0
                let note = try await makeNote(
                    repo, inWork ? project : personal, "关键词 \(samples.count)",
                    kind: handwriting ? .handwriting : .document, tags: [workTag ? "工作/项目a" : "生活"])
                samples.append(
                    Sample(
                        id: note.id, inWork: inWork, workTag: workTag, handwriting: handwriting, recent: recent,
                        trashed: trashed))
            }
        }
        for sample in samples where sample.trashed { try await repo.moveToTrash(sample.id) }

        for inTrash in [false, true] {
            for conditions in 0..<16 {
                var filter = SearchFilter(inTrash: inTrash)
                if conditions & 1 != 0 { filter.notebook = work.id }
                if conditions & 2 != 0 { filter.tag = "工作" }
                if conditions & 4 != 0 { filter.kinds = [.handwriting] }
                if conditions & 8 != 0 { filter.modified = boundary..<Date.distantFuture }
                let expected = samples.filter { sample in
                    sample.trashed == inTrash && (filter.notebook == nil || sample.inWork)
                        && (filter.tag == nil || sample.workTag) && (filter.kinds == nil || sample.handwriting)
                        && (filter.modified == nil || sample.recent)
                }
                let found = try await search.search(SearchQuery("关键词", filter: filter, limit: 100))
                try expect(
                    Set(found.hits.map(\.noteID)) == Set(expected.map(\.id)) && found.totalCount == expected.count,
                    "\(filter)：应搜到 \(expected.count) 篇，实际 \(found.hits.count) 篇（totalCount \(found.totalCount)）")
            }
        }
    }

    static func bodySnippet(_ repo: any NoteRepository, _ search: any SearchService) async throws {
        let book = try await makeNotebook(repo, "收件箱")
        let late = try await makeNote(
            repo, book, "调研",
            body: ["第一块没有要找的词", "这是一段很长的开头文字用来把命中的地方推到后面，这里出现了向量检索，后面还有字"])
        let early = try await makeNote(repo, book, "记录", body: ["向量检索放在开头"])
        let results = try await search.search(SearchQuery("向量检索"))
        for hit in results.hits {
            try expect(hit.source == .body, "正文命中时 source 应为 .body")
            try expect(hit.highlights.map { String(hit.snippet[$0]) } == ["向量检索"], "摘要里应标出命中的词：\(hit.snippet)")
        }
        let lateHit = try require(results.hits.first { $0.noteID == late.id }, "应搜到“调研”")
        try expect(lateHit.snippet.hasPrefix("…"), "前面截掉了文字，摘要应以“…”开头：\(lateHit.snippet)")
        let lead = lateHit.snippet.dropFirst().prefix { $0 != "向" }.count
        try expect((1...10).contains(lead), "摘要应从命中处往前留几个字（不超过 10 个），实际 \(lead) 个：\(lateHit.snippet)")
        try expect(lateHit.blockID == late.blocks[1].id, "blockID 应是命中的那一块")
        let earlyHit = try require(results.hits.first { $0.noteID == early.id }, "应搜到“记录”")
        try expect(earlyHit.snippet.hasPrefix("向量检索"), "命中在正文开头时不加“…”：\(earlyHit.snippet)")
    }

    static func titleHighlights(_ repo: any NoteRepository, _ search: any SearchService) async throws {
        let book = try await makeNotebook(repo, "收件箱")
        let titleOnly = try await makeNote(repo, book, "季度周报", body: ["正文里没有"])
        let both = try await makeNote(repo, book, "周报模板", body: ["周报放在共享盘"])
        let bodyOnly = try await makeNote(repo, book, "杂记", body: ["顺便记一下周报"])
        let hits = try await search.search(SearchQuery("周报")).hits
        func hit(_ id: NoteID) throws -> SearchHit { try require(hits.first { $0.noteID == id }, "应搜到 \(id)") }
        func marked(_ hit: SearchHit) -> [String] { hit.titleHighlights.map { String(hit.title[$0]) } }

        let a = try hit(titleOnly.id)
        try expect(a.source == .title && a.snippet == "季度周报", "只有标题命中时 source 是 .title，摘要是标题")
        try expect(a.title == "季度周报" && marked(a) == ["周报"], "只有标题命中时标题里标出命中的词")
        let b = try hit(both.id)
        try expect(b.source == .body, "正文也命中时 source 是 .body")
        try expect(b.title == "周报模板" && marked(b) == ["周报"], "正文也命中时照样给标题的高亮")
        let c = try hit(bodyOnly.id)
        try expect(c.title == "杂记" && c.titleHighlights.isEmpty, "标题没命中时标题高亮是空的")
    }

    // MARK: - 工具

    struct MadeNote {
        let note: Note
        let blocks: [Block]
        var id: NoteID { note.id }
    }

    static func makeNotebook(_ repo: any NoteRepository, _ name: String, parent: NotebookID? = nil) async throws
        -> Notebook
    {
        let notebook = Notebook(parentID: parent, name: name, sortKey: SortKey.between(nil, nil))
        try await repo.save(notebook)
        return notebook
    }

    @discardableResult
    static func makeNote(
        _ repo: any NoteRepository, _ notebook: Notebook, _ title: String, body: [String] = [],
        kind: NoteKind = .document, tags: Set<String> = []
    ) async throws -> MadeNote {
        let note = Note(notebookID: notebook.id, kind: kind, title: title, tags: tags)
        let blocks = zip(SortKey.sequence(count: body.count), body).map {
            Block(noteID: note.id, sortKey: $0, content: .paragraph(RichText($1)))
        }
        try await repo.create(note, blocks: blocks)
        return MadeNote(note: note, blocks: blocks)
    }

    static func updatedAt(_ repo: any NoteRepository, _ id: NoteID) async throws -> Date {
        try require(try await repo.note(id), "笔记 \(id) 不存在").updatedAt
    }

    /// 结果里的笔记，按结果的顺序
    static func ids(_ search: any SearchService, _ text: String, _ filter: SearchFilter = SearchFilter())
        async throws -> [NoteID]
    {
        try await search.search(SearchQuery(text, filter: filter, limit: 100)).hits.map(\.noteID)
    }

    static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw Violation(description: message) }
    }

    static func require<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw Violation(description: message) }
        return value
    }
}
