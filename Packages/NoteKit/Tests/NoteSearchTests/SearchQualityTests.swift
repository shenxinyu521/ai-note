import Foundation
import GRDB
import NoteCore
import NoteCoreTesting
import NoteSearch
import NoteStore
import SQLite3
import Testing

/// 用 G-02 的中英混合语料（含“铅笔…记录”“Swift…并发”这类拆开的干扰句）检查准确率和速度。
@Suite("全文搜索：语料准确率和万篇速度", .serialized)
struct SearchQualityTests {
    /// 500 篇：每条评测查询的结果都和按原文判定的一致，高亮落在查询词上
    @Test func corpusResultsMatchGroundTruth() async throws {
        let f = try await SearchFixture()
        let documents = SearchBenchmarkCorpus.generateCorpus(count: 500)
        try await f.repository.insertCorpus(documents, notebookID: f.notebook.id)

        for query in SearchBenchmarkCorpus.evaluationQueries() {
            let expected = Set(documents.filter(query.isRelevant).map(\.noteID))
            let hits = try await f.search.search(SearchQuery(query.text, limit: 1_000)).hits
            #expect(Set(hits.map(\.noteID)) == expected, "\(query.category.rawValue)：\(query.text)")
            for hit in hits {
                let highlighted = hit.highlights.map { String(hit.snippet[$0]) }
                #expect(query.highlightMatches(highlighted), "\(query.text) 的高亮：\(highlighted)，摘要：\(hit.snippet)")
            }
        }
    }

    /// 1 万篇笔记，每条查询（带高亮和摘要，取前 50 篇）都在 100 毫秒以内。数据在测试里生成，存在磁盘上的笔记库里。
    ///
    /// 不拿最慢的一次来判（C-23）：CI 的托管机器偶尔整机卡一下，单次查询会突然慢好几倍，
    /// 2026-12-17 见过最慢 106、123 ms，同一次的 P95 只有 41、60 ms。现在这样判：
    /// - 每条查询先跑一遍预热，不计入下面两条；
    /// - 再轮流跑 5 轮（一轮把所有查询各跑一次，同一条查询的 5 次分散在不同时刻），每条查询 5 次的中位数都 < 100 ms。
    ///   某条查询真的变慢了，每次都慢，中位数就超；机器偶尔卡一下只影响其中一两次。
    /// - 这 5 轮合在一起的 P95 < 100 ms：查询普遍忽快忽慢也算退化。
    /// - 连预热在内，任何一次都 < 500 ms：挡住只偶尔出现、但慢得多的退化。
    @Test func tenThousandNotesQueryUnder100Milliseconds() async throws {
        try await PerformanceTestGate.exclusively { try await measureTenThousandNotesQuery() }
    }

    private func measureTenThousandNotesQuery() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(component: "fts-10k-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try NoteLibrary.open(at: directory, extensions: [FTSSearchService.storeExtension])
        let search = FTSSearchService(repository: library.repository, indexingDelay: .seconds(3600))
        let book = Notebook(name: "收件箱", sortKey: "V")
        try await library.repository.save(book)
        let documents = SearchBenchmarkCorpus.generateCorpus(count: 10_000)

        let clock = ContinuousClock()
        let insertTime = try await clock.measure {
            try await library.repository.insertCorpus(documents, notebookID: book.id)
        }
        let indexTime = try await clock.measure { try await search.waitUntilIndexed() }
        #expect(try await library.repository.indexedDocumentCount() == 10_000)

        let queries = SearchBenchmarkCorpus.evaluationQueries().map(\.text) + ["s", "sw", "笔记本", "不存在的词"]
        let measure = { (text: String) async throws -> Duration in
            try await clock.measure { _ = try await search.search(SearchQuery(text)) }
        }
        var warmUp: [Duration] = []
        for text in queries {
            warmUp.append(try await measure(text))
        }
        // samples[i]：第 i 条查询每一轮的耗时
        let rounds = 5
        var samples = Array(repeating: [Duration](), count: queries.count)
        for _ in 0..<rounds {
            for (index, text) in queries.enumerated() {
                samples[index].append(try await measure(text))
            }
        }

        let medians = samples.map { $0.sorted()[$0.count / 2] }
        let slowest = samples.map { $0.max() ?? .zero }
        let measured = samples.flatMap { $0 }.sorted()
        let p95 = measured[measured.count * 95 / 100]
        /// 最大的那个值和对应的查询
        func worst(_ values: [Duration]) -> String {
            let index = values.indices.max { values[$0] < values[$1] } ?? 0
            return "\(values[index].msText)（\(queries[index])）"
        }
        print(
            """
            [C-12] 1 万篇：写入 \(insertTime.secondsText)，建索引 \(indexTime.secondsText)；\
            预热 \(warmUp.count) 次，最慢 \(worst(warmUp))；\
            计时 \(measured.count) 次，P50 \(measured[measured.count / 2].msText)，P95 \(p95.msText)，\
            最慢 \(worst(slowest))；单条查询 \(rounds) 次的中位数最慢 \(worst(medians))
            """)

        for (index, text) in queries.enumerated() {
            #expect(
                medians[index] < .milliseconds(100),
                "\(text) \(rounds) 次的中位数 \(medians[index].msText)，每次：\(samples[index].map(\.msText))")
            #expect(
                max(warmUp[index], slowest[index]) < .milliseconds(500),
                "\(text) 预热 \(warmUp[index].msText)，计时的 \(rounds) 次最慢 \(slowest[index].msText)")
        }
        #expect(p95 < .milliseconds(100), "\(measured.count) 次查询的 P95：\(p95.msText)")
    }
}

