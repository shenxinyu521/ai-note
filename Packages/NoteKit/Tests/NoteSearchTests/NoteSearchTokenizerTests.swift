import Foundation
import GRDB
import NoteCore
import NoteSearch
import Testing

@Suite("NoteSearch 分词器与 FTS5 基础行为")
struct NoteSearchTokenizerTests {
    @Test func cjkNGramDocumentAndQueryTokens() async throws {
        let index = try FTSSearchIndex.inMemory(strategy: .cjkNGram)
        let docTokens = try await index.debugTokenize("笔记软件 SwiftUI 26", forQuery: false)
        // 文档：每个中文位置生成双字（主）+ 单字（同位），末尾单字为主；英文/数字规范化为小写单词
        #expect(docTokens == ["笔记", "笔", "记软", "记", "软件", "软", "件", "swiftui", "26"])

        let q1 = try await index.debugTokenize("笔", forQuery: true)
        #expect(q1 == ["笔"])

        let q2 = try await index.debugTokenize("笔记", forQuery: true)
        #expect(q2 == ["笔记"])

        let q4 = try await index.debugTokenize("向量检索", forQuery: true)
        #expect(q4 == ["向量", "量检", "检索"])

        let qMixed = try await index.debugTokenize("Swift并发", forQuery: true)
        #expect(qMixed == ["swift", "并发"])
    }

    @Test func cjkNGramTwoCharPrecisionAndNoFalsePositive() async throws {
        let index = try FTSSearchIndex.inMemory(strategy: .cjkNGram)
        let hitID = UUID()
        let missID = UUID()
        try await index.upsertBatch([
            IndexedDocument(noteID: hitID, title: "产品架构", body: "我们在做一款原生笔记应用"),
            IndexedDocument(noteID: missID, title: "日常杂记", body: "买了一支铅笔，顺手记录今天的天气"),
        ])

        let results = try await index.search("笔记")
        #expect(results.map(\.noteID) == [hitID])
        #expect(results[0].highlightedSubstrings == ["笔记"])
    }

    @Test func cjkNGramSnippetColocatedPrimaryComparison() async throws {
        let doc = IndexedDocument(
            noteID: UUID(),
            title: "检索方案",
            body: "这款原生笔记本软件支持向量检索和Swift并发模型"
        )

        // 默认（双字为主词元 + 单字同位）：2字/3字/4字/混排高亮精准覆盖完整词组
        let bigramPrimary = try FTSSearchIndex.inMemory(strategy: .cjkNGram)
        try await bigramPrimary.upsert(doc)

        let r2 = try await bigramPrimary.search("笔记")
        #expect(r2.first?.highlightedSubstrings == ["笔记"])

        let r3 = try await bigramPrimary.search("笔记本")
        #expect(r3.first?.highlightedSubstrings == ["笔记本"])

        let r4 = try await bigramPrimary.search("向量检索")
        #expect(r4.first?.highlightedSubstrings == ["向量检索"])

        let rMixed = try await bigramPrimary.search("Swift并发")
        #expect(rMixed.first?.highlightedSubstrings == ["Swift并发"])

        let r1 = try await bigramPrimary.search("笔")
        #expect(r1.first?.highlightedSubstrings == ["笔"])

        // 对照实验（单字为主词元 + 双字同位）：SQLite snippet() 忽略 COLOCATED 词元，导致多字高亮少覆盖尾字
        let unigramPrimary = try FTSSearchIndex.inMemory(
            strategy: .cjkNGram,
            tokenizerArguments: ["unigram_primary"]
        )
        try await unigramPrimary.upsert(doc)
        let u2 = try await unigramPrimary.search("笔记")
        let u4 = try await unigramPrimary.search("向量检索")
        let u1 = try await unigramPrimary.search("笔")
        print(
            """
            [Colocated Snippet 验证]
              bigramPrimary  -> "笔记": \(r2.first?.highlightedSubstrings ?? []), \
            "笔记本": \(r3.first?.highlightedSubstrings ?? []), \
            "向量检索": \(r4.first?.highlightedSubstrings ?? []), \
            "笔": \(r1.first?.highlightedSubstrings ?? [])
              unigramPrimary -> "笔记": \(u2.first?.highlightedSubstrings ?? []), \
            "向量检索": \(u4.first?.highlightedSubstrings ?? []), \
            "笔": \(u1.first?.highlightedSubstrings ?? [])
            """
        )
        #expect(u2.first?.highlightedSubstrings == ["笔"])
        #expect(u4.first?.highlightedSubstrings == ["向量检"])
        #expect(u1.first?.highlightedSubstrings == ["笔"])
    }

    @Test func nlWordTokenizerProbeAndBasicSearch() async throws {
        let index = try FTSSearchIndex.inMemory(strategy: .nlWord)
        let zhIndex = try FTSSearchIndex.inMemory(strategy: .nlWord, tokenizerArguments: ["zh-Hans"])
        let samples = [
            "笔记", "笔记本电脑", "向量检索", "分数索引", "双链", "支持双链图谱", "块引用", "启用块引用功能",
            "Swift并发", "iCloud同步", "我们通过 iCloud 同步所有笔记", "TextKit2排版", "GRDB.swift",
            "本地优先架构", "离线优先设计", "数据库迁移方案",
        ]
        for s in samples {
            let autoTokens = try await index.debugTokenize(s, forQuery: false)
            let zhTokens = try await zhIndex.debugTokenize(s, forQuery: false)
            print("[NLTokenizer] \(s) -> auto: \(autoTokens) | zh-Hans: \(zhTokens)")
        }

        let id1 = UUID()
        let id2 = UUID()
        try await index.upsertBatch([
            IndexedDocument(noteID: id1, title: "会议纪要", body: "讨论了 iCloud 同步与 SwiftUI 性能优化"),
            IndexedDocument(noteID: id2, title: "读书心得", body: "买了一台笔记本电脑用于开发"),
        ])

        let hits = try await index.search("swiftui")
        #expect(hits.map(\.noteID) == [id1])
        #expect(hits[0].highlightedSubstrings == ["SwiftUI"])
    }

