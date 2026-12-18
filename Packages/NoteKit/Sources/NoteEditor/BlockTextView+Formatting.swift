import AppKit
import NoteCore
import NoteDesign

/// “格式”命令：块类型、缩进、行内格式、分隔线；正文右键的“格式”子菜单；从别处粘贴进来的带格式文字。
/// 都是先改一份副本、再整段换回去（`replaceStorageRangeWithUndo`），一次命令一步撤销。
extension BlockTextView {
    // MARK: 执行命令

    /// 执行“格式”菜单里的命令。输入法组合中不执行。
    public func perform(_ command: EditorFormatCommand) {
        guard isEditable, !hasMarkedText() else { return }
        switch command {
        case .paragraph: setBlockKind(.paragraph, toggles: false)
        case .heading(let level): setBlockKind(.heading(level: level), toggles: true)
        case .bulletList: setBlockKind(.bulletItem, toggles: true)
        case .numberedList: setBlockKind(.numberedItem, toggles: true)
        case .todo: setBlockKind(.todo(checked: false), toggles: true)
        case .toggleTodoDone: toggleTodoDoneInSelection()
        case .quote: setBlockKind(.quote, toggles: true)
        case .divider: insertDivider()
        case .increaseIndent: changeIndent(by: 1)
        case .decreaseIndent: changeIndent(by: -1)
        case .bold: toggleInlineMark(.bold, actionName: command.title)
        case .italic: toggleInlineMark(.italic, actionName: command.title)
        case .underline: toggleInlineMark(.underline, actionName: command.title)
        case .strikethrough: toggleInlineMark(.strikethrough, actionName: command.title)
        case .highlight:
            toggleInlineMark(.highlight(color: EditorFormatCommand.highlightColorName), actionName: command.title)
        case .inlineCode: toggleInlineMark(.code, actionName: command.title)
        }
    }

    /// 菜单栏“格式”菜单用：只在当前窗口的正文有焦点时执行（菜单项按 `EditorFocus.isBodyFocused` 置灰）。
    /// 焦点在侧栏、列表、标题里时不执行，不会悄悄改掉正文。工具栏的“格式”菜单是编辑区自己的按钮，另走
    /// `NoteEditorController.perform`。
    @discardableResult
    public static func performInKeyWindow(_ command: EditorFormatCommand) -> Bool {
        guard let editor = NSApp.keyWindow?.firstResponder as? BlockTextView, editor.isEditable else { return false }
        editor.perform(command)
        return true
    }

    // MARK: 选区里的段落

    /// 选区碰到的段落（按文档顺序）。选区正好停在下一段开头时不算下一段。
    func paragraphsInSelection() -> [ParagraphInfo] {
        let selection = selectedRange()
        var current = paragraphInfo(atUTF16Location: selection.location)
        var result = [current]
        let end = NSMaxRange(selection)
        while current.fullRange.length > 0 {
            let next = NSMaxRange(current.fullRange)
            guard next < end else { break }
            current = paragraphInfo(atUTF16Location: next)
            result.append(current)
        }
        return result
    }

