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

    public init(
        noteID: NoteID,
        blocks: [Block],
        isEditable: Bool = true,
        attachmentStore: (any AttachmentStore)? = nil,
        controller: NoteEditorController? = nil,
        onConfirmedChange: @escaping (NoteID, BlockChangeSet, [Block]) -> Void,
        onOpenNoteLink: @escaping (NoteID) -> Void = { _ in },
        onLoadMetrics: ((EditorLoadMetrics) -> Void)? = nil
    ) {
        self.noteID = noteID
        self.blocks = blocks
        self.isEditable = isEditable
        self.attachmentStore = attachmentStore
        self.controller = controller
        self.onConfirmedChange = onConfirmedChange
        self.onOpenNoteLink = onOpenNoteLink
        self.onLoadMetrics = onLoadMetrics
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
        scrollView.backgroundColor = .textBackgroundColor

        let textView = BlockTextView.makeTextKit2View(frame: CGRect(x: 0, y: 0, width: 720, height: 600))
        textView.isEditable = isEditable
        textView.changeEmitDebounce = .milliseconds(300)
        scrollView.documentView = textView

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

        // 若外部推送的块与编辑器刚刚上报的快照一致，直接跳过重载以保留光标、滚动与撤销栈
        if context.coordinator.matchesLastSnapshot(blocks) {
            textView.acceptBaseline(blocks)
            return
        }

        context.coordinator.loadExternalUpdate(
            blocks: blocks,
            noteID: noteID,
            attachmentStore: attachmentStore
        )
    }

    public static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.cancelPendingMetrics()
        coordinator.textView?.flushPendingConfirmedChange()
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
        var loadedNoteID: NoteID?
        weak var textView: BlockTextView?
        var onLoadMetrics: ((EditorLoadMetrics) -> Void)?
        private var lastSyncedSignature: [(BlockID, BlockContent, String, BlockID?)] = []
        private var pendingMetricsTask: Task<Void, Never>?

        init(noteID: NoteID) {
            self.loadedNoteID = nil
            _ = noteID
        }

        func loadInitial(blocks: [Block], noteID: NoteID, attachmentStore: (any AttachmentStore)?) {
            loadedNoteID = noteID
            lastSyncedSignature = signature(of: blocks)
            guard let textView else { return }
            let baseMetrics = textView.load(
                blocks: blocks,
                noteID: noteID,
                attachmentStore: attachmentStore,
                performViewportLayout: false
            )
            scheduleDeferredViewportMetrics(baseMetrics: baseMetrics, noteID: noteID)
        }

        func loadExternalUpdate(blocks: [Block], noteID: NoteID, attachmentStore: (any AttachmentStore)?) {
            guard let textView else { return }
            let savedSelection = textView.selectedRange()
            lastSyncedSignature = signature(of: blocks)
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
            lastSyncedSignature = signature(of: blocks)
        }

        func matchesLastSnapshot(_ blocks: [Block]) -> Bool {
            let incoming = signature(of: blocks)
            guard incoming.count == lastSyncedSignature.count else { return false }
            for (lhs, rhs) in zip(incoming, lastSyncedSignature) {
                if lhs.0 != rhs.0 || lhs.1 != rhs.1 || lhs.2 != rhs.2 || lhs.3 != rhs.3 {
                    return false
                }
            }
            return true
        }

        private func signature(of blocks: [Block]) -> [(BlockID, BlockContent, String, BlockID?)] {
            blocks.map { ($0.id, $0.content, $0.sortKey, $0.parentID) }
        }
    }
}
