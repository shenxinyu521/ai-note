import AppKit
import Foundation
import NoteCore
import NoteDesign

/// 加载文档时的分阶段耗时与 TextKit 2 视口懒布局观测指标。
public struct EditorLoadMetrics: Equatable, Sendable {
    public let blockCount: Int
    public let buildAttributedStringMs: Double
    public let applyTextStorageMs: Double
    public let layoutViewportMs: Double
    public let totalOpenMs: Double
    public let isTextKit2: Bool
    public let laidOutFragmentCount: Int

    public init(
        blockCount: Int,
        buildAttributedStringMs: Double,
        applyTextStorageMs: Double,
        layoutViewportMs: Double,
        totalOpenMs: Double,
        isTextKit2: Bool,
        laidOutFragmentCount: Int
    ) {
        self.blockCount = blockCount
        self.buildAttributedStringMs = buildAttributedStringMs
        self.applyTextStorageMs = applyTextStorageMs
        self.layoutViewportMs = layoutViewportMs
        self.totalOpenMs = totalOpenMs
        self.isTextKit2 = isTextKit2
        self.laidOutFragmentCount = laidOutFragmentCount
    }
}

/// 基于 TextKit 2 的单视图块式笔记编辑器核心视图。
///
/// 关键约束：
/// 1. 始终运行在 TextKit 2（`NSTextContentStorage` + `NSTextLayoutManager`），绝不访问 `.layoutManager`。
/// 2. 严格保护中文输入法（拼音/五笔/手写）组合态：凡 `hasMarkedText() == true` 时绝不触发
///    Markdown 快捷转换、拦截回车/退格或覆盖文档内容。
/// 3. 通过 `BlockTextLayoutFragment` 绘制列表圆点、序号、待办勾选框、引用线与分隔线；
///    通过 `NoteImageTextAttachment` + `NoteImageAttachmentViewProvider` 嵌入图片块视图。
@MainActor
public final class BlockTextView: NSTextView {
    public let blockContentStorage: NSTextContentStorage
    public let blockLayoutManager: NSTextLayoutManager
    public let layoutManagerDelegate = NoteEditorLayoutManagerDelegate()
    public let palette: EditorStylePalette

    private let editorUndoManager = UndoManager()

    private var currentNoteID: NoteID = UUID()
    private var baselineBlocks: [Block] = []
    private var preservedMetadata: [BlockID: PreservedBlockMetadata] = [:]
    private var trailingEmptyBlock: TrailingEmptyBlockState?
    private var isProgrammaticMutation = false
    private var attachmentStore: (any AttachmentStore)?
    private var pendingDebounceTask: Task<Void, Never>?
    private var hasPendingUnflushedChange = false

    /// 每次已确认编辑（`!hasMarkedText()`）完成后触发，回报当前笔记的最小变更集和完整块快照。
    public var onConfirmedChange: ((NoteID, BlockChangeSet, [Block]) -> Void)?
    /// 点击双向链接（`ainote://note/...`）时触发。
    public var onOpenNoteLink: ((NoteID) -> Void)?
    /// 加载文档后的性能指标回调。
    public var onLoadMetrics: ((EditorLoadMetrics) -> Void)?
    /// 可选防抖时长：为 `nil` 时每次已确认编辑同步立即上报（便于测试）；在 App 内设为 300ms 以避免 5000 段长文逐键全量差分。
    public var changeEmitDebounce: Duration?

    /// 是否确认运行在 TextKit 2 管线。
    public var isUsingTextKit2: Bool {
        textLayoutManager != nil && textContentStorage != nil
    }

    /// 是否存在尚未超过防抖窗口冲刷上报的本地编辑。
    public var hasUnflushedChanges: Bool {
        hasPendingUnflushedChange
    }

    public override var undoManager: UndoManager? {
        editorUndoManager
    }

    public static func makeTextKit2View(
        frame: CGRect = CGRect(x: 0, y: 0, width: 720, height: 600),
        palette: EditorStylePalette = .shared
    ) -> BlockTextView {
        let contentStorage = NSTextContentStorage()
        let layoutManager = NSTextLayoutManager()
        contentStorage.addTextLayoutManager(layoutManager)

        let container = NSTextContainer(
            size: NSSize(width: max(frame.width - 48, 240), height: CGFloat.greatestFiniteMagnitude)
        )
        container.widthTracksTextView = true
        container.heightTracksTextView = false
        layoutManager.textContainer = container

        return BlockTextView(
            frame: frame,
            textContainer: container,
            contentStorage: contentStorage,
            layoutManager: layoutManager,
            palette: palette
        )
    }

    public init(
        frame frameRect: NSRect,
        textContainer container: NSTextContainer,
        contentStorage: NSTextContentStorage,
        layoutManager: NSTextLayoutManager,
        palette: EditorStylePalette = .shared
    ) {
        self.blockContentStorage = contentStorage
        self.blockLayoutManager = layoutManager
        self.palette = palette
        super.init(frame: frameRect, textContainer: container)

        layoutManager.delegate = layoutManagerDelegate
        layoutManagerDelegate.trailingEmptyBlockProvider = { [weak self] in
            guard let self else { return (.paragraph, 1) }
            if let trailing = self.trailingEmptyBlock {
                return (trailing.kind, trailing.listNumber)
            }
            let kind = EditorBlockKind.decode(self.typingAttributes[.noteBlockKind] as? String)
            let number = (self.typingAttributes[.noteListNumber] as? Int) ?? 1
            return (kind, number)
        }

        configureDefaults(initialHeight: frameRect.height)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("BlockTextView does not support NSCoder")
    }

