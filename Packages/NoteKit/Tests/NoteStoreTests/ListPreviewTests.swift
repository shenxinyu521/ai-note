import Foundation
import GRDB
import NoteCore
import NoteCoreTesting
import NoteStore
import Testing

/// 列表卡片的预览（`note-list-preview` 迁移、`note_previews` 表）和侧栏篇数在真实库上的行为。
/// 契约里的行为（规则、加密、分页、订阅）由 `RepositoryContract` 检查，这里只测存储层自己的事。
@Suite("NoteStore 列表卡片和篇数")
struct ListPreviewTests {
    private func withDirectory(_ run: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(component: "C22-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try await run(directory)
    }

    /// v1 的旧库（有笔记、块、图片、手写、加密和废纸篓里的笔记）升级：迁移给每篇笔记回填预览，结果和按规则现算的一样。
    @Test func upgradeFromV1BackfillsEveryNote() async throws {
        try await withDirectory { directory in
            let book = Notebook(name: "收件箱", sortKey: "V")
            let image = AttachmentRef(
                sha256: String(repeating: "a", count: 64), mimeType: "image/png", fileName: "图.png", byteCount: 3)
            let canvas = InkRef(width: 800, height: 1100, paper: .lined)
            let text = Note(notebookID: book.id, title: "图文")
            let sketch = Note(notebookID: book.id, kind: .handwriting, title: "手写")
            let secret = Note(notebookID: book.id, title: "加密", isLocked: true)
            let trashed = Note(notebookID: book.id, title: "废纸篓")
            let empty = Note(notebookID: book.id, title: "空白")
            do {
                let library = try NoteLibrary.open(at: directory)
                let repo = library.repository
                try await repo.save(book)
                let toggle = Block(noteID: text.id, sortKey: "2", content: .toggle("折叠"))
                try await repo.create(
                    text,
                    blocks: [
                        Block(noteID: text.id, sortKey: "1", content: .heading(level: 1, text: "迁移前\n写的")),
                        toggle,
                        Block(noteID: text.id, parentID: toggle.id, sortKey: "0", content: .image(image, width: 120)),
                        Block(noteID: text.id, sortKey: "3", content: .paragraph("最后一段")),
                    ])
                try await repo.create(sketch, blocks: [Block(noteID: sketch.id, sortKey: "V", content: .ink(canvas))])
                try await repo.create(
                    secret, blocks: [Block(noteID: secret.id, sortKey: "V", content: .paragraph("不能出现在列表里"))])
                try await repo.create(
                    trashed, blocks: [Block(noteID: trashed.id, sortKey: "V", content: .paragraph("删掉之前写的"))])
                try await repo.moveToTrash(trashed.id)
                try await repo.create(empty, blocks: [])
                try await rollBackToV1(repo)
            }

            let library = try NoteLibrary.open(at: directory)
            let repo = library.repository
            let migrations = try await repo.writer.read { db in
                try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
            }
            #expect(migrations == ["v1", "note-list-preview"])

            let active = try await repo.listItems(in: NoteQuery())
            let inTrash = try await repo.listItems(in: NoteQuery(scope: .trash))
            let previews = Dictionary(uniqueKeysWithValues: (active + inTrash).map { ($0.id, $0.preview) })
            #expect(
                previews[text.id]
                    == NoteListPreview(summary: "迁移前 写的 折叠 最后一段", firstImage: image, ink: nil))
            #expect(previews[sketch.id] == NoteListPreview(ink: canvas))
            #expect(previews[secret.id] == .empty, "加密笔记回填空的预览")
            #expect(previews[trashed.id]?.summary == "删掉之前写的", "废纸篓里的笔记也回填")
            #expect(previews[empty.id] == .empty)
            for (id, preview) in previews where id != secret.id {
                #expect(preview == NoteListPreview(blocks: try await repo.blocks(of: id)), "和按规则现算的一样")
            }
            // 每篇笔记都有一行，加密的那行是空的
            let (rowCount, secretRow) = try await repo.writer.read { db in
                let count = try Int.fetchOne(db, sql: "SELECT count(*) FROM note_previews")
                let row = try Row.fetchOne(
                    db,
                    sql:
                        "SELECT summary, firstImage IS NULL AND ink IS NULL AS noRefs FROM note_previews WHERE noteID = ?",
                    arguments: [secret.id])
                let summary: String? = row?["summary"]
                let noRefs: Bool? = row?["noRefs"]
                return (count, summary.map { ($0, noRefs) })
            }
            #expect(rowCount == 5)
            #expect(secretRow?.0 == "" && secretRow?.1 == true)
        }
    }

