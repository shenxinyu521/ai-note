import AppKit
import NoteCore
import NoteDesign
import SwiftUI

/// 笔记列表的一行：分组标题（“置顶 / 今天 / 本周 / 更早”）或一张笔记卡片。
enum NoteListRow: Equatable {
    case header(String)
    case note(NoteCardContent)

    var noteID: NoteID? {
        if case .note(let content) = self { return content.note.id }
        return nil
    }

    enum Identity: Hashable {
        case header(String)
        case note(NoteID)
    }

    /// 只看身份不看内容：身份序列没变时只刷新内容，不重载整张表。
    var identity: Identity {
        switch self {
        case .header(let title): .header(title)
        case .note(let content): .note(content.note.id)
        }
    }
}

/// 一张卡片要显示的东西（docs/04 第 2 节）。字符串在画到屏幕上时才格式化，几千篇笔记时不会每次都全算一遍。
struct NoteCardContent: Equatable {
    let note: Note
    /// 标题（包括还在防抖里没存的草稿）
    let title: String
    let notebookName: String?
    /// 摘要：搜索命中的片段，否则是正文开头；手写笔记写“手写”、白板写“白板”、加密笔记写“已加密”
    let snippet: String?
    /// 右边的缩略图：第一张图片，没有图片时是手写画布
    var thumbnail: NoteThumbnail? = nil
    /// 元信息里显示的时间（按创建时间排序时是创建时间，其余是更新时间）
    let date: Date
    /// 搜索时标题、摘要里命中的词（UTF-16 范围），用 `highlight` 底色标出（docs/04 第 5.2 节）
    var titleHighlights: [NSRange] = []
    var snippetHighlights: [NSRange] = []
}

/// 笔记列表：`NSTableView`，卡片和选中态自己画（docs/04 第 4 节）。
///
/// 键盘导航、多选（⌘ 点、⇧ 点、⇧↑↓）、按标题跳转（type-select）、VoiceOver 都用 `NSTableView` 现成的。
/// 行高按卡片内容算好缓存，几千篇笔记时滚动只排看得见的行。
struct NoteListTable: NSViewRepresentable {
    let rows: [NoteListRow]
    let selection: Set<NoteID>
    let primary: NoteID?
    /// 算“18 分钟前”用的当前时间（每分钟刷新一次）
    let now: Date
    let onSelectionChange: (Set<NoteID>, NoteID?) -> Void
    let onFocusChange: (Bool) -> Void
    /// 列表有焦点时按 ⌫
    let onDeleteKey: () -> Void
    /// 列表有焦点时按 ↩：进入编辑区
    let onReturnKey: () -> Void
    /// 列表有焦点时按 ⌘F：在当前笔记里查找
    let onFindKey: () -> Void
    /// 列表有焦点时按 esc：搜索时清空搜索词（docs/04 第 5.2 节）。返回 false 表示不处理，交给系统
    var onEscapeKey: () -> Bool = { false }
    /// 右键菜单：参数是要操作的笔记（右键点在选中的笔记上就是全部选中的，否则只是点的那篇）
    let menuItems: ([NoteID]) -> [NSMenuItem]
    /// 卡片缩略图的缓存（每个窗口一份）
    let thumbnails: NoteThumbnailCache

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NoteTableView()
        table.headerView = nil
        table.style = .plain
        table.selectionHighlightStyle = .regular
        table.backgroundColor = NoteColor.listBackground.nsColor
        table.intercellSpacing = .zero
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.focusRingType = .none
        table.setAccessibilityLabel("笔记列表")
        let column = NSTableColumn(identifier: NoteCardCellView.identifier)
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu

