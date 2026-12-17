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

        let chinese = try await search.search(SearchQuery("表格"))
        #expect(chinese.count == 1)
        let hit = try #require(chinese.first)
        #expect(String(hit.snippet[hit.highlights[0]]) == "表格")

        #expect(try await search.search(SearchQuery("MIXED")).count == 1, "英文不区分大小写")
        #expect(try await search.search(SearchQuery("需求评审")).first?.source == .title, "标题命中排在前面")
        #expect(try await search.search(SearchQuery("已经不需要")).isEmpty, "默认不搜废纸篓")
        #expect(try await search.search(SearchQuery("已经不需要", scope: .trash)).count == 1)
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