    /// 摘要满了以后只解码可能是图片、手写的块：结果要和全部解码一样。解码不了的块（未来的块类型）跳过。
    /// 没有嵌套（让 SQLite 按顺序给）和有嵌套（在内存里排先序）两条路都测。
    @Test(arguments: [false, true])
    func lateMediaIsFoundAfterSummaryIsFull(nested: Bool) async throws {
        let repo = try GRDBNoteRepository.inMemory()
        let note = Note(notebookID: UUID(), title: "长笔记")
        let keys = SortKey.sequence(count: 205)
        var blocks = (0..<200).map { index in
            Block(noteID: note.id, sortKey: keys[index], content: .paragraph(RichText("第 \(index) 段，写满摘要以后还有很多")))
        }
        if nested {
            // 第 3 段挂到第 1 段下面：按块树它排在第 1 段后面、第 2 段前面
            blocks[3].parentID = blocks[1].id
        }
        let image = AttachmentRef(
            sha256: String(repeating: "b", count: 64), mimeType: "image/jpeg", fileName: "image", byteCount: 9)
        let fileNamedInk = AttachmentRef(
            sha256: String(repeating: "c", count: 64), mimeType: "text/plain", fileName: "ink", byteCount: 1)
        let canvas = InkRef(width: 10, height: 20, paper: .dotted)
        blocks += [
            // 文件名碰巧叫 "ink"：字节里有 "ink"，解码后发现不是手写块，接着往后找
            Block(noteID: note.id, sortKey: keys[200], content: .file(fileNamedInk)),
            Block(noteID: note.id, sortKey: keys[201], content: .paragraph("正文里写 \"image\" 不算图片")),
            Block(noteID: note.id, sortKey: keys[202], content: .image(image, width: nil)),
            Block(noteID: note.id, sortKey: keys[203], content: .ink(canvas)),
        ]
        try await repo.create(note, blocks: blocks)
        // 未来版本的块类型：解码不了，跳过，不影响别的块
        let future = UUID()
        try await repo.writer.write { db in
            try db.execute(
                literal: """
                    INSERT INTO blocks (id, noteID, sortKey, content, version, updatedAt)
                    VALUES (\(future), \(note.id), \(SortKey.between(nil, keys[0])), \(Data(#"{"hologram":{}}"#.utf8)), 1, 0)
                    """)
        }
        // 随便改一块，触发从库里重算
        try await repo.apply(BlockChangeSet(upserts: [blocks[1]]), to: note.id)

        let item = try #require(try await repo.listItems(in: NoteQuery()).first)
        var expected = NoteListPreview(blocks: blocks)
        #expect(expected.summary.count == NoteListPreview.summaryLength)
        #expect(expected.summary.hasPrefix(nested ? "第 0 段，写满摘要以后还有很多 第 1 段，写满摘要以后还有很多 第 3 段" : "第 0 段"))
        expected.firstImage = image
        expected.ink = canvas
        #expect(item.preview == expected)
    }

    /// 绕过 Repository 直接写进库的笔记（比如测试语料）没有预览行：列表照样列出来，预览是空的。
    @Test func noteWithoutPreviewRowIsListedWithEmptyPreview() async throws {
        let repo = try GRDBNoteRepository.inMemory()
        let note = Note(notebookID: UUID(), title: "直接写进库的")
        try await repo.create(note, blocks: [Block(noteID: note.id, sortKey: "V", content: .paragraph("正文"))])
        try await repo.writer.write { db in try db.execute(sql: "DELETE FROM note_previews") }
        let items = try await repo.listItems(in: NoteQuery())
        #expect(items.map(\.id) == [note.id])
        #expect(items.first?.preview == .empty)
    }

