import AppKit
import Foundation
import NoteCore
import NoteDesign
import SwiftUI

/// SwiftUI 与底层 `BlockTextView` 之间的命令桥接对象，用于工具栏触发块样式、图片插入与撤销/重做。
@MainActor
public final class NoteEditorController {
    weak var textView: BlockTextView?

    public init() {}

    public func setCurrentParagraphKind(_ kind: EditorBlockKind) {
        textView?.setCurrentParagraphKind(kind)
    }

    /// 执行“格式”菜单里的命令（工具栏的“格式”菜单用），执行完焦点放到正文里。
    public func perform(_ command: EditorFormatCommand) {
        guard let textView else { return }
        if textView.window?.firstResponder !== textView {
            textView.window?.makeFirstResponder(textView)
        }
        textView.perform(command)
    }

    @discardableResult
    public func insertImageBlock(ref: AttachmentRef, image: NSImage? = nil, width: Double? = 420) -> BlockID? {
        textView?.insertImageBlock(ref: ref, image: image, width: width)
    }

    public func undo() {
        textView?.undoManager?.undo()
    }

    public func redo() {
        textView?.undoManager?.redo()
    }

    public func focus() {
        guard let textView else { return }
        textView.window?.makeFirstResponder(textView)
    }

    public func flushPendingChanges() {
        textView?.flushPendingConfirmedChange()
    }
}

/// 正文栏：正文最宽多少、左右至少留多少、上下留多少。编辑器比正文宽时正文居中。
public struct NoteEditorColumn: Equatable, Sendable {
    /// 正文（文字本身）最宽多少
    public var maxTextWidth: CGFloat
    /// 正文左右至少留多少
    public var horizontalPadding: CGFloat
    /// 正文上下留多少
    public var verticalPadding: CGFloat

    public init(maxTextWidth: CGFloat, horizontalPadding: CGFloat, verticalPadding: CGFloat) {
        self.maxTextWidth = maxTextWidth
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
    }

    /// 编辑器宽 `width` 时，正文左边缘离编辑器左边多远（编辑器上方的标题等内容按它对齐）
    public func textLeading(in width: CGFloat) -> CGFloat {
        max(horizontalPadding, ((width - maxTextWidth) / 2).rounded(.down))
    }
}

/// 基于 TextKit 2 的 SwiftUI 块式编辑器组件（内部托管 `NSScrollView` + `BlockTextView`，
/// 避免被外层 SwiftUI `ScrollView` 强制全量排版，确保 5000 段长文档走视口懒布局）。
public struct NoteEditorView: NSViewRepresentable {
    public let noteID: NoteID
    public let blocks: [Block]
    public let isEditable: Bool
    public let attachmentStore: (any AttachmentStore)?
    public let controller: NoteEditorController?
    public let onConfirmedChange: (NoteID, BlockChangeSet, [Block]) -> Void
    public let onOpenNoteLink: (NoteID) -> Void
    public let onLoadMetrics: ((EditorLoadMetrics) -> Void)?
    /// 正文栏的宽度和留白；nil 表示固定留白
    public let column: NoteEditorColumn?
    /// 正文上面的头部（日期行、标题、标签行），放在文本视图里跟正文一起滚，左右和正文对齐。只在有 `column` 时显示。
    public let header: AnyView?

    public init(
        noteID: NoteID,
        blocks: [Block],
        isEditable: Bool = true,
        attachmentStore: (any AttachmentStore)? = nil,
        controller: NoteEditorController? = nil,
        onConfirmedChange: @escaping (NoteID, BlockChangeSet, [Block]) -> Void,
        onOpenNoteLink: @escaping (NoteID) -> Void = { _ in },
        onLoadMetrics: ((EditorLoadMetrics) -> Void)? = nil,
        column: NoteEditorColumn? = nil,
        header: AnyView? = nil
    ) {
        self.noteID = noteID
        self.blocks = blocks
        self.isEditable = isEditable
        self.attachmentStore = attachmentStore
        self.controller = controller
        self.onConfirmedChange = onConfirmedChange
        self.onOpenNoteLink = onOpenNoteLink
        self.onLoadMetrics = onLoadMetrics
        self.column = column
        self.header = header
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(noteID: noteID)
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NoteColor.contentBackground.nsColor

        let textView = BlockTextView.makeTextKit2View(frame: CGRect(x: 0, y: 0, width: 720, height: 600))
        textView.isEditable = isEditable
        textView.changeEmitDebounce = .milliseconds(300)
        textView.column = column
        scrollView.documentView = textView
        updateHeader(on: textView)

        context.coordinator.textView = textView
        controller?.textView = textView

        wireCallbacks(on: textView, coordinator: context.coordinator)
        context.coordinator.loadInitial(
            blocks: blocks,
            noteID: noteID,
            attachmentStore: attachmentStore
        )
        return scrollView
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = context.coordinator.textView else { return }
        controller?.textView = textView
        wireCallbacks(on: textView, coordinator: context.coordinator)

        if textView.isEditable != isEditable {
            textView.isEditable = isEditable
        }
        textView.column = column
        updateHeader(on: textView)

        if context.coordinator.loadedNoteID != noteID {
            // 切换笔记前先结束旧笔记的输入会话并立即冲刷未落库的防抖编辑
            if textView.window?.firstResponder === textView, textView.hasMarkedText() {
                textView.window?.makeFirstResponder(nil)
            }
            textView.flushPendingConfirmedChange()
            context.coordinator.loadInitial(
                blocks: blocks,
                noteID: noteID,
                attachmentStore: attachmentStore
            )
            return
        }

        // 中文输入法组合态期间绝不覆盖文档内容
        guard !textView.hasMarkedText() else { return }

        context.coordinator.reconcileIncomingBlocks(
            blocks,
            noteID: noteID,
            attachmentStore: attachmentStore
        )
    }

