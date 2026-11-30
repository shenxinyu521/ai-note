import NoteCore
import SwiftUI

struct NoteDetailView: View {
    @Bindable var model: AppShellModel

    var body: some View {
        if let note = model.selectedNote {
            NoteEditorPane(model: model, note: note)
                .id(note.id)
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
    @State private var titleDraft: String

    init(model: AppShellModel, note: Note) {
        self.model = model
        self.note = note
        _titleDraft = State(initialValue: note.title)
    }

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
        .task(id: titleDraft) {
            guard !note.isTrashed, titleDraft != note.title else { return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await model.updateTitle(of: note, to: titleDraft)
        }
    }

    private func trashBanner(for note: Note) -> some View {
        HStack {
            Label("此笔记位于废纸篓中，恢复后可继续编辑。", systemImage: "trash")
                .font(.callout)
            Spacer()
            Button("恢复") {
                Task { await model.restore(note) }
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
        VStack(alignment: .leading, spacing: 8) {
            if note.isTrashed {
                Text(note.title.isEmpty ? "未命名笔记" : note.title)
                    .font(.largeTitle.bold())
            } else {
                TextField("标题", text: $titleDraft)
                    .textFieldStyle(.plain)
                    .font(.largeTitle.bold())
                    .onSubmit {
                        Task { await model.updateTitle(of: note, to: titleDraft) }
                    }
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
            if model.selectedBlocks.isEmpty {
                Text("空白文档（完整 TextKit 2 编辑器将在 A-02 / M1 接入）")
                    .foregroundStyle(.tertiary)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(model.selectedBlocks.enumerated()), id: \.element.id) { index, block in
                        blockView(block, number: numberedIndex(at: index), editable: !note.isTrashed)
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

    private func numberedIndex(at index: Int) -> Int {
        var count = 0
        var cursor = index
        while cursor >= 0, case .numberedItem = model.selectedBlocks[cursor].content {
            count += 1
            cursor -= 1
        }
        return max(count, 1)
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
        let linkedNoteID = richText.noteLinks.first?.note
        let textView = Text(Self.attributed(richText))
            .textSelection(.enabled)
        return HStack(spacing: 4) {
            textView
            if let linkedNoteID {
                Button {
                    model.navigateToNote(linkedNoteID)
                } label: {
                    Image(systemName: "arrow.up.forward.square")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help("跳转到关联笔记")
            }
        }
    }

    private static func attributed(_ richText: RichText) -> AttributedString {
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
            if run.marks.contains(where: {
                if case .noteLink = $0 { return true }
                return false
            }) {
                part.foregroundColor = .accentColor
                part.underlineStyle = .single
            }
            result += part
        }
        return result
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
