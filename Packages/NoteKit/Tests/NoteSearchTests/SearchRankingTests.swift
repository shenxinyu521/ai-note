import Foundation
import NoteCore
import NoteSearch
import Testing

/// C-12 留下的疑问：笔记很少、一个词出现在一半以上的笔记里时，FTS5 把负的 IDF 截成 1e-6，
/// 分数都接近 0，排序会不会变得随意（C-14 实测后定下来）。
@Suite("全文搜索：笔记很少时的排序")
struct SearchRankingTests {
    /// 分数整体变小，但相对大小照样看标题权重、出现次数和长度
    @Test func commonWordStillRanksTitleThenFrequency() async throws {
        let f = try await SearchFixture()
        let inTitle = try await f.add("周报", ["本周进展"])
        let threeTimes = try await f.add("杂记", ["周报 周报 周报 写了三遍"])
        let onceInLongText = try await f.add("随手", ["提到一次周报，后面还有很多很多很多字把这段拉长拉长拉长拉长拉长拉长"])
        let titleAndBody = try await f.add("周报模板", ["每周五交周报"])

        let hits = try await f.search.search(SearchQuery("周报")).hits
        let order = hits.map(\.noteID)
        #expect(hits.allSatisfy { $0.score > 0 }, "分数接近 0 但仍是正数：\(hits.map(\.score))")
        #expect(Set(order.prefix(2)) == [inTitle.note.id, titleAndBody.note.id], "标题命中的排在前面")
        #expect(order.suffix(2) == [threeTimes.note.id, onceInLongText.note.id], "正文出现次数多的排在前面")
    }

    /// 分数一样时修改时间新的在前（原来按索引行号，等于按建索引的先后）
    @Test func tiesAreOrderedByModifiedTime() async throws {
        let f = try await SearchFixture()
        let older = try await f.add("周会纪要", ["讨论排期"])
        try await Task.sleep(for: .milliseconds(5))
        let newer = try await f.add("周会纪要", ["讨论排期"])
        let hits = try await f.search.search(SearchQuery("周会")).hits
        #expect(hits.count == 2 && hits[0].score == hits[1].score, "前提：两篇分数一样")
        #expect(hits.map(\.noteID) == [newer.note.id, older.note.id])

        // 改了旧的那篇，它就排到前面
        try await f.repository.update(older.note)
        #expect(try await f.search.search(SearchQuery("周会")).hits.map(\.noteID) == [older.note.id, newer.note.id])
    }
}
