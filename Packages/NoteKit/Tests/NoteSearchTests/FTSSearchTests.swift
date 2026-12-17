import Foundation
import GRDB
import NoteCore
import NoteSearch
import NoteStore
import Testing

@Suite("全文搜索：分词和结果")
struct FTSSearchTests {
    @Test func twoCharacterWordMatchesCompoundsButNotSplitCharacters() async throws {
        let f = try await SearchFixture()
        let plain = try await f.add("周会", ["今天整理了笔记。"])
        let compound = try await f.add("采购", ["新买的笔记本电脑到了。"])
        let reading = try await f.add("读书笔记", [])
        try await f.add("干扰", ["用铅笔写下记录。", "钢笔　记号"])

        #expect(try await f.ids("笔记") == [plain.note.id, compound.note.id, reading.note.id])
        let hit = try #require(try await f.search.search(SearchQuery("笔记")).first { $0.noteID == plain.note.id })
        #expect(hit.highlights.map { String(hit.snippet[$0]) } == ["笔记"])
    }

    @Test func singleCharacterMatchesEveryPositionAndHighlightsOneCharacter() async throws {
        let f = try await SearchFixture()
        let first = try await f.add("一", ["笔记本"])
        let middle = try await f.add("二", ["用铅笔写"])
        let last = try await f.add("三", ["一支笔"])
        try await f.add("四", ["没有那个字"])

        #expect(try await f.ids("笔") == [first.note.id, middle.note.id, last.note.id])
        for hit in try await f.search.search(SearchQuery("笔")) {
            #expect(hit.highlights.map { String(hit.snippet[$0]) } == ["笔"], "\(hit.snippet)")
        }
    }

    @Test func mixedChineseAndEnglishMatchWithOrWithoutSpaces() async throws {
        let f = try await SearchFixture()
        let tight = try await f.add("同步", ["打开iCloud同步以后"])
        let spaced = try await f.add("同步二", ["用 iCloud 同步所有笔记"])
        try await f.add("干扰", ["登录 iCloud 服务，稍后检查同步状态"])
        let swift = try await f.add("并发", ["Swift并发模型"])

        #expect(try await f.ids("iCloud同步") == [tight.note.id, spaced.note.id])
        #expect(try await f.ids("icloud 同步").count == 3, "空格分开是两个条件，都出现就算")
        #expect(try await f.ids("swift并发") == [swift.note.id])
        let hit = try #require(try await f.hit("Swift并发"))
        #expect(hit.highlights.map { String(hit.snippet[$0]) } == ["Swift并发"])
    }

    @Test func englishIsCaseInsensitiveAndLastWordMatchesAsPrefix() async throws {
        let f = try await SearchFixture()
        let swiftUI = try await f.add("界面", ["用 SwiftUI 写界面"])
        let swift = try await f.add("语言", ["Swift 6 的严格并发"])
        let textKit = try await f.add("排版", ["ＴｅｘｔＫｉｔ 2 的布局"])
        try await f.add("其它", ["Rust 和 Go"])

        #expect(try await f.ids("swi") == [swiftUI.note.id, swift.note.id], "边打边搜：最后一个词按前缀")
        #expect(try await f.ids("SWIFTUI") == [swiftUI.note.id])
        #expect(try await f.ids("textkit") == [textKit.note.id], "全角字母折成半角")
        #expect(try await f.ids("swift 并发") == [swift.note.id], "不是最后一个词时整词匹配，SwiftUI 不算")
        #expect(try await f.ids("text*") == [textKit.note.id])
        #expect(try await f.ids("s").isEmpty, "一个字母不按前缀，免得边打边搜时一下子全命中")
    }

    @Test func severalWordsMustAllMatch() async throws {
        let f = try await SearchFixture()
        let both = try await f.add("笔记", ["本地搜索要快"])
        try await f.add("只有笔记", ["别的内容"])
        try await f.add("只有搜索", ["搜索框"])
        #expect(try await f.ids("笔记 搜索") == [both.note.id])
    }

    @Test func querySyntaxIsTreatedAsPlainText() async throws {
        let f = try await SearchFixture()
        let note = try await f.add("语法", ["AND OR NOT 都是普通单词，还有 \"引号\" 和 (括号)"])
        for text in ["AND", "\"引号\"", "NOT", "(括号", "NEAR(a b)", "a:b", "-", "***", "，。！", "   "] {
            _ = try await f.search.search(SearchQuery(text))
        }
        #expect(try await f.ids("AND") == [note.note.id])
        #expect(try await f.ids("\"引号\"") == [note.note.id])
        #expect(try await f.ids("，。！").isEmpty)
        #expect(try await f.search.search(SearchQuery("引号", limit: 0)).isEmpty)
    }

