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

/// 编辑区头部（`BlockTextView.headerView`）告诉编辑器自己在某个宽度下有多高；不实现时按 `fittingSize` 算。
@MainActor
public protocol EditorHeaderSizing: AnyObject {
    func editorHeaderHeight(forWidth width: CGFloat) -> CGFloat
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

    let editorUndoManager = UndoManager()

    private var currentNoteID: NoteID = UUID()
    private var baselineBlocks: [Block] = []
    private var preservedMetadata: [BlockID: PreservedBlockMetadata] = [:]
    var trailingEmptyBlock: TrailingEmptyBlockState?
    var isProgrammaticMutation = false
    private var attachmentStore: (any AttachmentStore)?
    private var pendingDebounceTask: Task<Void, Never>?
    private var hasPendingUnflushedChange = false
    /// 这次文字改动有没有加减换行（段落变了，要重新整理列表的级别和序号）
    private var editChangesParagraphs = false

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

    /// 菜单栏的“撤销”“重做”（⌘Z / ⇧⌘Z）沿响应链找 `undo:`、`redo:`。没人接的话会落到窗口自己的撤销管理器，
    /// 那里没有正文的记录（正文用自己的 `editorUndoManager`），菜单项一直是灰的。正文有焦点时由这里接住。
    @objc public func undo(_ sender: Any?) {
        guard !hasMarkedText() else { return }
        editorUndoManager.undo()
    }

    @objc public func redo(_ sender: Any?) {
        guard !hasMarkedText() else { return }
        editorUndoManager.redo()
    }