        let scrollView = NSScrollView()
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NoteColor.listBackground.nsColor
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: NoteSpacing.md, right: 0)

        context.coordinator.table = table
        table.onWidthChange = { [weak coordinator = context.coordinator] in coordinator?.widthMayHaveChanged() }
        // 深浅色切换时重新取缩略图：手写的笔迹颜色跟着外观变
        table.onAppearanceChange = { [weak coordinator = context.coordinator] in coordinator?.refreshVisibleCells() }
        context.coordinator.update(from: self)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.update(from: self)
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        weak var table: NoteTableView?
        private var parent: NoteListTable?
        private var rows: [NoteListRow] = []
        private var isApplyingSelection = false
        private var lastWidth: CGFloat = 0
        private var lastNow = Date.distantPast
        private let measurer = NoteCardMeasurer()

        func update(from parent: NoteListTable) {
            self.parent = parent
            guard let table else { return }
            table.onFocusChange = parent.onFocusChange
            table.onDeleteKey = parent.onDeleteKey
            table.onReturnKey = parent.onReturnKey
            table.onFindKey = parent.onFindKey
            table.onEscapeKey = parent.onEscapeKey
            parent.thumbnails.onLoad = { [weak self] thumbnail in self?.thumbnailDidLoad(thumbnail) }

            // 几千行时这里每次刷新都要走一遍，所以只比一遍：先比身份（笔记 ID），身份一样再找内容变了的行
            let newRows = parent.rows
            let sameIdentity =
                newRows.count == rows.count && zip(newRows, rows).allSatisfy { $0.identity == $1.identity }
            var changed = IndexSet()
            if sameIdentity {
                for index in newRows.indices where newRows[index] != rows[index] { changed.insert(index) }
            }
            if !sameIdentity || !changed.isEmpty {
                // 换行期间如果 AppKit 发选中变化通知，那时的行号对不上新数据，不能写回模型；
                // 换完由下面的 applySelection 按笔记 ID 重新选
                isApplyingSelection = true
                defer { isApplyingSelection = false }
                rows = newRows
                if sameIdentity {
                    // 同样的笔记、同样的顺序：只刷新内容变了的行，不打断滚动和键盘操作
                    table.noteHeightOfRows(withIndexesChanged: changed)
                    for index in changed { reconfigure(row: index) }
                } else {
                    table.reloadData()
                }
            }
            if parent.now != lastNow {
                lastNow = parent.now
                refreshVisibleCells()
            }
            applySelection(parent.selection, primary: parent.primary)
        }

        func widthMayHaveChanged() {
            guard let table else { return }
            let width = table.bounds.width
            guard abs(width - lastWidth) > 0.5 else { return }
            lastWidth = width
            // 摘要的行数跟宽度有关；行高按缓存的单行宽度算，几千行也很快
            table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
            refreshVisibleCells()
        }

        /// 重新配置全部已经建好的行。不能只配看得见的：AppKit 在可见区外也预先建好几行，
        /// 它们滚进来时不再调 `viewFor`，会留着旧内容（旧的摘要行数、旧的缩略图）
        func refreshVisibleCells() {
            table?.enumerateAvailableRowViews { _, row in self.reconfigure(row: row) }
        }

        private func reconfigure(row: Int) {
            guard let table, rows.indices.contains(row) else { return }
            if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? NoteCardCellView,
                case .note(let content) = rows[row]
            {
                configure(cell, with: content)
            } else if let header = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? NoteGroupHeaderView,
                case .header(let title) = rows[row]
            {
                header.title = title
            }
        }

        private func configure(_ cell: NoteCardCellView, with content: NoteCardContent) {
            let thumbnail = NoteCardMeasurer.showsThumbnail(content, compact: isCompact) ? content.thumbnail : nil
            let image = thumbnail.flatMap { parent?.thumbnails.image(for: $0, isDark: isDark) }
            cell.configure(
                content, now: parent?.now ?? .now, snippetLines: snippetLines(for: content), thumbnail: thumbnail,
                thumbnailImage: image)
        }

        /// 缩略图加载好了：已经建好的卡片里用到它的换上（包括可见区外预先建好的，见 `refreshVisibleCells`）
        private func thumbnailDidLoad(_ thumbnail: NoteThumbnail) {
            guard let table, let thumbnails = parent?.thumbnails else { return }
            let isDark = isDark
            table.enumerateAvailableRowViews { rowView, _ in
                guard let cell = rowView.view(atColumn: 0) as? NoteCardCellView, cell.thumbnail == thumbnail else {
                    return
                }
                cell.setThumbnailImage(thumbnails.image(for: thumbnail, isDark: isDark))
            }
        }

        private var isDark: Bool {
            table?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        }

        /// 列表窄的时候摘要只显示两行、不显示缩略图（docs/04 第 8 节第 4 条）
        private var isCompact: Bool { (table?.bounds.width ?? 330) < NoteCardLayout.compactBelowWidth }

        /// 摘要几行：和行高用同一个宽度算，单元格自己还没放进表格时量不准
        private func snippetLines(for content: NoteCardContent) -> Int {
            measurer.snippetLines(for: content, tableWidth: table?.bounds.width ?? 330, compact: isCompact)
        }

        // MARK: 选中

        private func applySelection(_ selection: Set<NoteID>, primary: NoteID?) {
            guard let table else { return }
            let current = Set(table.selectedRowIndexes.compactMap { rows[safe: $0]?.noteID })
            guard current != selection else { return }
            isApplyingSelection = true
            defer { isApplyingSelection = false }
            var indexes = IndexSet()
            for (index, row) in rows.enumerated() {
                if let id = row.noteID, selection.contains(id) { indexes.insert(index) }
            }
            table.selectRowIndexes(indexes, byExtendingSelection: false)
            if let primary, let index = rows.firstIndex(where: { $0.noteID == primary }) {
                table.scrollRowToVisible(index)
            }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isApplyingSelection, let table else { return }
            let ids = Set(table.selectedRowIndexes.compactMap { rows[safe: $0]?.noteID })
            // selectedRow 是最后选中（或加进选中）的那一行，编辑区显示它
            let primary = rows[safe: table.selectedRow]?.noteID ?? ids.first
            parent?.onSelectionChange(ids, primary)
        }

        func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
            let notes = proposed.filteredIndexSet { rows[safe: $0]?.noteID != nil }
            // 点在分组标题上、点在列表下面的空白处：不改选中（上下键 AppKit 自己会跳过标题）。
            // 清空了的话下一次刷新又会选回第一篇。程序里清空选中不经过这里（`selectRowIndexes`），
            // 所以不用 `allowsEmptySelection = false`
            if notes.isEmpty { return tableView.selectedRowIndexes }
            return notes
        }

        // MARK: NSTableViewDataSource / Delegate

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            switch rows[safe: row] {
            case .header(let title)?:
                row == 0 || title.isEmpty ? NoteCardLayout.firstHeaderHeight : NoteCardLayout.headerHeight
            case .note(let content)?:
                measurer.rowHeight(for: content, tableWidth: tableView.bounds.width, compact: isCompact)
            case nil:
                NoteCardLayout.headerHeight
            }
        }

        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { false }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let identifier = NSUserInterfaceItemIdentifier("NoteCardRow")
            let rowView =
                tableView.makeView(withIdentifier: identifier, owner: nil) as? NoteCardRowView ?? NoteCardRowView()
            rowView.identifier = identifier
            rowView.isCard = rows[safe: row]?.noteID != nil
            return rowView
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            switch rows[safe: row] {
            case .header(let title)?:
                let header =
                    tableView.makeView(withIdentifier: NoteGroupHeaderView.identifier, owner: nil)
                    as? NoteGroupHeaderView ?? NoteGroupHeaderView()
                header.identifier = NoteGroupHeaderView.identifier
                header.title = title
                return header
            case .note(let content)?:
                let cell =
                    tableView.makeView(withIdentifier: NoteCardCellView.identifier, owner: nil) as? NoteCardCellView
                    ?? NoteCardCellView()
                cell.identifier = NoteCardCellView.identifier
                configure(cell, with: content)
                return cell
            case nil:
                return nil
            }
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            rows[safe: row]?.noteID != nil
        }

        func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
            guard case .note(let content)? = rows[safe: row] else { return nil }
            return content.title
        }

        // MARK: 右键菜单

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, let parent, let clicked = rows[safe: table.clickedRow]?.noteID else { return }
            let selected = table.selectedRowIndexes.compactMap { rows[safe: $0]?.noteID }
            let targets = selected.contains(clicked) ? selected : [clicked]
            for item in parent.menuItems(targets) { menu.addItem(item) }
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

