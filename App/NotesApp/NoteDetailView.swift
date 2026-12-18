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

/// 编辑区：保存失败横幅、编辑区工具栏（“格式”“插入图片”“更多”）、笔记内容或“没有选中笔记”（docs/04 第 2 节）。
struct NoteDetailView: View {
    @Bindable var model: AppShellModel
    @State private var editorController = NoteEditorController()

    var body: some View {
        VStack(spacing: 0) {
            if let failure = model.saveFailure {
                SaveFailureBanner(
                    failure: failure, currentNoteID: model.selectedNoteID, onRetry: { model.retryFailedSaves() }
                ) {
                    model.saveFailure = nil
                }
            }
            if let note = model.selectedNote {
                NoteEditorPane(model: model, note: note, editorController: editorController)
            } else {
                NoSelectionView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(NoteColor.contentBackground)
        .toolbar { detailToolbar }
        .onChange(of: model.editorCommand) { _, request in
            if let request { perform(request.command) }
        }
        // ⌘F：焦点在侧栏、列表时系统的“查找…”找不到对象，这里接住（docs/04 第 7.2 节）
        .background(FindKeyMonitor { perform(.find) })
    }

    // MARK: 工具栏

    /// 废纸篓里的笔记和手写笔记只留“更多”；没选中笔记时按钮保留但变灰，列表栏的按钮不会跟着跳
    private var showsFormatting: Bool {
        guard let note = model.selectedNote else { return true }
        return note.kind == .document && !note.isTrashed
    }

    private var canEditDocument: Bool {
        guard let note = model.selectedNote else { return false }
        return note.kind == .document && !note.isTrashed && !model.isLoadingSelectedDetail
    }

    @ToolbarContentBuilder
    private var detailToolbar: some ToolbarContent {
        if showsFormatting {
            ToolbarItemGroup {
                Menu {
                    formatMenuItems
                } label: {
                    Label("格式", systemImage: "textformat")
                }
                .disabled(!canEditDocument)
                .help("格式")
                Button {
                    model.send(.insertImage)
                } label: {
                    Label("插入图片", systemImage: "photo")
                }
                .disabled(!canEditDocument)
                .help("插入图片（⇧⌘I）")
            }
            ToolbarSpacer(.fixed)
        }
        ToolbarItem {
            Menu {
                NoteActionMenuItems(model: model)
            } label: {
                Label("更多", systemImage: "ellipsis")
            }
            // 列表里没有选中的笔记时菜单项都没有对象（会显示成“取消置顶”，点了也没反应），和菜单栏一样变灰
            .disabled(!model.hasSelectedNotes)
            .help("更多")
        }
    }

    /// 和菜单栏的“格式”菜单一样（快捷键只挂在菜单栏上，这里不重复注册）
    @ViewBuilder
    private var formatMenuItems: some View {
        ForEach(Array(EditorFormatCommand.menuSections.enumerated()), id: \.offset) { index, section in
            if index > 0 { Divider() }
            ForEach(section, id: \.self) { command in
                Button(command.title) { editorController.perform(command) }
            }
        }
    }

    // MARK: 菜单和按键交给编辑区的事

    private func perform(_ command: EditorCommand) {
        switch command {
        case .focus:
            if canEditDocument || model.selectedNote?.kind == .document { editorController.focus() }
        case .find:
            // ⌘F：编辑区有文字笔记时在笔记里查找，没有时同 ⌥⌘F（docs/04 第 7.2 节）
            guard model.selectedNote?.kind == .document, !model.isLoadingSelectedDetail else {
                model.isSearchPresented = true
                return
            }
            editorController.focus()
            let sender = NSMenuItem()
            sender.tag = NSTextFinder.Action.showFindInterface.rawValue
            NSApp.sendAction(#selector(NSResponder.performTextFinderAction(_:)), to: nil, from: sender)
        case .insertImage:
            guard canEditDocument, let noteID = model.selectedNoteID else { return }
            chooseImages(for: noteID)
        case .insertSampleImage:
            guard canEditDocument, let noteID = model.selectedNoteID else { return }
            Task { await insertSampleImage(into: noteID) }
        }
    }

    /// 选图片文件插进正文：一次可以选多张，每张单独一块，宽度是原图宽和正文宽里小的那个
    private func chooseImages(for noteID: NoteID) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "插入"
        panel.message = "选择要插入的图片"
        let handler: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { await insertImages(at: urls, into: noteID) }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    private func insertImages(at urls: [URL], into noteID: NoteID) async {
        var unreadable: [String] = []
        for url in urls {
            guard let image = NSImage(contentsOf: url) else {
                unreadable.append(url.lastPathComponent)
                continue
            }
            do {
                let ref = try await model.dependencies.attachments.importFile(at: url)
                // 导入是异步的：回来时还是同一篇、没进废纸篓才插，防止插错笔记
                guard model.selectedNoteID == noteID, model.selectedNote?.isTrashed != true else { return }
                editorController.insertImageBlock(
                    ref: ref, image: image, width: min(Double(image.size.width), NoteEditorLayout.maxTextWidth))
            } catch {
                unreadable.append(url.lastPathComponent)
            }
        }
        if !unreadable.isEmpty {
            model.errorMessage = "这些图片读不出来，没有插入：\(unreadable.joined(separator: "、"))。笔记里别的内容没受影响。"
        }
    }

    /// 调试菜单：插入一张生成的示例图片
    private func insertSampleImage(into noteID: NoteID) async {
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
            guard model.selectedNoteID == noteID, model.selectedNote?.isTrashed != true else { return }
            editorController.insertImageBlock(ref: ref, image: image, width: 420)
        } catch {
            model.errorMessage = "示例图片没插进去：\(error.localizedDescription)"
        }
    }
}

/// “更多”菜单和菜单栏“笔记”里共用的操作：对列表里选中的笔记（多选时是全部）
struct NoteActionMenuItems: View {
    let model: AppShellModel

    var body: some View {
        let selected = model.selectedNotes
        if selected.contains(where: \.isTrashed) {
            Button("恢复") { Task { await model.restoreSelection() } }
            // 按下去那一刻再读选中：菜单是打开时排好的，选中可能已经变了
            Button("永久删除…") { model.requestPermanentDelete(model.selectedNotes.map(\.id)) }
        } else {
            Button(model.shouldPin(selected.map(\.id)) ? "置顶" : "取消置顶") {
                Task { await model.togglePinForSelection() }
            }
            Divider()
            Button("移到废纸篓") { Task { await model.moveSelectionToTrash() } }
        }
    }
}

/// 编辑区的版心（docs/04 第 3.5 节、第 8 节）
enum NoteEditorLayout {
    /// 正文最宽
    static let maxTextWidth: CGFloat = 640
    /// 编辑区窄于这个宽度时左右留白从 56 改成 32
    static let compactBelowWidth: CGFloat = 560
    static let regularPadding: CGFloat = 56
    static let compactPadding: CGFloat = 32

    static func horizontalPadding(forWidth width: CGFloat) -> CGFloat {
        width < compactBelowWidth ? compactPadding : regularPadding
    }

    static func column(forWidth width: CGFloat) -> NoteEditorColumn {
        NoteEditorColumn(
            maxTextWidth: maxTextWidth, horizontalPadding: horizontalPadding(forWidth: width),
            verticalPadding: NoteSpacing.lg)
    }
}

private struct NoteEditorPane: View {
    @Bindable var model: AppShellModel
    let note: Note
    let editorController: NoteEditorController

    @State private var width: CGFloat = 700
    @State private var lastLoadMetrics: EditorLoadMetrics?

    var body: some View {
        VStack(spacing: 0) {
            if note.isTrashed {
                trashBanner
            }
            switch note.kind {
            case .document:
                documentLayout
            case .handwriting:
                handwritingLayout
            case .whiteboard:
                whiteboardLayout
            }
        }
        .onGeometryChange(for: CGFloat.self) {
            $0.size.width
        } action: {
            width = $0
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

    private var column: NoteEditorColumn { NoteEditorLayout.column(forWidth: width) }

    /// 放进编辑器里的头部：编辑器按正文栏给它定左边和宽度，它跟正文一起滚（docs/04 第 3.5 节）
    private var editorHeader: AnyView {
        AnyView(
            NoteHeader(model: model, note: note)
                .padding(.top, NoteSpacing.xxl)
                .tint(NoteColor.accent.color)
        )
    }

    /// 头部和正文同宽，都在 640pt 版心里（正在读正文、白板占位时用，位置和编辑器里的头部一样）
    private var header: some View {
        let leading = column.textLeading(in: width)
        return NoteHeader(model: model, note: note)
            .frame(width: max(0, min(NoteEditorLayout.maxTextWidth, width - 2 * leading)), alignment: .leading)
            .padding(.leading, leading)
            .padding(.top, NoteSpacing.xxl)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 文字笔记：自带 `NSScrollView` 的 TextKit 2 编辑器，头部放在编辑器里跟正文一起滚。
    /// 不套在 SwiftUI 的 `ScrollView` 里，5000 段的长文档才能只排看得见的部分。
    private var documentLayout: some View {
        VStack(spacing: 0) {
            Group {
                if model.isLoadingSelectedDetail {
                    VStack(spacing: 0) {
                        header
                        ProgressView()
                            .controlSize(.small)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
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
                        },
                        column: column,
                        header: editorHeader
                    )
                    .onDisappear {
                        editorController.flushPendingChanges()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #if DEBUG
                .overlay(alignment: .bottomTrailing) { loadMetricsLabel }
            #endif

            if !model.selectedBacklinks.isEmpty {
                ScrollView {
                    backlinksSection
                        .padding(.horizontal, column.textLeading(in: width))
                        .padding(.vertical, NoteSpacing.md)
                }
                .frame(maxHeight: 150)
                .background(NoteColor.sidebarBackground)
            }
        }
    }

    #if DEBUG
        /// 调试编译里显示打开笔记的耗时（配合调试菜单的“5000 段压测”）
        @ViewBuilder
        private var loadMetricsLabel: some View {
            if let metrics = lastLoadMetrics, model.showsInkDebugTools || metrics.blockCount >= 1000 {
                Text(
                    String(
                        format: "%d 段 · %.1f ms · 视口 %d 片段", metrics.blockCount, metrics.totalOpenMs,
                        metrics.laidOutFragmentCount)
                )
                .font(NoteFont.caption.font.monospacedDigit())
                .foregroundStyle(NoteColor.secondaryText)
                .padding(NoteSpacing.sm)
            }
        }
    #endif

    /// 手写笔记：头部不放在版心里，跟着画布左对齐，左右留白 56（窄时 32），下面是整页画布（docs/04 第 5.7 节）
    private var handwritingLayout: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: NoteSpacing.sm) {
                NoteHeader(model: model, note: note)
                    .padding(.horizontal, NoteEditorLayout.horizontalPadding(forWidth: width))
                    .padding(.top, NoteSpacing.xxl)
                Group {
                    if model.isLoadingSelectedDetail {
                        ProgressView()
                            .controlSize(.small)
                            .frame(maxWidth: .infinity, minHeight: 260)
                    } else if let inkRef = firstInkRef(in: model.selectedBlocks) {
                        InkNoteView(
                            inkRef: inkRef, library: model.inkLibrary, isEditable: !note.isTrashed,
                            showsDebugTools: model.showsInkDebugTools)
                    } else {
                        Text("这篇手写笔记里没有画布。")
                            .font(NoteFont.body.font)
                            .foregroundStyle(NoteColor.secondaryText)
                            .frame(maxWidth: .infinity, minHeight: 260)
                    }
                }
                .padding(.horizontal, NoteEditorLayout.horizontalPadding(forWidth: width))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// 白板入口在 M5 之前去掉了，开发版里已经建过的白板笔记显示占位（docs/04 第 5.12 节）
    private var whiteboardLayout: some View {
        VStack(spacing: 0) {
            header
            VStack(spacing: NoteSpacing.md) {
                Image(systemName: "rectangle.on.rectangle")
                    .resizable()
                    .scaledToFit()
                    .fontWeight(.ultraLight)
                    .frame(width: 34, height: 34)
                    .foregroundStyle(NoteColor.tertiaryText)
                    .accessibilityHidden(true)
                Text("白板功能还在做，这篇白板的内容都保存着，之后的版本可以打开。")
                    .font(NoteFont.body.font)
                    .foregroundStyle(NoteColor.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var trashBanner: some View {
        HStack(spacing: NoteSpacing.sm) {
            Image(systemName: "trash")
                .foregroundStyle(NoteColor.secondaryText)
                .accessibilityHidden(true)
            Text("这篇笔记在废纸篓里，恢复后才能编辑。")
                .font(NoteFont.callout.font)
                .foregroundStyle(NoteColor.secondaryText)
            Spacer()
            Button("永久删除…") { model.requestPermanentDelete([note.id]) }
                .controlSize(.small)
            Button("恢复") {
                Task { await model.restoreFromList([note.id]) }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .noteFillTint()
        }
        .padding(.horizontal, NoteSpacing.lg)
        .padding(.vertical, NoteSpacing.sm)
        .background(NoteColor.sidebarBackground)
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
        .frame(maxWidth: NoteEditorLayout.maxTextWidth, alignment: .leading)
    }
}

/// 编辑区头部：日期行（置顶时前面有赭红图钉，后面是笔记本路径）、标题、标签行，下面一条 36pt 的短线。
private struct NoteHeader: View {
    let model: AppShellModel
    let note: Note

    var body: some View {
        let title = model.displayTitle(for: note)
        VStack(alignment: .leading, spacing: 0) {
            dateLine
                .padding(.bottom, NoteSpacing.sm)
            if note.isTrashed {
                Text(title.isEmpty ? "未命名笔记" : title)
                    .font(NoteFont.title.font)
                    .foregroundStyle(NoteColor.primaryText)
                    .lineLimit(1)
                    .textSelection(.enabled)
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
            if !note.tags.isEmpty {
                tagRow
                    .padding(.top, NoteSpacing.sm)
            }
            Capsule()
                .fill(NoteColor.separator)
                .frame(width: 36, height: 2)
                .padding(.top, NoteSpacing.lg)
                .accessibilityHidden(true)
        }
    }

    private var dateLine: some View {
        HStack(spacing: NoteSpacing.xs) {
            if note.isPinned, !note.isTrashed {
                Image(systemName: "pin.fill")
                    .font(NoteFont.caption.font)
                    .foregroundStyle(NoteColor.accent)
                    .accessibilityLabel("已置顶")
            }
            Text(dateText)
                .font(NoteFont.callout.font)
                .foregroundStyle(NoteColor.tertiaryText)
                .lineLimit(1)
        }
    }

    /// “12 月 16 日 星期三 · 工作 / 项目 A”；废纸篓里是“12 月 13 日删除 · 原来在 工作 / 项目 A”
    private var dateText: String {
        let calendar = Calendar.current
        let path = model.notebookPath(for: note.notebookID)
        if note.isTrashed, let deletedAt = note.deletedAt {
            let parts = calendar.dateComponents([.month, .day], from: deletedAt)
            let day = "\(parts.month ?? 0) 月 \(parts.day ?? 0) 日删除"
            return path.isEmpty ? day : "\(day) · 原来在 \(path)"
        }
        let parts = calendar.dateComponents([.month, .day, .weekday], from: note.updatedAt)
        let weekdays = ["星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六"]
        let weekday = weekdays[((parts.weekday ?? 1) - 1 + 7) % 7]
        let day = "\(parts.month ?? 0) 月 \(parts.day ?? 0) 日 \(weekday)"
        return path.isEmpty ? day : "\(day) · \(path)"
    }

    /// 标签用强调色，点一下到侧栏的这个标签。添加标签在 C-18
    private var tagRow: some View {
        HStack(spacing: NoteSpacing.md) {
            ForEach(note.tags.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, id: \.self) { tag in
                Button("#\(tag)") { model.selection = .tag(tag) }
                    .buttonStyle(.plain)
                    .font(NoteFont.body.font)
                    .foregroundStyle(NoteColor.accent)
                    .help("显示标签“\(tag)”下的笔记")
            }
        }
    }
}

/// 后台保存失败的横幅：`dangerBackground` 底，不打断打字（docs/04 第 5.11 节）
private struct SaveFailureBanner: View {
    let failure: SaveFailure
    let currentNoteID: NoteID?
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: NoteSpacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(NoteFont.caption.font)
                .foregroundStyle(NoteColor.danger)
                .accessibilityHidden(true)
            Text(failure.message(currentNoteID: currentNoteID))
                .font(NoteFont.callout.font)
                .foregroundStyle(NoteColor.danger)
                .lineLimit(2)
                .textSelection(.enabled)
            Spacer(minLength: NoteSpacing.sm)
            if failure.canRetry {
                Button("重试", action: onRetry)
                    .controlSize(.small)
            } else {
                Button("知道了", action: onDismiss)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, NoteSpacing.lg)
        .padding(.vertical, NoteSpacing.sm)
        .background(NoteColor.dangerBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(NoteColor.separator).frame(height: 1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// ⌘F 在当前笔记里查找。焦点在正文里时交给系统的“查找…”（正文自己弹查找条）；
/// 焦点在侧栏、列表、标题、搜索框或者哪儿都不在时，系统的“查找…”找不到正文，这里接住交给 `onFind`。
/// 只管这个窗口自己的按键，表单、弹窗里的 ⌘F 不动。
private struct FindKeyMonitor: NSViewRepresentable {
    let onFind: @MainActor () -> Void

    func makeNSView(context: Context) -> FindKeyMonitorView {
        let view = FindKeyMonitorView()
        view.onFind = onFind
        return view
    }

    func updateNSView(_ view: FindKeyMonitorView, context: Context) {
        view.onFind = onFind
    }

    static func dismantleNSView(_ view: FindKeyMonitorView, coordinator: ()) {
        view.stopMonitoring()
    }
}

private final class FindKeyMonitorView: NSView {
    var onFind: (@MainActor () -> Void)?
    private var monitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopMonitoring()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return handled ? nil : event
        }
    }

    func stopMonitoring() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard let window, event.window === window else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags == .command, event.charactersIgnoringModifiers?.lowercased() == "f" else { return false }
        guard !(window.firstResponder is BlockTextView), let onFind else { return false }
        onFind()
        return true
    }
}

/// 编辑区没选中笔记：只有灰色图标和一行字
private struct NoSelectionView: View {
    var body: some View {
        VStack(spacing: NoteSpacing.md) {
            Image(systemName: "text.page")
                .resizable()
                .scaledToFit()
                .fontWeight(.ultraLight)
                .frame(width: 34, height: 34)
                .foregroundStyle(NoteColor.tertiaryText)
                .accessibilityHidden(true)
            Text("没有选中笔记")
                .font(NoteFont.body.font)
                .foregroundStyle(NoteColor.tertiaryText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
