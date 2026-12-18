import Foundation

/// 行首 Markdown 快捷输入匹配结果。
public struct MarkdownShortcutMatch: Equatable, Sendable {
    /// 需要被删除的 Markdown 触发前缀长度（UTF-16 长度，直接对应 NSRange）。
    public let prefixUTF16Length: Int
    /// 触发后转换的目标块类型。
    public let targetKind: EditorBlockKind

    public init(prefixUTF16Length: Int, targetKind: EditorBlockKind) {
        self.prefixUTF16Length = prefixUTF16Length
        self.targetKind = targetKind
    }
}

/// 纯函数式行首 Markdown 快捷语法识别器（docs/04 第 9 节）。
/// 仅在普通段落（`.paragraph`）且调用方已确认 `hasMarkedText() == false` 时触发，只认半角符号。
/// 单独一行的 `---` 不在这里：它要等按回车才变成分隔线（`BlockTextView.insertNewline`）。
public enum MarkdownShortcutRecognizer {
    /// 最长的前缀（`###### `）有多长，调用方只需要取行首这么多字
    public static let maxPrefixLength = 7

    /// 检查当前段落从行首到光标前的文本是否命中行首快捷语法。
    /// - Parameters:
    ///   - linePrefixBeforeCaret: 当前段落开头到光标位置的子串（不含换行符）。
    ///   - currentKind: 当前段落现有的块类型。
    ///   - hasMarkedText: 输入法是否处于组合态；为 `true` 时始终返回 `nil`。
    public static func match(
        linePrefixBeforeCaret: String,
        currentKind: EditorBlockKind,
        hasMarkedText: Bool
    ) -> MarkdownShortcutMatch? {
        guard !hasMarkedText, currentKind == .paragraph else { return nil }
        let length = linePrefixBeforeCaret.utf16.count
        switch linePrefixBeforeCaret {
        case "# ", "## ", "### ", "#### ", "##### ", "###### ":
            return MarkdownShortcutMatch(prefixUTF16Length: length, targetKind: .heading(level: length - 1))
        case "- ", "* ":
            return MarkdownShortcutMatch(prefixUTF16Length: length, targetKind: .bulletItem)
        case "1. ":
            return MarkdownShortcutMatch(prefixUTF16Length: length, targetKind: .numberedItem)
        case "[] ", "[ ] ":
            return MarkdownShortcutMatch(prefixUTF16Length: length, targetKind: .todo(checked: false))
        case "[x] ", "[X] ":
            return MarkdownShortcutMatch(prefixUTF16Length: length, targetKind: .todo(checked: true))
        case "> ":
            return MarkdownShortcutMatch(prefixUTF16Length: length, targetKind: .quote)
        default:
            return nil
        }
    }
}