    /// 正文栏的宽度和留白。nil 表示固定留白（左右 24、上下 18）。
    public var column: NoteEditorColumn? {
        didSet {
            if column != oldValue { applyColumn() }
        }
    }

    override public func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        applyColumn()
    }

    /// 按编辑器现在的宽度算左右留白：正文最宽 `maxTextWidth`，再宽就居中
    private func applyColumn() {
        guard let column else { return }
        let padding = textContainer?.lineFragmentPadding ?? 0
        let inset = NSSize(
            width: max(0, column.textLeading(in: bounds.width) - padding), height: column.verticalPadding)
        if textContainerInset != inset { textContainerInset = inset }
    }

    private func configureDefaults(initialHeight: CGFloat) {
        isRichText = true
        allowsUndo = true
        isEditable = true
        isSelectable = true
        importsGraphics = false
        usesFindBar = true
        drawsBackground = true
        backgroundColor = NoteColor.contentBackground.nsColor
        insertionPointColor = NoteColor.accent.nsColor

        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false

        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        minSize = NSSize(width: 0, height: max(initialHeight, 240))
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textContainerInset = NSSize(width: 24, height: 18)

        typingAttributes = defaultTypingAttributes(for: .paragraph, blockID: UUID())
    }

    // MARK: - 加载与提取文档

    /// 批量加载笔记块到 TextKit 2 存储，并仅触发视口懒布局，返回分阶段性能指标。
    @discardableResult
    public func load(
        blocks: [Block],
        noteID: NoteID,
        attachmentStore: (any AttachmentStore)? = nil,
        resolvedImages: [String: NSImage] = [:],
        performViewportLayout: Bool = true
    ) -> EditorLoadMetrics {
        pendingDebounceTask?.cancel()
        pendingDebounceTask = nil
        hasPendingUnflushedChange = false

        let clock = ContinuousClock()
        let totalStart = clock.now

        self.currentNoteID = noteID
        self.baselineBlocks = blocks
        self.attachmentStore = attachmentStore

        let buildStart = clock.now
        let mapped = NoteEditorDocumentMapper.buildDocument(
            from: blocks,
            palette: palette,
            attachmentStore: attachmentStore,
            resolvedImages: resolvedImages
        )
        let buildMs = Self.milliseconds(since: buildStart, clock: clock)

        self.preservedMetadata = mapped.metadata
        self.trailingEmptyBlock = mapped.trailingEmptyBlock

        let applyStart = clock.now
        isProgrammaticMutation = true
        editorUndoManager.removeAllActions()
        editorUndoManager.disableUndoRegistration()

        blockContentStorage.performEditingTransaction {
            if let storage = self.textStorage {
                storage.setAttributedString(mapped.attributedString)
            } else {
                self.blockContentStorage.attributedString = mapped.attributedString
            }
        }

        if let trailing = mapped.trailingEmptyBlock {
            typingAttributes = defaultTypingAttributes(
                for: trailing.kind,
                blockID: trailing.id,
                listNumber: trailing.listNumber
            )
        } else if let first = blocks.first {
            let kind = EditorBlockKind.from(first.content)
            typingAttributes = defaultTypingAttributes(for: kind, blockID: first.id)
        } else {
            typingAttributes = defaultTypingAttributes(for: .paragraph, blockID: UUID())
        }
        setSelectedRange(NSRange(location: 0, length: 0))

        editorUndoManager.enableUndoRegistration()
        isProgrammaticMutation = false
        let applyMs = Self.milliseconds(since: applyStart, clock: clock)

        let layoutStart = clock.now
        let fragmentCount = performViewportLayout ? layoutCurrentViewportAndCountFragments() : 0
        let layoutMs = Self.milliseconds(since: layoutStart, clock: clock)
        let totalMs = Self.milliseconds(since: totalStart, clock: clock)

        let metrics = EditorLoadMetrics(
            blockCount: blocks.count,
            buildAttributedStringMs: buildMs,
            applyTextStorageMs: applyMs,
            layoutViewportMs: layoutMs,
            totalOpenMs: totalMs,
            isTextKit2: isUsingTextKit2,
            laidOutFragmentCount: fragmentCount
        )
        onLoadMetrics?(metrics)
        return metrics
    }

    /// 显式执行当前视口排版并统计已排版的片段数量（供 `NoteEditorView` 在布局完成后补测）。
    public func layoutCurrentViewportAndCountFragments() -> Int {
        blockLayoutManager.textViewportLayoutController.layoutViewport()
        var fragmentCount = 0
        if let viewportRange = blockLayoutManager.textViewportLayoutController.viewportRange {
            blockLayoutManager.enumerateTextLayoutFragments(
                from: viewportRange.location,
                options: [.ensuresLayout]
            ) { fragment in
                fragmentCount += 1
                return fragment.rangeInElement.endLocation.compare(viewportRange.endLocation) == .orderedAscending
            }
        }
        return fragmentCount
    }

    /// 供性能对比测试使用：强制对整篇文档执行全量布局（用于和视口懒布局做 A/B 实测对比）。
    public func forceFullDocumentLayoutForBenchmark() {
        blockLayoutManager.ensureLayout(for: blockLayoutManager.documentRange)
    }

    /// 提取当前编辑器文档对应的 `[Block]` 及相对基线的最小 `BlockChangeSet`。
    public func currentBlocksAndChangeSet() -> (blocks: [Block], changeSet: BlockChangeSet) {
        let source: NSAttributedString = textStorage ?? blockContentStorage.attributedString ?? NSAttributedString()
        return NoteEditorDocumentMapper.extractBlocksAndChangeSet(
            from: source,
            noteID: currentNoteID,
            baseline: baselineBlocks,
            metadata: preservedMetadata,
            trailingEmptyBlock: trailingEmptyBlock,
            palette: palette
        )
    }

    /// 更新已提交基线（例如在调用 `NoteRepository.apply` 成功后同步）。
    public func acceptBaseline(_ blocks: [Block]) {
        baselineBlocks = blocks
    }

    /// 查询光标所在段落当前的块类型。
    public var currentParagraphKind: EditorBlockKind {
        let loc = selectedRange().location
        return paragraphKind(atUTF16Location: loc)
    }

    // MARK: - 文本变更与 Markdown 快捷输入（严格保护 IME 组合态）

    public override func didChangeText() {
        super.didChangeText()
        handlePostTextChange()
    }

    /// 处理文本变更后的逻辑：组合态下立即跳过；已确认态下尝试识别行首 Markdown 快捷语法并上报变更。
    public func handlePostTextChange() {
        guard !isProgrammaticMutation else { return }
        // 核心底线：中文输入法（拼音/五笔/手写）组合态期间绝不触发快捷转换或篡改文本。
        guard !hasMarkedText() else { return }

        synchronizeTrailingEmptyBlockState()

        if tryApplyMarkdownShortcutAtSelection() {
            renumberOrderedListsIfNeeded()
            scheduleOrEmitConfirmedChange()
            return
        }

        ensureCurrentParagraphBlockIDUnique()
        let caretKind = currentParagraphKind
        if caretKind == .numberedItem {
            renumberOrderedListsIfNeeded()
        }
        scheduleOrEmitConfirmedChange()
    }

    /// 立即冲刷尚未发出的防抖变更（例如切换笔记、失焦或窗口关闭时）。
    public func flushPendingConfirmedChange() {
        pendingDebounceTask?.cancel()
        pendingDebounceTask = nil
        guard hasPendingUnflushedChange, !hasMarkedText() else { return }
        hasPendingUnflushedChange = false
        emitConfirmedChange()
    }

    public override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            flushPendingConfirmedChange()
        }
        return resigned
    }

    // MARK: - 键盘命令（严格保护 IME 组合态）

    public override func insertNewline(_ sender: Any?) {
        guard !hasMarkedText() else {
            super.insertNewline(sender)
            return
        }
        guard isEditable else { return }

        let selection = selectedRange()
        let paraInfo = paragraphInfo(atUTF16Location: selection.location)

        // 空的列表或待办行按回车：退回普通段落，不插入多余空行
        if selection.length == 0,
            paraInfo.kind.isListLike,
            paraInfo.contentRange.length == 0
        {
            applyParagraphKind(.paragraph, atUTF16Location: paraInfo.fullRange.location, registerUndo: true)
            return
        }

        let isAtParagraphEnd = selection.location + selection.length == NSMaxRange(paraInfo.contentRange)
        let nextKind: EditorBlockKind
        if paraInfo.kind.isListLike {
            nextKind =
                switch paraInfo.kind {
                case .todo: .todo(checked: false)
                default: paraInfo.kind
                }
        } else if isAtParagraphEnd {
            nextKind = .paragraph
        } else {
            nextKind = paraInfo.kind
        }

        super.insertNewline(sender)

        guard !hasMarkedText() else { return }
        let newCaret = selectedRange().location
        let newBlockID = UUID()

        isProgrammaticMutation = true
        editorUndoManager.disableUndoRegistration()
        let newPara = paragraphInfo(atUTF16Location: newCaret)
        if newPara.fullRange.length > 0 {
            applyStyleAttributes(kind: nextKind, blockID: newBlockID, to: newPara.fullRange)
        } else {
            trailingEmptyBlock = TrailingEmptyBlockState(id: newBlockID, kind: nextKind)
            invalidateParagraphLayout(aroundUTF16Location: newCaret)
        }
        typingAttributes = defaultTypingAttributes(for: nextKind, blockID: newBlockID)
        editorUndoManager.enableUndoRegistration()
        isProgrammaticMutation = false

        renumberOrderedListsIfNeeded()
        emitConfirmedChange()
    }

    public override func deleteBackward(_ sender: Any?) {
        guard !hasMarkedText() else {
            super.deleteBackward(sender)
            return
        }
        guard isEditable else { return }

        let selection = selectedRange()
        if selection.length == 0 {
            let paraInfo = paragraphInfo(atUTF16Location: selection.location)
            if selection.location == paraInfo.fullRange.location,
                paraInfo.kind.resetsToParagraphOnLeadingBackspace
            {
                applyParagraphKind(.paragraph, atUTF16Location: paraInfo.fullRange.location, registerUndo: true)
                return
            }
        }

        super.deleteBackward(sender)
    }

    // MARK: - 鼠标交互（点击待办勾选框与双向链接）

    public override func mouseDown(with event: NSEvent) {
        let viewPoint = convert(event.locationInWindow, from: nil)
        let containerPoint = CGPoint(
            x: viewPoint.x - textContainerOrigin.x,
            y: viewPoint.y - textContainerOrigin.y
        )
        if handleClick(atContainerPoint: containerPoint) {
            return
        }
        super.mouseDown(with: event)
    }

    /// 处理 TextContainer 坐标下的点击：若命中待办勾选框则切换勾选状态并返回 `true`。
    @discardableResult
    public func handleClick(atContainerPoint point: CGPoint) -> Bool {
        guard isEditable, !hasMarkedText() else { return false }
        guard let fragment = blockLayoutManager.textLayoutFragment(for: point) as? BlockTextLayoutFragment else {
            return false
        }
        guard case .todo = fragment.decoration,
            let hitRect = fragment.checkboxHitRect(),
            hitRect.contains(point)
        else {
            return false
        }

        let utf16Location = blockContentStorage.offset(
            from: blockContentStorage.documentRange.location,
            to: fragment.rangeInElement.location
        )
        return toggleTodo(atUTF16Location: max(0, utf16Location))
    }

    public override func clicked(onLink link: Any, at charIndex: Int) {
        if let url = link as? URL, let noteID = EditorNoteLinkCodec.noteID(from: url) {
            onOpenNoteLink?(noteID)
            return
        }
        super.clicked(onLink: link, at: charIndex)
    }

    // MARK: - 块样式转换、待办切换与图片插入（均接入 NSUndoManager）

    /// 将当前光标所在段落转换为指定块类型（支持撤销/重做）。
    public func setCurrentParagraphKind(_ kind: EditorBlockKind) {
        guard isEditable, !hasMarkedText() else { return }
        applyParagraphKind(kind, atUTF16Location: selectedRange().location, registerUndo: true)
    }

    /// 切换指定 UTF-16 位置所在待办块的勾选状态（支持撤销/重做）。
    @discardableResult
    public func toggleTodo(atUTF16Location location: Int) -> Bool {
        guard isEditable, !hasMarkedText() else { return false }
        let info = paragraphInfo(atUTF16Location: location)
        guard case .todo(let checked) = info.kind else { return false }
        applyParagraphKind(.todo(checked: !checked), atUTF16Location: info.fullRange.location, registerUndo: true)
        return true
    }

    /// 按 `BlockID` 切换待办勾选状态（支持撤销/重做）。
    @discardableResult
    public func toggleTodo(blockID: BlockID) -> Bool {
        guard isEditable, !hasMarkedText() else { return false }
        if let location = paragraphLocation(for: blockID) {
            return toggleTodo(atUTF16Location: location)
        }
        if let trailing = trailingEmptyBlock, trailing.id == blockID, case .todo(let checked) = trailing.kind {
            let endLoc = textStorage?.length ?? 0
            applyParagraphKind(.todo(checked: !checked), atUTF16Location: endLoc, registerUndo: true)
            return true
        }
        return false
    }

    /// 在当前位置后插入图片附件块（使用 `NoteImageTextAttachment` + `NoteImageAttachmentViewProvider`，支持撤销/重做）。
    @discardableResult
    public func insertImageBlock(
        ref: AttachmentRef,
        image: NSImage? = nil,
        width: Double? = 420
    ) -> BlockID? {
        guard isEditable, !hasMarkedText(), let storage = textStorage else { return nil }

        let imageBlockID = UUID()
        let attachment = NoteImageTextAttachment(
            attachmentRef: ref,
            preferredWidth: width,
            resolvedImage: image,
            attachmentStore: attachmentStore
        )

        var imageAttrs = palette.baseAttributes(for: .image)
        imageAttrs[.noteBlockID] = imageBlockID.uuidString

        let insertion = NSMutableAttributedString()
        let caret = min(selectedRange().location, storage.length)
        let currentPara = paragraphInfo(atUTF16Location: caret)
        let insertLocation: Int

        if currentPara.contentRange.length == 0 {
            insertLocation = currentPara.fullRange.location
        } else {
            insertLocation = NSMaxRange(currentPara.contentRange)
            var currentAttrs = palette.baseAttributes(for: currentPara.kind)
            currentAttrs[.noteBlockID] = currentPara.blockID.uuidString
            insertion.append(NSAttributedString(string: "\n", attributes: currentAttrs))
        }

        let attachPart = NSMutableAttributedString(attachment: attachment)
        attachPart.addAttributes(imageAttrs, range: NSRange(location: 0, length: attachPart.length))
        insertion.append(attachPart)

        // 若插入在文档末尾，紧跟一个新段落以便用户继续打字
        let trailingAfterInsert = insertLocation == storage.length
        if trailingAfterInsert {
            insertion.append(NSAttributedString(string: "\n", attributes: imageAttrs))
        }

        let replaceRange = NSRange(location: insertLocation, length: 0)
        let newCaret = insertLocation + insertion.length
        let nextTrailing =
            trailingAfterInsert ? TrailingEmptyBlockState(id: UUID(), kind: .paragraph) : trailingEmptyBlock

        replaceStorageRangeWithUndo(
            range: replaceRange,
            replacement: insertion,
            newSelection: NSRange(location: newCaret, length: 0),
            newTrailingEmpty: nextTrailing,
            actionName: "插入图片"
        )
        return imageBlockID
    }

    // MARK: - Markdown 快捷转换实现

    private func tryApplyMarkdownShortcutAtSelection() -> Bool {
        let selection = selectedRange()
        guard selection.length == 0, let storage = textStorage else { return false }

        let info = paragraphInfo(atUTF16Location: selection.location)
        guard info.kind == .paragraph else { return false }

        let prefixLength = selection.location - info.fullRange.location
        guard prefixLength > 0, prefixLength <= 4 else { return false }
        let prefixRange = NSRange(location: info.fullRange.location, length: prefixLength)
        guard NSMaxRange(prefixRange) <= storage.length else { return false }

        let prefix = (storage.string as NSString).substring(with: prefixRange)
        guard
            let match = MarkdownShortcutRecognizer.match(
                linePrefixBeforeCaret: prefix,
                currentKind: info.kind,
                hasMarkedText: hasMarkedText()
            )
        else {
            return false
        }

        let targetRange = NSRange(location: info.fullRange.location, length: match.prefixUTF16Length)
        let previousBlockID = info.blockID
        let targetKind = match.targetKind
        let deletedPrefixAttr = storage.attributedSubstring(from: targetRange)
        let previousTrailing = trailingEmptyBlock

        // 将“删前缀 + 切换块样式”注册为一次原子撤销/重做操作
        applyMarkdownConversionAtomic(
            prefixRange: targetRange,
            deletedPrefix: deletedPrefixAttr,
            blockID: previousBlockID,
            fromKind: info.kind,
            toKind: targetKind,
            previousTrailing: previousTrailing
        )
        return true
    }

    private func applyMarkdownConversionAtomic(
        prefixRange: NSRange,
        deletedPrefix: NSAttributedString,
        blockID: BlockID,
        fromKind: EditorBlockKind,
        toKind: EditorBlockKind,
        previousTrailing: TrailingEmptyBlockState?
    ) {
        guard let storage = textStorage else { return }

        isProgrammaticMutation = true
        blockContentStorage.performEditingTransaction {
            if NSMaxRange(prefixRange) <= storage.length {
                storage.deleteCharacters(in: prefixRange)
            }
            let updatedPara = self.paragraphInfo(atUTF16Location: prefixRange.location)
            if updatedPara.fullRange.length > 0 {
                self.applyStyleAttributes(kind: toKind, blockID: blockID, to: updatedPara.fullRange)
                self.trailingEmptyBlock =
                    (updatedPara.fullRange.location == storage.length)
                    ? TrailingEmptyBlockState(id: blockID, kind: toKind) : nil
            } else {
                self.trailingEmptyBlock = TrailingEmptyBlockState(id: blockID, kind: toKind)
            }
        }
        setSelectedRange(NSRange(location: prefixRange.location, length: 0))
        typingAttributes = defaultTypingAttributes(for: toKind, blockID: blockID)
        invalidateParagraphLayout(aroundUTF16Location: prefixRange.location)
        isProgrammaticMutation = false

        performDiscreteUndoAction(name: "转换为\(toKind.displayName)") {
            self.editorUndoManager.registerUndo(withTarget: self) { target in
                target.revertMarkdownConversionAtomic(
                    at: prefixRange.location,
                    restoredPrefix: deletedPrefix,
                    blockID: blockID,
                    originalKind: fromKind,
                    convertedKind: toKind,
                    restoredTrailing: previousTrailing
                )
            }
        }
    }

    private func revertMarkdownConversionAtomic(
        at location: Int,
        restoredPrefix: NSAttributedString,
        blockID: BlockID,
        originalKind: EditorBlockKind,
        convertedKind: EditorBlockKind,
        restoredTrailing: TrailingEmptyBlockState?
    ) {
        guard let storage = textStorage else { return }
        let safeLoc = min(location, storage.length)

        isProgrammaticMutation = true
        blockContentStorage.performEditingTransaction {
            storage.insert(restoredPrefix, at: safeLoc)
            let para = self.paragraphInfo(atUTF16Location: safeLoc)
            if para.fullRange.length > 0 {
                self.applyStyleAttributes(kind: originalKind, blockID: blockID, to: para.fullRange)
            }
            self.trailingEmptyBlock = restoredTrailing
        }
        let restoredCaret = safeLoc + restoredPrefix.length
        setSelectedRange(NSRange(location: restoredCaret, length: 0))
        typingAttributes = defaultTypingAttributes(for: originalKind, blockID: blockID)
        invalidateParagraphLayout(aroundUTF16Location: safeLoc)
        isProgrammaticMutation = false

        renumberOrderedListsIfNeeded()
        emitConfirmedChange()

        editorUndoManager.setActionName("转换为\(convertedKind.displayName)")
        editorUndoManager.registerUndo(withTarget: self) { target in
            target.applyMarkdownConversionAtomic(
                prefixRange: NSRange(location: safeLoc, length: restoredPrefix.length),
                deletedPrefix: restoredPrefix,
                blockID: blockID,
                fromKind: originalKind,
                toKind: convertedKind,
                previousTrailing: restoredTrailing
            )
            target.renumberOrderedListsIfNeeded()
            target.emitConfirmedChange()
        }
    }

    // MARK: - 通用 Undo 辅助方法

    /// 将一次独立语义操作（Markdown 转换、待办切换、块样式变更、图片插入）拆成独立的撤销分组。
    /// 严格保持调用前后 `groupingLevel` 不变，避免破坏 `NSUndoManager(groupsByEvent: true)` 的 RunLoop 状态机。
    private func performDiscreteUndoAction(name: String, register: () -> Void) {
        breakUndoCoalescing()
        if editorUndoManager.isUndoing || editorUndoManager.isRedoing {
            editorUndoManager.setActionName(name)
            register()
            return
        }
        if editorUndoManager.groupingLevel > 0 {
            editorUndoManager.endUndoGrouping()
            editorUndoManager.beginUndoGrouping()
            editorUndoManager.setActionName(name)
            register()
        } else {
            let wasGroupingByEvent = editorUndoManager.groupsByEvent
            editorUndoManager.groupsByEvent = false
            editorUndoManager.beginUndoGrouping()
            editorUndoManager.setActionName(name)
            register()
            editorUndoManager.endUndoGrouping()
            editorUndoManager.groupsByEvent = wasGroupingByEvent
        }
        breakUndoCoalescing()
    }

    private func applyParagraphKind(
        _ newKind: EditorBlockKind,
        atUTF16Location location: Int,
        registerUndo: Bool
    ) {
        let info = paragraphInfo(atUTF16Location: location)
        let oldKind = info.kind
        let blockID = info.blockID
        guard oldKind != newKind else { return }

        isProgrammaticMutation = true
        blockContentStorage.performEditingTransaction {
            if info.fullRange.length > 0 {
                self.applyStyleAttributes(kind: newKind, blockID: blockID, to: info.fullRange)
            } else {
                let currentNum = self.trailingEmptyBlock?.listNumber ?? 1
                self.trailingEmptyBlock = TrailingEmptyBlockState(id: blockID, kind: newKind, listNumber: currentNum)
            }
        }

        let caret = selectedRange().location
        let caretPara = paragraphInfo(atUTF16Location: caret)
        if caretPara.fullRange.location == info.fullRange.location {
            typingAttributes = defaultTypingAttributes(for: newKind, blockID: blockID)
        }
        invalidateParagraphLayout(aroundUTF16Location: info.fullRange.location)
        isProgrammaticMutation = false

        if registerUndo {
            performDiscreteUndoAction(name: "更改块样式") {
                self.editorUndoManager.registerUndo(withTarget: self) { target in
                    target.applyParagraphKind(oldKind, atUTF16Location: info.fullRange.location, registerUndo: true)
                }
            }
        }

        renumberOrderedListsIfNeeded()
        emitConfirmedChange()
    }

    private func replaceStorageRangeWithUndo(
        range: NSRange,
        replacement: NSAttributedString,
        newSelection: NSRange,
        newTrailingEmpty: TrailingEmptyBlockState?,
        actionName: String
    ) {
        guard let storage = textStorage else { return }
        let safeRange = NSRange(
            location: min(range.location, storage.length),
            length: min(range.length, max(0, storage.length - min(range.location, storage.length)))
        )
        let previousContent = storage.attributedSubstring(from: safeRange)
        let previousSelection = selectedRange()
        let previousTrailing = trailingEmptyBlock

        isProgrammaticMutation = true
        blockContentStorage.performEditingTransaction {
            storage.replaceCharacters(in: safeRange, with: replacement)
            self.trailingEmptyBlock = newTrailingEmpty
        }
        let clampedSelection = NSRange(
            location: min(newSelection.location, storage.length),
            length: min(newSelection.length, max(0, storage.length - min(newSelection.location, storage.length)))
        )
        setSelectedRange(clampedSelection)
        if let trailing = newTrailingEmpty {
            typingAttributes = defaultTypingAttributes(
                for: trailing.kind,
                blockID: trailing.id,
                listNumber: trailing.listNumber
            )
        }
        invalidateParagraphLayout(aroundUTF16Location: safeRange.location)
        isProgrammaticMutation = false

        let reverseRange = NSRange(location: safeRange.location, length: replacement.length)
        performDiscreteUndoAction(name: actionName) {
            self.editorUndoManager.registerUndo(withTarget: self) { target in
                target.replaceStorageRangeWithUndo(
                    range: reverseRange,
                    replacement: previousContent,
                    newSelection: previousSelection,
                    newTrailingEmpty: previousTrailing,
                    actionName: actionName
                )
            }
        }

        renumberOrderedListsIfNeeded()
        emitConfirmedChange()
    }

    // MARK: - 段落查询、样式应用与编号维护

    private struct ParagraphInfo {
        let fullRange: NSRange
        let contentRange: NSRange
        let blockID: BlockID
        let kind: EditorBlockKind
    }

    private func paragraphInfo(atUTF16Location location: Int) -> ParagraphInfo {
        guard let storage = textStorage else {
            let trailing = trailingEmptyBlock
            return ParagraphInfo(
                fullRange: NSRange(location: 0, length: 0),
                contentRange: NSRange(location: 0, length: 0),
                blockID: trailing?.id ?? UUID(),
                kind: trailing?.kind ?? .paragraph
            )
        }

        let nsString = storage.string as NSString
        let totalLength = nsString.length
        let clamped = min(max(location, 0), totalLength)

        // 空文档或位于末尾 '\n' 之后的空段落
        if totalLength == 0 || (clamped == totalLength && nsString.character(at: totalLength - 1) == 0x0A) {
            let blockID =
                trailingEmptyBlock?.id
                ?? (typingAttributes[.noteBlockID] as? String).flatMap(UUID.init(uuidString:))
                ?? UUID()
            let kind =
                trailingEmptyBlock?.kind
                ?? EditorBlockKind.decode(typingAttributes[.noteBlockKind] as? String)
            let emptyRange = NSRange(location: totalLength, length: 0)
            return ParagraphInfo(fullRange: emptyRange, contentRange: emptyRange, blockID: blockID, kind: kind)
        }

        let probeIndex = clamped == totalLength ? totalLength - 1 : clamped
        let fullRange = nsString.paragraphRange(for: NSRange(location: probeIndex, length: 0))
        var contentLength = fullRange.length
        if contentLength > 0, nsString.character(at: fullRange.location + contentLength - 1) == 0x0A {
            contentLength -= 1
        }
        let contentRange = NSRange(location: fullRange.location, length: contentLength)

        let attrs = storage.attributes(at: fullRange.location, effectiveRange: nil)
        let blockID = (attrs[.noteBlockID] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
        let kind = EditorBlockKind.decode(attrs[.noteBlockKind] as? String)
        return ParagraphInfo(fullRange: fullRange, contentRange: contentRange, blockID: blockID, kind: kind)
    }

    public func paragraphKind(atUTF16Location location: Int) -> EditorBlockKind {
        paragraphInfo(atUTF16Location: location).kind
    }

    private func paragraphLocation(for blockID: BlockID) -> Int? {
        guard let storage = textStorage else { return nil }
        let target = blockID.uuidString
        let nsString = storage.string as NSString
        var cursor = 0
        while cursor < nsString.length {
            let fullRange = nsString.paragraphRange(for: NSRange(location: cursor, length: 0))
            if (storage.attribute(.noteBlockID, at: fullRange.location, effectiveRange: nil) as? String) == target {
                return fullRange.location
            }
            cursor = NSMaxRange(fullRange)
        }
        return nil
    }

    /// 将块级样式属性应用到指定段落范围，同时保留段落内的行内标记（如粗体、斜体、链接）。
    private func applyStyleAttributes(kind: EditorBlockKind, blockID: BlockID, to range: NSRange) {
        guard let storage = textStorage, range.length > 0, NSMaxRange(range) <= storage.length else { return }
        let base = palette.baseAttributes(for: kind)
        let baseFont = palette.baseFont(for: kind)

        storage.addAttribute(.noteBlockID, value: blockID.uuidString, range: range)
        if let paragraphStyle = base[.paragraphStyle] {
            storage.addAttribute(.paragraphStyle, value: paragraphStyle, range: range)
        }
        if let fg = base[.foregroundColor] {
            storage.addAttribute(.foregroundColor, value: fg, range: range)
        }

        // 先基于旧 .noteBlockKind 识别真实行内粗体/斜体，再写入新 .noteBlockKind，避免把标题基础加粗误转成行内 Mark.bold
        storage.enumerateAttributes(in: range, options: []) { attrs, subRange, _ in
            let isInlineCode = (attrs[.noteInlineCode] as? Bool) == true
            if !isInlineCode {
                var marks: Set<Mark> = []
                if let currentFont = attrs[.font] as? NSFont {
                    let oldKind = EditorBlockKind.decode(attrs[.noteBlockKind] as? String)
                    let oldBaseTraits = palette.baseFont(for: oldKind).fontDescriptor.symbolicTraits
                    let traits = currentFont.fontDescriptor.symbolicTraits
                    if traits.contains(.bold) && !oldBaseTraits.contains(.bold) { marks.insert(.bold) }
                    if traits.contains(.italic) && !oldBaseTraits.contains(.italic) { marks.insert(.italic) }
                }
                let updatedFont = palette.inlineFont(base: baseFont, marks: marks)
                storage.addAttribute(.font, value: updatedFont, range: subRange)
            }

            if attrs[.noteLinkTarget] != nil {
                storage.addAttribute(.foregroundColor, value: NoteColor.accent.nsColor, range: subRange)
            }

            let hasInlineStrike = (attrs[.noteInlineStrikethrough] as? Bool) == true
            if case .todo(checked: true) = kind {
                storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: subRange)
                storage.addAttribute(.strikethroughColor, value: NoteColor.secondaryText.nsColor, range: subRange)
            } else if !hasInlineStrike {
                storage.removeAttribute(.strikethroughStyle, range: subRange)
                storage.removeAttribute(.strikethroughColor, range: subRange)
            }

            if attrs[.noteHighlightColor] == nil && !isInlineCode {
                if let bg = base[.backgroundColor] {
                    storage.addAttribute(.backgroundColor, value: bg, range: subRange)
                } else {
                    storage.removeAttribute(.backgroundColor, range: subRange)
                }
            }
        }
        storage.addAttribute(.noteBlockKind, value: kind.encodedValue, range: range)
    }

    private func synchronizeTrailingEmptyBlockState() {
        guard let storage = textStorage else { return }
        let nsString = storage.string as NSString
        if nsString.length == 0 {
            if trailingEmptyBlock == nil {
                let id = (typingAttributes[.noteBlockID] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
                let kind = EditorBlockKind.decode(typingAttributes[.noteBlockKind] as? String)
                trailingEmptyBlock = TrailingEmptyBlockState(id: id, kind: kind)
            }
        } else if nsString.character(at: nsString.length - 1) != 0x0A {
            trailingEmptyBlock = nil
        }
    }

    /// 检查当前段落及其相邻段落是否存在重复 BlockID（常规打字 O(1)，避免 5000 段逐键全扫）。
    private func ensureCurrentParagraphBlockIDUnique() {
        guard let storage = textStorage, storage.length > 0 else { return }
        let nsString = storage.string as NSString
        let caret = min(selectedRange().location, nsString.length)
        let current = paragraphInfo(atUTF16Location: caret)
        guard current.fullRange.length > 0 else { return }

        let currentID = current.blockID.uuidString
        var hasDuplicate = false

        if current.fullRange.location > 0 {
            let prev = paragraphInfo(atUTF16Location: current.fullRange.location - 1)
            if prev.blockID.uuidString == currentID {
                hasDuplicate = true
            }
        }
        if !hasDuplicate, NSMaxRange(current.fullRange) < nsString.length {
            let next = paragraphInfo(atUTF16Location: NSMaxRange(current.fullRange))
            if next.blockID.uuidString == currentID {
                hasDuplicate = true
            }
        }

        guard hasDuplicate else { return }
        isProgrammaticMutation = true
        editorUndoManager.disableUndoRegistration()
        blockContentStorage.performEditingTransaction {
            storage.addAttribute(.noteBlockID, value: UUID().uuidString, range: current.fullRange)
        }
        editorUndoManager.enableUndoRegistration()
        isProgrammaticMutation = false
    }

    /// 动态刷新连续有序列表的 `.noteListNumber` 属性，只更新数值变化的段落，不污染撤销栈。
    public func renumberOrderedListsIfNeeded() {
        guard let storage = textStorage else { return }
        let nsString = storage.string as NSString
        var cursor = 0
        var run = 0
        var updates: [(NSRange, Int)] = []

        while cursor < nsString.length {
            let fullRange = nsString.paragraphRange(for: NSRange(location: cursor, length: 0))
            let kind = EditorBlockKind.decode(
                storage.attribute(.noteBlockKind, at: fullRange.location, effectiveRange: nil) as? String
            )
            if kind == .numberedItem {
                run += 1
                let currentNum = storage.attribute(.noteListNumber, at: fullRange.location, effectiveRange: nil) as? Int
                if currentNum != run {
                    updates.append((fullRange, run))
                }
            } else {
                run = 0
            }
            cursor = NSMaxRange(fullRange)
        }

        if var trailing = trailingEmptyBlock, trailing.kind == .numberedItem {
            let expected = run + 1
            if trailing.listNumber != expected {
                trailing.listNumber = expected
                trailingEmptyBlock = trailing
                typingAttributes[.noteListNumber] = expected
                invalidateParagraphLayout(aroundUTF16Location: nsString.length)
            }
        }

        guard !updates.isEmpty else { return }
        isProgrammaticMutation = true
        editorUndoManager.disableUndoRegistration()
        blockContentStorage.performEditingTransaction {
            for (range, number) in updates {
                storage.addAttribute(.noteListNumber, value: number, range: range)
            }
        }
        for (range, _) in updates {
            invalidateParagraphLayout(aroundUTF16Location: range.location)
        }
        editorUndoManager.enableUndoRegistration()
        isProgrammaticMutation = false
    }

    private func invalidateParagraphLayout(aroundUTF16Location utf16Location: Int) {
        let docStart = blockContentStorage.documentRange.location
        let docEnd = blockContentStorage.documentRange.endLocation
        let length = textStorage?.length ?? 0
        let clamped = min(max(utf16Location, 0), length)
        if let start = blockContentStorage.location(docStart, offsetBy: clamped) {
            let end = blockContentStorage.location(start, offsetBy: 1) ?? docEnd
            if let range = NSTextRange(location: start, end: end) {
                blockLayoutManager.invalidateLayout(for: range)
            } else {
                blockLayoutManager.invalidateLayout(for: blockLayoutManager.documentRange)
            }
        } else {
            blockLayoutManager.invalidateLayout(for: blockLayoutManager.documentRange)
        }
        needsDisplay = true
    }

    private func defaultTypingAttributes(
        for kind: EditorBlockKind,
        blockID: BlockID,
        listNumber: Int = 1
    ) -> [NSAttributedString.Key: Any] {
        var attrs = palette.baseAttributes(for: kind)
        attrs[.noteBlockID] = blockID.uuidString
        if kind == .numberedItem {
            attrs[.noteListNumber] = listNumber
        }
        return attrs
    }

    private func scheduleOrEmitConfirmedChange() {
        guard let debounce = changeEmitDebounce else {
            emitConfirmedChange()
            return
        }
        hasPendingUnflushedChange = true
        pendingDebounceTask?.cancel()
        let targetNoteID = currentNoteID
        pendingDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled, let self, self.currentNoteID == targetNoteID else { return }
            guard !self.hasMarkedText() else { return }
            self.hasPendingUnflushedChange = false
            self.emitConfirmedChange()
        }
    }

    private func emitConfirmedChange() {
        let (blocks, changeSet) = currentBlocksAndChangeSet()
        guard !changeSet.isEmpty else { return }
        onConfirmedChange?(currentNoteID, changeSet, blocks)
    }

    private static func milliseconds(since start: ContinuousClock.Instant, clock: ContinuousClock) -> Double {
        let duration = start.duration(to: clock.now)
        let seconds = Double(duration.components.seconds)
        let attoseconds = Double(duration.components.attoseconds)
        return (seconds + attoseconds / 1_000_000_000_000_000_000.0) * 1000.0
    }
}