    /// 永久删除笔记时预览行跟着删（外键级联）。
    @Test func deletingNoteRemovesItsPreview() async throws {
        let repo = try GRDBNoteRepository.inMemory()
        let note = Note(notebookID: UUID(), title: "要删的")
        try await repo.create(note, blocks: [Block(noteID: note.id, sortKey: "V", content: .paragraph("正文"))])
        try await repo.deletePermanently(note.id)
        let count = try await repo.writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM note_previews") }
        #expect(count == 0)
    }

    /// 1 万篇笔记：一页列表卡片 < 100 毫秒，一次算完全部篇数 < 50 毫秒。数据在测试里生成，存在磁盘上的笔记库里；
    /// 先当成 v1 的旧库写进去，再打开升级，顺便量回填要多久。
    ///
    /// 不拿最慢的一次来判（同 C-23 的万篇搜索测试）：CI 的托管机器偶尔整机卡一下，单次会突然慢好几倍，
    /// 2026-12-17 第一次推送时篇数 10 次的 P50 44 ms、最慢 50.2 ms 就挂过。现在这样判，列表一页和篇数各自：
    /// - 先预热一遍，不计入下面两条；
    /// - 列表一页：7 种查询轮流跑 5 轮，每种 5 次的中位数 < 100 ms，35 次合起来的 P95 < 100 ms；
    ///   篇数：计时 40 次，中位数和 P95 都 < 50 ms。真的变慢了每次都慢，中位数就超；机器偶尔卡一下只影响一两次；
    /// - 连预热在内，任何一次都不超过要求的 5 倍（一页 500 ms，篇数 250 ms）：挡住只偶尔出现、但慢得多的退化。
    @Test func tenThousandNotes() async throws {
        try await PerformanceTestGate.exclusively { try await measureTenThousandNotes() }
    }

