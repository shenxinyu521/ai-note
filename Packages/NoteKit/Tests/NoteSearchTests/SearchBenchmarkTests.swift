import Foundation
import GRDB
import NoteCore
import NoteSearch
import NoteStore
import Testing

@Suite("NoteSearch 评测与万篇基准")
struct SearchBenchmarkTests {
    private struct QueryMetrics {
        let query: EvaluationQuery
        let expectedCount: Int
        let retrievedCount: Int
        let truePositives: Int
        let precision: Double
        let recall: Double
        let f1: Double
        let snippetChecked: Int
        let snippetExact: Int
        let latenciesMs: [Double]
    }

    private struct StrategyReport {
        let strategy: SearchTokenizerStrategy
        let indexBuildSeconds: Double
        let optimizeSeconds: Double
        let totalDBBytes: Int64
        let deltaBytes: Int64
        let metrics: [QueryMetrics]
    }

    /// 默认 CI 运行的 500 篇中英混合快速评测：验证两种方案的基本行为、方案 A 精确率/召回率与高亮质量。
    @Test func smokeEvaluation500Notes() async throws {
        let docs = SearchBenchmarkCorpus.generateCorpus(count: 500)
        let queries = SearchBenchmarkCorpus.evaluationQueries()

        let indexA = try FTSSearchIndex.inMemory(strategy: .cjkNGram)
        try await indexA.upsertBatch(docs)
        let indexB = try FTSSearchIndex.inMemory(strategy: .nlWord)
        try await indexB.upsertBatch(docs)

        let metricsA = try await evaluateAccuracy(index: indexA, docs: docs, queries: queries, measureIterations: 1)
        let metricsB = try await evaluateAccuracy(index: indexB, docs: docs, queries: queries, measureIterations: 1)

        // 方案 A 在所有非空查询上应达到极高召回与精确率，且常见 2 字词（含“笔记”）零误命中
        for m in metricsA where m.expectedCount > 0 {
            #expect(m.recall == 1.0, "方案 A 召回率应为 1.0，查询：\(m.query.text)")
            #expect(m.precision >= 0.98, "方案 A 精确率应 ≥ 0.98，查询：\(m.query.text)，实际：\(m.precision)")
            #expect(m.snippetExact == m.snippetChecked, "方案 A 高亮应 100% 精准，查询：\(m.query.text)")
        }

        // 对比验证：方案 B 在单字/复合词/中英混排上存在可观测召回率下降
        let avgRecallA = average(metricsA.filter { $0.expectedCount > 0 }.map(\.recall))
        let avgRecallB = average(metricsB.filter { $0.expectedCount > 0 }.map(\.recall))
        #expect(avgRecallA > avgRecallB)
    }

    /// 1 万篇中英混合笔记完整磁盘基准测试（通过 `RUN_SEARCH_BENCHMARK=1` 触发）。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RUN_SEARCH_BENCHMARK"] == "1"))
    func benchmark10000NotesOnDisk() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(component: "note-search-benchmark-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let corpusSize = 10_000
        let docs = SearchBenchmarkCorpus.generateCorpus(count: corpusSize)
        let queries = SearchBenchmarkCorpus.evaluationQueries()

        // 1. 构建真实 NoteStore v1 基础数据库（notes + blocks 表），落盘并 checkpoint 后测量基础体积
        let baseURL = directory.appending(component: "base.sqlite")
        let totalRawTextBytes = docs.reduce(Int64(0)) { $0 + Int64($1.title.utf8.count + $1.body.utf8.count) }
        try populateBaseNoteStoreDatabase(at: baseURL, documents: docs)
        let baseBytes = sqliteTotalFileBytes(at: baseURL)

        // 2. 分别复制基础库并建立方案 A 与方案 B 的磁盘 FTS5 索引
        let reportA = try await runDiskBenchmark(
            baseURL: baseURL,
            baseBytes: baseBytes,
            targetURL: directory.appending(component: "scheme_a_cjk_ngram.sqlite"),
            strategy: .cjkNGram,
            documents: docs,
            queries: queries
        )
        let reportB = try await runDiskBenchmark(
            baseURL: baseURL,
            baseBytes: baseBytes,
            targetURL: directory.appending(component: "scheme_b_nl_word.sqlite"),
            strategy: .nlWord,
            documents: docs,
            queries: queries
        )

        // 3. 额外测量无 snippet 的纯查询耗时（作为对比基线）
        let pureLatencyA = try await measureLatency(
            databaseURL: directory.appending(component: "scheme_a_cjk_ngram.sqlite"),
            strategy: .cjkNGram,
            queries: queries,
            includeSnippets: false,
            iterations: 8
        )
        let pureLatencyB = try await measureLatency(
            databaseURL: directory.appending(component: "scheme_b_nl_word.sqlite"),
            strategy: .nlWord,
            queries: queries,
            includeSnippets: false,
            iterations: 8
        )

        printFullBenchmarkReport(
            corpusSize: corpusSize,
            rawTextBytes: totalRawTextBytes,
            baseBytes: baseBytes,
            reportA: reportA,
            reportB: reportB,
            pureLatencyA: pureLatencyA,
            pureLatencyB: pureLatencyB
        )

        // 验证核心质量底线：1 万篇下带高亮查询 P99 < 100 ms
        let allLatenciesA = reportA.metrics.flatMap(\.latenciesMs)
        #expect(percentile(allLatenciesA, 0.99) < 100.0)
    }

