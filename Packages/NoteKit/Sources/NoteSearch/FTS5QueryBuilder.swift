import Foundation

/// 把用户输入转成安全的 FTS5 `MATCH` 表达式。
///
/// 规则：
/// - 按空白拆成几个子句，子句之间是“并且”（FTS5 里用空格连接）。
/// - 每个子句加双引号、里面的双引号转义，`AND`/`OR`/`NOT`、标点都当普通文字，不会让 FTS5 报语法错误。
/// - 子句末尾写了 `*` 是前缀匹配（`swift*`）。
/// - 边打边搜：最后一个子句以英文或数字结尾、结尾的词至少 `minimumPrefixLength` 个字符时，自动按前缀匹配
///   （搜 `swi` 能找到 Swift）。汉字不用：1+2-gram 本来就能搜到打了一半的词。
/// - 不含任何可索引字符的子句（纯标点）忽略。
public enum FTS5QueryBuilder {
    public static let minimumPrefixLength = 2

    /// 没有可搜的内容时返回 `nil`。
    public static func buildMatchExpression(from rawQuery: String) -> String? {
        let clauses = rawQuery.split(whereSeparator: \.isWhitespace).compactMap { raw -> (String, Bool)? in
            let explicitPrefix = raw.hasSuffix("*")
            let body = raw.drop(while: { $0 == "*" }).dropLastWhileStar()
            let hasIndexable = body.unicodeScalars.contains {
                TextNormalizer.isCJK($0) || TextNormalizer.isWordScalar($0)
            }
            guard hasIndexable else { return nil }
            return (String(body), explicitPrefix)
        }
        guard !clauses.isEmpty else { return nil }
        return clauses.enumerated().map { index, clause in
            let (body, explicitPrefix) = clause
            let isPrefix = explicitPrefix || (index == clauses.count - 1 && endsWithWord(body))
            let escaped = body.replacingOccurrences(of: "\"", with: "\"\"")
            return isPrefix ? "\"\(escaped)\"*" : "\"\(escaped)\""
        }
        .joined(separator: " ")
    }

    /// 以英文或数字结尾，并且结尾的词够长
    private static func endsWithWord(_ clause: String) -> Bool {
        clause.unicodeScalars.reversed().prefix { TextNormalizer.isWordScalar($0) }.count >= minimumPrefixLength
    }
}

extension Substring {
    fileprivate func dropLastWhileStar() -> Substring {
        var end = endIndex
        while end > startIndex {
            let prev = index(before: end)
            if self[prev] == "*" {
                end = prev
            } else {
                break
            }
        }
        return self[startIndex..<end]
    }
}