/// 卡片的尺寸（docs/04 第 3.5 节）。布局尺寸，直接写数字。
enum NoteCardLayout {
    /// 卡片左右各缩进
    static let horizontalInset: CGFloat = 16
    /// 卡片上下各留（卡片之间 8）
    static let verticalInset: CGFloat = 4
    /// 卡片内边距
    static let padding: CGFloat = 12
    /// 缩略图边长
    static let thumbnailSize: CGFloat = 52
    /// 标题、摘要、元信息之间
    static let lineGap: CGFloat = 4
    /// 分组标题行
    static let headerHeight: CGFloat = 30
    static let firstHeaderHeight: CGFloat = 24
    /// 列表窄于这个宽度时卡片变紧凑
    static let compactBelowWidth: CGFloat = 300
    /// 摘要最多几行：有缩略图或紧凑时 2 行，否则 3 行
    static func maxSnippetLines(compact: Bool, hasThumbnail: Bool) -> Int { compact || hasThumbnail ? 2 : 3 }
}

/// 算卡片高度。摘要的行数按“摘要排成一行有多宽”除以可用宽度估算，单行宽度按笔记缓存，
/// 拖动栏宽时几千行只做除法。估少了时最后一行显示省略号，不会叠字。
@MainActor
final class NoteCardMeasurer {
    private var singleLineWidths: [NoteID: (snippet: String, width: CGFloat)] = [:]

