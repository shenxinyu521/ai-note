import Foundation
import GRDB
import NoteCore

/// FTS5 中文分词方案。
public enum SearchTokenizerStrategy: String, CaseIterable, Sendable {
    /// 方案 A：中文 1+2-gram（双字为主词元 + 同位单字）+ 英文/数字按单词规范化。
    case cjkNGram
    /// 方案 B：Apple NaturalLanguage `NLTokenizer(unit: .word)` + 规范化。
    case nlWord

    /// FTS5 建表时使用的 tokenizer 描述符。
    public var tokenizerDescriptor: FTS5TokenizerDescriptor {
        switch self {
        case .cjkNGram:
            CJKNGramTokenizer.tokenizerDescriptor()
        case .nlWord:
            NLWordTokenizer.tokenizerDescriptor()
        }
    }
}

/// 写入全文检索索引的文档快照。
public struct IndexedDocument: Hashable, Sendable {
    public var noteID: NoteID
    public var title: String
    public var body: String
    public var isLocked: Bool
    public var isTrashed: Bool

    public init(
        noteID: NoteID,
        title: String,
        body: String,
        isLocked: Bool = false,
        isTrashed: Bool = false
    ) {
        self.noteID = noteID
        self.title = title
        self.body = body
        self.isLocked = isLocked
        self.isTrashed = isTrashed
    }
}

/// FTS5 全文搜索命中结果（含 BM25 相关性分数与可高亮片段）。
public struct FTSSearchResult: Hashable, Sendable {
    public var noteID: NoteID
    public var title: String
    public var source: SearchHit.Source
    public var snippet: String
    public var highlights: [Range<String.Index>]
    public var score: Double

    public init(
        noteID: NoteID,
        title: String,
        source: SearchHit.Source,
        snippet: String,
        highlights: [Range<String.Index>],
        score: Double
    ) {
        self.noteID = noteID
        self.title = title
        self.source = source
        self.snippet = snippet
        self.highlights = highlights
        self.score = score
    }

    /// 转换为契约层 `SearchHit`，便于 M1 正式接入 `SearchService`。
    public func asSearchHit() -> SearchHit {
        SearchHit(
            noteID: noteID,
            blockID: nil,
            source: source,
            snippet: snippet,
            highlights: highlights,
            score: score
        )
    }

    /// 方便测试与调试断言：提取所有高亮子串。
    public var highlightedSubstrings: [String] {
        highlights.map { String(snippet[$0]) }
    }
}
