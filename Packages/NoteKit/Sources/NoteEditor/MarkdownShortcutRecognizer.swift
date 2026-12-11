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

/// 纯函数式行首 Markdown 快捷语法识别器。
/// 仅在普通段落（`.paragraph`）且调用方已确认 `hasMarkedText() == false` 时触发。
public enum MarkdownShortcutRecognizer {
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
        switch linePrefixBeforeCaret {
        case "# ":
            return MarkdownShortcutMatch(prefixUTF16Length: 2, targetKind: .heading(level: 1))
        case "## ":
            return MarkdownShortcutMatch(prefixUTF16Length: 3, targetKind: .heading(level: 2))
        case "### ":
            return MarkdownShortcutMatch(prefixUTF16Length: 4, targetKind: .heading(level: 3))
        case "- ":
            return MarkdownShortcutMatch(prefixUTF16Length: 2, targetKind: .bulletItem)
        case "1. ":
            return MarkdownShortcutMatch(prefixUTF16Length: 3, targetKind: .numberedItem)
        case "[] ":
            return MarkdownShortcutMatch(prefixUTF16Length: 3, targetKind: .todo(checked: false))
        case "[ ] ":
            return MarkdownShortcutMatch(prefixUTF16Length: 4, targetKind: .todo(checked: false))
        case "[x] ", "[X] ":
            return MarkdownShortcutMatch(prefixUTF16Length: 4, targetKind: .todo(checked: true))
        default:
            return nil
        }
    }
}
