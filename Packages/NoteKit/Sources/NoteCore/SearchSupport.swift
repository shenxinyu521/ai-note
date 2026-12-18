import Foundation

// 搜索的实现共用的规则（C-14）：筛选条件在内存里怎么判断、摘要怎么截。
// 存储层的筛选写成 SQL（NoteStore 的 `NoteConditions`），和这里的判断由 SearchServiceContract 对齐。

extension SearchFilter {
    /// 有没有筛选条件（`inTrash` 不算：它说的是在哪里搜，不是筛选）
    public var isEmpty: Bool {
        notebook == nil && tag == nil && kinds == nil && modified == nil
    }

    /// 在内存里按这些条件挑笔记，内存实现用。
    /// - Parameter notebooks: 没删除的笔记本（`NoteRepository.notebooks()`），用来找子笔记本。
    public func matcher(notebooks: [Notebook]) -> @Sendable (Note) -> Bool {
        let notebookIDs: Set<NotebookID>? = notebook.map { root in
            let children = Dictionary(grouping: notebooks.filter { $0.deletedAt == nil }, by: \.parentID)
            var result: Set<NotebookID> = [root]
            var frontier = [root]
            while let parent = frontier.popLast() {
                for child in children[parent] ?? [] where result.insert(child.id).inserted {
                    frontier.append(child.id)
                }
            }
            return result
        }
        // 标签不合法时什么都不匹配
        let tagFilter: String?? = tag.map { Tag.normalize($0) }
        return { [inTrash, kinds, modified] note in
            guard note.isTrashed == inTrash else { return false }
            if let notebookIDs, !notebookIDs.contains(note.notebookID) { return false }
            if let tagFilter {
                guard let tagFilter, note.tags.contains(where: { Tag.tag($0, isWithin: tagFilter) }) else {
                    return false
                }
            }
            if let kinds, !kinds.contains(note.kind) { return false }
            if let modified, !modified.contains(note.updatedAt) { return false }
            return true
        }
    }
}

/// 搜索结果的摘要：从第一个命中的地方截取（前面留几个字），前后截掉了文字的地方加“…”（docs/04 第 5.2 节）。
public enum SearchSnippet {
    /// 摘要往前留几个字
    public static let leadingCharacters = 10
    /// 摘要最多多少个字（不算“…”）
    public static let length = 120

    /// - Parameters:
    ///   - text: 正文，一块一行（行里没有换行）。
    ///   - hits: 命中的位置，按先后排好。
    /// - Returns: 摘要（换行变成空格）、摘要里的命中位置、第一个命中在第几行。没有命中时从头截取，行号是 nil。
    ///   往前留字只留到这一行的开头为止。
    public static func excerpt(of text: String, hits: [Range<String.Index>]) -> (
        text: String, highlights: [Range<String.Index>], line: Int?
    ) {
        var start = text.startIndex
        var line: Int?
        if let first = hits.first {
            line = text.utf8[..<first.lowerBound].count { $0 == UInt8(ascii: "\n") }
            let lineStart =
                text[..<first.lowerBound].lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
            start = first.lowerBound
            var taken = 0
            while taken < leadingCharacters, start > lineStart {
                start = text.index(before: start)
                taken += 1
            }
        }
        let end = text.index(start, offsetBy: length, limitedBy: text.endIndex) ?? text.endIndex

        let prefix = start > text.startIndex ? "…" : ""
        let suffix = end < text.endIndex ? "…" : ""
        // 换行和空格都是一个字节，替换以后命中的偏移不变
        let excerpt = prefix + String(text[start..<end]).replacing("\n", with: " ") + suffix
        let shift = prefix.utf8.count - text.utf8.distance(from: text.startIndex, to: start)
        let highlights = hits.compactMap { hit -> Range<String.Index>? in
            let lower = max(hit.lowerBound, start)
            let upper = min(hit.upperBound, end)
            guard lower < upper else { return nil }
            let from = text.utf8.distance(from: text.startIndex, to: lower) + shift
            let to = text.utf8.distance(from: text.startIndex, to: upper) + shift
            let lowerIndex = excerpt.utf8.index(excerpt.utf8.startIndex, offsetBy: from)
            return lowerIndex..<excerpt.utf8.index(lowerIndex, offsetBy: to - from)
        }
        return (excerpt, highlights, line)
    }
}