@Suite("全文搜索：迁移和自动重建")
struct SearchIndexRecoveryTests {
    private func withDirectory(_ run: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(component: "fts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try await run(directory)
    }

    private func addNote(_ repository: GRDBNoteRepository, title: String, body: String) async throws -> NoteID {
        let book = Notebook(name: "收件箱", sortKey: "V")
        try await repository.save(book)
        let note = Note(notebookID: book.id, title: title)
        try await repository.create(
            note, blocks: [Block(noteID: note.id, sortKey: "V", content: .paragraph(RichText(body)))])
        return note.id
    }

    /// 没有全文索引的旧库：带上扩展打开时跑 `fts-index` 迁移，已有的笔记在后台补进索引
    @Test func existingLibraryIsBackfilledAfterMigration() async throws {
        try await withDirectory { directory in
            let id: NoteID
            do {
                let old = try NoteLibrary.open(at: directory)
                id = try await addNote(old.repository, title: "旧笔记", body: "迁移之前写的向量检索")
            }
            let library = try NoteLibrary.open(at: directory, extensions: [FTSSearchService.storeExtension])
            let search = FTSSearchService(library: library)
            #expect(try await search.search(SearchQuery("向量检索")).hits.map(\.noteID) == [id])
            #expect(try await search.search(SearchQuery("旧笔记")).hits.map(\.noteID) == [id])
        }
    }

    /// 少传了扩展：库里有不认识的迁移，当成更新版本的库，不改文件
    @Test func openingWithoutTheExtensionIsRefused() async throws {
        try await withDirectory { directory in
            _ = try NoteLibrary.open(at: directory, extensions: [FTSSearchService.storeExtension])
            #expect {
                try NoteLibrary.open(at: directory)
            } throws: { error in
                guard case NoteLibraryOpenError.newerVersion(_, let unknown) = error else { return false }
                return unknown == ["fts-index"]
            }
        }
    }

    /// FTS5 表不见了：打开时发现，整个重建
    @Test func missingIndexIsRebuiltOnLaunch() async throws {
        try await withDirectory { directory in
            let id: NoteID
            do {
                let library = try NoteLibrary.open(at: directory, extensions: [FTSSearchService.storeExtension])
                id = try await addNote(library.repository, title: "标题", body: "离线优先的同步")
                try await FTSSearchService(library: library).waitUntilIndexed()
                try await library.repository.writer.write { db in try db.execute(sql: "DROP TABLE search_fts") }
            }
            let library = try NoteLibrary.open(at: directory, extensions: [FTSSearchService.storeExtension])
            let search = FTSSearchService(library: library)
            let rebuilt = try await waitUntil(timeout: .seconds(5)) {
                (try? await library.repository.indexedNoteIDs(matching: "\"离线优先\"")) == [id]
            }
            #expect(rebuilt != nil, "后台检查发现索引缺失后重建")
            #expect(try await search.search(SearchQuery("离线优先")).hits.map(\.noteID) == [id])
        }
    }

    /// 索引数据坏了：查询时 SQLite 报损坏，重建后再查一次，结果照样对
    @Test func corruptIndexIsRebuiltWhenSearching() async throws {
        try await withDirectory { directory in
            let library = try NoteLibrary.open(at: directory, extensions: [FTSSearchService.storeExtension])
            let search = FTSSearchService(repository: library.repository, indexingDelay: .seconds(3600))
            var ids: [NoteID] = []
            for index in 0..<50 {
                ids.append(try await addNote(library.repository, title: "第 \(index) 篇", body: "块引用和双链 \(index)"))
            }
            try await search.waitUntilIndexed()
            let code = try await library.repository.writer.write { db in try corruptFTSIndex(db) }
            #expect(code == SQLITE_OK)
            await #expect(throws: DatabaseError.self, "确认索引真的坏了") {
                try await library.repository.writer.read { db in
                    try Int64.fetchAll(db, sql: "SELECT rowid FROM search_fts WHERE search_fts MATCH '块引'")
                }
            }
            #expect(try await Set(search.search(SearchQuery("块引用", limit: 100)).hits.map(\.noteID)) == Set(ids))
        }
    }
}

extension Duration {
    /// 打印用：毫秒，一位小数
    fileprivate var msText: String { String(format: "%.1f ms", milliseconds) }
    /// 打印用：秒，一位小数
    fileprivate var secondsText: String { String(format: "%.1f s", milliseconds / 1_000) }

    private var milliseconds: Double {
        Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1e15
    }
}

/// 把 FTS5 的索引数据改坏（段数据截成几个字节，结构记录不动）。
///
/// macOS 的 SQLite 开着防御模式，平时不能直接写 FTS5 的影子表；在一条语句执行期间（这里是自定义函数里）
/// 可以。`sqlite3_exec` 直接用 C 接口，不经过 GRDB。返回 SQLite 的结果码。
private func corruptFTSIndex(_ db: Database) throws -> Int32? {
    let corrupt: @convention(c) (OpaquePointer?, Int32, UnsafeMutablePointer<OpaquePointer?>?) -> Void = {
        context, _, _ in
        let code = sqlite3_exec(
            sqlite3_context_db_handle(context), "UPDATE search_fts_data SET block = X'0102' WHERE id > 10", nil, nil,
            nil)
        sqlite3_result_int(context, code)
    }
    sqlite3_create_function_v2(db.sqliteConnection, "test_corrupt_fts", 0, SQLITE_UTF8, nil, corrupt, nil, nil, nil)
    return try Int32.fetchOne(db, sql: "SELECT test_corrupt_fts()")
}