    @Test func bodyHitGivesExcerptFromFirstHitAndItsBlock() async throws {
        let f = try await SearchFixture()
        let long = String(repeating: "前面的内容很长很长，", count: 8)
        let added = try await f.add("会议记录", ["第一段没有那个词", long + "这里提到向量检索的做法", "第三段也提到向量检索"])

        let hit = try #require(try await f.hit("向量检索"))
        #expect(hit.noteID == added.note.id)
        #expect(hit.source == .body)
        #expect(hit.blockID == added.blocks[1].id, "第一个命中所在的块")
        #expect(hit.snippet.hasPrefix("…"), "从第一个命中的地方截取，前面加省略号")
        #expect(hit.snippet.contains("这里提到向量检索的做法 第三段"), "块之间的换行变成空格")
        #expect(hit.highlights.map { String(hit.snippet[$0]) } == ["向量检索", "向量检索"])
        let beforeHit = hit.snippet[hit.snippet.startIndex..<hit.highlights[0].lowerBound]
        #expect(beforeHit.count <= 11, "命中前面只留几个字")
    }

    @Test func titleOnlyHitGivesTitle() async throws {
        let f = try await SearchFixture()
        let added = try await f.add("季度规划", ["正文里没有"])
        let hit = try #require(try await f.hit("规划"))
        #expect(hit.noteID == added.note.id)
        #expect(hit.source == .title)
        #expect(hit.blockID == nil)
        #expect(hit.snippet == "季度规划")
        #expect(hit.highlights.map { String(hit.snippet[$0]) } == ["规划"])
    }

    @Test func titleMatchesRankAboveBodyMatches() async throws {
        let f = try await SearchFixture()
        let inBody = try await f.add("杂记", ["顺便记一下周报模板放在哪"])
        let inTitle = try await f.add("周报模板", ["每周五交"])
        let results = try await f.search.search(SearchQuery("周报"))
        #expect(results.map(\.noteID) == [inTitle.note.id, inBody.note.id])
        #expect(results[0].score > results[1].score)
    }

    @Test func textBlocksOfEveryKindAreIndexedAndOthersAreSkipped() async throws {
        let f = try await SearchFixture()
        let note = Note(notebookID: f.notebook.id, title: "各种块")
        let keys = SortKey.sequence(count: 6)
        let contents: [BlockContent] = [
            .heading(level: 2, text: "标题块"), .todo(checked: false, text: "待办块"), .quote("引用块"),
            .code(language: "swift", text: "let 代码块 = 1"), .divider,
            .ink(InkRef(width: 100, height: 100)),
        ]
        let blocks = zip(contents, keys).map { Block(noteID: note.id, sortKey: $1, content: $0) }
        try await f.repository.create(note, blocks: blocks)
        for text in ["标题块", "待办块", "引用块", "代码块"] {
            let hit = try #require(try await f.hit(text), "\(text)")
            #expect(hit.blockID == blocks[["标题块", "待办块", "引用块", "代码块"].firstIndex(of: text)!].id)
        }
    }

    @Test func highlightMarkerCharactersInTextDoNotBreakResults() async throws {
        let f = try await SearchFixture()
        try await f.add("标记", ["私用区\u{E000}字符\u{E001}在正文里"])
        let hit = try #require(try await f.hit("字符"))
        #expect(hit.highlights.map { String(hit.snippet[$0]) } == ["字符"])
    }
}

@Suite("全文搜索：索引跟着笔记变")
struct SearchIndexLifecycleTests {
    @Test func editsAreSearchableRightAway() async throws {
        let f = try await SearchFixture()
        let added = try await f.add("草稿", ["旧的内容"])
        var block = added.blocks[0]
        block.content = .paragraph("新的内容是向量检索")
        try await f.repository.apply(BlockChangeSet(upserts: [block]), to: added.note.id)
        #expect(try await f.ids("向量检索") == [added.note.id])
        #expect(try await f.ids("旧的").isEmpty)

        var note = added.note
        note.title = "改过的标题"
        try await f.repository.update(note)
        #expect(try await f.ids("改过") == [added.note.id])
        #expect(try await f.ids("草稿").isEmpty)

        try await f.repository.apply(BlockChangeSet(deletions: [block.id]), to: added.note.id)
        #expect(try await f.ids("向量检索").isEmpty, "删掉的块不再搜得到")
    }

    @Test func lockedNotesNeverEnterTheIndex() async throws {
        let f = try await SearchFixture()
        try await f.add("机密", ["银行卡密码提示"], isLocked: true)
        let open = try await f.add("公开", ["普通内容"])
        #expect(try await f.ids("密码").isEmpty)
        #expect(try await f.ids("机密").isEmpty, "标题也不进索引")

        var locked = open.note
        locked.isLocked = true
        try await f.repository.update(locked)
        #expect(try await f.ids("普通").isEmpty)
        try await f.search.waitUntilIndexed()
        #expect(try await f.repository.indexedDocumentCount() == 0, "加密以后索引里的内容删掉")
        #expect(try await f.repository.indexedNoteIDs(matching: "普通").isEmpty)
    }

