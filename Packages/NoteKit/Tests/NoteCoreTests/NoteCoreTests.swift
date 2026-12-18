import Foundation
import NoteCore
import NoteCoreTesting
import Testing

@Suite("InMemoryRepository 契约")
struct InMemoryContractTests {
    @Test(arguments: RepositoryContract.checks)
    func contract(_ check: RepositoryContract.Check) async throws {
        try await check.run(InMemoryRepository())
    }
}

@Suite("InMemoryAttachmentStore 契约")
struct InMemoryAttachmentStoreContractTests {
    @Test(arguments: AttachmentStoreContract.checks)
    func contract(_ check: AttachmentStoreContract.Check) async throws {
        try await check.run(InMemoryAttachmentStore())
    }
}

@Suite("InMemoryInkStore 契约")
struct InMemoryInkStoreContractTests {
    @Test(arguments: InkStoreContract.checks)
    func contract(_ check: InkStoreContract.Check) async throws {
        try await check.run(InMemoryInkStore())
    }
}

@Suite("SortKey")
struct SortKeyTests {
    @Test func betweenIsStrictlyBetween() {
        let cases: [(String?, String?)] = [
            (nil, nil), (nil, "V"), ("V", nil), ("a", "b"), ("a", "a1"), ("az", "b"), ("1", "2"), ("zzz", nil),
            (nil, "01"), ("y", "z"),
        ]
        for (a, b) in cases {
            let mid = SortKey.between(a, b)
            #expect(SortKey.isValid(mid), "\(mid) 不合法")
            if let a { #expect(a < mid, "\(a) < \(mid)") }
            if let b { #expect(mid < b, "\(mid) < \(b)") }
        }
    }

    @Test func randomInsertionsKeepOrder() {
        var rng = SystemRandomNumberGenerator()
        var keys: [String] = []
        for _ in 0..<2_000 {
            let i = Int.random(in: 0...keys.count, using: &rng)
            let key = SortKey.between(i > 0 ? keys[i - 1] : nil, i < keys.count ? keys[i] : nil)
            keys.insert(key, at: i)
        }
        #expect(keys == keys.sorted())
        #expect(Set(keys).count == keys.count)
        #expect(keys.allSatisfy(SortKey.isValid))
    }

    @Test func sequenceIsShortAndOrdered() {
        let keys = SortKey.sequence(count: 10_000)
        #expect(keys.count == 10_000)
        #expect(keys == keys.sorted())
        #expect(Set(keys).count == keys.count)
        #expect(keys.map(\.count).max()! <= 6, "1 万个 key 的长度应只按 log 增长")

        let inside = SortKey.sequence(count: 100, between: "a", and: "b")
        #expect(inside.first! > "a" && inside.last! < "b")
        #expect(inside == inside.sorted())
    }

    @Test func validity() {
        #expect(SortKey.isValid("V"))
        #expect(!SortKey.isValid(""))
        #expect(!SortKey.isValid("a0"))
        #expect(!SortKey.isValid("中"))
    }
}

@Suite("Tag")
struct TagTests {
    @Test func normalize() {
        #expect(Tag.normalize("#Work/ProjectA") == "work/projecta")
        #expect(Tag.normalize("  读书  ") == "读书")
        #expect(Tag.normalize("/a//b/") == "a/b")
        #expect(Tag.normalize("#") == nil)
        #expect(Tag.normalize("   ") == nil)
    }

    @Test func hierarchy() {
        #expect(Tag.tag("工作/项目a", isWithin: "工作"))
        #expect(Tag.tag("工作", isWithin: "工作"))
        #expect(!Tag.tag("工作室", isWithin: "工作"))
    }
}

@Suite("模型")
struct ModelTests {
    @Test func blockContentRoundTripsThroughJSON() throws {
        let contents: [BlockContent] = [
            .heading(level: 2, text: "标题"),
            .todo(checked: true, text: RichText(runs: [TextRun("粗", marks: [.bold, .highlight(color: "yellow")])])),
            .paragraph(RichText(runs: [TextRun("链接", marks: [.noteLink(UUID(), blockID: UUID())])])),
            .image(AttachmentRef(sha256: "ab", mimeType: "image/png", fileName: "a.png", byteCount: 1), width: 320),
            .ink(InkRef(width: 100, height: 200, paper: .grid)),
            .table(columns: 3),
            .divider,
        ]
        let data = try JSONEncoder().encode(contents)
        let decoded = try JSONDecoder().decode([BlockContent].self, from: data)
        #expect(decoded == contents)
    }

    @Test func plainTextAndLinks() {
        let target = UUID()
        let text = RichText(runs: [TextRun("见 "), TextRun("这里", marks: [.noteLink(target, blockID: nil)])])
        #expect(text.plainText == "见 这里")
        #expect(text.noteLinks.map(\.note) == [target])
        #expect(BlockContent.code(language: "swift", text: "let x = 1").plainText == "let x = 1")
        #expect(BlockContent.divider.plainText.isEmpty)
    }
}

@Suite("示例数据与内存服务")
struct InMemoryServiceTests {
    @Test func sampleDataPopulates() async throws {
        let repo = await InMemoryRepository.withSampleData()
        #expect(try await repo.notebooks().count == 4)
        let live = try await repo.notes(in: NoteQuery())
        #expect(live.count == 5)
        #expect(live.first?.isPinned == true, "置顶笔记应排在最前")
        #expect(try await repo.notes(in: NoteQuery(scope: .trash)).count == 1)
        let plan = live.first { $0.title == "项目 A 需求评审" }!
        #expect(try await repo.backlinks(to: plan.id).count == 1)
    }

    @Test func searchFindsChineseAndEnglish() async throws {
        let repo = await InMemoryRepository.withSampleData()
        let search = InMemorySearchService(repository: repo)

        let chinese = try await search.search(SearchQuery("表格")).hits
        #expect(chinese.count == 1)
        let hit = try #require(chinese.first)
        #expect(String(hit.snippet[hit.highlights[0]]) == "表格")

        #expect(try await search.search(SearchQuery("MIXED")).hits.count == 1, "英文不区分大小写")
        let review = try #require(try await search.search(SearchQuery("需求评审")).hits.first, "标题命中排在前面")
        #expect(review.title == "项目 A 需求评审")
        #expect(review.titleHighlights.map { String(review.title[$0]) } == ["需求评审"])
        #expect(try await search.search(SearchQuery("已经不需要")).hits.isEmpty, "默认不搜废纸篓")
        #expect(try await search.search(SearchQuery("已经不需要", filter: SearchFilter(inTrash: true))).hits.count == 1)
    }

    @Test func attachmentsAreDeduplicated() async throws {
        let store = InMemoryAttachmentStore()
        let data = Data("hello".utf8)
        let a = try await store.importData(data, fileName: "a.txt", mimeType: "text/plain")
        let b = try await store.importData(data, fileName: "b.txt", mimeType: "text/plain")
        #expect(a.sha256 == b.sha256)
        #expect(a.sha256 == "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
        #expect(try Data(contentsOf: try await store.url(for: a)) == data)
    }
}

@Suite("列表卡片预览的规则")
struct NoteListPreviewTests {
    private let note = UUID()

    private func block(_ key: String, _ text: String, parent: BlockID? = nil, id: BlockID = UUID()) -> Block {
        Block(id: id, noteID: note, parentID: parent, sortKey: key, content: .paragraph(RichText(text)))
    }

    @Test func documentOrderIsPreorderOfTheBlockTree() {
        let a = block("1", "a")
        let a1 = block("5", "a1", parent: a.id)
        let a2 = block("6", "a2", parent: a.id)
        let a1x = block("0", "a1x", parent: a1.id)
        let b = block("2", "b")
        let orphan = block("3", "父块还没到", parent: UUID())
        let ordered = NoteListPreview.documentOrder(
            [a2, orphan, a1x, b, a, a1], id: \.id, parentID: \.parentID, sortKey: \.sortKey)
        #expect(ordered.map(\.content.plainText) == ["a", "a1", "a1x", "a2", "b", "父块还没到"])
    }

    @Test func sameSortKeyIsOrderedByIDBytes() {
        let ids = (0..<20).map { _ in UUID() }
        let blocks = ids.map { block("V", $0.uuidString, id: $0) }
        let ordered = NoteListPreview.documentOrder(
            blocks.shuffled(), id: \.id, parentID: \.parentID, sortKey: \.sortKey)
        #expect(ordered.map(\.id) == ids.sorted { $0.uuidString < $1.uuidString })
    }

    @Test func cyclesAreKeptAfterReachableBlocks() {
        let x = UUID()
        let y = UUID()
        let cycleX = block("1", "环 x", parent: y, id: x)
        let cycleY = block("2", "环 y", parent: x, id: y)
        let selfParent = UUID()
        let loop = block("0", "自己是自己的父块", parent: selfParent, id: selfParent)
        let root = block("9", "顶层")
        let ordered = NoteListPreview.documentOrder(
            [cycleY, root, loop, cycleX], id: \.id, parentID: \.parentID, sortKey: \.sortKey)
        #expect(ordered.map(\.content.plainText) == ["顶层", "自己是自己的父块", "环 x", "环 y"])
    }

    @Test func whitespaceCollapsesToSingleSpaces() {
        let preview = NoteListPreview(blocks: [
            block("1", "  开头\r\n第二行\u{00A0}\u{3000}全角空格\t\t制表符  "),
            block("2", "\n\n"),
            block("3", "下一块"),
        ])
        #expect(preview.summary == "开头 第二行 全角空格 制表符 下一块")
    }

    @Test func summaryStopsAtLengthWithoutTrailingSpace() {
        let limit = NoteListPreview.summaryLength
        let exact = NoteListPreview(blocks: [block("1", String(repeating: "x", count: limit))])
        #expect(exact.summary.count == limit)
        let exactThenMore = NoteListPreview(blocks: [
            block("1", String(repeating: "x", count: limit - 2)), block("2", "yz"),
        ])
        #expect(exactThenMore.summary == String(repeating: "x", count: limit - 2) + " y", "空格也算一个字符")
        let spaceAtEnd = NoteListPreview(blocks: [block("1", String(repeating: "x", count: limit - 1) + " y")])
        #expect(spaceAtEnd.summary == String(repeating: "x", count: limit - 1))
    }

    @Test func builderReportsWhatItStillNeeds() {
        var builder = NoteListPreview.Builder()
        #expect(builder.needsText && builder.needsImage && builder.needsInk && !builder.isComplete)
        builder.add(.paragraph(RichText(String(repeating: "字", count: NoteListPreview.summaryLength))))
        #expect(!builder.needsText)
        let image = AttachmentRef(
            sha256: String(repeating: "f", count: 64), mimeType: "image/png", fileName: "a", byteCount: 1)
        builder.add(.image(image, width: nil))
        builder.add(.image(AttachmentRef(sha256: "", mimeType: "", fileName: "", byteCount: 0), width: nil))
        #expect(!builder.needsImage && builder.preview.firstImage == image, "只认第一张图片")
        let ink = InkRef(width: 1, height: 2)
        builder.add(.ink(ink))
        #expect(builder.isComplete && builder.preview.ink == ink)
    }
}