    // MARK: - 磁盘库构建与测量

    private func populateBaseNoteStoreDatabase(at url: URL, documents: [IndexedDocument]) throws {
        // 先用 GRDBNoteRepository 初始化真实 v1 表结构，再以单事务批量写入 1 万篇笔记与对应段落块
        _ = try GRDBNoteRepository(databaseURL: url)
        let pool = try DatabasePool(path: url.path)
        let notebookID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        let now = Date(timeIntervalSinceReferenceDate: 790_000_000).timeIntervalSinceReferenceDate
        let encoder = JSONEncoder()

        try pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO notebooks (id, parentID, name, sortKey, updatedAt, deletedAt)
                    VALUES (?, NULL, ?, ?, ?, NULL)
                    """,
                arguments: [notebookID, "基准测试库", "V", now]
            )
            for doc in documents {
                try db.execute(
                    sql: """
                        INSERT INTO notes (id, notebookID, kind, title, isPinned, isLocked, createdAt, updatedAt, deletedAt)
                        VALUES (?, ?, 'document', ?, 0, 0, ?, ?, NULL)
                        """,
                    arguments: [doc.noteID, notebookID, doc.title, now, now]
                )
                let paragraphs = doc.body.split(separator: "\n", omittingEmptySubsequences: false)
                for (offset, para) in paragraphs.enumerated() {
                    let content = try encoder.encode(BlockContent.paragraph(RichText(String(para))))
                    let blockID = UUID()
                    try db.execute(
                        sql: """
                            INSERT INTO blocks (id, noteID, parentID, sortKey, content, updatedAt, version, deletedAt)
                            VALUES (?, ?, NULL, ?, ?, ?, 1, NULL)
                            """,
                        arguments: [blockID, doc.noteID, String(format: "%04d", offset), content, now]
                    )
                }
            }
        }
        try pool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }

    private func runDiskBenchmark(
        baseURL: URL,
        baseBytes: Int64,
        targetURL: URL,
        strategy: SearchTokenizerStrategy,
        documents: [IndexedDocument],
        queries: [EvaluationQuery]
    ) async throws -> StrategyReport {
        try FileManager.default.copyItem(at: baseURL, to: targetURL)
        let index = try FTSSearchIndex(databaseURL: targetURL, strategy: strategy)

        let clock = ContinuousClock()
        let buildDuration = try await clock.measure {
            try await index.upsertBatch(documents)
        }
        let optimizeDuration = try await clock.measure {
            try await index.optimizeAndCheckpoint()
        }

        let totalBytes = sqliteTotalFileBytes(at: targetURL)
        let deltaBytes = totalBytes - baseBytes

        let metrics = try await evaluateAccuracy(index: index, docs: documents, queries: queries, measureIterations: 8)
        return StrategyReport(
            strategy: strategy,
            indexBuildSeconds: durationSeconds(buildDuration),
            optimizeSeconds: durationSeconds(optimizeDuration),
            totalDBBytes: totalBytes,
            deltaBytes: deltaBytes,
            metrics: metrics
        )
    }

    private func evaluateAccuracy(
        index: FTSSearchIndex,
        docs: [IndexedDocument],
        queries: [EvaluationQuery],
        measureIterations: Int
    ) async throws -> [QueryMetrics] {
        let clock = ContinuousClock()
        var results: [QueryMetrics] = []
        results.reserveCapacity(queries.count)

        for query in queries {
            let expectedIDs = Set(docs.filter(query.isRelevant).map(\.noteID))

            // 全量召回集（用于精确率/召回率/F1）
            let fullHits = try await index.search(query.text, limit: docs.count + 100, includeSnippets: false)
            let retrievedIDs = Set(fullHits.map(\.noteID))
            let tp = expectedIDs.intersection(retrievedIDs).count
            let precision =
                retrievedIDs.isEmpty ? (expectedIDs.isEmpty ? 1.0 : 0.0) : Double(tp) / Double(retrievedIDs.count)
            let recall = expectedIDs.isEmpty ? 1.0 : Double(tp) / Double(expectedIDs.count)
            let f1 = (precision + recall) > 0 ? 2.0 * precision * recall / (precision + recall) : 0.0

            // Top-50 带高亮片段查询：预热 + 多次计时，并抽查前 10 条高亮质量
            let warmupHits = try await index.search(query.text, limit: 50, includeSnippets: true)
            let checkedHits = Array(warmupHits.prefix(10))
            let exactCount = checkedHits.filter { hit in
                !hit.highlights.isEmpty && query.highlightMatches(hit.highlightedSubstrings)
            }.count

            var latenciesMs: [Double] = []
            latenciesMs.reserveCapacity(measureIterations)
            for _ in 0..<measureIterations {
                let elapsed = try await clock.measure {
                    _ = try await index.search(query.text, limit: 50, includeSnippets: true)
                }
                latenciesMs.append(durationMilliseconds(elapsed))
            }

            results.append(
                QueryMetrics(
                    query: query,
                    expectedCount: expectedIDs.count,
                    retrievedCount: retrievedIDs.count,
                    truePositives: tp,
                    precision: precision,
                    recall: recall,
                    f1: f1,
                    snippetChecked: checkedHits.count,
                    snippetExact: exactCount,
                    latenciesMs: latenciesMs
                )
            )
        }
        return results
    }

    private func measureLatency(
        databaseURL: URL,
        strategy: SearchTokenizerStrategy,
        queries: [EvaluationQuery],
        includeSnippets: Bool,
        iterations: Int
    ) async throws -> [Double] {
        let index = try FTSSearchIndex(databaseURL: databaseURL, strategy: strategy)
        let clock = ContinuousClock()
        var samples: [Double] = []
        samples.reserveCapacity(queries.count * iterations)
        for query in queries {
            _ = try await index.search(query.text, limit: 50, includeSnippets: includeSnippets)
            for _ in 0..<iterations {
                let elapsed = try await clock.measure {
                    _ = try await index.search(query.text, limit: 50, includeSnippets: includeSnippets)
                }
                samples.append(durationMilliseconds(elapsed))
            }
        }
        return samples
    }

    // MARK: - 统计与输出

    private func sqliteTotalFileBytes(at url: URL) -> Int64 {
        let fm = FileManager.default
        let paths = [url.path, url.path + "-wal", url.path + "-shm"]
        return paths.reduce(Int64(0)) { sum, path in
            let size = (try? fm.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
            return sum + size
        }
    }

    private func durationSeconds(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    private func durationMilliseconds(_ d: Duration) -> Double {
        durationSeconds(d) * 1000.0
    }

    private func average(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / Double(values.count)
    }

    private func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let rank = Int(ceil(p * Double(sorted.count))) - 1
        return sorted[min(max(rank, 0), sorted.count - 1)]
    }

    private func formatMB(_ bytes: Int64) -> String {
        String(format: "%.2f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    private func printFullBenchmarkReport(
        corpusSize: Int,
        rawTextBytes: Int64,
        baseBytes: Int64,
        reportA: StrategyReport,
        reportB: StrategyReport,
        pureLatencyA: [Double],
        pureLatencyB: [Double]
    ) {
        print("==================== G-02 中文全文搜索 1 万篇实测报告 ====================")
        print(
            "语料规模：\(corpusSize) 篇中英混合笔记 | 原始纯文本：\(formatMB(rawTextBytes)) | 基础 SQLite(v1)：\(formatMB(baseBytes))"
        )
        print(
            String(
                format: "方案 A (CJK 1+2-gram): 建索引 %.2fs (optimize %.2fs) | 总库 %@ | 索引增量 %@ (%.1f%% of base)",
                reportA.indexBuildSeconds,
                reportA.optimizeSeconds,
                formatMB(reportA.totalDBBytes),
                formatMB(reportA.deltaBytes),
                Double(reportA.deltaBytes) / Double(baseBytes) * 100.0
            )
        )
        print(
            String(
                format: "方案 B (NLTokenizer) : 建索引 %.2fs (optimize %.2fs) | 总库 %@ | 索引增量 %@ (%.1f%% of base)",
                reportB.indexBuildSeconds,
                reportB.optimizeSeconds,
                formatMB(reportB.totalDBBytes),
                formatMB(reportB.deltaBytes),
                Double(reportB.deltaBytes) / Double(baseBytes) * 100.0
            )
        )

        let latA = reportA.metrics.flatMap(\.latenciesMs)
        let latB = reportB.metrics.flatMap(\.latenciesMs)
        print(
            String(
                format:
                    "方案 A 总体耗时(带snippet Top50): P50=%.2fms P95=%.2fms P99=%.2fms Max=%.2fms | 无snippet: P50=%.2fms P95=%.2fms P99=%.2fms",
                percentile(latA, 0.50), percentile(latA, 0.95), percentile(latA, 0.99), latA.max() ?? 0,
                percentile(pureLatencyA, 0.50), percentile(pureLatencyA, 0.95), percentile(pureLatencyA, 0.99)
            )
        )
        print(
            String(
                format:
                    "方案 B 总体耗时(带snippet Top50): P50=%.2fms P95=%.2fms P99=%.2fms Max=%.2fms | 无snippet: P50=%.2fms P95=%.2fms P99=%.2fms",
                percentile(latB, 0.50), percentile(latB, 0.95), percentile(latB, 0.99), latB.max() ?? 0,
                percentile(pureLatencyB, 0.50), percentile(pureLatencyB, 0.95), percentile(pureLatencyB, 0.99)
            )
        )

        print("\n--- 按查询类别汇总 ---")
        for cat in EvaluationCategory.allCases {
            let groupA = reportA.metrics.filter { $0.query.category == cat }
            let groupB = reportB.metrics.filter { $0.query.category == cat }
            let pA = average(groupA.map(\.precision))
            let rA = average(groupA.map(\.recall))
            let fA = average(groupA.map(\.f1))
            let pB = average(groupB.map(\.precision))
            let rB = average(groupB.map(\.recall))
            let fB = average(groupB.map(\.f1))
            let lA = groupA.flatMap(\.latenciesMs)
            let lB = groupB.flatMap(\.latenciesMs)
            let snA = (groupA.map(\.snippetExact).reduce(0, +), groupA.map(\.snippetChecked).reduce(0, +))
            let snB = (groupB.map(\.snippetExact).reduce(0, +), groupB.map(\.snippetChecked).reduce(0, +))
            print(
                String(
                    format:
                        "[%@] A: P=%.1f%% R=%.1f%% F1=%.1f%% P50=%.2fms P95=%.2fms P99=%.2fms 高亮=%d/%d | B: P=%.1f%% R=%.1f%% F1=%.1f%% P50=%.2fms P95=%.2fms P99=%.2fms 高亮=%d/%d",
                    cat.rawValue,
                    pA * 100, rA * 100, fA * 100,
                    percentile(lA, 0.50), percentile(lA, 0.95), percentile(lA, 0.99),
                    snA.0, snA.1,
                    pB * 100, rB * 100, fB * 100,
                    percentile(lB, 0.50), percentile(lB, 0.95), percentile(lB, 0.99),
                    snB.0, snB.1
                )
            )
        }

        print("\n--- 逐条查询明细 ---")
        for (mA, mB) in zip(reportA.metrics, reportB.metrics) {
            print(
                String(
                    format:
                        "%@ | %-12@ | exp=%4d | A: hit=%4d P=%.1f%% R=%.1f%% F1=%.1f%% P50=%.2fms 高亮=%d/%d | B: hit=%4d P=%.1f%% R=%.1f%% F1=%.1f%% P50=%.2fms 高亮=%d/%d",
                    mA.query.category.rawValue,
                    mA.query.text as NSString,
                    mA.expectedCount,
                    mA.retrievedCount, mA.precision * 100, mA.recall * 100, mA.f1 * 100,
                    percentile(mA.latenciesMs, 0.50), mA.snippetExact, mA.snippetChecked,
                    mB.retrievedCount, mB.precision * 100, mB.recall * 100, mB.f1 * 100,
                    percentile(mB.latenciesMs, 0.50), mB.snippetExact, mB.snippetChecked
                )
            )
        }
        print("=========================================================================")
    }
}