    public override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)):
            (item as? NSMenuItem)?.title = editorUndoManager.undoMenuItemTitle
            return !hasMarkedText() && editorUndoManager.canUndo
        case #selector(redo(_:)):
            (item as? NSMenuItem)?.title = editorUndoManager.redoMenuItemTitle
            return !hasMarkedText() && editorUndoManager.canRedo
        default:
            return super.validateUserInterfaceItem(item)
        }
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
            guard let self else { return (.paragraph, 1, 0) }
            if let trailing = self.trailingEmptyBlock {
                let style =
                    self.palette.baseAttributes(for: trailing.kind, level: trailing.displayLevel)[.paragraphStyle]
                    as? NSParagraphStyle
                return (trailing.kind, trailing.listNumber, style?.firstLineHeadIndent ?? 0)
            }
            let kind = EditorBlockKind.decode(self.typingAttributes[.noteBlockKind] as? String)
            let number = (self.typingAttributes[.noteListNumber] as? Int) ?? 1
            let style = self.typingAttributes[.paragraphStyle] as? NSParagraphStyle
            return (kind, number, style?.firstLineHeadIndent ?? 0)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrollerStyleDidChange),
            name: NSScroller.preferredScrollerStyleDidChangeNotification,
            object: nil)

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

    /// 正文上面的头部（日期行、标题、标签行）。放在文本视图里面，跟正文一起滚；正文从头部下面开始。
    public var headerView: NSView? {
        didSet {
            guard headerView !== oldValue else { return }
            oldValue?.removeFromSuperview()
            if let headerView { addSubview(headerView) }
            applyColumn()
        }
    }

    /// 头部的高度变了（标签行出现、标题换行）时调用，重新排正文的位置。
    public func headerHeightDidChange() {
        applyColumn()
    }

    override public func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        applyColumn()
    }

    override public func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        applyColumn()
    }

    @objc private func scrollerStyleDidChange() {
        applyColumn()
    }

    /// 正文和头部的左边：按整个编辑区（滚动视图，含滚动条）的宽度算，和编辑区头部的算法一样。
    /// 不按文本视图自己的宽度算：滚动条设成“始终显示”时文本视图窄一条滚动条，正文会和头部差半条滚动条，
    /// 滚动条出现、消失时还会左右跳。正文宽度固定成版心宽，不跟着文本视图变（不然滚动条一出现就重新折行）。
    private func applyColumn() {
        guard let column, let container = textContainer else { return }
        let padding = container.lineFragmentPadding
        let outerWidth = enclosingScrollView?.frame.width ?? bounds.width
        let leading = column.textLeading(in: outerWidth)
        let textWidth = max(0, min(column.maxTextWidth, outerWidth - 2 * leading))

        if container.widthTracksTextView { container.widthTracksTextView = false }
        let containerSize = NSSize(width: textWidth + 2 * padding, height: CGFloat.greatestFiniteMagnitude)
        if container.size != containerSize { container.size = containerSize }

        var top = column.verticalPadding
        if let headerView {
            let height =
                (headerView as? EditorHeaderSizing)?.editorHeaderHeight(forWidth: textWidth)
                ?? headerView.fittingSize.height
            let frame = NSRect(x: leading, y: 0, width: textWidth, height: height).integral
            if headerView.frame != frame { headerView.frame = frame }
            top += height
        }
        let originChanged = headerTopInset != top
        if originChanged {
            headerTopInset = top
            invalidateTextContainerOrigin()
        }
        // 上下留白一样多（NSTextView 只有一个上下留白）；正文的起点另外往下挪到头部下面（`textContainerOrigin`）
        let inset = NSSize(width: max(0, leading - padding), height: (top + column.verticalPadding) / 2)
        if textContainerInset != inset { textContainerInset = inset }
        if originChanged {
            // 头部高度常常在正文排好以后才报上来（SwiftUI 异步排版）。原点变了 TextKit 2 不一定重排看得见的部分，
            // 已经排好的片段会留在旧位置、和头部叠在一起（实机偶发），这里主动重排一次
            textLayoutManager?.textViewportLayoutController.layoutViewport()
            needsDisplay = true
        }
    }

    /// 正文离文本视图顶上多远：头部高度加上下留白
    private var headerTopInset: CGFloat = 0

    override public var textContainerOrigin: NSPoint {
        let origin = super.textContainerOrigin
        guard column != nil else { return origin }
        return NSPoint(x: origin.x, y: headerTopInset)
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
        // 编辑器的选中色、插入点、链接（docs/04 第 3.2 节）。网址的颜色和下划线、笔记链接的颜色
        // 由各自的属性给（笔记链接不带下划线），这里只管鼠标指针。
        insertionPointColor = NoteColor.accent.nsColor
        selectedTextAttributes = [.backgroundColor: NoteColor.textSelection.nsColor]
        linkTextAttributes = [.cursor: NSCursor.pointingHand]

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
                listNumber: trailing.listNumber,
                level: trailing.level
            )
        } else if mapped.attributedString.length > 0 {
            var attrs = mapped.attributedString.attributes(at: 0, effectiveRange: nil)
            attrs[.attachment] = nil
            typingAttributes = attrs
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

    public override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        guard super.shouldChangeText(in: affectedCharRange, replacementString: replacementString) else { return false }
        return noteChange(in: affectedCharRange, replacementString: replacementString)
    }

    public override func shouldChangeText(inRanges affectedRanges: [NSValue], replacementStrings: [String]?) -> Bool {
        guard super.shouldChangeText(inRanges: affectedRanges, replacementStrings: replacementStrings) else {
            return false
        }
        for (index, value) in affectedRanges.enumerated() {
            let replacement = replacementStrings.flatMap { index < $0.count ? $0[index] : nil }
            guard noteChange(in: value.rangeValue, replacementString: replacement) else { return false }
        }
        return true
    }

    /// 记下这次改动有没有加减换行（段落变了，`handlePostTextChange` 要重新整理块 ID、列表级别和序号）；
    /// 挡住往分隔线、图片这类没有文字的块里插字（存的时候这些块只认自己的内容，插进去的字会丢）。
    private func noteChange(in range: NSRange, replacementString: String?) -> Bool {
        guard !isProgrammaticMutation, let storage = textStorage else { return true }
        let string = storage.string as NSString
        let safeRange = NSIntersectionRange(range, NSRange(location: 0, length: string.length))
        if let replacementString, !replacementString.isEmpty, range.length == 0,
            !editorUndoManager.isUndoing, !editorUndoManager.isRedoing
        {
            let info = paragraphInfo(atUTF16Location: range.location)
            if info.fullRange.length > 0, !info.kind.isTextEditable {
                return false
            }
        }
        if replacementString?.contains("\n") == true
            || (safeRange.length > 0
                && string.range(of: "\n", options: .literal, range: safeRange).location != NSNotFound)
        {
            editChangesParagraphs = true
        }
        return true
    }

    public override func didChangeText() {
        super.didChangeText()
        handlePostTextChange()
    }

    /// 处理文本变更后的逻辑：组合态下立即跳过；已确认态下尝试识别行首 Markdown 快捷语法并上报变更。
    public func handlePostTextChange() {
        guard !isProgrammaticMutation else { return }
        // 核心底线：中文输入法（拼音/五笔/手写）组合态期间绝不触发快捷转换或篡改文本。
        guard !hasMarkedText() else { return }

        let paragraphsChanged = editChangesParagraphs
        editChangesParagraphs = false
        synchronizeTrailingEmptyBlockState()

        if tryApplyMarkdownShortcutAtSelection() {
            normalizeDocumentStructure()
            scheduleOrEmitConfirmedChange()
            return
        }

        ensureCurrentParagraphBlockIDUnique()
        if paragraphsChanged {
            normalizeDocumentStructure()
        }
        refreshItalicCJKSlantAroundSelection()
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
            EditorFocus.shared.refreshSoon()
        }
        return resigned
    }

    public override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { EditorFocus.shared.refreshSoon() }
        return accepted
    }

    // MARK: - 光标和输入

    /// 光标停在段落开头时，接着打的字跟这一段（系统默认取光标前一个字符，也就是上一段的换行）。
    public override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool
    ) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        guard !stillSelectingFlag, !isProgrammaticMutation, !hasMarkedText(), ranges.count == 1,
            ranges[0].rangeValue.length == 0
        else { return }
        let caret = ranges[0].rangeValue.location
        let info = paragraphInfo(atUTF16Location: caret)
        if caret == info.fullRange.location {
            refreshTypingAttributes()
        }
    }

    public override func insertText(_ string: Any, replacementRange: NSRange) {
        if !hasMarkedText(), isEditable, replacementRange.location == NSNotFound {
            moveCaretOutOfNonTextBlockIfNeeded()
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    public override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if !hasMarkedText(), isEditable, replacementRange.location == NSNotFound {
            moveCaretOutOfNonTextBlockIfNeeded()
        }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    /// 光标在分隔线、图片这类没有文字的块上时打字：先在它后面新起一段，字打在新的一段里。
    private func moveCaretOutOfNonTextBlockIfNeeded() {
        let selection = selectedRange()
        guard selection.length == 0 else { return }
        let info = paragraphInfo(atUTF16Location: selection.location)
        guard info.fullRange.length > 0, !info.kind.isTextEditable else { return }
        insertEmptyParagraph(after: info)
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

        if selection.length == 0 {
            // 单独一行的 --- 按回车：变成分隔线（docs/04 第 9 节）
            if paraInfo.kind == .paragraph, selection.location == NSMaxRange(paraInfo.contentRange),
                let storage = textStorage,
                (storage.string as NSString).substring(with: paraInfo.contentRange) == "---"
            {
                convertToDivider(paraInfo)
                return
            }
            // 光标在分隔线、图片这类没有文字的块上：在它后面新起一段
            if paraInfo.fullRange.length > 0, !paraInfo.kind.isTextEditable {
                insertEmptyParagraph(after: paraInfo)
                return
            }
            // 空的列表或待办行按回车：缩进的先往外退一级，顶格的退回普通段落，不插入多余空行
            if paraInfo.kind.isListLike, paraInfo.contentRange.length == 0 {
                let level = effectiveLevel(of: paraInfo)
                if level > 0 {
                    applyParagraphKind(
                        paraInfo.kind, level: level - 1, atUTF16Location: paraInfo.fullRange.location,
                        registerUndo: true, actionName: "减少缩进")
                } else {
                    applyParagraphKind(.paragraph, atUTF16Location: paraInfo.fullRange.location, registerUndo: true)
                }
                return
            }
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
        let nextLevel = nextKind.isListLike ? effectiveLevel(of: paraInfo) : 0

        // 换行本身由系统插入（进撤销栈）；新段落的样式下面自己套，不走 handlePostTextChange
        isProgrammaticMutation = true
        super.insertNewline(sender)
        isProgrammaticMutation = false

        guard !hasMarkedText() else { return }
        let newCaret = selectedRange().location
        let newBlockID = UUID()

        isProgrammaticMutation = true
        editorUndoManager.disableUndoRegistration()
        let newPara = paragraphInfo(atUTF16Location: newCaret)
        if newPara.fullRange.length > 0 {
            blockContentStorage.performEditingTransaction {
                self.applyStyleAttributes(kind: nextKind, blockID: newBlockID, level: nextLevel, to: newPara.fullRange)
            }
        } else {
            trailingEmptyBlock = TrailingEmptyBlockState(id: newBlockID, kind: nextKind, level: nextLevel)
            invalidateParagraphLayout(aroundUTF16Location: newCaret)
        }
        typingAttributes = defaultTypingAttributes(for: nextKind, blockID: newBlockID, level: nextLevel)
        editorUndoManager.enableUndoRegistration()
        isProgrammaticMutation = false

        normalizeDocumentStructure()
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
            if selection.location == paraInfo.fullRange.location {
                if paraInfo.kind.resetsToParagraphOnLeadingBackspace {
                    applyParagraphKind(.paragraph, atUTF16Location: paraInfo.fullRange.location, registerUndo: true)
                    return
                }
                // 上一块是分隔线：删掉分隔线；是图片这类块：先选中它（不把这一段的字并进去，并进去存的时候会丢）
                if paraInfo.fullRange.location > 0 {
                    let previous = paragraphInfo(atUTF16Location: paraInfo.fullRange.location - 1)
                    if previous.kind == .divider {
                        removeParagraph(previous, actionName: "删除分隔线")
                        return
                    }
                    if !previous.kind.isTextEditable {
                        setSelectedRange(previous.contentRange)
                        return
                    }
                }
            }
        }

        super.deleteBackward(sender)
    }

    public override func deleteForward(_ sender: Any?) {
        guard !hasMarkedText(), isEditable, let storage = textStorage else {
            super.deleteForward(sender)
            return
        }
        let selection = selectedRange()
        if selection.length == 0 {
            let paraInfo = paragraphInfo(atUTF16Location: selection.location)
            if selection.location == NSMaxRange(paraInfo.contentRange), NSMaxRange(paraInfo.fullRange) < storage.length,
                paraInfo.kind.isTextEditable
            {
                let next = paragraphInfo(atUTF16Location: NSMaxRange(paraInfo.fullRange))
                if next.kind == .divider {
                    removeParagraph(next, actionName: "删除分隔线")
                    return
                }
                if !next.kind.isTextEditable, next.fullRange.length > 0 {
                    setSelectedRange(next.contentRange)
                    return
                }
            }
        }
        super.deleteForward(sender)
    }

    /// 列表和待办里 ⇥ / ⇧⇥ 增加、减少缩进（docs/04 第 6 节）；别处是系统的制表符。
    public override func insertTab(_ sender: Any?) {
        guard !hasMarkedText(), isEditable, paragraphsInSelection().contains(where: { $0.kind.isListLike }) else {
            super.insertTab(sender)
            return
        }
        changeIndent(by: 1)
    }

    public override func insertBacktab(_ sender: Any?) {
        guard !hasMarkedText(), isEditable, paragraphsInSelection().contains(where: { $0.kind.isListLike }) else {
            super.insertBacktab(sender)
            return
        }
        changeIndent(by: -1)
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
        if case .todo = fragment.decoration, let hitRect = fragment.checkboxHitRect(), hitRect.contains(point) {
            let utf16Location = blockContentStorage.offset(
                from: blockContentStorage.documentRange.location,
                to: fragment.rangeInElement.location
            )
            return toggleTodo(atUTF16Location: max(0, utf16Location))
        }
        if case .todo = fragment.trailingDecoration, let hitRect = fragment.checkboxHitRect(trailing: true),
            hitRect.contains(point), let trailing = trailingEmptyBlock
        {
            return toggleTodo(blockID: trailing.id)
        }
        return false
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
            // 新插的换行跟当前段落（块 ID、类型、缩进都一样）
            var currentAttrs = storage.attributes(at: insertLocation - 1, effectiveRange: nil)
            currentAttrs[.attachment] = nil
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

    // MARK: - 分隔线

    /// 把一段（内容是 `---` 或空的）变成分隔线，后面新起一段空的正文，光标放过去。块 ID 留给分隔线。
    func convertToDivider(_ info: ParagraphInfo) {
        guard let storage = textStorage else { return }
        // 刚打的 --- 要被换掉：先让输入法丢掉它记着的这几个字，不然有的输入法（微信输入法）换完以后会把最后一个 - 再补进来
        inputContext?.discardMarkedText()
        var dividerAttrs = palette.baseAttributes(for: .divider)
        dividerAttrs[.noteBlockID] = info.blockID.uuidString
        let newParagraphID = UUID()

        let replacement = NSMutableAttributedString(
            string: NoteEditorDocumentMapper.dividerPlaceholder + "\n", attributes: dividerAttrs)
        let hasNewline = NSMaxRange(info.fullRange) > NSMaxRange(info.contentRange)
        var newTrailing = trailingEmptyBlock
        if hasNewline {
            var paragraphAttrs = palette.baseAttributes(for: .paragraph)
            paragraphAttrs[.noteBlockID] = newParagraphID.uuidString
            replacement.append(NSAttributedString(string: "\n", attributes: paragraphAttrs))
        } else {
            // 分隔线是最后一块：新的一段是文档末尾的空段落
            newTrailing = TrailingEmptyBlockState(id: newParagraphID, kind: .paragraph)
        }
        let caret = info.fullRange.location + 2
        replaceStorageRangeWithUndo(
            range: info.fullRange.length > 0 ? info.fullRange : NSRange(location: storage.length, length: 0),
            replacement: replacement,
            newSelection: NSRange(location: caret, length: 0),
            newTrailingEmpty: newTrailing,
            actionName: "插入分隔线"
        )
    }

    /// 在这一块后面插一段空的正文，光标放过去。
    func insertEmptyParagraph(after info: ParagraphInfo) {
        guard let storage = textStorage else { return }
        let newParagraphID = UUID()
        var paragraphAttrs = palette.baseAttributes(for: .paragraph)
        paragraphAttrs[.noteBlockID] = newParagraphID.uuidString
        let hasNewline = NSMaxRange(info.fullRange) > NSMaxRange(info.contentRange)
        if hasNewline {
            replaceStorageRangeWithUndo(
                range: NSRange(location: NSMaxRange(info.fullRange), length: 0),
                replacement: NSAttributedString(string: "\n", attributes: paragraphAttrs),
                newSelection: NSRange(location: NSMaxRange(info.fullRange), length: 0),
                newTrailingEmpty: trailingEmptyBlock,
                actionName: "新起一段"
            )
        } else {
            var attrs = storage.attributes(at: max(0, NSMaxRange(info.contentRange) - 1), effectiveRange: nil)
            attrs[.attachment] = nil
            replaceStorageRangeWithUndo(
                range: NSRange(location: storage.length, length: 0),
                replacement: NSAttributedString(string: "\n", attributes: attrs),
                newSelection: NSRange(location: storage.length + 1, length: 0),
                newTrailingEmpty: TrailingEmptyBlockState(id: newParagraphID, kind: .paragraph),
                actionName: "新起一段"
            )
        }
    }

    /// 整段删掉（连同它的换行）。
    private func removeParagraph(_ info: ParagraphInfo, actionName: String) {
        guard info.fullRange.length > 0 else { return }
        replaceStorageRangeWithUndo(
            range: info.fullRange,
            replacement: NSAttributedString(),
            newSelection: NSRange(location: info.fullRange.location, length: 0),
            newTrailingEmpty: trailingEmptyBlock,
            actionName: actionName
        )
    }

    // MARK: - Markdown 快捷转换实现

    private func tryApplyMarkdownShortcutAtSelection() -> Bool {
        let selection = selectedRange()
        guard selection.length == 0, let storage = textStorage else { return false }

        let info = paragraphInfo(atUTF16Location: selection.location)
        guard info.kind == .paragraph else { return false }

        let prefixLength = selection.location - info.fullRange.location
        guard prefixLength > 0, prefixLength <= MarkdownShortcutRecognizer.maxPrefixLength else { return false }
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
                self.trailingEmptyBlock = previousTrailing
            } else {
                // 文档末尾的空段落（或空文档）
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

        normalizeDocumentStructure()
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
            target.normalizeDocumentStructure()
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

    /// 改一段的块类型（和列表级别）。`level` 为 nil 时：列表换列表保留级别，别的回到顶格。
    private func applyParagraphKind(
        _ newKind: EditorBlockKind,
        level: Int? = nil,
        atUTF16Location location: Int,
        registerUndo: Bool,
        actionName: String = "更改块样式"
    ) {
        let info = paragraphInfo(atUTF16Location: location)
        let oldKind = info.kind
        let oldLevel = info.level
        let newLevel = newKind.isListLike ? max(0, level ?? (oldKind.isListLike ? oldLevel : 0)) : 0
        let blockID = info.blockID
        guard oldKind != newKind || oldLevel != newLevel else { return }

        isProgrammaticMutation = true
        blockContentStorage.performEditingTransaction {
            if info.fullRange.length > 0 {
                self.applyStyleAttributes(kind: newKind, blockID: blockID, level: newLevel, to: info.fullRange)
            } else {
                let currentNum = self.trailingEmptyBlock?.listNumber ?? 1
                self.trailingEmptyBlock = TrailingEmptyBlockState(
                    id: blockID, kind: newKind, listNumber: currentNum, level: newLevel)
            }
        }

        let caretPara = paragraphInfo(atUTF16Location: selectedRange().location)
        if caretPara.fullRange.location == info.fullRange.location {
            refreshTypingAttributes()
        }
        invalidateParagraphLayout(aroundUTF16Location: info.fullRange.location)
        isProgrammaticMutation = false

        if registerUndo {
            performDiscreteUndoAction(name: actionName) {
                self.editorUndoManager.registerUndo(withTarget: self) { target in
                    target.applyParagraphKind(
                        oldKind, level: oldLevel, atUTF16Location: info.fullRange.location, registerUndo: true,
                        actionName: actionName)
                }
            }
        }

        normalizeDocumentStructure()
        emitConfirmedChange()
    }

    /// 把一段范围换成新的内容（或者同样的字、新的属性），整体进撤销栈：撤销时换回原来的内容、选区和末尾空段落。
    func replaceStorageRangeWithUndo(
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
        refreshTypingAttributes()
        invalidateParagraphLayout(aroundUTF16Location: safeRange.location)
        if newTrailingEmpty != previousTrailing {
            invalidateParagraphLayout(aroundUTF16Location: storage.length)
        }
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

        normalizeDocumentStructure()
        emitConfirmedChange()
    }

    // MARK: - 段落查询、样式应用与编号维护

    struct ParagraphInfo {
        let fullRange: NSRange
        let contentRange: NSRange
        let blockID: BlockID
        let kind: EditorBlockKind
        /// 列表缩进级别（用户设的；实际显示的级别见 `effectiveLevel(of:)`）
        let level: Int
    }

    func paragraphInfo(atUTF16Location location: Int) -> ParagraphInfo {
        guard let storage = textStorage else {
            let trailing = trailingEmptyBlock
            return ParagraphInfo(
                fullRange: NSRange(location: 0, length: 0),
                contentRange: NSRange(location: 0, length: 0),
                blockID: trailing?.id ?? UUID(),
                kind: trailing?.kind ?? .paragraph,
                level: trailing?.level ?? 0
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
            let level = trailingEmptyBlock?.level ?? (typingAttributes[.noteIndentLevel] as? Int) ?? 0
            let emptyRange = NSRange(location: totalLength, length: 0)
            return ParagraphInfo(
                fullRange: emptyRange, contentRange: emptyRange, blockID: blockID, kind: kind,
                level: kind.isListLike ? level : 0)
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
        let level = kind.isListLike ? ((attrs[.noteIndentLevel] as? Int) ?? 0) : 0
        return ParagraphInfo(
            fullRange: fullRange, contentRange: contentRange, blockID: blockID, kind: kind, level: level)
    }

    public func paragraphKind(atUTF16Location location: Int) -> EditorBlockKind {
        paragraphInfo(atUTF16Location: location).kind
    }

    /// 列表实际显示的缩进级别（用户设的级别被前一项限住时会浅一些，见 `ListStructureWalker`）。
    /// `normalizeDocumentStructure` 让段落样式的缩进始终和实际级别一致，这里从段落样式读。
    func effectiveLevel(of info: ParagraphInfo) -> Int {
        guard info.kind.isListLike else { return 0 }
        let style: NSParagraphStyle?
        if info.fullRange.length > 0 {
            style =
                textStorage?.attribute(.paragraphStyle, at: info.fullRange.location, effectiveRange: nil)
                as? NSParagraphStyle
        } else {
            style = typingAttributes[.paragraphStyle] as? NSParagraphStyle
        }
        guard let style else { return info.level }
        return min(
            max(Int((style.headIndent / EditorMetrics.listIndent).rounded()) - 1, 0), EditorMetrics.maxIndentLevel)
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

    /// 一段文字套上块样式后的属性：块的字体、段落样式、颜色，加上原来的行内标记（或给定的 `marks`）。
    func styledAttributes(
        from attrs: [NSAttributedString.Key: Any],
        kind: EditorBlockKind,
        blockID: BlockID,
        level: Int,
        marks: Set<Mark>? = nil
    ) -> [NSAttributedString.Key: Any] {
        var result = palette.baseAttributes(for: kind, level: level)
        result[.noteBlockID] = blockID.uuidString
        if kind == .numberedItem {
            result[.noteListNumber] = (attrs[.noteListNumber] as? Int) ?? 1
        }
        if kind == .callout, let icon = attrs[.noteCalloutIcon] {
            result[.noteCalloutIcon] = icon
        }
        if let attachment = attrs[.attachment] {
            result[.attachment] = attachment
        }
        palette.applyMarks(marks ?? EditorStylePalette.marks(from: attrs), kind: kind, to: &result)
        return result
    }

    /// 给一段范围（整段）套块样式，保留里面的行内标记。
    func restyle(
        _ text: NSMutableAttributedString, range: NSRange, kind: EditorBlockKind, blockID: BlockID, level: Int
    ) {
        guard range.length > 0, NSMaxRange(range) <= text.length else { return }
        var runs: [(NSRange, [NSAttributedString.Key: Any])] = []
        text.enumerateAttributes(in: range, options: []) { attrs, subRange, _ in
            runs.append((subRange, attrs))
        }
        for (subRange, attrs) in runs {
            text.setAttributes(
                styledAttributes(from: attrs, kind: kind, blockID: blockID, level: level), range: subRange)
        }
        NoteEditorDocumentMapper.applyItalicCJKSlant(in: text, range: range)
    }

    /// 将块级样式属性应用到指定段落范围，同时保留段落内的行内标记（如粗体、斜体、链接）。
    func applyStyleAttributes(kind: EditorBlockKind, blockID: BlockID, level: Int = 0, to range: NSRange) {
        guard let storage = textStorage else { return }
        restyle(storage, range: range, kind: kind, blockID: blockID, level: level)
    }

    /// 打字用的属性跟光标所在的段落：段落开头取这一段第一个字，段落中间取光标前一个字，末尾空段落按它的块类型。
    func refreshTypingAttributes() {
        guard let storage = textStorage else { return }
        let caret = selectedRange().location
        let info = paragraphInfo(atUTF16Location: caret)
        if info.fullRange.length == 0 {
            var attrs = defaultTypingAttributes(
                for: info.kind, blockID: info.blockID, listNumber: trailingEmptyBlock?.listNumber ?? 1,
                level: info.level)
            if info.kind.isListLike, let style = typingAttributes[.paragraphStyle],
                (typingAttributes[.noteBlockID] as? String) == info.blockID.uuidString
            {
                // 实际级别（`normalizeDocumentStructure` 算好的）
                attrs[.paragraphStyle] = style
            }
            typingAttributes = attrs
            return
        }
        let index = caret > info.fullRange.location ? caret - 1 : caret
        guard index < storage.length else { return }
        var attrs = storage.attributes(at: index, effectiveRange: nil)
        attrs[.attachment] = nil
        typingAttributes = attrs
    }

    private func synchronizeTrailingEmptyBlockState() {
        guard let storage = textStorage else { return }
        let nsString = storage.string as NSString
        if nsString.length == 0 {
            if trailingEmptyBlock == nil {
                let id = (typingAttributes[.noteBlockID] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
                let kind = EditorBlockKind.decode(typingAttributes[.noteBlockKind] as? String)
                trailingEmptyBlock = TrailingEmptyBlockState(
                    id: id, kind: kind, level: (typingAttributes[.noteIndentLevel] as? Int) ?? 0)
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
        let newID = UUID().uuidString
        isProgrammaticMutation = true
        editorUndoManager.disableUndoRegistration()
        blockContentStorage.performEditingTransaction {
            storage.addAttribute(.noteBlockID, value: newID, range: current.fullRange)
        }
        typingAttributes[.noteBlockID] = newID
        editorUndoManager.enableUndoRegistration()
        isProgrammaticMutation = false
    }

    /// 兼容旧名字：整理文档结构（见 `normalizeDocumentStructure`）。
    public func renumberOrderedListsIfNeeded() {
        normalizeDocumentStructure()
    }

    /// 整理整篇文档的结构，不进撤销栈（结果完全由段落的类型和用户设的级别决定，撤销、重做之后重新算一遍就对了）：
    /// - 重复的块 ID（粘贴多段、拆段）后面的换新的；
    /// - 列表的实际缩进级别（段落样式）和有序列表序号按 `ListStructureWalker` 重算，和存的时候算父块的规则一样。
    public func normalizeDocumentStructure() {
        guard let storage = textStorage else { return }
        let nsString = storage.string as NSString
        var walker = ListStructureWalker()
        var seenIDs: Set<String> = []
        var idFixes: [NSRange] = []
        var styleFixes: [(NSRange, Any)] = []
        var numberFixes: [(NSRange, Int)] = []

        var cursor = 0
        var index = 0
        while cursor < nsString.length {
            let fullRange = nsString.paragraphRange(for: NSRange(location: cursor, length: 0))
            let attrs = storage.attributes(at: fullRange.location, effectiveRange: nil)
            let kind = EditorBlockKind.decode(attrs[.noteBlockKind] as? String)
            let item = walker.next(
                index: index, kind: kind, requestedLevel: (attrs[.noteIndentLevel] as? Int) ?? 0)

            if let id = attrs[.noteBlockID] as? String, seenIDs.insert(id).inserted {
                // 第一次出现的留着
            } else {
                idFixes.append(fullRange)
            }
            if kind.isListLike, let expected = palette.baseAttributes(for: kind, level: item.level)[.paragraphStyle],
                let current = attrs[.paragraphStyle] as? NSParagraphStyle, !current.isEqual(expected)
            {
                styleFixes.append((fullRange, expected))
            }
            if kind == .numberedItem, (attrs[.noteListNumber] as? Int) != item.number {
                numberFixes.append((fullRange, item.number))
            }
            cursor = NSMaxRange(fullRange)
            index += 1
        }

        // 文档末尾的空段落（最后一个换行之后）
        var trailingChanged = false
        let endsWithEmptyParagraph = nsString.length == 0 || nsString.character(at: nsString.length - 1) == 0x0A
        if endsWithEmptyParagraph, var trailing = trailingEmptyBlock, trailing.kind.isListLike {
            let item = walker.next(index: index, kind: trailing.kind, requestedLevel: trailing.level)
            if trailing.listNumber != item.number || trailing.displayLevel != item.level {
                trailing.listNumber = item.number
                trailing.displayLevel = item.level
                trailingEmptyBlock = trailing
                trailingChanged = true
            }
            if selectedRange().location == nsString.length,
                (typingAttributes[.noteBlockID] as? String) == trailing.id.uuidString,
                let expected = palette.baseAttributes(for: trailing.kind, level: item.level)[.paragraphStyle]
            {
                if let current = typingAttributes[.paragraphStyle] as? NSParagraphStyle, !current.isEqual(expected) {
                    typingAttributes[.paragraphStyle] = expected
                    trailingChanged = true
                }
                if trailing.kind == .numberedItem {
                    typingAttributes[.noteListNumber] = item.number
                }
            }
        }

        if !idFixes.isEmpty || !styleFixes.isEmpty || !numberFixes.isEmpty {
            isProgrammaticMutation = true
            editorUndoManager.disableUndoRegistration()
            blockContentStorage.performEditingTransaction {
                for range in idFixes {
                    storage.addAttribute(.noteBlockID, value: UUID().uuidString, range: range)
                }
                for (range, style) in styleFixes {
                    storage.addAttribute(.paragraphStyle, value: style, range: range)
                }
                for (range, number) in numberFixes {
                    storage.addAttribute(.noteListNumber, value: number, range: range)
                }
            }
            editorUndoManager.enableUndoRegistration()
            if !idFixes.isEmpty || !styleFixes.isEmpty {
                refreshTypingAttributes()
            }
            isProgrammaticMutation = false
            for (range, _) in numberFixes {
                invalidateParagraphLayout(aroundUTF16Location: range.location)
            }
        }
        if trailingChanged {
            invalidateParagraphLayout(aroundUTF16Location: nsString.length)
        }
    }

    /// 打字、输入法上屏以后，光标所在段落里斜体的中文换成倾斜的字体，不再是中文的字换回斜体字体
    /// （见 `NoteEditorDocumentMapper.applyItalicCJKSlant`）。不进撤销栈：只改显示用的字体。
    private func refreshItalicCJKSlantAroundSelection() {
        guard let storage = textStorage, storage.length > 0 else { return }
        let info = paragraphInfo(atUTF16Location: selectedRange().location)
        guard info.fullRange.length > 0 else { return }
        var needsUpdate = false
        storage.enumerateAttributes(in: info.fullRange) { attrs, _, stop in
            if attrs[.noteItalic] != nil || attrs[.noteItalicFont] != nil {
                needsUpdate = true
                stop.pointee = true
            }
        }
        guard needsUpdate else { return }
        let wasProgrammatic = isProgrammaticMutation
        isProgrammaticMutation = true
        editorUndoManager.disableUndoRegistration()
        blockContentStorage.performEditingTransaction {
            NoteEditorDocumentMapper.applyItalicCJKSlant(in: storage, range: info.fullRange)
        }
        editorUndoManager.enableUndoRegistration()
        isProgrammaticMutation = wasProgrammatic
    }

    /// 末尾空段落的装饰（列表圆点、勾选框、序号）记在最后一段的片段上（`trailingDecoration`），片段生成时定下来。
    /// 光 `invalidateLayout` 只会重排、不会重新生成片段；末尾空块换了类型而最后一段的字没变时（比如在文末打 `- `，
    /// 删掉的是后面那一段），片段还是旧的，空列表项就没有圆点。这里报一次“最后一个字的属性改了”，
    /// 让 TextKit 2 重新生成最后一段的片段。不改任何内容，也不记撤销。
    private func regenerateLastParagraphFragment() {
        guard let storage = textStorage, storage.length > 0 else { return }
        let wasProgrammatic = isProgrammaticMutation
        isProgrammaticMutation = true
        editorUndoManager.disableUndoRegistration()
        blockContentStorage.performEditingTransaction {
            storage.edited(
                .editedAttributes, range: NSRange(location: storage.length - 1, length: 1), changeInLength: 0)
        }
        editorUndoManager.enableUndoRegistration()
        isProgrammaticMutation = wasProgrammatic
    }

    func invalidateParagraphLayout(aroundUTF16Location utf16Location: Int) {
        let docStart = blockContentStorage.documentRange.location
        let docEnd = blockContentStorage.documentRange.endLocation
        let length = textStorage?.length ?? 0
        let clamped = min(max(utf16Location, 0), length)
        // 末尾空段落排在最后一段的片段里，往前挪一个字符才能碰到那个片段
        let probe = clamped == length && length > 0 ? length - 1 : clamped
        if clamped == length, length > 0 {
            regenerateLastParagraphFragment()
        }
        if let start = blockContentStorage.location(docStart, offsetBy: probe) {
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

    func defaultTypingAttributes(
        for kind: EditorBlockKind,
        blockID: BlockID,
        listNumber: Int = 1,
        level: Int = 0
    ) -> [NSAttributedString.Key: Any] {
        var attrs = palette.baseAttributes(for: kind, level: level)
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

    func emitConfirmedChange() {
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