    static let titleLineHeight = lineHeight(NoteFont.headline.nsFont)
    static let snippetLineHeight = lineHeight(NoteFont.snippet.nsFont)
    static let metaLineHeight = lineHeight(NoteFont.caption.nsFont)

    /// 一行字的高度（包括中文回退到苹方后的高度）
    private static func lineHeight(_ font: NSFont) -> CGFloat {
        let sample = NSAttributedString(string: "中文 Ag", attributes: [.font: font])
        return ceil(
            sample.boundingRect(with: NSSize(width: 1000, height: 1000), options: [.usesLineFragmentOrigin]).height)
    }

    static func snippetHeight(lines: Int) -> CGFloat {
        guard lines > 0 else { return 0 }
        return CGFloat(lines) * snippetLineHeight + CGFloat(lines - 1) * NoteFont.snippetLineSpacing
    }

    /// 卡片里文字能用的宽度
    static func textWidth(tableWidth: CGFloat, hasThumbnail: Bool) -> CGFloat {
        var width = tableWidth - 2 * (NoteCardLayout.horizontalInset + NoteCardLayout.padding)
        if hasThumbnail { width -= NoteCardLayout.thumbnailSize + NoteCardLayout.padding }
        return max(width, 40)
    }

    /// 卡片显示缩略图吗：列表窄的时候不显示（docs/04 第 8 节第 4 条）
    static func showsThumbnail(_ content: NoteCardContent, compact: Bool) -> Bool {
        content.thumbnail != nil && !compact
    }

    func snippetLines(for content: NoteCardContent, tableWidth: CGFloat, compact: Bool) -> Int {
        guard let snippet = content.snippet, !snippet.isEmpty else { return 0 }
        let hasThumbnail = Self.showsThumbnail(content, compact: compact)
        let width: CGFloat
        if let cached = singleLineWidths[content.note.id], cached.snippet == snippet {
            width = cached.width
        } else {
            width = ceil(NSAttributedString(string: snippet, attributes: [.font: NoteFont.snippet.nsFont]).size().width)
            singleLineWidths[content.note.id] = (snippet, width)
        }
        let available = Self.textWidth(tableWidth: tableWidth, hasThumbnail: hasThumbnail) * 0.95
        let needed = Int(ceil(width / max(available, 1)))
        return min(max(needed, 1), NoteCardLayout.maxSnippetLines(compact: compact, hasThumbnail: hasThumbnail))
    }

