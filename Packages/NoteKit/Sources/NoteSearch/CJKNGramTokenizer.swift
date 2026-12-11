import Foundation
import GRDB
import SQLite3

/// 方案 A：CJK 1+2-gram + 英文/数字单词分词器。
///
/// 索引阶段（`.document` / `.aux`）：
/// - 连续中文区间按位置 `i` 切出双字词 `c[i]c[i+1]`（主词元）与同位单字 `c[i]`（`FTS5_TOKEN_COLOCATED`），
///   末尾单字作为主词元；这样既保证单字可查，又能让 2 字及以上查询的 `snippet()` 高亮精准覆盖完整词组。
/// - 英文/数字按单词切分并做大小写与全角折叠。
///
/// 查询阶段（`.query`）：
/// - 长度为 1 的中文区间输出单字；长度 ≥ 2 的中文区间仅输出相邻双字词序列，
///   由 FTS5 短语位置约束保证 2 字、3 字及长词组的精确连续匹配。
public final class CJKNGramTokenizer: FTS5CustomTokenizer {
    public static let name = "note_cjk_ngram"

    /// 供测试和对比实验使用的词元位置顺序：默认双字为主词元、单字同位；
    /// 传入参数 `"unigram_primary"` 可切换为单字为主词元、双字同位，用于验证 `snippet()` 行为差异。
    private let unigramPrimary: Bool

    public required init(db: Database, arguments: [String]) throws {
        self.unigramPrimary = arguments.contains("unigram_primary")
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
        let isQuery = tokenization.contains(.query)

        let scalars = text.unicodeScalars
        var index = scalars.startIndex
        var byteOffset = 0

        // 暂存当前连续 CJK 区间内的标量与 UTF-8 字节范围
        var cjkRun: [(scalar: Unicode.Scalar, start: Int, end: Int)] = []

        func flushCJKRun() -> CInt {
            guard !cjkRun.isEmpty else { return SQLITE_OK }
            defer { cjkRun.removeAll(keepingCapacity: true) }

            let count = cjkRun.count
            let colocatedFlag = FTS5TokenFlags.colocated.rawValue

            if isQuery {
                if count == 1 {
                    let item = cjkRun[0]
                    return TextNormalizer.emit(
                        token: String(item.scalar),
                        flags: 0,
                        byteStart: item.start,
                        byteEnd: item.end,
                        maxBytes: maxBytes,
                        context: context,
                        callback: tokenCallback
                    )
                }
                for i in 0..<(count - 1) {
                    let first = cjkRun[i]
                    let second = cjkRun[i + 1]
                    var bigram = String()
                    bigram.unicodeScalars.reserveCapacity(2)
                    bigram.unicodeScalars.append(first.scalar)
                    bigram.unicodeScalars.append(second.scalar)
                    let code = TextNormalizer.emit(
                        token: bigram,
                        flags: 0,
                        byteStart: first.start,
                        byteEnd: second.end,
                        maxBytes: maxBytes,
                        context: context,
                        callback: tokenCallback
                    )
                    if code != SQLITE_OK { return code }
                }
                return SQLITE_OK
            }

            // 文档建索引与 aux（snippet/highlight）
            for i in 0..<count {
                let current = cjkRun[i]
                let unigram = String(current.scalar)
                if i + 1 < count {
                    let next = cjkRun[i + 1]
                    var bigram = String()
                    bigram.unicodeScalars.reserveCapacity(2)
                    bigram.unicodeScalars.append(current.scalar)
                    bigram.unicodeScalars.append(next.scalar)

                    if unigramPrimary {
                        let c1 = TextNormalizer.emit(
                            token: unigram,
                            flags: 0,
                            byteStart: current.start,
                            byteEnd: current.end,
                            maxBytes: maxBytes,
                            context: context,
                            callback: tokenCallback
                        )
                        if c1 != SQLITE_OK { return c1 }
                        let c2 = TextNormalizer.emit(
                            token: bigram,
                            flags: colocatedFlag,
                            byteStart: current.start,
                            byteEnd: next.end,
                            maxBytes: maxBytes,
                            context: context,
                            callback: tokenCallback
                        )
                        if c2 != SQLITE_OK { return c2 }
                    } else {
                        let c1 = TextNormalizer.emit(
                            token: bigram,
                            flags: 0,
                            byteStart: current.start,
                            byteEnd: next.end,
                            maxBytes: maxBytes,
                            context: context,
                            callback: tokenCallback
                        )
                        if c1 != SQLITE_OK { return c1 }
                        let c2 = TextNormalizer.emit(
                            token: unigram,
                            flags: colocatedFlag,
                            byteStart: current.start,
                            byteEnd: current.end,
                            maxBytes: maxBytes,
                            context: context,
                            callback: tokenCallback
                        )
                        if c2 != SQLITE_OK { return c2 }
                    }
                } else {
                    let code = TextNormalizer.emit(
                        token: unigram,
                        flags: 0,
                        byteStart: current.start,
                        byteEnd: current.end,
                        maxBytes: maxBytes,
                        context: context,
                        callback: tokenCallback
                    )
                    if code != SQLITE_OK { return code }
                }
            }
            return SQLITE_OK
        }

        while index < scalars.endIndex {
            let scalar = scalars[index]
            let scalarByteLen = scalar.utf8.count

            if TextNormalizer.isCJK(scalar) {
                cjkRun.append((scalar, byteOffset, byteOffset + scalarByteLen))
                byteOffset += scalarByteLen
                index = scalars.index(after: index)
            } else if TextNormalizer.isWordScalar(scalar) {
                let flushCode = flushCJKRun()
                if flushCode != SQLITE_OK { return flushCode }

                let wordStartIndex = index
                let wordStartByte = byteOffset
                while index < scalars.endIndex
                    && (TextNormalizer.isWordScalar(scalars[index])
                        || scalars[index].properties.generalCategory == .nonspacingMark)
                {
                    byteOffset += scalars[index].utf8.count
                    index = scalars.index(after: index)
                }
                let rawWord = text[wordStartIndex..<index]
                let normalized = TextNormalizer.normalizeWord(rawWord)
                let emitCode = TextNormalizer.emit(
                    token: normalized,
                    flags: 0,
                    byteStart: wordStartByte,
                    byteEnd: byteOffset,
                    maxBytes: maxBytes,
                    context: context,
                    callback: tokenCallback
                )
                if emitCode != SQLITE_OK { return emitCode }
            } else {
                let flushCode = flushCJKRun()
                if flushCode != SQLITE_OK { return flushCode }
                byteOffset += scalarByteLen
                index = scalars.index(after: index)
            }
        }

        return flushCJKRun()
    }
}
