import NoteCore
import SwiftUI

enum NoteLinkURL {
    static let scheme = "ainote"
    static let host = "note"

    static func url(for noteID: NoteID) -> URL? {
        URL(string: "\(scheme)://\(host)/\(noteID.uuidString)")
    }

    static func noteID(from url: URL) -> NoteID? {
        guard url.scheme == scheme, url.host == host else { return nil }
        return UUID(uuidString: url.lastPathComponent)
    }
}

enum RichTextRenderer {
    static func attributed(_ richText: RichText) -> AttributedString {
        var result = AttributedString()
        for run in richText.runs {
            var part = AttributedString(run.text)
            var intent = InlinePresentationIntent()
            if run.marks.contains(.bold) { intent.insert(.stronglyEmphasized) }
            if run.marks.contains(.italic) { intent.insert(.emphasized) }
            if run.marks.contains(.code) { intent.insert(.code) }
            if !intent.isEmpty { part.inlinePresentationIntent = intent }
            if run.marks.contains(.strikethrough) { part.strikethroughStyle = .single }
            if run.marks.contains(.underline) { part.underlineStyle = .single }

            for mark in run.marks {
                switch mark {
                case .noteLink(let targetNoteID, _):
                    part.link = NoteLinkURL.url(for: targetNoteID)
                    part.foregroundColor = .accentColor
                    part.underlineStyle = .single
                case .link(let externalURL):
                    part.link = externalURL
                default:
                    break
                }
            }
            result += part
        }
        return result
    }
}

struct NoteDetailView: View {
    @Bindable var model: AppShellModel

    var body: some View {
        if let note = model.selectedNote {
            NoteEditorPane(model: model, note: note)
        } else {
            ContentUnavailableView {
                Label("未选择笔记", systemImage: "doc.text")
            } description: {
                Text("从左侧列表选择一篇笔记，或按下 ⌘N 新建笔记。")
            } actions: {
                Button("新建文字笔记") {
                    Task { await model.createNote(kind: .document) }
                }
            }
        }
    }
}

private struct NoteEditorPane: View {
    @Bindable var model: AppShellModel
    let note: Note

