import Foundation

/// `highlight()` 输出的文字：去掉标记后的纯文本，加上命中的位置。
struct MarkedText {
    let text: String
    let hits: [Range<String.Index>]

    /// - Parameter singleCharacters: 查询里单独的一个汉字（比如搜“笔”）。双字是主词元、单字和它同位，
    ///   FTS5 标高亮时只认主词元的范围，单字命中会标成两个字（“笔记”），这里收回成一个字。
    init(marked: String, singleCharacters: SingleCharacterHits?) {
        var output = String.UnicodeScalarView()
        // 命中的范围先记成 UTF-8 偏移，最后再换成下标
        var offsets: [Range<Int>] = []
        var utf8Count = 0
        var openedAt: Int?
        var hitScalars: [Unicode.Scalar] = []
        for scalar in marked.unicodeScalars {
            switch scalar {
            case SearchHighlightMarker.start:
                openedAt = utf8Count
                hitScalars.removeAll(keepingCapacity: true)
            case SearchHighlightMarker.end:
                guard let start = openedAt, start < utf8Count else { break }
                openedAt = nil
                var end = utf8Count
                if let singleCharacters, singleCharacters.shouldTrim(hitScalars) {
                    end = start + hitScalars[0].utf8.count
                }
                offsets.append(start..<end)
            default:
                output.append(scalar)
                utf8Count += scalar.utf8.count
                if openedAt != nil, hitScalars.count < 3 { hitScalars.append(scalar) }
            }
        }
        let text = String(output)
        self.text = text
        self.hits = offsets.map { text.utf8Range($0) }
    }
}

/// 查询里单独的汉字和多字的子句，用来把单字命中的高亮收回成一个字。
struct SingleCharacterHits {
    private let singles: Set<Unicode.Scalar>
    private let clauses: Set<String>

    /// 查询里没有单独的汉字时返回 nil
    init?(query: String) {
        var singles: Set<Unicode.Scalar> = []
        var clauses: Set<String> = []
        for raw in query.split(whereSeparator: \.isWhitespace) {
            let clause = raw.trimmingCharacters(in: CharacterSet(charactersIn: "*\""))
            let scalars = Array(clause.unicodeScalars)
            if scalars.count == 1, TextNormalizer.isCJK(scalars[0]) {
                singles.insert(scalars[0])
            } else if scalars.count >= 2 {
                clauses.insert(clause)
            }
        }
        guard !singles.isEmpty else { return nil }
        self.singles = singles
        self.clauses = clauses
    }

    /// 两个汉字的高亮，第一个字是查询里的单字、第二个不是，而且这两个字不是查询里的词：只有第一个字是命中的
    func shouldTrim(_ hit: [Unicode.Scalar]) -> Bool {
        guard hit.count == 2, TextNormalizer.isCJK(hit[0]), TextNormalizer.isCJK(hit[1]) else { return false }
        return singles.contains(hit[0]) && !singles.contains(hit[1])
            && !clauses.contains(String(String.UnicodeScalarView(hit)))
    }
}

extension String {
    /// UTF-8 偏移换成下标。偏移都落在 Unicode 标量的边界上。
    fileprivate func utf8Range(_ offsets: Range<Int>) -> Range<String.Index> {
        let lower = utf8.index(utf8.startIndex, offsetBy: offsets.lowerBound)
        let upper = utf8.index(lower, offsetBy: offsets.count)
        return lower..<upper
    }
}