    func rowHeight(for content: NoteCardContent, tableWidth: CGFloat, compact: Bool) -> CGFloat {
        let lines = snippetLines(for: content, tableWidth: tableWidth, compact: compact)
        var text = Self.titleLineHeight + NoteCardLayout.lineGap + Self.metaLineHeight
        if lines > 0 { text += Self.snippetHeight(lines: lines) + NoteCardLayout.lineGap }
        // 只有图片没有字的笔记：卡片至少放得下缩略图
        if Self.showsThumbnail(content, compact: compact) { text = max(text, NoteCardLayout.thumbnailSize) }
        return ceil(2 * (NoteCardLayout.verticalInset + NoteCardLayout.padding) + text)
    }
}

/// 列表：记录焦点、处理 ⌫ 和 ↩。
final class NoteTableView: NSTableView {
    var onWidthChange: (() -> Void)?
    var onAppearanceChange: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?
    var onDeleteKey: (() -> Void)?
    var onReturnKey: (() -> Void)?
    var onFindKey: (() -> Void)?
    var onEscapeKey: (() -> Bool)?

    /// ⌘F：系统的“查找…”只在正文有焦点时可用，列表有焦点时也让它在当前笔记里查找（docs/04 第 7.2 节）
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if window?.firstResponder === self, modifiers == .command, event.charactersIgnoringModifiers == "f",
            let onFindKey
        {
            onFindKey()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// 宽度变了摘要行数和行高要重算（拖栏宽、窗口变宽窄、滚动条出现或消失）
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - frame.width) > 0.5
        super.setFrameSize(newSize)
        if widthChanged { onWidthChange?() }
    }

    private var windowObservers: [NSObjectProtocol] = []

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocusChange?(window?.isKeyWindow ?? false) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onFocusChange?(false) }
        return resigned
    }

    /// 列表是第一响应者、所在窗口又是 key window 时才算有焦点。弹出“新建笔记本”这类对话框时，
    /// 对话框成了 key window，列表还是主窗口的第一响应者：这时 ⌘⌫ 要留给对话框里的文字框，
    /// 不能让菜单里的“移到废纸篓”接走（菜单项只在列表有焦点时可用）
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            windowObservers.append(
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.reportFocus() }
                })
        }
    }

    private func reportFocus() {
        guard let window else { return }
        onFocusChange?(window.isKeyWindow && window.firstResponder === self)
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch Int(event.keyCode) {
        // 按住不放时不重复：列表有限频，按住 ⌫ 会连着移走好几篇，列表却要晚一会儿才变，看不出来多删了
        case 36 where modifiers.isEmpty, 76 where modifiers.isEmpty:  // ↩、小键盘 ↩
            if !event.isARepeat { onReturnKey?() }
        case 51 where modifiers.isEmpty:  // ⌫
            if !event.isARepeat { onDeleteKey?() }
        case 53 where modifiers.isEmpty:  // esc
            if onEscapeKey?() != true { super.keyDown(with: event) }
        default:
            super.keyDown(with: event)
        }
    }
}