    var body: some View {
        VStack(spacing: 0) {
            if note.isTrashed {
                trashBanner(for: note)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    headerSection(for: note)
                    Divider()
                    contentSection(for: note)
                    if !model.selectedBacklinks.isEmpty {
                        Divider()
                        backlinksSection
                    }
                }
                .padding(24)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .environment(
            \.openURL,
            OpenURLAction { url in
                if let targetID = NoteLinkURL.noteID(from: url) {
                    model.navigateToNote(targetID)
                    return .handled
                }
                return .systemAction
            }
        )
    }

    private func trashBanner(for note: Note) -> some View {
        HStack {
            Label("此笔记位于废纸篓中，恢复后可继续编辑。", systemImage: "trash")
                .font(.callout)
            Spacer()
            Button("恢复") {
                Task { await model.restore(note.id) }
            }
            Button("永久删除…", role: .destructive) {
                model.pendingPermanentDelete = note
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func headerSection(for note: Note) -> some View {
        let title = model.displayTitle(for: note)
        return VStack(alignment: .leading, spacing: 8) {
            if note.isTrashed {
                Text(title.isEmpty ? "未命名笔记" : title)
                    .font(.largeTitle.bold())
            } else {
                TitleTextField(
                    noteID: note.id,
                    title: title,
                    placeholder: "标题",
                    onConfirmedChange: { noteID, newTitle in
                        model.editTitle(of: noteID, to: newTitle)
                    },
                    onCommit: { noteID, newTitle in
                        Task { await model.commitTitle(of: noteID, to: newTitle) }
                    }
                )
                .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 12) {
                Label(note.kind.displayName, systemImage: note.kind.systemImage)
                if let notebookName = model.notebookName(for: note.notebookID) {
                    Label(notebookName, systemImage: "folder")
                }
                Text("更新于 \(note.updatedAt.formatted(date: .abbreviated, time: .shortened))")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if !note.tags.isEmpty {
                HStack(spacing: 6) {
                    ForEach(note.tags.sorted(), id: \.self) { tag in
                        Button("#\(tag)") {
                            model.selection = .tag(tag)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func contentSection(for note: Note) -> some View {
        switch note.kind {
        case .document:
            if model.isLoadingSelectedDetail {
                ProgressView()
                    .controlSize(.small)
                    .padding(.vertical, 12)
            } else if model.selectedBlocks.isEmpty {
                Text("空白文档（完整 TextKit 2 编辑器将在 A-02 / M1 接入）")
                    .foregroundStyle(.tertiary)
            } else {
                // 先取快照再编号：切换笔记时 SwiftUI 可能用旧行重新求值，
                // 行内不能再按下标读取会随时变空的 model.selectedBlocks。
                let blocks = model.selectedBlocks
                let numbers = BlockNumbering.listNumbers(for: blocks)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(zip(blocks, numbers)), id: \.0.id) { block, number in
                        blockView(block, number: number, editable: !note.isTrashed)
                    }
                }
            }
        case .handwriting:
            ContentUnavailableView(
                "手写画布占位",
                systemImage: "pencil.tip",
                description: Text("NoteInk 手写引擎将在 A-03 / M4 接入。")
            )
            .frame(minHeight: 260)
        case .whiteboard:
            ContentUnavailableView(
                "无限白板占位",
                systemImage: "rectangle.on.rectangle",
                description: Text("NoteCanvas 白板引擎将在 M5 接入。")
            )
            .frame(minHeight: 260)
        }
    }

    @ViewBuilder
    private func blockView(_ block: Block, number: Int, editable: Bool) -> some View {
        switch block.content {
        case .heading(let level, let text):
            richTextView(text)
                .font(level == 1 ? .title.bold() : level == 2 ? .title2.bold() : .title3.bold())
                .padding(.top, level == 1 ? 6 : 4)
        case .paragraph(let text):
            richTextView(text)
        case .bulletItem(let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("•")
                richTextView(text)
            }
        case .numberedItem(let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(number).")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                richTextView(text)
            }
        case .todo(let checked, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Button {
                    Task { await model.toggleTodo(block) }
                } label: {
                    Image(systemName: checked ? "checkmark.square.fill" : "square")
                        .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .disabled(!editable)
                richTextView(text)
                    .strikethrough(checked)
                    .foregroundStyle(checked ? .secondary : .primary)
            }
        case .quote(let text):
            HStack(spacing: 10) {
                Capsule().fill(.tertiary).frame(width: 3)
                richTextView(text).foregroundStyle(.secondary)
            }
        case .callout(let icon, let text):
            HStack(alignment: .top, spacing: 8) {
                Text(icon)
                richTextView(text)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        case .code(let language, let code):
            VStack(alignment: .leading, spacing: 4) {
                if !language.isEmpty {
                    Text(language).font(.caption2).foregroundStyle(.secondary)
                }
                Text(code)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        case .math(let latex):
            Text(latex)
                .font(.system(.body, design: .serif))
                .italic()
                .padding(8)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
        case .ink(let ref):
            Label(
                "内嵌手写块（\(Int(ref.width))×\(Int(ref.height))，\(ref.paper.rawValue)）",
                systemImage: "pencil.tip"
            )
            .foregroundStyle(.secondary)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        case .divider:
            Divider().padding(.vertical, 4)
        default:
            Text(block.content.plainText)
        }
    }

    private func richTextView(_ richText: RichText) -> some View {
        Text(RichTextRenderer.attributed(richText))
            .textSelection(.enabled)
    }

    private var backlinksSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("反向链接（\(model.selectedBacklinks.count)）")
                .font(.headline)
                .foregroundStyle(.secondary)
            ForEach(model.selectedBacklinks, id: \.sourceBlock) { hit in
                Button {
                    model.navigateToNote(hit.sourceNote)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(model.noteTitle(for: hit.sourceNote), systemImage: "link")
                            .font(.subheadline.weight(.medium))
                        Text(hit.context)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
            }
        }
    }
}

enum BlockNumbering {
    /// 每个块在连续有序列表里的序号（从 1 开始）；被其它块隔开后重新从 1 数；非有序列表块为 1。
    static func listNumbers(for blocks: [Block]) -> [Int] {
        var numbers: [Int] = []
        numbers.reserveCapacity(blocks.count)
        var run = 0
        for block in blocks {
            if case .numberedItem = block.content {
                run += 1
                numbers.append(run)
            } else {
                run = 0
                numbers.append(1)
            }
        }
        return numbers
    }
}