    /// 改选中段落的块类型或级别。`transform` 按文档顺序对每一段调用一次，返回 nil 表示这段不改。
    func applyBlockChange(
        to paragraphs: [ParagraphInfo],
        actionName: String,
        transform: (ParagraphInfo) -> (kind: EditorBlockKind, level: Int)?
    ) {
        guard let storage = textStorage else { return }
        let textParagraphs = paragraphs.filter { $0.fullRange.length > 0 }
        let range: NSRange
        if let firstText = textParagraphs.first, let lastText = textParagraphs.last {
            range = NSRange(
                location: firstText.fullRange.location,
                length: NSMaxRange(lastText.fullRange) - firstText.fullRange.location)
        } else {
            range = NSRange(location: storage.length, length: 0)
        }
        let replacement = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: range))
        var trailing = trailingEmptyBlock
        var changed = false
        for info in paragraphs {
            guard let change = transform(info), change.kind != info.kind || change.level != info.level else {
                continue
            }
            if info.fullRange.length > 0 {
                let local = NSRange(location: info.fullRange.location - range.location, length: info.fullRange.length)
                restyle(replacement, range: local, kind: change.kind, blockID: info.blockID, level: change.level)
            } else {
                trailing = TrailingEmptyBlockState(
                    id: info.blockID, kind: change.kind, listNumber: trailing?.listNumber ?? 1, level: change.level)
            }
            changed = true
        }
        guard changed else { return }
        replaceStorageRangeWithUndo(
            range: range,
            replacement: replacement,
            newSelection: selectedRange(),
            newTrailingEmpty: trailing,
            actionName: actionName
        )
    }

    // MARK: 块类型、待办、缩进

    /// 把选中的段落改成 `kind`。`toggles` 为 true 时，选中的已经全是这种就改回正文（列表、待办、引用、标题）。
    func setBlockKind(_ kind: EditorBlockKind, toggles: Bool) {
        let paragraphs = paragraphsInSelection()
        let targets = paragraphs.filter { $0.kind.acceptsBlockFormatting }
        guard !targets.isEmpty else { return }
        let alreadyAll = targets.allSatisfy { Self.sameBlockFormat($0.kind, kind) }
        let target = toggles && alreadyAll ? EditorBlockKind.paragraph : kind
        applyBlockChange(to: paragraphs, actionName: "转换为\(target.displayName)") { info in
            guard info.kind.acceptsBlockFormatting else { return nil }
            var newKind = target
            // 已经是待办的保留勾选状态
            if case .todo = target, case .todo = info.kind { newKind = info.kind }
            let level = newKind.isListLike && info.kind.isListLike ? info.level : 0
            return (newKind, level)
        }
    }

    private static func sameBlockFormat(_ lhs: EditorBlockKind, _ rhs: EditorBlockKind) -> Bool {
        switch (lhs, rhs) {
        case (.todo, .todo): true
        default: lhs == rhs
        }
    }

    /// 选中的待办勾上；都已经勾上了就全部取消。选区里没有待办时什么都不做。
    func toggleTodoDoneInSelection() {
        let paragraphs = paragraphsInSelection()
        let todos = paragraphs.filter { if case .todo = $0.kind { true } else { false } }
        guard !todos.isEmpty else { return }
        let allChecked = todos.allSatisfy { $0.kind == .todo(checked: true) }
        applyBlockChange(to: paragraphs, actionName: allChecked ? "标为未完成" : "标为已完成") { info in
            guard case .todo = info.kind else { return nil }
            return (.todo(checked: !allChecked), info.level)
        }
    }

    /// 列表和待办增加、减少一级缩进。最多比上一项深一级（第一项只能顶格），最多 `EditorMetrics.maxIndentLevel` 级。
    /// 只有列表和待办能缩进（docs/03 C-13 范围第 5 条）；数据里用 `Block.parentID` 表示层级。
    func changeIndent(by delta: Int) {
        let paragraphs = paragraphsInSelection()
        guard let first = paragraphs.first, paragraphs.contains(where: { $0.kind.isListLike }) else { return }
        var previousLevel: Int?
        if first.fullRange.location > 0 {
            let previous = paragraphInfo(atUTF16Location: first.fullRange.location - 1)
            if previous.kind.isListLike { previousLevel = effectiveLevel(of: previous) }
        }
        applyBlockChange(to: paragraphs, actionName: delta > 0 ? "增加缩进" : "减少缩进") { info in
            guard info.kind.isListLike else {
                previousLevel = nil
                return nil
            }
            let maxLevel = min(EditorMetrics.maxIndentLevel, previousLevel.map { $0 + 1 } ?? 0)
            let newLevel = min(max(effectiveLevel(of: info) + delta, 0), maxLevel)
            previousLevel = newLevel
            return (info.kind, newLevel)
        }
    }

    // MARK: 分隔线

    /// 插入分隔线：光标在空的一段上就把这段变成分隔线，否则插在这段后面；分隔线后面新起一段空的正文。
    func insertDivider() {
        guard let storage = textStorage else { return }
        let paragraphs = paragraphsInSelection()
        guard let info = paragraphs.last else { return }
        if info.contentRange.length == 0, info.kind.acceptsBlockFormatting {
            convertToDivider(info)
            return
        }

        let newParagraphID = UUID()
        var dividerAttrs = palette.baseAttributes(for: .divider)
        dividerAttrs[.noteBlockID] = UUID().uuidString
        var paragraphAttrs = palette.baseAttributes(for: .paragraph)
        paragraphAttrs[.noteBlockID] = newParagraphID.uuidString

        // 这一段的换行换成：这一段的换行 + 分隔线 + （有下一段时）新的一段
        let newlineRange = NSRange(
            location: NSMaxRange(info.contentRange), length: NSMaxRange(info.fullRange) - NSMaxRange(info.contentRange))
        var ownAttrs = storage.attributes(
            at: max(info.fullRange.location, NSMaxRange(info.contentRange) - 1), effectiveRange: nil)
        ownAttrs[.attachment] = nil
        let replacement = NSMutableAttributedString(string: "\n", attributes: ownAttrs)
        replacement.append(
            NSAttributedString(string: NoteEditorDocumentMapper.dividerPlaceholder + "\n", attributes: dividerAttrs))
        var newTrailing = trailingEmptyBlock
        if newlineRange.length > 0 {
            replacement.append(NSAttributedString(string: "\n", attributes: paragraphAttrs))
        } else {
            newTrailing = TrailingEmptyBlockState(id: newParagraphID, kind: .paragraph)
        }
        replaceStorageRangeWithUndo(
            range: newlineRange,
            replacement: replacement,
            newSelection: NSRange(location: newlineRange.location + 3, length: 0),
            newTrailingEmpty: newTrailing,
            actionName: "插入分隔线"
        )
    }

    // MARK: 行内格式

    /// 选中的文字加上或去掉一种行内格式（全都有就去掉，否则加上）；没选中文字时改接下来打的字。
    func toggleInlineMark(_ mark: Mark, actionName: String) {
        guard let storage = textStorage else { return }
        let selection = selectedRange()
        guard selection.length > 0 else {
            toggleTypingMark(mark)
            return
        }
        // 选区里各段的文字（不含换行；分隔线、图片这类块不管）
        let ranges = paragraphsInSelection().compactMap { info -> NSRange? in
            guard info.kind.acceptsBlockFormatting else { return nil }
            let range = NSIntersectionRange(selection, info.contentRange)
            return range.length > 0 ? range : nil
        }
        guard let first = ranges.first, let last = ranges.last else { return }

        var allHave = true
        for range in ranges where allHave {
            storage.enumerateAttributes(in: range) { attrs, _, stop in
                if !EditorStylePalette.marks(from: attrs).contains(where: { Self.sameMark($0, mark) }) {
                    allHave = false
                    stop.pointee = true
                }
            }
        }

        let union = NSRange(location: first.location, length: NSMaxRange(last) - first.location)
        let replacement = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: union))
        for range in ranges {
            let local = NSRange(location: range.location - union.location, length: range.length)
            var runs: [(NSRange, [NSAttributedString.Key: Any])] = []
            replacement.enumerateAttributes(in: local) { attrs, subRange, _ in runs.append((subRange, attrs)) }
            for (subRange, attrs) in runs {
                var marks = EditorStylePalette.marks(from: attrs).filter { !Self.sameMark($0, mark) }
                if !allHave { marks.insert(mark) }
                let kind = EditorBlockKind.decode(attrs[.noteBlockKind] as? String)
                let blockID = (attrs[.noteBlockID] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
                var newAttrs = styledAttributes(
                    from: attrs, kind: kind, blockID: blockID, level: (attrs[.noteIndentLevel] as? Int) ?? 0,
                    marks: marks)
                // 段落样式不动（列表的实际缩进级别）
                newAttrs[.paragraphStyle] = attrs[.paragraphStyle]
                replacement.setAttributes(newAttrs, range: subRange)
            }
        }
        NoteEditorDocumentMapper.applyItalicCJKSlant(
            in: replacement, range: NSRange(location: 0, length: replacement.length))
        replaceStorageRangeWithUndo(
            range: union,
            replacement: replacement,
            newSelection: selection,
            newTrailingEmpty: trailingEmptyBlock,
            actionName: actionName
        )
    }

    private func toggleTypingMark(_ mark: Mark) {
        var attrs = typingAttributes
        let kind = EditorBlockKind.decode(attrs[.noteBlockKind] as? String)
        guard kind.acceptsBlockFormatting else { return }
        var marks = EditorStylePalette.marks(from: attrs)
        let had = marks.contains { Self.sameMark($0, mark) }
        marks = marks.filter { !Self.sameMark($0, mark) }
        if !had { marks.insert(mark) }
        palette.applyMarks(marks, kind: kind, to: &attrs)
        typingAttributes = attrs
    }

    /// 同一种格式（高亮不管颜色）
    private static func sameMark(_ lhs: Mark, _ rhs: Mark) -> Bool {
        switch (lhs, rhs) {
        case (.highlight, .highlight): true
        default: lhs == rhs
        }
    }

    // MARK: 右键菜单

    override public func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        // 系统的“字体”子菜单改的是字体本身，不是笔记的行内格式，存不下来，去掉
        let fontItems = menu.items.filter { item in
            item.submenu?.items.contains { $0.action == #selector(NSFontManager.orderFrontFontPanel(_:)) } == true
        }
        for item in fontItems { menu.removeItem(item) }
        guard isEditable else { return menu }

        let submenu = NSMenu(title: "格式")
        for (index, section) in EditorFormatCommand.menuSections.enumerated() {
            if index > 0 { submenu.addItem(.separator()) }
            for command in section {
                let item = NSMenuItem(
                    title: command.title, action: #selector(performFormatMenuItem(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = command
                submenu.addItem(item)
            }
        }
        let formatItem = NSMenuItem(title: "格式", action: nil, keyEquivalent: "")
        formatItem.submenu = submenu
        menu.addItem(.separator())
        menu.addItem(formatItem)
        return menu
    }

    @objc private func performFormatMenuItem(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? EditorFormatCommand else { return }
        perform(command)
    }

    // MARK: 复制

    /// 复制、拖出去的富文本：斜体里的中文换回原来的斜体字体。倾斜的回退字体只为显示
    /// （`NoteEditorDocumentMapper.applyItalicCJKSlant`），RTF 存不下字体矩阵，原样写出去，
    /// 粘贴回来就认不出是斜体了。
    override public func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard Self.richCopyTypes.contains(type), let storage = textStorage else {
            return super.writeSelection(to: pboard, type: type)
        }
        let ranges = selectedRanges.map(\.rangeValue).filter { $0.length > 0 && NSMaxRange($0) <= storage.length }
        guard ranges.count == 1, let range = ranges.first else { return super.writeSelection(to: pboard, type: type) }
        var slanted = false
        storage.enumerateAttribute(.noteItalicFont, in: range) { value, _, stop in
            if value != nil {
                slanted = true
                stop.pointee = true
            }
        }
        guard slanted else { return super.writeSelection(to: pboard, type: type) }

        let copy = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: range))
        let whole = NSRange(location: 0, length: copy.length)
        copy.enumerateAttribute(.noteItalicFont, in: whole) { value, subRange, _ in
            if let italic = value as? NSFont { copy.addAttribute(.font, value: italic, range: subRange) }
        }
        copy.removeAttribute(.noteItalicFont, range: whole)
        let data =
            Self.rtfdCopyTypes.contains(type)
            ? copy.rtfd(from: whole, documentAttributes: [:])
            : copy.rtf(from: whole, documentAttributes: [:])
        guard let data else { return false }
        return pboard.setData(data, forType: type)
    }

    /// 系统复制时用的还是旧的类型名（`writablePasteboardTypes`），新旧名字都认
    private static let rtfdCopyTypes: Set<NSPasteboard.PasteboardType> = [
        .rtfd, NSPasteboard.PasteboardType("NeXT RTFD pasteboard type"),
    ]
    private static let richCopyTypes: Set<NSPasteboard.PasteboardType> = rtfdCopyTypes.union([
        .rtf, NSPasteboard.PasteboardType("NeXT Rich Text Format v1.0 pasteboard type"),
    ])

    // MARK: 粘贴

    /// 从别的 App 粘贴、拖进来的带格式文字：认出粗体、斜体、行内代码、下划线、删除线、链接，
    /// 换成笔记自己的格式（字体、颜色按笔记的来）。别的格式和图片交给系统。
    override public func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard isEditable, !hasMarkedText(), let documentType = Self.richDocumentTypes[type],
            let data = pboard.data(forType: type),
            let foreign = try? NSAttributedString(
                data: data, options: [.documentType: documentType], documentAttributes: nil),
            !foreign.containsAttachments
        else {
            return super.readSelection(from: pboard, type: type)
        }
        let selection = selectedRange()
        if selection.length == 0 {
            let info = paragraphInfo(atUTF16Location: selection.location)
            if info.fullRange.length > 0, !info.kind.isTextEditable {
                insertEmptyParagraph(after: info)
            }
        }
        let range = rangeForUserTextChange
        guard range.location != NSNotFound, let storage = textStorage else { return false }
        let converted = convertedPaste(foreign, at: range.location)
        guard shouldChangeText(in: range, replacementString: converted.string) else { return false }
        storage.replaceCharacters(in: range, with: converted)
        setSelectedRange(NSRange(location: range.location + converted.length, length: 0))
        didChangeText()
        return true
    }

    private static let richDocumentTypes: [NSPasteboard.PasteboardType: NSAttributedString.DocumentType] = [
        .rtf: .rtf,
        .rtfd: .rtfd,
        .html: .html,
        NSPasteboard.PasteboardType("com.apple.webarchive"): .webArchive,
        NSPasteboard.PasteboardType("Apple Web Archive pasteboard type"): .webArchive,
    ]

    /// 粘贴进来的文字套上光标所在段落的样式：第一段并进这一段；后面的段落在列表里接着是同类列表项，别处是正文。
    private func convertedPaste(_ foreign: NSAttributedString, at location: Int) -> NSAttributedString {
        let info = paragraphInfo(atUTF16Location: location)
        let firstKind = info.kind.acceptsBlockFormatting ? info.kind : .paragraph
        let laterKind: EditorBlockKind =
            switch firstKind {
            case .todo: .todo(checked: false)
            case .bulletItem, .numberedItem: firstKind
            default: .paragraph
            }
        let level = firstKind.isListLike ? info.level : 0

        // 换行统一成 \n：在可变的富文本上替换，属性跟着字走，不会丢
        let source = NSMutableAttributedString(attributedString: foreign)
        for newline in ["\r\n", "\r"] {
            source.mutableString.replaceOccurrences(
                of: newline, with: "\n", options: .literal, range: NSRange(location: 0, length: source.length))
        }
        let result = NSMutableAttributedString(string: source.string)
        let nsString = source.string as NSString
        var paragraphStart = 0
        var kind = firstKind
        var blockID = info.blockID
        source.enumerateAttributes(in: NSRange(location: 0, length: source.length)) { attrs, range, _ in
            var cursor = range.location
            while cursor < NSMaxRange(range) {
                let newline = nsString.range(
                    of: "\n", options: .literal, range: NSRange(location: cursor, length: NSMaxRange(range) - cursor))
                let pieceEnd = newline.location == NSNotFound ? NSMaxRange(range) : NSMaxRange(newline)
                let piece = NSRange(location: cursor, length: pieceEnd - cursor)
                if paragraphStart > 0, cursor == paragraphStart {
                    kind = laterKind
                    blockID = UUID()
                }
                let marks = EditorStylePalette.inferredMarks(fromForeign: attrs, baseFont: palette.baseFont(for: kind))
                result.setAttributes(
                    styledAttributes(from: [:], kind: kind, blockID: blockID, level: level, marks: marks), range: piece)
                if newline.location != NSNotFound { paragraphStart = pieceEnd }
                cursor = pieceEnd
            }
        }
        NoteEditorDocumentMapper.applyItalicCJKSlant(in: result, range: NSRange(location: 0, length: result.length))
        return result
    }
}