/// 卡片的行视图：自己画选中的卡片（卡片底、描边、阴影）和悬停（docs/04 第 4.1 节）。
final class NoteCardRowView: NSTableRowView {
    var isCard = true
    private var isHovered = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }
    private var trackingArea: NSTrackingArea?
    private var windowObservers: [NSObjectProtocol] = []

    /// 选中时不让 AppKit 把行里的文字换成白色
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override var isEmphasized: Bool {
        didSet { needsDisplay = true }
    }

    private var cardRect: NSRect {
        bounds.insetBy(dx: NoteCardLayout.horizontalInset, dy: NoteCardLayout.verticalInset)
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard isCard else { return }
        let windowIsKey = window?.isKeyWindow ?? false
        let path = NSBezierPath(roundedRect: cardRect, xRadius: NoteRadius.large, yRadius: NoteRadius.large)
        NSGraphicsContext.saveGraphicsState()
        if windowIsKey {
            // 阴影 y 2、模糊 6；窗口在后台时没有阴影
            let shadow = NSShadow()
            shadow.shadowOffset = NSSize(width: 0, height: -2)
            shadow.shadowBlurRadius = 6
            shadow.shadowColor = NoteColor.cardShadow.nsColor
            shadow.set()
        }
        NoteColor.cardBackground.nsColor.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()

        // 列表有焦点：强调色描边 1.5pt；焦点在别处或窗口在后台：分隔线色 1pt
        let lineWidth: CGFloat = isEmphasized ? 1.5 : 1
        let border = NSBezierPath(
            roundedRect: cardRect.insetBy(dx: lineWidth / 2, dy: lineWidth / 2),
            xRadius: NoteRadius.large - lineWidth / 2, yRadius: NoteRadius.large - lineWidth / 2)
        border.lineWidth = lineWidth
        (isEmphasized ? NoteColor.selectedBorder : NoteColor.separator).nsColor.setStroke()
        border.stroke()
    }

    override func drawBackground(in dirtyRect: NSRect) {
        guard isCard, isHovered, !isSelected else { return }
        NoteColor.hoverBackground.nsColor.setFill()
        NSBezierPath(roundedRect: cardRect, xRadius: NoteRadius.large, yRadius: NoteRadius.large).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func prepareForReuse() {
        super.prepareForReuse()
        isHovered = false
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            windowObservers.append(
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.needsDisplay = true }
                })
        }
    }
}

/// 分组标题：“置顶”“今天”“本周”“更早”。
final class NoteGroupHeaderView: NSView {
    static let identifier = NSUserInterfaceItemIdentifier("NoteGroupHeader")
    private let label = NSTextField(labelWithString: "")

    var title: String = "" {
        didSet {
            label.attributedStringValue = NSAttributedString(
                string: title,
                attributes: [
                    .font: NoteFont.groupLabel.nsFont,
                    .foregroundColor: NoteColor.tertiaryText.nsColor,
                    .kern: NoteFont.groupLabel.tracking,
                ])
            label.setAccessibilityLabel(title)
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setAccessibilityRole(.staticText)
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: NoteSpacing.md),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -NoteSpacing.xs),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("NoteGroupHeaderView 不支持 NSCoder")
    }
}