    private func measureTenThousandNotes() async throws {
        try await withDirectory { directory in
            let fixture = TenThousandNotes()
            do {
                let library = try NoteLibrary.open(at: directory)
                try await fixture.insert(into: library.repository)
                try await rollBackToV1(library.repository)
            }
            let clock = ContinuousClock()
            var opened: NoteLibrary?
            let backfill = try clock.measure { opened = try NoteLibrary.open(at: directory) }
            let repo = try #require(opened).repository

            let pageQueries: [(String, NoteQuery, Int)] = [
                ("全部第一页", NoteQuery(), 0),
                ("全部第 100 页", NoteQuery(), 4_950),
                ("笔记本（含子笔记本）", NoteQuery(scope: .notebook(fixture.notebooks[0].id, includeDescendants: true)), 0),
                ("标签（含子标签）", NoteQuery(scope: .tag("工作")), 0),
                ("置顶", NoteQuery(scope: .pinned), 0),
                ("废纸篓", NoteQuery(scope: .trash), 0),
                ("按标题", NoteQuery(sort: .titleAscending), 0),
            ]
            let measurePage = { (index: Int) async throws -> Duration in
                let (name, query, offset) = pageQueries[index]
                var count = 0
                let elapsed = try await clock.measure {
                    count = try await repo.listItems(in: query, offset: offset, limit: 50).count
                }
                #expect(count > 0, "\(name) 应有结果")
                return elapsed
            }
            var pageWarmUp: [Duration] = []
            for index in pageQueries.indices {
                pageWarmUp.append(try await measurePage(index))
            }
            // pageSamples[i]：第 i 种查询每一轮的耗时
            let rounds = 5
            var pageSamples = Array(repeating: [Duration](), count: pageQueries.count)
            for _ in 0..<rounds {
                for index in pageQueries.indices {
                    pageSamples[index].append(try await measurePage(index))
                }
            }

            var counts = NoteCounts()
            let countWarmUp = try await clock.measure { counts = try await repo.noteCounts() }
            var countSamples: [Duration] = []
            for _ in 0..<40 {
                countSamples.append(try await clock.measure { counts = try await repo.noteCounts() })
            }
            var fullList: [NoteListItem] = []
            let fullTime = try await clock.measure { fullList = try await repo.listItems(in: NoteQuery()) }
            let notesTime = try await clock.measure { _ = try await repo.notes(in: NoteQuery()) }

            #expect(counts.all + counts.trash == 10_000)
            #expect(counts.all == fullList.count)
            for tag in ["工作", "工作/会议", "读书", "读书/1"] {
                let queried = try await repo.notes(in: NoteQuery(scope: .tag(tag))).count
                #expect(counts.tags[tag] == queried, "标签“\(tag)”的篇数应等于查询的篇数")
            }
            #expect(
                fullList.filter { $0.note.kind == .document }.allSatisfy {
                    !$0.preview.summary.isEmpty || $0.note.isLocked
                })

            let pageMedians = pageSamples.map { $0.sorted()[$0.count / 2] }
            let pageSlowest = pageSamples.map { $0.max() ?? .zero }
            let pageMeasured = pageSamples.flatMap(\.self).sorted()
            let pageP95 = pageMeasured[pageMeasured.count * 95 / 100]
            let countMeasured = countSamples.sorted()
            let countMedian = countMeasured[countMeasured.count / 2]
            let countP95 = countMeasured[countMeasured.count * 95 / 100]
            /// 最大的那个值和对应的查询
            func worst(_ values: [Duration]) -> String {
                let index = values.indices.max { values[$0] < values[$1] } ?? 0
                return "\(values[index].msText)（\(pageQueries[index].0)）"
            }
            print(
                """
                [C-22] 1 万篇：回填 \(backfill.msText)；\
                一页 50 篇：预热最慢 \(worst(pageWarmUp))，计时 \(pageMeasured.count) 次 P50 \(pageMeasured[pageMeasured.count / 2].msText)，\
                P95 \(pageP95.msText)，最慢 \(worst(pageSlowest))，每种 \(rounds) 次的中位数最慢 \(worst(pageMedians))；\
                篇数：预热 \(countWarmUp.msText)，计时 \(countMeasured.count) 次 P50 \(countMedian.msText)，\
                P95 \(countP95.msText)，最慢 \((countMeasured.last ?? .zero).msText)；\
                不分页全部 \(fullList.count) 篇 \(fullTime.msText)（对照：notes(in:) \(notesTime.msText)）
                """)

            for (index, (name, _, _)) in pageQueries.enumerated() {
                #expect(
                    pageMedians[index] < .milliseconds(100),
                    "一页列表卡片（\(name)）\(rounds) 次的中位数 \(pageMedians[index].msText)，每次：\(pageSamples[index].map(\.msText))"
                )
                #expect(
                    max(pageWarmUp[index], pageSlowest[index]) < .milliseconds(500),
                    "一页列表卡片（\(name)）预热 \(pageWarmUp[index].msText)，计时的 \(rounds) 次最慢 \(pageSlowest[index].msText)")
            }
            #expect(pageP95 < .milliseconds(100), "一页列表卡片 \(pageMeasured.count) 次的 P95：\(pageP95.msText)")
            #expect(countMedian < .milliseconds(50), "全部篇数 \(countMeasured.count) 次的中位数：\(countMedian.msText)")
            #expect(countP95 < .milliseconds(50), "全部篇数 \(countMeasured.count) 次的 P95：\(countP95.msText)")
            #expect(
                max(countWarmUp, countMeasured.last ?? .zero) < .milliseconds(250),
                "全部篇数预热 \(countWarmUp.msText)，计时的最慢 \((countMeasured.last ?? .zero).msText)")
        }
    }
}

/// 把库退回 v1：删掉 `note-list-preview` 建的表和迁移记录。v1 的表结构没变过，这样得到的库和 v1 写出来的一样。
private func rollBackToV1(_ repo: GRDBNoteRepository) async throws {
    try await repo.writer.write { db in
        try db.execute(sql: "DROP TABLE note_previews")
        try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'note-list-preview'")
        let tables = try String.fetchAll(
            db, sql: "SELECT name FROM sqlite_schema WHERE type = 'table' AND name != 'grdb_migrations' ORDER BY name")
        precondition(tables == ["blocks", "links", "note_tags", "notebooks", "notes"], "\(tables)")
    }
}

