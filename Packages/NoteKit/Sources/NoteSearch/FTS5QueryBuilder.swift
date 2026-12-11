import Foundation

/// 将用户输入安全转换为 FTS5 `MATCH` 表达式。
///
/// 规则：
/// - 按空白拆分为多个子句，默认以空格（逻辑 AND）连接。
/// - 支持末尾 `*` 触发前缀匹配（如 `swift*`、`text*`）。
/// - 每个子句用双引号包裹并对内部双引号转义，避免 `AND`/`OR`/`NOT`/标点触发 FTS5 语法错误。
/// - 忽略不含任何可索引字符的纯标点/空子句。
public enum FTS5QueryBuilder {
    /// 构造安全的 FTS5 `MATCH` 表达式；无有效词元时返回 `nil`。
    public static func buildMatchExpression(from rawQuery: String) -> String? {
        let clauses = rawQuery.split(whereSeparator: \.isWhitespace)
        var parts: [String] = []
        parts.reserveCapacity(clauses.count)

        for rawClause in clauses {
            let isPrefix = rawClause.hasSuffix("*")
            let body = isPrefix ? rawClause.drop(while: { $0 == "*" }).dropLastWhileStar() : rawClause
            let hasIndexable = body.unicodeScalars.contains {
                TextNormalizer.isCJK($0) || TextNormalizer.isWordScalar($0)
            }
            guard hasIndexable else { continue }

            let escaped = body.replacingOccurrences(of: "\"", with: "\"\"")
            if isPrefix {
                parts.append("\"\(escaped)\"*")
            } else {
                parts.append("\"\(escaped)\"")
            }
        }

        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " ")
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