    @Test(arguments: SearchTokenizerStrategy.allCases)
    func indexLifecycleLockedTrashAndRanking(_ strategy: SearchTokenizerStrategy) async throws {
        let index = try FTSSearchIndex.inMemory(strategy: strategy)
        let titleHit = UUID()
        let bodyHit = UUID()
        let lockedID = UUID()
        let trashedID = UUID()

        try await index.upsertBatch([
            IndexedDocument(noteID: titleHit, title: "SwiftUI 指南", body: "今天记录一些基础概念"),
            IndexedDocument(noteID: bodyHit, title: "开发日志", body: "今天主要在写 SwiftUI 界面"),
            IndexedDocument(noteID: lockedID, title: "加密 SwiftUI", body: "秘密 SwiftUI 内容", isLocked: true),
            IndexedDocument(noteID: trashedID, title: "废弃 SwiftUI", body: "已移入废纸篓", isTrashed: true),
        ])

        // 加密笔记不入索引，废纸篓默认排除
        #expect(try await index.indexedDocumentCount() == 3)
        let hits = try await index.search("swiftui")
        #expect(hits.map(\.noteID) == [titleHit, bodyHit])
        #expect(hits[0].source == .title)
        #expect(hits[1].source == .body)
        #expect(hits[0].score > hits[1].score)

        // 允许搜废纸篓时可命中 trashedID，但加密笔记仍不可见
        let withTrash = try await index.search("swiftui", includeTrashed: true)
        #expect(Set(withTrash.map(\.noteID)) == [titleHit, bodyHit, trashedID])

        // 更新已有笔记为加密后应从索引移除
        try await index.upsert(
            IndexedDocument(noteID: titleHit, title: "SwiftUI 指南", body: "锁定后不可搜", isLocked: true)
        )
        #expect(try await index.search("swiftui").map(\.noteID) == [bodyHit])

        // 更新正文内容后应反映新内容
        try await index.upsert(
            IndexedDocument(noteID: bodyHit, title: "开发日志", body: "已改为 AppKit 原生渲染")
        )
        #expect(try await index.search("swiftui").isEmpty)
        #expect(try await index.search("appkit").map(\.noteID) == [bodyHit])

        // 移除笔记
        try await index.remove(noteID: bodyHit)
        #expect(try await index.search("appkit").isEmpty)
    }

    @Test(arguments: SearchTokenizerStrategy.allCases)
    func specialSyntaxAndEdgeCasesDoNotCrash(_ strategy: SearchTokenizerStrategy) async throws {
        let index = try FTSSearchIndex.inMemory(strategy: strategy)
        let id = UUID()
        try await index.upsert(
            IndexedDocument(
                noteID: id,
                title: "全角 Ｓｗｉｆｔ 与 C++ 笔记",
                body: "测试 AND OR NOT \"引号\" (括号) foo:bar 以及 TextKit2 前缀搜索"
            )
        )

        #expect(try await index.search("").isEmpty)
        #expect(try await index.search("   ").isEmpty)
        #expect(try await index.search("...---***").isEmpty)
        #expect(try await index.search("AND").map(\.noteID) == [id])
        #expect(try await index.search("OR NOT").map(\.noteID) == [id])
        #expect(try await index.search("\"引号\"").map(\.noteID) == [id])
        #expect(try await index.search("foo:bar").map(\.noteID) == [id])
        #expect(try await index.search("swift").map(\.noteID) == [id])
        #expect(try await index.search("textk*").map(\.noteID) == [id])
    }

    @Test func cjkNGramNfdAndNfcDiacriticsNormalizeConsistently() async throws {
        let index = try FTSSearchIndex.inMemory(strategy: .cjkNGram)
        let id = UUID()
        // NFD 拆分的 "cafe\u{0301}s" 应与 NFC "cafés" 和纯 ASCII "cafes" 折叠为同一词元
        try await index.upsert(
            IndexedDocument(noteID: id, title: "NFD 回归", body: "我们在 cafe\u{0301}s 讨论设计")
        )
        #expect(try await index.debugTokenize("cafe\u{0301}s", forQuery: false) == ["cafes"])
        #expect(try await index.debugTokenize("cafés", forQuery: false) == ["cafes"])
        #expect(try await index.search("cafes").map(\.noteID) == [id])
        #expect(try await index.search("cafés").map(\.noteID) == [id])

        // 顺带验证 NLTokenizer 在 NFC 变音符号上同样支持折叠
        let nlIndex = try FTSSearchIndex.inMemory(strategy: .nlWord)
        try await nlIndex.upsert(
            IndexedDocument(noteID: id, title: "NFC 回归", body: "我们在 cafés 讨论设计")
        )
        #expect(try await nlIndex.search("cafes").map(\.noteID) == [id])
    }
}
