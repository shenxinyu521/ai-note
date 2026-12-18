import AppKit
import NoteCore
import SwiftUI

/// “格式”菜单里的命令（docs/04 第 6 节、第 7.2 节）。菜单栏、工具栏、正文右键菜单的“格式”都用这一份，
/// 由 `BlockTextView.perform(_:)` 执行，都能撤销。
public enum EditorFormatCommand: Hashable, Sendable {
    case paragraph
    case heading(Int)
    case bulletList
    case numberedList
    case todo
    case toggleTodoDone
    case quote
    case divider
    case increaseIndent
    case decreaseIndent
    case bold
    case italic
    case underline
    case strikethrough
    case highlight
    case inlineCode

    /// 菜单分组，组和组之间放分隔线
    public static let menuSections: [[EditorFormatCommand]] = [
        [.paragraph] + EditorBlockKind.headingLevels.map { .heading($0) },
        [.bulletList, .numberedList, .todo, .toggleTodoDone, .quote, .divider],
        [.increaseIndent, .decreaseIndent],
        [.bold, .italic, .underline, .strikethrough, .highlight, .inlineCode],
    ]

    /// 高亮存成哪个颜色名（`Mark.highlight(color:)`）
    public static let highlightColorName = "yellow"

    public var title: String {
        switch self {
        case .paragraph: "正文"
        case .heading(let level): "标题 \(level)"
        case .bulletList: "无序列表"
        case .numberedList: "有序列表"
        case .todo: "待办"
        case .toggleTodoDone: "标为已完成"
        case .quote: "引用"
        case .divider: "分隔线"
        case .increaseIndent: "增加缩进"
        case .decreaseIndent: "减少缩进"
        case .bold: "粗体"
        case .italic: "斜体"
        case .underline: "下划线"
        case .strikethrough: "删除线"
        case .highlight: "高亮"
        case .inlineCode: "行内代码"
        }
    }

    /// 快捷键（docs/04 第 7.2 节“编辑区”）。分隔线没有快捷键，只有行首 `---` 回车。
    public var keyboardShortcut: KeyboardShortcut? {
        switch self {
        case .paragraph: KeyboardShortcut("0", modifiers: [.command, .option])
        case .heading(let level):
            KeyboardShortcut(KeyEquivalent(Character("\(level)")), modifiers: [.command, .option])
        case .bulletList: KeyboardShortcut("7", modifiers: [.command, .shift])
        case .numberedList: KeyboardShortcut("9", modifiers: [.command, .shift])
        case .todo: KeyboardShortcut("l", modifiers: [.command, .shift])
        case .toggleTodoDone: KeyboardShortcut("u", modifiers: [.command, .shift])
        case .quote: KeyboardShortcut("'", modifiers: .command)
        case .divider: nil
        case .increaseIndent: KeyboardShortcut("]", modifiers: .command)
        case .decreaseIndent: KeyboardShortcut("[", modifiers: .command)
        case .bold: KeyboardShortcut("b", modifiers: .command)
        case .italic: KeyboardShortcut("i", modifiers: .command)
        case .underline: KeyboardShortcut("u", modifiers: .command)
        case .strikethrough: KeyboardShortcut("x", modifiers: [.command, .shift])
        case .highlight: KeyboardShortcut("h", modifiers: [.command, .shift])
        case .inlineCode: KeyboardShortcut("k", modifiers: [.command, .shift])
        }
    }
}
