/// 分数索引（fractional indexing）：在任意两个 key 之间都能生成一个新 key，
/// 插入、移动元素时只改它自己的 sortKey，不用重排兄弟节点，同步冲突也更少。
///
/// key 是由 0-9A-Za-z 组成的字符串，按字节（ASCII）比较大小，
/// 和 Swift 的 String 比较、SQLite 默认的 BINARY 排序规则一致。
/// 一个合法的 key 非空，且不以 "0" 结尾。
public enum SortKey {
    static let digits: [UInt8] = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8)
    static let zero: UInt8 = digits[0]

    /// 返回一个严格位于 `before` 和 `after` 之间的 key。
    /// - Parameters:
    ///   - before: 前一个元素的 key；nil 表示插在最前面
    ///   - after: 后一个元素的 key；nil 表示插在最后面
    /// - Precondition: 两个都非 nil 时 before < after，且都是合法 key
    public static func between(_ before: String?, _ after: String?) -> String {
        let a = before.map { Array($0.utf8) } ?? []
        let b = after.map { Array($0.utf8) }
        if let before { precondition(isValid(before), "非法 sortKey: \(before)") }
        if let after { precondition(isValid(after), "非法 sortKey: \(after)") }
        if let before, let after { precondition(before < after, "sortKey 顺序错误: \(before) >= \(after)") }
        return String(decoding: midpoint(a, b), as: UTF8.self)
    }

    /// 在 `before` 和 `after` 之间生成 count 个递增的 key，用于批量创建（比如导入一篇笔记的所有块）。
    ///
    /// 用二分生成，key 长度只按 log(count) 增长。不要在循环里反复调用 `between(last, nil)`：
    /// 那样 key 长度会随数量线性增长。
    ///
    /// 已知限制：用户在末尾一直追加时，key 也会逐渐变长（每追加约 5 次长 1 个字符）。
    /// 存储层可以在 key 超过一定长度时，用本方法给整篇笔记重新分配 key。
    public static func sequence(count: Int, between before: String? = nil, and after: String? = nil) -> [String] {
        guard count > 0 else { return [] }
        let mid = between(before, after)
        let left = count / 2
        return sequence(count: left, between: before, and: mid)
            + [mid]
            + sequence(count: count - left - 1, between: mid, and: after)
    }

    public static func isValid(_ key: String) -> Bool {
        let bytes = Array(key.utf8)
        guard let lastByte = bytes.last, lastByte != zero else { return false }
        return bytes.allSatisfy { digits.contains($0) }
    }

    // 算法参考 David Greenspan 的 "Implementing Fractional Indexing"。
    // a、b 都看作 [0, 1) 之间的小数的小数部分；b == nil 表示 1。
    private static func midpoint(_ a: [UInt8], _ b: [UInt8]?) -> [UInt8] {
        if let b {
            // 跳过公共前缀（a 不够长时按 "0" 补齐）
            var n = 0
            while n < b.count, (n < a.count ? a[n] : zero) == b[n] { n += 1 }
            if n > 0 {
                let restA = n < a.count ? Array(a[n...]) : []
                return Array(b[..<n]) + midpoint(restA, Array(b[n...]))
            }
        }
        let digitA = a.isEmpty ? 0 : index(of: a[0])
        let digitB = b.map { index(of: $0[0]) } ?? digits.count
        if digitB - digitA > 1 {
            // 中间还有空位，直接取中间的数字
            return [digits[(digitA + digitB + 1) / 2]]
        }
        // 两个数字相邻
        if let b, b.count > 1 {
            return [b[0]]
        }
        let restA = a.count > 1 ? Array(a[1...]) : []
        return [digits[digitA]] + midpoint(restA, nil)
    }

    private static func index(of byte: UInt8) -> Int {
        // digits 是有序的，可以直接算，但 firstIndex 更直观，数组只有 62 个元素
        digits.firstIndex(of: byte)!
    }
}
