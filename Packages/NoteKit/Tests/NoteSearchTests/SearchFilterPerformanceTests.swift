import Foundation
import GRDB
import NoteCore
import NoteCoreTesting
import NoteSearch
import NoteStore
import Testing

/// 1 万篇笔记，带筛选条件的查询（C-14）。判法和 C-23 的万篇测试一样（见 `SearchQualityTests`）：
/// 预热一轮不计；轮流跑 5 轮，每条查询 5 次的中位数 < 100 ms；合起来的 P95 < 100 ms；连预热在内任何一次 < 500 ms。
@Suite("全文搜索：万篇带筛选的速度", .serialized)
struct SearchFilterPerformanceTests {
    @Test func tenThousandNotesWithFiltersUnder100Milliseconds() async throws {
        try await PerformanceTestGate.exclusively { try await measureTenThousandNotesWithFilters() }
    }

    private func measureTenThousandNotesWithFilters() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(component: "fts-filter-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try NoteLibrary.open(at: directory, extensions: [FTSSearchService.storeExtension])
        let search = FTSSearchService(repository: library.repository, indexingDelay: .seconds(3600))
        let now = Date.now
        let notebooks = try await Self.makeNotebooks(library.repository)
        let documents = SearchBenchmarkCorpus.generateCorpus(count: 10_000)

        let clock = ContinuousClock()
        let insertTime = try await clock.measure {
            try await Self.insert(documents, notebooks: notebooks, now: now, into: library.repository)
        }
        let indexTime = try await clock.measure { try await search.waitUntilIndexed() }

        let work = notebooks[0]
        let child = notebooks[1]
        let recent = now.addingTimeInterval(-30 * 86_400)..<Date.distantFuture
        let filters: [(name: String, filter: SearchFilter)] = [
            ("笔记本（含子笔记本）", SearchFilter(notebook: work)),
            ("子笔记本", SearchFilter(notebook: child)),
            ("标签（含子标签）", SearchFilter(tag: "工作")),
            ("类型", SearchFilter(kinds: [.handwriting])),
            ("最近 30 天", SearchFilter(modified: recent)),
            ("笔记本 + 标签", SearchFilter(notebook: work, tag: "会议")),
            ("四个都有", SearchFilter(notebook: work, tag: "工作", kinds: [.document], modified: recent)),
            ("废纸篓 + 类型", SearchFilter(inTrash: true, kinds: [.document])),
        ]
        let texts = ["笔记", "会议", "笔", "会议纪要", "向量检索", "SwiftUI", "Swift 并发", "s"]
        let queries = filters.flatMap { filter in
            texts.map { (label: "\($0)｜\(filter.name)", query: SearchQuery($0, filter: filter.filter)) }
        }

        // 先确认筛选真的起了作用（不是一篇都没有），再计时
        let unfiltered = try await search.search(SearchQuery("笔记")).totalCount
        for (name, filter) in filters {
            let total = try await search.search(SearchQuery("笔记", filter: filter)).totalCount
            #expect(total > 0 && total < unfiltered, "\(name)：筛出 \(total) 篇，不筛 \(unfiltered) 篇")
        }

        let measure = { (query: SearchQuery) async throws -> Duration in
            try await clock.measure { _ = try await search.search(query) }
        }
        var warmUp: [Duration] = []
        for item in queries {
            warmUp.append(try await measure(item.query))
        }
        let rounds = 5
        var samples = Array(repeating: [Duration](), count: queries.count)
        for _ in 0..<rounds {
            for (index, item) in queries.enumerated() {
                samples[index].append(try await measure(item.query))
            }
        }

        let medians = samples.map { $0.sorted()[$0.count / 2] }
        let slowest = samples.map { $0.max() ?? .zero }
        let measured = samples.flatMap { $0 }.sorted()
        let p95 = measured[measured.count * 95 / 100]
        func worst(_ values: [Duration]) -> String {
            let index = values.indices.max { values[$0] < values[$1] } ?? 0
            return "\(values[index].milliseconds)（\(queries[index].label)）"
        }
        print(
            """
            [C-14] 1 万篇带筛选：写入 \(insertTime.milliseconds)，建索引 \(indexTime.milliseconds)；\
            \(queries.count) 条查询，预热最慢 \(worst(warmUp))；计时 \(measured.count) 次，\
            P50 \(measured[measured.count / 2].milliseconds)，P95 \(p95.milliseconds)，最慢 \(worst(slowest))；\
            单条查询 \(rounds) 次的中位数最慢 \(worst(medians))
            """)

        for (index, item) in queries.enumerated() {
            #expect(
                medians[index] < .milliseconds(100),
                "\(item.label) \(rounds) 次的中位数 \(medians[index].milliseconds)，每次：\(samples[index].map(\.milliseconds))")
            #expect(
                max(warmUp[index], slowest[index]) < .milliseconds(500),
                "\(item.label) 预热 \(warmUp[index].milliseconds)，计时的最慢 \(slowest[index].milliseconds)")
        }
        #expect(p95 < .milliseconds(100), "\(measured.count) 次查询的 P95：\(p95.milliseconds)")
    }

    /// 三个笔记本，各有两个子笔记本；返回的第一个是“工作”，第二个是它的子笔记本
    private static func makeNotebooks(_ repository: GRDBNoteRepository) async throws -> [NotebookID] {
        var ids: [NotebookID] = []
        for (index, name) in ["工作", "个人", "读书"].enumerated() {
            let parent = Notebook(name: name, sortKey: SortKey.sequence(count: 3)[index])
            try await repository.save(parent)
            ids.append(parent.id)
            for (childIndex, childName) in ["甲", "乙"].enumerated() {
                let child = Notebook(
                    parentID: parent.id, name: "\(name)\(childName)", sortKey: SortKey.sequence(count: 2)[childIndex])
                try await repository.save(child)
                ids.append(child.id)
            }
        }
        return ids
    }

    /// 一个事务里写入 1 万篇：笔记本、标签、类型、修改时间（一年里）、废纸篓（2%）都摊开。走真实的表和触发器。
    private static func insert(
        _ documents: [CorpusDocument], notebooks: [NotebookID], now: Date, into repository: GRDBNoteRepository
    ) async throws {
        let tagSets: [[String]] = [["工作"], ["工作/项目a", "会议"], ["会议"], ["读书", "想法"], [], ["工作/项目b"]]
        let encoder = JSONEncoder()
        try await repository.writer.write { db in
            for (index, document) in documents.enumerated() {
                let updated = now.addingTimeInterval(-Double(index % 365) * 86_400).timeIntervalSinceReferenceDate
                let kind: NoteKind = index % 5 == 0 ? .handwriting : .document
                let deleted: Double? = index % 50 == 1 ? updated : nil
                try db.execute(
                    literal: """
                        INSERT INTO notes (id, notebookID, kind, title, isPinned, isLocked, createdAt, updatedAt, deletedAt)
                        VALUES (\(document.noteID), \(notebooks[index % notebooks.count]), \(kind.rawValue),
                            \(document.title), 0, 0, \(updated), \(updated), \(deleted))
                        """)
                for tag in tagSets[index % tagSets.count] {
                    try db.execute(literal: "INSERT INTO note_tags (noteID, tag) VALUES (\(document.noteID), \(tag))")
                }
                for (text, key) in zip(document.paragraphs, SortKey.sequence(count: document.paragraphs.count)) {
                    let block = Block(noteID: document.noteID, sortKey: key, content: .paragraph(RichText(text)))
                    try db.execute(
                        literal: """
                            INSERT INTO blocks (id, noteID, sortKey, content, version, updatedAt)
                            VALUES (\(block.id), \(document.noteID), \(key), \(try encoder.encode(block.content)), 1, \(updated))
                            """)
                }
            }
        }
    }
}

extension Duration {
    fileprivate var milliseconds: String {
        let (seconds, attoseconds) = components
        return String(format: "%.1f ms", Double(seconds) * 1_000 + Double(attoseconds) / 1e15)
    }
}