/// 卡片内容：标题（手写、白板前面有图标）、摘要、元信息（时间 · 笔记本 · 第一个标签）。
/// 手动排版，和 `NoteCardMeasurer` 算的高度一致。
final class NoteCardCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("NoteCard")

    private let kindIcon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let snippetLabel = NSTextField(wrappingLabelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let thumbnailView = NoteThumbnailView()
    private var snippetLines = 0
    private var hasKindIcon = false
    /// 这张卡片显示的是哪篇笔记、哪张缩略图（缩略图异步加载好后按它找到卡片）
    private(set) var noteID: NoteID?
    private(set) var thumbnail: NoteThumbnail?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        kindIcon.imageScaling = .scaleNone
        kindIcon.contentTintColor = NoteColor.tertiaryText.nsColor
        kindIcon.setAccessibilityElement(false)

        titleLabel.font = NoteFont.headline.nsFont
        titleLabel.textColor = NoteColor.primaryText.nsColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setAccessibilityElement(false)
        textField = titleLabel

        snippetLabel.font = NoteFont.snippet.nsFont
        snippetLabel.textColor = NoteColor.secondaryText.nsColor
        snippetLabel.lineBreakMode = .byWordWrapping
        snippetLabel.cell?.truncatesLastVisibleLine = true
        snippetLabel.setAccessibilityElement(false)

        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.maximumNumberOfLines = 1
        metaLabel.setAccessibilityElement(false)

        thumbnailView.setAccessibilityElement(false)
        for view in [kindIcon, titleLabel, snippetLabel, metaLabel, thumbnailView] as [NSView] { addSubview(view) }
        setAccessibilityElement(true)
        setAccessibilityRole(.cell)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("NoteCardCellView 不支持 NSCoder")
    }

    // 辅助功能（VoiceOver、自动化）选中这张卡片时选中它这一行，和点击一样
    override func isAccessibilitySelected() -> Bool {
        (superview as? NSTableRowView)?.isSelected ?? false
    }

    override func setAccessibilitySelected(_ selected: Bool) {
        guard selected, let table = enclosingTableView else { return }
        let row = table.row(for: self)
        guard row >= 0 else { return }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }

    private var enclosingTableView: NSTableView? {
        var view = superview
        while let current = view, !(current is NSTableView) { view = current.superview }
        return view as? NSTableView
    }

    /// - Parameters:
    ///   - thumbnail: 要显示的缩略图（列表窄的时候是 nil），`thumbnailImage` 是它已经加载好的图，还没加载好时是 nil
    func configure(
        _ content: NoteCardContent, now: Date, snippetLines: Int, thumbnail: NoteThumbnail?, thumbnailImage: NSImage?
    ) {
        let note = content.note
        noteID = note.id
        self.thumbnail = thumbnail
        thumbnailView.isHidden = thumbnail == nil
        thumbnailView.image = thumbnailImage
        let title = content.title.isEmpty ? "未命名笔记" : content.title
        let titleParagraph = NSMutableParagraphStyle()
        titleParagraph.lineBreakMode = .byTruncatingTail
        titleLabel.attributedStringValue = Self.highlighted(
            title, ranges: content.title.isEmpty ? [] : content.titleHighlights,
            attributes: [
                .font: NoteFont.headline.nsFont, .foregroundColor: NoteColor.primaryText.nsColor,
                .paragraphStyle: titleParagraph,
            ])

        // 加密笔记看不到正文，标题前放锁（docs/04 没有画加密笔记的卡片，照手写笔记的样子：图标 + 摘要位置写一个词）
        let symbol: String? =
            if note.isLocked { "lock" } else {
                switch note.kind {
                case .document: nil
                case .handwriting: "pencil.tip"
                case .whiteboard: "rectangle.on.rectangle"
                }
            }
        hasKindIcon = symbol != nil
        kindIcon.isHidden = symbol == nil
        if let symbol {
            kindIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
        }

        let snippet = content.snippet ?? ""
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = NoteFont.snippetLineSpacing
        paragraph.lineBreakMode = .byWordWrapping
        snippetLabel.attributedStringValue = Self.highlighted(
            snippet, ranges: content.snippetHighlights,
            attributes: [
                .font: NoteFont.snippet.nsFont, .foregroundColor: NoteColor.secondaryText.nsColor,
                .paragraphStyle: paragraph,
            ])
        self.snippetLines = snippet.isEmpty ? 0 : snippetLines
        snippetLabel.maximumNumberOfLines = self.snippetLines
        snippetLabel.isHidden = self.snippetLines == 0

        // 废纸篓里写删除时间（剩余天数在 C-18）
        let time = NoteDateText.relative(content.date, now: now) + (note.isTrashed ? "删除" : "")
        let meta = NSMutableAttributedString(
            string: [time, content.notebookName].compactMap { $0 }.joined(separator: " · "),
            attributes: [.font: NoteFont.caption.nsFont, .foregroundColor: NoteColor.tertiaryText.nsColor])
        let firstTag = note.tags.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.first
        if let firstTag {
            meta.append(
                NSAttributedString(
                    string: "  #\(firstTag)",
                    attributes: [.font: NoteFont.caption.nsFont, .foregroundColor: NoteColor.accent.nsColor]))
        }
        metaLabel.attributedStringValue = meta

        // VoiceOver：“项目 A 需求评审，18 分钟前，项目 A，标签 会议，已置顶”（docs/04 第 10 节）
        var spoken = [title]
        if note.kind != .document { spoken.append(note.kind.displayName + "笔记") }
        if case .image = thumbnail { spoken.append("有图片") }
        if !snippet.isEmpty { spoken.append(snippet) }
        spoken.append(time)
        if let notebook = content.notebookName { spoken.append(notebook) }
        if let firstTag { spoken.append("标签 \(firstTag)") }
        if note.isPinned, !note.isTrashed { spoken.append("已置顶") }
        setAccessibilityLabel(spoken.joined(separator: "，"))
        needsLayout = true
    }

    /// 文字加上搜索命中的 `highlight` 底色。范围超出文字的跳过
    static func highlighted(
        _ text: String, ranges: [NSRange], attributes: [NSAttributedString.Key: Any]
    ) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text, attributes: attributes)
        for range in ranges where range.length > 0 && NSMaxRange(range) <= result.length {
            result.addAttribute(.backgroundColor, value: NoteColor.highlight.nsColor, range: range)
        }
        return result
    }

    /// 缩略图加载好了
    func setThumbnailImage(_ image: NSImage?) {
        thumbnailView.image = image
    }

    override func layout() {
        super.layout()
        var content = bounds.insetBy(
            dx: NoteCardLayout.horizontalInset + NoteCardLayout.padding,
            dy: NoteCardLayout.verticalInset + NoteCardLayout.padding)
        if thumbnail != nil {
            let side = NoteCardLayout.thumbnailSize
            thumbnailView.frame = NSRect(x: content.maxX - side, y: content.maxY - side, width: side, height: side)
            content.size.width -= side + NoteCardLayout.padding
        }
        // 单元格是翻转的坐标吗：NSTableCellView 不翻转，从上往下排要换算
        var top = content.maxY
        let titleHeight = NoteCardMeasurer.titleLineHeight
        var titleX = content.minX
        if hasKindIcon {
            let iconSize: CGFloat = 14
            kindIcon.frame = NSRect(
                x: titleX, y: top - titleHeight + (titleHeight - iconSize) / 2, width: iconSize, height: iconSize)
            titleX += iconSize + NoteSpacing.xs
        }
        titleLabel.frame = NSRect(x: titleX, y: top - titleHeight, width: content.maxX - titleX, height: titleHeight)
        top -= titleHeight + NoteCardLayout.lineGap
        if snippetLines > 0 {
            let height = NoteCardMeasurer.snippetHeight(lines: snippetLines) + 1
            snippetLabel.preferredMaxLayoutWidth = content.width
            snippetLabel.frame = NSRect(x: content.minX, y: top - height, width: content.width, height: height)
            top -= height - 1 + NoteCardLayout.lineGap
        }
        let metaHeight = NoteCardMeasurer.metaLineHeight
        metaLabel.frame = NSRect(x: content.minX, y: top - metaHeight, width: content.width, height: metaHeight)
    }
}

