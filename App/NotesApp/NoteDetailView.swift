import AppKit
import NoteCore
import NoteDesign
import NoteEditor
import NoteInk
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
                    part.foregroundColor = NoteColor.accent.color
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

    @State private var editorController = NoteEditorController()
    @State private var lastLoadMetrics: EditorLoadMetrics?

    var body: some View {
        VStack(spacing: 0) {
            if note.isTrashed {
                trashBanner(for: note)
            }

            if note.kind == .document {
                documentLayout(for: note)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: NoteSpacing.lg) {
                        headerSection(for: note)
                        Divider()
                        nonDocumentContent(for: note)
                        if !model.selectedBacklinks.isEmpty {
                            Divider()
                            backlinksSection
                        }
                    }
                    .padding(NoteSpacing.xl)
                    .frame(maxWidth: 760, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
            }
        }
        .onDisappear {
            editorController.flushPendingChanges()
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

    /// 文字笔记布局：头部固定，主体直接承载自带 `NSScrollView` 的 TextKit 2 编辑器，
    /// 绝不嵌套在外层 SwiftUI `ScrollView` 中，以保证 5000 段视口懒布局生效。
    private func documentLayout(for note: Note) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: NoteSpacing.md) {
                headerSection(for: note)
                if !note.isTrashed {
                    editorToolbar
                }
            }
            .padding(.horizontal, NoteSpacing.xl)
            .padding(.top, NoteSpacing.lg)
            .padding(.bottom, NoteSpacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            Group {
                if model.isLoadingSelectedDetail {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    NoteEditorView(
                        noteID: note.id,
                        blocks: model.selectedBlocks,
                        isEditable: !note.isTrashed,
                        attachmentStore: model.dependencies.attachments,
                        controller: editorController,
                        onConfirmedChange: { changedNoteID, changeSet, _ in
                            model.applyBlockChanges(changeSet, to: changedNoteID)
                        },
                        onOpenNoteLink: { targetID in
                            model.navigateToNote(targetID)
                        },
                        onLoadMetrics: { metrics in
                            lastLoadMetrics = metrics
                        }
                    )
                    .onDisappear {
                        editorController.flushPendingChanges()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !model.selectedBacklinks.isEmpty {
                Divider()
                ScrollView {
                    backlinksSection
                        .padding(.horizontal, NoteSpacing.xl)
                        .padding(.vertical, NoteSpacing.md)
                }
                .frame(maxHeight: 150)
                .background(NoteMaterial.bar)
            }
        }
    }

    private var editorToolbar: some View {
        HStack(spacing: NoteSpacing.xs) {
            Group {
                Button("正文") { editorController.setCurrentParagraphKind(.paragraph) }
                Button("H1") { editorController.setCurrentParagraphKind(.heading(level: 1)) }
                Button("H2") { editorController.setCurrentParagraphKind(.heading(level: 2)) }
                Button("H3") { editorController.setCurrentParagraphKind(.heading(level: 3)) }
                Divider().frame(height: 16)
                Button {
                    editorController.setCurrentParagraphKind(.bulletItem)
                } label: {
                    Image(systemName: "list.bullet")
                }
                .help("无序列表（行首输入 - ）")
                Button {
                    editorController.setCurrentParagraphKind(.numberedItem)
                } label: {
                    Image(systemName: "list.number")
                }
                .help("有序列表（行首输入 1. ）")
                Button {
                    editorController.setCurrentParagraphKind(.todo(checked: false))
                } label: {
                    Image(systemName: "checklist")
                }
                .help("待办（行首输入 [] ）")
                Divider().frame(height: 16)
                Button {
                    Task { await insertSampleImage() }
                } label: {
                    Label("插图", systemImage: "photo")
                }
                .help("插入示例图片附件（验证 NSTextAttachmentViewProvider）")
                Button {
                    editorController.undo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .help("撤销（⌘Z）")
                Button {
                    editorController.redo()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                }
                .help("重做（⇧⌘Z）")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Spacer()

            if let metrics = lastLoadMetrics {
                Text(
                    String(
                        format: "%d 段 · %.1f ms · 视口 %d 片段",
                        metrics.blockCount,
                        metrics.totalOpenMs,
                        metrics.laidOutFragmentCount
                    )
                )
                .font(NoteFont.caption.font.monospacedDigit())
                .foregroundStyle(NoteColor.secondaryText)
                .lineLimit(1)
            }

            Button {
                Task { await model.createStressTestNote(paragraphCount: 5000) }
            } label: {
                Label("5000 段压测", systemImage: "gauge.with.dots.needle.67percent")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("生成并打开 5000 段落长笔记，实测 TextKit 2 视口懒布局耗时")
        }
    }

    private func insertSampleImage() async {
        let targetNoteID = note.id
        let size = NSSize(width: 420, height: 200)
        let image = NSImage(size: size)
        image.lockFocus()
        NoteColor.placeholderBackground.nsColor.setFill()
        NSRect(origin: .zero, size: size).fill()
        let caption = "AI·Note TextKit 2 图片附件预览" as NSString
        let captionAttributes: [NSAttributedString.Key: Any] = [
            .font: NoteFont.sectionTitle.nsFont,
            .foregroundColor: NoteColor.textOnAccent.nsColor,
        ]
        let captionHeight = caption.size(withAttributes: captionAttributes).height
        caption.draw(
            at: NSPoint(x: NoteSpacing.xl, y: (size.height - captionHeight) / 2),
            withAttributes: captionAttributes
        )
        image.unlockFocus()

        guard let tiff = image.tiffRepresentation,
            let rep = NSBitmapImageRep(data: tiff),
            let pngData = rep.representation(using: .png, properties: [:])
        else { return }

        do {
            let ref = try await model.dependencies.attachments.importData(
                pngData,
                fileName: "textkit2-sample-\(Int(Date.now.timeIntervalSince1970)).png",
                mimeType: "image/png"
            )
            // 异步导入返回前确认当前选中的仍是同一篇未移入废纸篓的笔记，防止串写
            guard !Task.isCancelled,
                model.selectedNoteID == targetNoteID,
                model.selectedNote?.isTrashed != true
            else { return }
            editorController.insertImageBlock(ref: ref, image: image, width: 420)
        } catch {
            guard !Task.isCancelled, model.selectedNoteID == targetNoteID else { return }
            model.errorMessage = "插入图片失败：\(error.localizedDescription)"
        }
    }

    private func trashBanner(for note: Note) -> some View {
        HStack {
            Label("此笔记位于废纸篓中，恢复后可继续编辑。", systemImage: "trash")
                .font(NoteFont.callout.font)
            Spacer()
            Button("恢复") {
                Task { await model.restore(note.id) }
            }
            Button("永久删除…", role: .destructive) {
                model.pendingPermanentDelete = note
            }
        }
        .padding(.horizontal, NoteSpacing.lg)
        .padding(.vertical, NoteSpacing.sm)
        .background(NoteMaterial.bar)
    }

    private func headerSection(for note: Note) -> some View {
        let title = model.displayTitle(for: note)
        return VStack(alignment: .leading, spacing: NoteSpacing.sm) {
            if note.isTrashed {
                Text(title.isEmpty ? "未命名笔记" : title)
                    .font(NoteFont.title.font)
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

            HStack(spacing: NoteSpacing.md) {
                Label(note.kind.displayName, systemImage: note.kind.systemImage)
                if let notebookName = model.notebookName(for: note.notebookID) {
                    Label(notebookName, systemImage: "folder")
                }
                Text("更新于 \(note.updatedAt.formatted(date: .abbreviated, time: .shortened))")
            }
            .font(NoteFont.caption.font)
            .foregroundStyle(NoteColor.secondaryText)

            if !note.tags.isEmpty {
                HStack(spacing: NoteSpacing.sm) {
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
    private func nonDocumentContent(for note: Note) -> some View {
        switch note.kind {
        case .document:
            EmptyView()
        case .handwriting:
            if model.isLoadingSelectedDetail {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: 260)
            } else if let inkRef = firstInkRef(in: model.selectedBlocks) {
                InkNoteView(inkRef: inkRef, library: model.inkLibrary, isEditable: !note.isTrashed)
            } else {
                ContentUnavailableView(
                    "没有手写内容",
                    systemImage: "pencil.tip",
                    description: Text("这篇手写笔记里没有手写块。")
                )
                .frame(minHeight: 260)
            }
        case .whiteboard:
            ContentUnavailableView(
                "无限白板占位",
                systemImage: "rectangle.on.rectangle",
                description: Text("NoteCanvas 白板引擎将在 M5 接入。")
            )
            .frame(minHeight: 260)
        }
    }

    private func firstInkRef(in blocks: [Block]) -> InkRef? {
        for block in blocks {
            if case .ink(let ref) = block.content { return ref }
        }
        return nil
    }

    private var backlinksSection: some View {
        VStack(alignment: .leading, spacing: NoteSpacing.sm) {
            Text("反向链接（\(model.selectedBacklinks.count)）")
                .font(NoteFont.headline.font)
                .foregroundStyle(NoteColor.secondaryText)
            ForEach(model.selectedBacklinks, id: \.sourceBlock) { hit in
                Button {
                    model.navigateToNote(hit.sourceNote)
                } label: {
                    VStack(alignment: .leading, spacing: NoteSpacing.xxs) {
                        Label(model.noteTitle(for: hit.sourceNote), systemImage: "link")
                            .font(NoteFont.subheadline.font.weight(.medium))
                        Text(hit.context)
                            .font(NoteFont.caption.font)
                            .foregroundStyle(NoteColor.secondaryText)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(NoteSpacing.sm)
                    .background(NoteColor.cardBackground, in: RoundedRectangle(cornerRadius: NoteRadius.medium))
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
