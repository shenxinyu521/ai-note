import AppKit
import NoteCore
import SwiftUI

/// 原生 AppKit 标题输入框：明确区分中文输入法（拼音/五笔/手写）的组合态与选词上屏态。
/// 组合态（`hasMarkedText() == true`）期间不触发草稿回写，避免打断候选词；
/// 选词上屏或失焦时立刻上报已确认文本，保证快速切换笔记不丢标题。
struct TitleTextField: NSViewRepresentable {
    let noteID: NoteID
    let title: String
    let placeholder: String
    let onConfirmedChange: (NoteID, String) -> Void
    let onCommit: (NoteID, String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            noteID: noteID,
            onConfirmedChange: onConfirmedChange,
            onCommit: onCommit
        )
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: title)
        field.placeholderString = placeholder
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        let baseSize = NSFont.preferredFont(forTextStyle: .largeTitle).pointSize
        field.font = NSFont.systemFont(ofSize: baseSize, weight: .bold)
        field.textColor = .labelColor
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ textField: NSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.onConfirmedChange = onConfirmedChange
        coordinator.onCommit = onCommit

        if coordinator.noteID != noteID {
            let previousID = coordinator.noteID
            if textField.currentEditor() != nil {
                if let window = textField.window {
                    // 先结束旧笔记的编辑会话，确保中文输入法组合态按旧 noteID 正常收尾
                    window.makeFirstResponder(nil)
                } else if let editor = textField.currentEditor() as? NSTextView, !editor.hasMarkedText() {
                    coordinator.onCommit(previousID, textField.stringValue)
                }
            }
            coordinator.noteID = noteID
            textField.stringValue = title
            return
        }

        // 编辑过程中绝不覆盖 field editor 的文本，防止打断中文输入法组合态
        if textField.currentEditor() == nil, textField.stringValue != title {
            textField.stringValue = title
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var noteID: NoteID
        var onConfirmedChange: (NoteID, String) -> Void
        var onCommit: (NoteID, String) -> Void

        init(
            noteID: NoteID,
            onConfirmedChange: @escaping (NoteID, String) -> Void,
            onCommit: @escaping (NoteID, String) -> Void
        ) {
            self.noteID = noteID
            self.onConfirmedChange = onConfirmedChange
            self.onCommit = onCommit
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            let fieldEditor = notification.userInfo?["NSFieldEditor"] as? NSTextView
            let hasMarkedText = fieldEditor?.hasMarkedText() ?? false
            handleTextChange(text: field.stringValue, hasMarkedText: hasMarkedText)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            handleEndEditing(text: field.stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.insertNewline(_:)),
                !textView.hasMarkedText(),
                let field = control as? NSTextField
            else {
                return false
            }
            handleEndEditing(text: field.stringValue)
            field.window?.makeFirstResponder(nil)
            return true
        }

        func handleTextChange(text: String, hasMarkedText: Bool) {
            guard !hasMarkedText else { return }
            onConfirmedChange(noteID, text)
        }

        func handleEndEditing(text: String) {
            onCommit(noteID, text)
        }
    }
}