/// 1 万篇测试笔记：5 个顶层笔记本各带 3 个子笔记本，中英混合正文，三篇里一篇有图，一成是整页手写，
/// 带两级、三级标签（约四分之一的笔记有两个以上标签落在同一个父标签下，篇数要去重），一些置顶、加密、在废纸篓里。
/// 一个事务里直接写表（逐篇 `create` 太慢），之后由迁移回填预览。
private struct TenThousandNotes {
    let notebooks: [Notebook]

    init() {
        var notebooks: [Notebook] = []
        let keys = SortKey.sequence(count: 5)
        for (index, key) in keys.enumerated() {
            let parent = Notebook(name: "笔记本 \(index)", sortKey: key)
            notebooks.append(parent)
            for (childIndex, childKey) in SortKey.sequence(count: 3).enumerated() {
                notebooks.append(Notebook(parentID: parent.id, name: "子笔记本 \(index)-\(childIndex)", sortKey: childKey))
            }
        }
        self.notebooks = notebooks
    }

    func insert(into repo: GRDBNoteRepository) async throws {
        for notebook in notebooks { try await repo.save(notebook) }
        let notebookIDs = notebooks.map(\.id)
        let encoder = JSONEncoder()
        let sentences = [
            "今天和团队讨论了 Swift 并发的迁移方案，", "会议纪要：下周发布 beta 版本，", "读书笔记：《设计模式》第三章，",
            "Follow up with the design review and update the roadmap.", "记录一下 SQLite FTS5 的分词器怎么注册，",
            "买菜：西红柿、鸡蛋、葱，", "The quick brown fox jumps over the lazy dog. ",
        ]
        try await repo.writer.write { db in
            let base = Date.now.timeIntervalSinceReferenceDate - 10_000 * 60
            for index in 0..<10_000 {
                let id = UUID()
                let kind: NoteKind = index % 10 == 9 ? .handwriting : .document
                let time = base + Double(index) * 60
                try db.execute(
                    literal: """
                        INSERT INTO notes (id, notebookID, kind, title, isPinned, isLocked, createdAt, updatedAt, deletedAt)
                        VALUES (\(id), \(notebookIDs[index % notebookIDs.count]), \(kind.rawValue), \("笔记 \(index)"),
                            \(index % 97 == 0), \(index % 101 == 0), \(time), \(time), \(index % 50 == 0 ? time : nil))
                        """)
                var tags = ["工作/项目\(index % 7)", index % 3 == 0 ? "读书/\(index % 5)/摘抄" : "生活"]
                if index % 5 == 0 { tags.append("工作/会议") }
                if index % 20 == 1 { tags.append("工作") }
                for tag in tags {
                    try db.execute(literal: "INSERT INTO note_tags (noteID, tag) VALUES (\(id), \(tag))")
                }
                var contents: [BlockContent]
                if kind == .handwriting {
                    contents = [.ink(InkRef(width: 800, height: 1100, paper: .lined))]
                } else {
                    contents = [.heading(level: 1, text: RichText("标题 \(index)"))]
                    for paragraph in 0..<4 {
                        let text = (0..<3).map { sentences[(index + paragraph + $0) % sentences.count] }.joined()
                        contents.append(.paragraph(RichText(text)))
                    }
                    if index % 3 == 0 {
                        let hash = String(format: "%064x", index)
                        let ref = AttachmentRef(
                            sha256: hash, mimeType: "image/png", fileName: "\(index).png", byteCount: 1)
                        contents.insert(.image(ref, width: nil), at: 2)
                    }
                }
                for (content, key) in zip(contents, SortKey.sequence(count: contents.count)) {
                    try db.execute(
                        literal: """
                            INSERT INTO blocks (id, noteID, sortKey, content, version, updatedAt)
                            VALUES (\(UUID()), \(id), \(key), \(try encoder.encode(content)), 1, \(time))
                            """)
                }
            }
        }
    }
}

extension Duration {
    /// 毫秒，保留一位小数，例如 "12.3 ms"
    fileprivate var msText: String {
        let (seconds, attoseconds) = components
        let milliseconds = Double(seconds) * 1_000 + Double(attoseconds) / 1e15
        return String(format: "%.1f ms", milliseconds)
    }
}
