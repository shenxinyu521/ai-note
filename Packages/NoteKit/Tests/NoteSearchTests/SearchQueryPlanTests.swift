import Foundation
import GRDB
import NoteCore
import NoteSearch
import NoteStore
import Testing

/// 全文搜索的执行计划（C-14）：不管 SQLite 是哪个版本、带什么筛选条件，都是扫全文索引 → 按 rowid 查 `search_docs`
/// → 按 id 查 `notes`。
///
/// 没有统计信息（没跑过 ANALYZE）时，SQLite 选计划不看数据有多少，所以这里用几篇笔记的库就能看到 1 万篇时的计划。
/// CI 的 macOS 26（SQLite 3.51.0）上原来带标签条件时是按 `noteID` 索引、拿整个标签列表去查 `search_docs`
/// （`noteID=? AND rowid=?`），1 万篇要一两秒，表的先后顺序却是对的，所以这里连每张表怎么查都检查。
@Suite("全文搜索：执行计划")
struct SearchQueryPlanTests {
    @Test func startsFromTheFullTextIndexWhateverTheFilter() async throws {
        let repository = try GRDBNoteRepository.inMemory(extensions: [FTSSearchService.storeExtension])
        let work = Notebook(name: "工作", sortKey: "M")
        try await repository.save(work)
        try await repository.save(Notebook(parentID: work.id, name: "项目", sortKey: "M"))
        let note = Note(notebookID: work.id, title: "笔记", tags: ["工作/项目"])
        try await repository.create(note, blocks: [])

        let match = try #require(FTS5QueryBuilder.buildMatchExpression(from: "笔记"))
        let lastMonth = Date.now.addingTimeInterval(-30 * 86_400)..<Date.distantFuture
        let filters: [(name: String, filter: SearchFilter)] = [
            ("不筛", SearchFilter()),
            ("笔记本", SearchFilter(notebook: work.id)),
            ("标签", SearchFilter(tag: "工作")),
            ("类型", SearchFilter(kinds: [.handwriting])),
            ("修改时间", SearchFilter(modified: lastMonth)),
            ("四个都有", SearchFilter(notebook: work.id, tag: "工作", kinds: [.document], modified: lastMonth)),
            ("废纸篓 + 标签", SearchFilter(inTrash: true, tag: "工作")),
        ]
        try await repository.writer.read { db in
            let version = try String.fetchOne(db, sql: "SELECT sqlite_version()") ?? "?"
            var report = ["[C-14] 全文搜索的执行计划（SQLite \(version)）"]
            for (name, filter) in filters {
                let ranking = try #require(FTSSearchService.rankingSQL(match: match, filter: filter, limit: 50))
                let (sql, arguments) = try ranking.build(db)
                let loops = try Self.loops(sql, arguments, in: db)
                let expected =
                    loops.count == 3 && loops[0].detail.hasPrefix("SCAN search_fts ")
                    && loops[1].detail == "SEARCH d USING INTEGER PRIMARY KEY (rowid=?)"
                    && loops[2].detail.hasPrefix("SEARCH notes USING ") && loops[2].detail.hasSuffix(" (id=?)")
                #expect(
                    expected,
                    "\(name)：要扫全文索引 → 按 rowid 查 search_docs → 按 id 查 notes。实际：\(loops.map(\.detail))")
                report.append("\(name)：\(loops.map(\.detail).joined(separator: " → "))")
            }
            print(report.joined(separator: "\n"))
        }
    }

    /// 查询里 `search_fts`、`search_docs`（别名 d）、`notes` 三张表的循环，按从外到内的顺序
    private static func loops(
        _ sql: String, _ arguments: StatementArguments, in db: Database
    ) throws -> [(table: String, detail: String)] {
        try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: arguments).compactMap { row in
            let detail: String = row["detail"]
            let words = detail.split(separator: " ")
            guard words.count > 1, ["SCAN", "SEARCH"].contains(words[0]) else { return nil }
            let table = String(words[1])
            return ["search_fts", "d", "notes"].contains(table) ? (table, detail) : nil
        }
    }
}
