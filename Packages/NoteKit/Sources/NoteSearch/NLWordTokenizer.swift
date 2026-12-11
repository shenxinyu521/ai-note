import Foundation
import GRDB
import NaturalLanguage
import SQLite3

/// 方案 B：基于 Apple `NaturalLanguage.NLTokenizer(unit: .word)` 的 FTS5 自定义分词器。
///
/// 对系统分词产出的每个词做全角/大小写/拉丁变音规范化，并上报精确的 UTF-8 字节偏移。
public final class NLWordTokenizer: FTS5CustomTokenizer {
    public static let name = "note_nl_word"

    /// 每个 SQLite 连接独立持有一个分词器实例，避免每次回调重复构造 `NLTokenizer`。
    private let tokenizer: NLTokenizer
    private let forcedLanguage: NLLanguage?

    public required init(db: Database, arguments: [String]) throws {
        self.tokenizer = NLTokenizer(unit: .word)
        if let langArg = arguments.first, !langArg.isEmpty {
            self.forcedLanguage = NLLanguage(rawValue: langArg)
        } else {
            self.forcedLanguage = nil
        }
    }

    public func tokenize(
        context: UnsafeMutableRawPointer?,
        tokenization: FTS5Tokenization,
        pText: UnsafePointer<CChar>?,
        nText: CInt,
        tokenCallback: @escaping FTS5TokenCallback
    ) -> CInt {
        guard let pText, nText > 0 else { return SQLITE_OK }
        let text = TextNormalizer.decodeUTF8(pText: pText, nText: nText)
        let maxBytes = Int(nText)

        tokenizer.string = text
        if let forcedLanguage {
            tokenizer.setLanguage(forcedLanguage)
        }

        var resultCode: CInt = SQLITE_OK
        var cursorIndex = text.startIndex
        var cursorUTF8Offset = 0

        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let startOffset = cursorUTF8Offset + text.utf8.distance(from: cursorIndex, to: range.lowerBound)
            let tokenBytes = text.utf8.distance(from: range.lowerBound, to: range.upperBound)
            let endOffset = startOffset + tokenBytes
            cursorIndex = range.upperBound
            cursorUTF8Offset = endOffset

            let normalized = TextNormalizer.normalizeMixedToken(text[range])
            guard !normalized.isEmpty else { return true }

            let code = TextNormalizer.emit(
                token: normalized,
                flags: 0,
                byteStart: startOffset,
                byteEnd: endOffset,
                maxBytes: maxBytes,
                context: context,
                callback: tokenCallback
            )
            if code != SQLITE_OK {
                resultCode = code
                return false
            }
            return true
        }

        tokenizer.string = nil
        return resultCode
    }
}