/// 卡片右边的缩略图：圆角，等比填满；还没加载好时是占位底色。
final class NoteThumbnailView: NSView {
    var image: NSImage? {
        didSet { if image !== oldValue { needsDisplay = true } }
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: NoteRadius.medium, yRadius: NoteRadius.medium)
        path.addClip()
        NoteColor.placeholderBackground.nsColor.setFill()
        path.fill()
        guard let image, image.size.width > 1 else { return }
        // 等比填满：短边贴边，长边从中间裁
        let scale = max(bounds.width / image.size.width, bounds.height / image.size.height)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let rect = NSRect(
            x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

/// 卡片元信息里的时间：“刚刚”“18 分钟前”“3 小时前”“昨天 18:05”“12 月 14 日”“2025 年 3 月 2 日”。
enum NoteDateText {
    static func relative(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分钟前" }
        if calendar.isDate(date, inSameDayAs: now) { return "\(Int(seconds / 3600)) 小时前" }
        let time = date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
            calendar.isDate(date, inSameDayAs: yesterday)
        {
            return "昨天 \(time)"
        }
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let year = parts.year ?? 0
        let month = parts.month ?? 0
        let day = parts.day ?? 0
        if calendar.component(.year, from: now) == year { return "\(month) 月 \(day) 日" }
        return "\(year) 年 \(month) 月 \(day) 日"
    }
}