    @Test func trashedNotesAreOnlyFoundInTrash() async throws {
        let f = try await SearchFixture()
        let added = try await f.add("旧方案", ["废弃的设计"])
        try await f.repository.moveToTrash(added.note.id)
        #expect(try await f.ids("设计").isEmpty)
        #expect(try await f.ids("设计", scope: .trash) == [added.note.id])

        try await f.repository.restore(added.note.id)
        #expect(try await f.ids("设计") == [added.note.id])
        #expect(try await f.ids("设计", scope: .trash).isEmpty)

        try await f.repository.moveToTrash(added.note.id)
        try await f.repository.deletePermanently(added.note.id)
        #expect(try await f.ids("设计", scope: .trash).isEmpty)
        try await f.search.waitUntilIndexed()
        #expect(try await f.repository.indexedDocumentCount() == 0, "永久删除以后索引行也删掉")
    }

    @Test func backgroundIndexingCatchesUpWithinOneSecond() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(component: "fts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try NoteLibrary.open(at: directory, extensions: [FTSSearchService.storeExtension])
        let search = FTSSearchService(library: library)
        let repository = library.repository
        let book = Notebook(name: "收件箱", sortKey: "V")
        try await repository.save(book)
        let note = Note(notebookID: book.id, title: "草稿")
        var block = Block(noteID: note.id, sortKey: "V", content: .paragraph("第一版"))
        try await repository.create(note, blocks: [block])
        // 先等后台任务把建好的笔记写进索引，之后的改动只能靠它收到改动通知，不能靠它启动时的那次检查
        let initial = try await waitUntil(timeout: .seconds(5)) {
            try await repository.indexedNoteIDs(matching: "\"第一版\"") == [note.id]
        }
        try #require(initial != nil)

        // 不调 search：只靠后台任务写索引。连改两次，确认队列空了以后还能接着收到通知
        for word in ["离线优先", "本地同步"] {
            try await Task.sleep(for: .milliseconds(300))
            block.content = .paragraph(RichText("这一版写了\(word)"))
            try await repository.apply(BlockChangeSet(upserts: [block]), to: note.id)
            let elapsed = try await waitUntil(timeout: .seconds(1)) {
                try await repository.indexedNoteIDs(matching: "\"\(word)\"") == [note.id]
            }
            #expect(elapsed != nil, "改完 1 秒内进索引：\(word)")
        }
        #expect(try await repository.pendingIndexCount() == 0)
        withExtendedLifetime(search) {}
    }
}

@Suite("全文搜索：范围和类型")
struct SearchScopeTests {
    /// 每种范围的结果都和 `notes(in:)` 一致：两边的过滤条件是分开写的，靠这个测试对齐
    @Test func scopesMatchRepositoryQueries() async throws {
        let f = try await SearchFixture()
        let work = Notebook(name: "工作", sortKey: "W")
        let project = Notebook(parentID: work.id, name: "项目 A", sortKey: "V")
        try await f.repository.save(work)
        try await f.repository.save(project)
        try await f.add("关键词 一", notebookID: work.id, tags: ["工作"])
        try await f.add("关键词 二", notebookID: project.id, tags: ["工作/项目A"], isPinned: true)
        try await f.add("关键词 三", kind: .handwriting, tags: ["工作项目"])
        try await f.add("关键词 四", isPinned: true)
        let trashed = try await f.add("关键词 五", notebookID: project.id, tags: ["工作"])
        try await f.repository.moveToTrash(trashed.note.id)
        try await f.add("关键词 六", isLocked: true)
        try await f.add("无关 七", notebookID: work.id, tags: ["工作"])

        let scopes: [NoteQuery.Scope] = [
            .all, .trash, .pinned, .notebook(work.id, includeDescendants: false),
            .notebook(work.id, includeDescendants: true), .tag("工作"), .tag("工作/项目A"), .tag("  "),
        ]
        for scope in scopes {
            for kinds in [nil, Set([NoteKind.handwriting]), Set<NoteKind>()] {
                let expected = try await f.repository.notes(in: NoteQuery(scope: scope, kinds: kinds))
                    .filter { $0.title.hasPrefix("关键词") && !$0.isLocked }.map(\.id)
                #expect(try await f.ids("关键词", scope: scope, kinds: kinds) == Set(expected), "\(scope) \(kinds ?? [])")
            }
        }
    }
}