    public static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.cancelPendingMetrics()
        coordinator.textView?.flushPendingConfirmedChange()
    }

    private func updateHeader(on textView: BlockTextView) {
        guard let header else {
            textView.headerView = nil
            return
        }
        let rootView = EditorHeaderHostingView.rootView(for: header) { [weak textView] height in
            guard let textView, let host = textView.headerView as? EditorHeaderHostingView,
                host.reportedHeight != height
            else { return }
            host.reportedHeight = height
            textView.headerHeightDidChange()
        }
        if let host = textView.headerView as? EditorHeaderHostingView {
            host.rootView = rootView
        } else {
            let host = EditorHeaderHostingView(rootView: rootView)
            // 大小由编辑器按正文栏定，不让宿主自己加尺寸约束
            host.sizingOptions = []
            textView.headerView = host
        }
    }

    private func wireCallbacks(on textView: BlockTextView, coordinator: Coordinator) {
        textView.onConfirmedChange = { changedNoteID, changeSet, snapshot in
            coordinator.recordLocalSnapshot(snapshot)
            onConfirmedChange(changedNoteID, changeSet, snapshot)
        }
        textView.onOpenNoteLink = onOpenNoteLink
        textView.onLoadMetrics = nil
        coordinator.onLoadMetrics = onLoadMetrics
    }

    @MainActor
    public final class Coordinator {
        private struct BlockSignature: Equatable {
            let id: BlockID
            let content: BlockContent
            let sortKey: String
            let parentID: BlockID?
        }

        var loadedNoteID: NoteID?
        weak var textView: BlockTextView?
        var onLoadMetrics: ((EditorLoadMetrics) -> Void)?

        /// 最近一次已被仓库确认（初始加载、外部更新或回声追平）的快照签名。
        private var acknowledgedSignature: [BlockSignature] = []
        /// 尚未收到仓库回声的本地已上报快照 FIFO 队列，防止滞后回声覆盖后续本地编辑。
        private var pendingLocalSignatures: [[BlockSignature]] = []
        private var pendingMetricsTask: Task<Void, Never>?

        init(noteID: NoteID) {
            self.loadedNoteID = nil
            _ = noteID
        }

        func loadInitial(blocks: [Block], noteID: NoteID, attachmentStore: (any AttachmentStore)?) {
            loadedNoteID = noteID
            acknowledgedSignature = signature(of: blocks)
            pendingLocalSignatures.removeAll()
            guard let textView else { return }
            let baseMetrics = textView.load(
                blocks: blocks,
                noteID: noteID,
                attachmentStore: attachmentStore,
                performViewportLayout: false
            )
            scheduleDeferredViewportMetrics(baseMetrics: baseMetrics, noteID: noteID)
        }

        func reconcileIncomingBlocks(_ blocks: [Block], noteID: NoteID, attachmentStore: (any AttachmentStore)?) {
            guard let textView else { return }
            let incoming = signature(of: blocks)

            // 1) 与上次已确认快照一致（SwiftUI 重绘或旧状态重复下发）：不重载；仅本地空闲时同步基线
            if incoming == acknowledgedSignature {
                if pendingLocalSignatures.isEmpty && !textView.hasUnflushedChanges {
                    textView.acceptBaseline(blocks)
                }
                return
            }

            // 2) 命中本地已上报的在途快照队列：消费该条及更早的回声并跳过重载，不破坏当前编辑与撤销栈；
            //    仅当队列彻底追平且无防抖中未冲刷编辑时才更新基线。
            if let matchIndex = pendingLocalSignatures.firstIndex(of: incoming) {
                pendingLocalSignatures.removeFirst(matchIndex + 1)
                acknowledgedSignature = incoming
                if pendingLocalSignatures.isEmpty && !textView.hasUnflushedChanges {
                    textView.acceptBaseline(blocks)
                }
                return
            }

            // 3) 仍有未冲刷本地打字（300ms 防抖窗口内）或仍有在途本地快照尚未回声时，不覆盖用户当前编辑
            if textView.hasUnflushedChanges || !pendingLocalSignatures.isEmpty {
                return
            }

            // 4) 本地空闲且收到真正的新外部快照：执行外部更新
            loadExternalUpdate(blocks: blocks, noteID: noteID, attachmentStore: attachmentStore)
        }

        func loadExternalUpdate(blocks: [Block], noteID: NoteID, attachmentStore: (any AttachmentStore)?) {
            guard let textView else { return }
            let savedSelection = textView.selectedRange()
            acknowledgedSignature = signature(of: blocks)
            pendingLocalSignatures.removeAll()
            let baseMetrics = textView.load(
                blocks: blocks,
                noteID: noteID,
                attachmentStore: attachmentStore,
                performViewportLayout: false
            )
            let maxLoc = textView.textStorage?.length ?? 0
            let clampedLoc = min(savedSelection.location, maxLoc)
            let clampedLen = min(savedSelection.length, max(0, maxLoc - clampedLoc))
            textView.setSelectedRange(NSRange(location: clampedLoc, length: clampedLen))
            scheduleDeferredViewportMetrics(baseMetrics: baseMetrics, noteID: noteID)
        }

        /// 在 SwiftUI 本轮布局结束后再触发视口排版与指标上报，避免布局重入警告及更新视图期间修改 @State。
        private func scheduleDeferredViewportMetrics(baseMetrics: EditorLoadMetrics, noteID: NoteID) {
            pendingMetricsTask?.cancel()
            pendingMetricsTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard !Task.isCancelled, let self, self.loadedNoteID == noteID, let textView = self.textView else {
                    return
                }
                let clock = ContinuousClock()
                let layoutStart = clock.now
                let fragments = textView.layoutCurrentViewportAndCountFragments()
                let dur = layoutStart.duration(to: clock.now)
                let layoutMs =
                    (Double(dur.components.seconds) + Double(dur.components.attoseconds) / 1e18) * 1000.0
                let finalMetrics = EditorLoadMetrics(
                    blockCount: baseMetrics.blockCount,
                    buildAttributedStringMs: baseMetrics.buildAttributedStringMs,
                    applyTextStorageMs: baseMetrics.applyTextStorageMs,
                    layoutViewportMs: layoutMs,
                    totalOpenMs: baseMetrics.totalOpenMs + layoutMs,
                    isTextKit2: baseMetrics.isTextKit2,
                    laidOutFragmentCount: fragments
                )
                self.onLoadMetrics?(finalMetrics)
            }
        }

        func cancelPendingMetrics() {
            pendingMetricsTask?.cancel()
            pendingMetricsTask = nil
        }

        func recordLocalSnapshot(_ blocks: [Block]) {
            pendingLocalSignatures.append(signature(of: blocks))
        }

        private func signature(of blocks: [Block]) -> [BlockSignature] {
            blocks.map {
                BlockSignature(id: $0.id, content: $0.content, sortKey: $0.sortKey, parentID: $0.parentID)
            }
        }
    }
}

/// 编辑区头部的宿主：SwiftUI 内容按给定的宽度排，排出来多高报给编辑器（`EditorHeaderSizing`），编辑器把正文往下挪。
@MainActor
final class EditorHeaderHostingView: NSHostingView<AnyView>, EditorHeaderSizing {
    var reportedHeight: CGFloat?

    func editorHeaderHeight(forWidth width: CGFloat) -> CGFloat {
        reportedHeight ?? fittingSize.height
    }

    /// 头部内容：竖直方向按自己需要的高度排、贴着顶上，高度变了通知编辑器。
    static func rootView(for header: AnyView, onHeightChange: @escaping @MainActor (CGFloat) -> Void) -> AnyView {
        AnyView(
            HeaderHeightReader(content: header, onHeightChange: onHeightChange)
        )
    }
}

private struct HeaderHeightReader: View {
    let content: AnyView
    let onHeightChange: @MainActor (CGFloat) -> Void

    var body: some View {
        content
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) {
                $0.size.height
            } action: { height in
                // 排版过程中不改 AppKit 视图的大小，等这一轮排完
                Task { @MainActor in
                    onHeightChange(height.rounded(.up))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
