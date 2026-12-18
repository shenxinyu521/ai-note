import AppKit
import NoteCore
import NoteDesign
import SwiftUI

/// 侧栏要显示的内容：一个值，内容不变就不重画（docs/04 第 2 节）。
struct SidebarSnapshot: Equatable {
    struct Node: Equatable {
        let destination: SidebarDestination
        let title: String
        /// SF Symbols 图标；标签没有图标，显示 `#`
        let symbol: String?
        let count: Int
        let children: [Node]
    }

    var allCount = 0
    var pinnedCount = 0
    var trashCount = 0
    var notebooks: [Node] = []
    var tags: [Node] = []
}

/// 侧栏：`NSOutlineView`，选中态自己画（docs/04 第 4 节）。
///
/// 键盘导航、按名字跳转（type-select）、← → 折叠展开、VoiceOver 都用 `NSOutlineView` 现成的。
/// 行的缩进和折叠箭头由行视图自己排（`SidebarCellView`），不用 `NSOutlineView` 的缩进和三角。
struct SidebarOutline: NSViewRepresentable {
    let snapshot: SidebarSnapshot
    let selection: SidebarDestination?
    let onSelect: (SidebarDestination) -> Void
    let onNewNotebook: (NotebookID?) -> Void
    let onNewNote: (NotebookID) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = SidebarOutlineView()
        outline.headerView = nil
        outline.style = .plain
        outline.selectionHighlightStyle = .regular
        outline.backgroundColor = NoteColor.sidebarBackground.nsColor
        outline.intercellSpacing = .zero
        outline.indentationPerLevel = 0
        // 点空白处、⌘ 点选中行时不取消选中，侧栏高亮和列表显示的范围始终一致
        outline.allowsEmptySelection = false
        outline.allowsMultipleSelection = false
        outline.floatsGroupRows = false
        outline.focusRingType = .none
        outline.setAccessibilityLabel("侧栏")
        let column = NSTableColumn(identifier: SidebarCellView.identifier)
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.dataSource = context.coordinator
        outline.delegate = context.coordinator
        let menu = NSMenu()
        menu.delegate = context.coordinator
        outline.menu = menu

        let scrollView = NSScrollView()
        scrollView.documentView = outline
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NoteColor.sidebarBackground.nsColor
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: NoteSpacing.xs, left: 0, bottom: NoteSpacing.md, right: 0)

        context.coordinator.outline = outline
        context.coordinator.update(from: self)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.update(from: self)
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        weak var outline: NSOutlineView?
        private var parent: SidebarOutline?
        private var roots: [SidebarItem] = []
        /// 按 key 复用行对象：`NSOutlineView` 按对象记展开状态，每次重建新对象会丢掉展开和选中
        private var itemCache: [String: SidebarItem] = [:]
        private var lastSnapshot: SidebarSnapshot?
        private var collapsedKeys: Set<String> = []
        private var expandedTagKeys: Set<String> = []
        private var isApplyingSelection = false

        func update(from parent: SidebarOutline) {
            self.parent = parent
            guard let outline else { return }
            if parent.snapshot != lastSnapshot {
                let previousStructure = roots.map(\.structureSignature)
                rebuild(from: parent.snapshot)
                if roots.map(\.structureSignature) == previousStructure, lastSnapshot != nil {
                    // 只有名字、篇数变了：直接改已经建好的行，不重载，免得打断键盘操作
                    refreshVisibleCells()
                } else {
                    // 重载和恢复展开时 AppKit 会按行号调整选中，那时选中的可能是别的行，不能写回模型；
                    // 下面的 applySelection 按目标重新选
                    isApplyingSelection = true
                    outline.reloadData()
                    restoreExpansion()
                    isApplyingSelection = false
                }
                lastSnapshot = parent.snapshot
            }
            applySelection(parent.selection)
        }

        // MARK: 内容

        private func item(_ key: String, _ kind: SidebarItem.Kind) -> SidebarItem {
            if let existing = itemCache[key] {
                existing.kind = kind
                return existing
            }
            let created = SidebarItem(key: key, kind: kind)
            itemCache[key] = created
            return created
        }

        private func node(_ node: SidebarSnapshot.Node, prefix: String) -> SidebarItem {
            let key = "\(prefix):\(node.destination)"
            let result = item(key, .destination(node.destination))
            result.title = node.title
            result.symbol = node.symbol
            result.count = node.count
            result.children = node.children.map { self.node($0, prefix: prefix) }
            return result
        }

        private func rebuild(from snapshot: SidebarSnapshot) {
            var rows: [SidebarItem] = []
            let all = item("all", .destination(.all))
            all.title = "全部笔记"
            all.symbol = "book.closed"
            all.count = snapshot.allCount
            rows.append(all)
            let pinned = item("pinned", .destination(.pinned))
            pinned.title = "置顶"
            pinned.symbol = "pin"
            pinned.count = snapshot.pinnedCount
            rows.append(pinned)

            let notebooksHeader = item("header:notebooks", .header(.notebooks))
            notebooksHeader.title = "笔记本"
            rows.append(notebooksHeader)
            rows += snapshot.notebooks.map { node($0, prefix: "notebook") }

            if !snapshot.tags.isEmpty {
                let tagsHeader = item("header:tags", .header(.tags))
                tagsHeader.title = "标签"
                rows.append(tagsHeader)
                rows += snapshot.tags.map { node($0, prefix: "tag") }
            }

            rows.append(item("spacer", .spacer))
            let trash = item("trash", .destination(.trash))
            trash.title = "废纸篓"
            trash.symbol = "trash"
            trash.count = snapshot.trashCount
            rows.append(trash)
            roots = rows
        }

        /// 笔记本默认展开、标签默认折叠（docs/04 第 2 节的效果图）；之后按用户的操作记住。
        private func shouldExpand(_ item: SidebarItem) -> Bool {
            guard case .destination(let destination) = item.kind else { return false }
            if case .tag = destination { return expandedTagKeys.contains(item.key) }
            return !collapsedKeys.contains(item.key)
        }

        private func restoreExpansion() {
            guard let outline else { return }
            func walk(_ items: [SidebarItem]) {
                for item in items where !item.children.isEmpty {
                    if shouldExpand(item) {
                        outline.expandItem(item)
                        walk(item.children)
                    } else {
                        outline.collapseItem(item)
                    }
                }
            }
            walk(roots)
        }

        /// 重新配置全部已经建好的行（包括可见区外预先建好的，它们滚进来时不再调 `viewFor`）
        private func refreshVisibleCells() {
            guard let outline else { return }
            outline.enumerateAvailableRowViews { rowView, row in
                guard let item = outline.item(atRow: row) as? SidebarItem,
                    let cell = rowView.view(atColumn: 0) as? SidebarCellView
                else { return }
                self.configure(cell, for: item, row: row)
            }
        }

        // MARK: 选中

        private func applySelection(_ destination: SidebarDestination?) {
            guard let outline else { return }
            let current = (outline.item(atRow: outline.selectedRow) as? SidebarItem)?.destination
            guard current != destination else { return }
            isApplyingSelection = true
            defer { isApplyingSelection = false }
            guard let destination, let target = find(destination, in: roots) else {
                outline.deselectAll(nil)
                return
            }
            // 选中折叠起来的子笔记本时，先展开上级
            for ancestor in ancestors(of: target) where !outline.isItemExpanded(ancestor) {
                outline.expandItem(ancestor)
                noteExpanded(ancestor, true)
            }
            let row = outline.row(forItem: target)
            guard row >= 0 else { return }
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            outline.scrollRowToVisible(row)
        }

        private func find(_ destination: SidebarDestination, in items: [SidebarItem]) -> SidebarItem? {
            for item in items {
                if item.destination == destination { return item }
                if let found = find(destination, in: item.children) { return found }
            }
            return nil
        }

        private func ancestors(of target: SidebarItem) -> [SidebarItem] {
            func path(in items: [SidebarItem]) -> [SidebarItem]? {
                for item in items {
                    if item === target { return [] }
                    if let sub = path(in: item.children) { return [item] + sub }
                }
                return nil
            }
            return path(in: roots) ?? []
        }

        private func noteExpanded(_ item: SidebarItem, _ expanded: Bool) {
            if case .destination(.tag) = item.kind {
                if expanded { expandedTagKeys.insert(item.key) } else { expandedTagKeys.remove(item.key) }
            } else {
                if expanded { collapsedKeys.remove(item.key) } else { collapsedKeys.insert(item.key) }
            }
        }

        // MARK: NSOutlineViewDataSource

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            guard let item = item as? SidebarItem else { return roots.count }
            return item.children.count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            guard let item = item as? SidebarItem else { return roots[index] }
            return item.children[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            !((item as? SidebarItem)?.children.isEmpty ?? true)
        }

        // MARK: NSOutlineViewDelegate

        func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
            switch (item as? SidebarItem)?.kind {
            case .header: SidebarLayout.headerHeight
            case .spacer: SidebarLayout.spacerHeight
            default: SidebarLayout.rowHeight
            }
        }

        func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
            let identifier = NSUserInterfaceItemIdentifier("SidebarRow")
            let rowView =
                outlineView.makeView(withIdentifier: identifier, owner: nil) as? SidebarRowView
                ?? SidebarRowView()
            rowView.identifier = identifier
            rowView.isSelectableRow = (item as? SidebarItem)?.destination != nil
            return rowView
        }

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let item = item as? SidebarItem else { return nil }
            let cell =
                outlineView.makeView(withIdentifier: SidebarCellView.identifier, owner: nil) as? SidebarCellView
                ?? SidebarCellView()
            cell.identifier = SidebarCellView.identifier
            configure(cell, for: item, row: outlineView.row(forItem: item))
            return cell
        }

        private func configure(_ cell: SidebarCellView, for item: SidebarItem, row: Int) {
            guard let outline else { return }
            let level = max(outline.level(forItem: item), 0)
            cell.configure(
                item: item,
                level: level,
                isExpandable: !item.children.isEmpty,
                isExpanded: outline.isItemExpanded(item),
                onToggle: { [weak self, weak item] in
                    guard let self, let item, let outline = self.outline else { return }
                    if outline.isItemExpanded(item) {
                        outline.collapseItem(item)
                    } else {
                        outline.expandItem(item)
                    }
                },
                onAdd: { [weak self] in self?.parent?.onNewNotebook(nil) }
            )
            if row >= 0, let rowView = outline.rowView(atRow: row, makeIfNecessary: false) as? SidebarRowView {
                rowView.updateCellState()
            }
        }

        func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
            (item as? SidebarItem)?.destination != nil
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !isApplyingSelection, let outline,
                let destination = (outline.item(atRow: outline.selectedRow) as? SidebarItem)?.destination
            else { return }
            parent?.onSelect(destination)
        }

        func outlineView(_ outlineView: NSOutlineView, typeSelectStringFor tableColumn: NSTableColumn?, item: Any)
            -> String?
        {
            guard let item = item as? SidebarItem, item.destination != nil else { return nil }
            return item.title
        }

        func outlineViewItemDidExpand(_ notification: Notification) {
            expansionChanged(notification, expanded: true)
        }

        func outlineViewItemDidCollapse(_ notification: Notification) {
            expansionChanged(notification, expanded: false)
        }

        private func expansionChanged(_ notification: Notification, expanded: Bool) {
            guard let item = notification.userInfo?["NSObject"] as? SidebarItem, let outline else { return }
            noteExpanded(item, expanded)
            let row = outline.row(forItem: item)
            if row >= 0, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCellView {
                cell.setExpanded(expanded)
            }
        }

        // MARK: 右键菜单

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let outline, outline.clickedRow >= 0,
                let item = outline.item(atRow: outline.clickedRow) as? SidebarItem
            else { return }
            switch item.kind {
            case .destination(.notebook(let id)):
                menu.addItem(ClosureMenuItem(title: "新建笔记") { [weak self] in self?.parent?.onNewNote(id) })
                menu.addItem(ClosureMenuItem(title: "新建子笔记本…") { [weak self] in self?.parent?.onNewNotebook(id) })
            case .header(.notebooks):
                menu.addItem(ClosureMenuItem(title: "新建笔记本…") { [weak self] in self?.parent?.onNewNotebook(nil) })
            default:
                break
            }
        }
    }
}

/// 侧栏的尺寸（docs/04 第 3.5 节）。布局尺寸，直接写数字。
enum SidebarLayout {
    /// 行距
    static let rowHeight: CGFloat = 32
    /// 选中底色的高
    static let selectionHeight: CGFloat = 30
    /// 选中底色左右的缩进
    static let selectionInset: CGFloat = 16
    /// 分组标题行（“笔记本”“标签”）
    static let headerHeight: CGFloat = 34
    /// “废纸篓”前面空的一行
    static let spacerHeight: CGFloat = 32
    /// 每一级缩进
    static let indentPerLevel: CGFloat = 16
}

/// 侧栏的一行。`NSOutlineView` 按对象记展开和选中，所以同一个 key 一直用同一个对象。
@MainActor
final class SidebarItem: NSObject {
    enum Header { case notebooks, tags }
    enum Kind: Equatable {
        case destination(SidebarDestination)
        case header(Header)
        case spacer
    }

    let key: String
    var kind: Kind
    var title = ""
    var symbol: String?
    var count = 0
    var children: [SidebarItem] = []

    init(key: String, kind: Kind) {
        self.key = key
        self.kind = kind
    }

    var destination: SidebarDestination? {
        if case .destination(let destination) = kind { return destination }
        return nil
    }

    /// 树的形状（不含名字和篇数）：形状没变时只刷新看得见的行。
    var structureSignature: String {
        children.isEmpty ? key : "\(key)[\(children.map(\.structureSignature).joined(separator: ","))]"
    }
}

/// 不用 `NSOutlineView` 自己的缩进和三角：行内容占满整行，缩进和箭头由 `SidebarCellView` 自己排。
final class SidebarOutlineView: NSOutlineView {
    override func frameOfOutlineCell(atRow row: Int) -> NSRect { .zero }

    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        let rowRect = rect(ofRow: row)
        return NSRect(x: 0, y: rowRect.minY, width: bounds.width, height: rowRect.height)
    }
}

/// 侧栏的行视图：自己画选中、悬停（docs/04 第 4.1 节）。选中时文字不变色。
final class SidebarRowView: NSTableRowView {
    var isSelectableRow = true
    private var isHovered = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }
    private var trackingArea: NSTrackingArea?
    private var windowObservers: [NSObjectProtocol] = []

    /// 选中时不让 AppKit 把行里的文字换成白色
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override var isSelected: Bool {
        didSet { updateCellState() }
    }

    /// 单元格可能在行视图设好选中之后才放进来（复用别的行的单元格时），放进来时按这一行的状态刷新
    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        if subview is SidebarCellView { updateCellState() }
    }

    override var isEmphasized: Bool {
        didSet {
            updateCellState()
            needsDisplay = true
        }
    }

    private var highlightRect: NSRect {
        let inset = (bounds.height - SidebarLayout.selectionHeight) / 2
        return bounds.insetBy(dx: SidebarLayout.selectionInset, dy: max(inset, 0))
    }

    override func drawSelection(in dirtyRect: NSRect) {
        // isEmphasized：这张表是第一响应者，并且窗口在前台
        let fill: NoteColor = isEmphasized ? .selectedBackground : .selectedBackgroundUnfocused
        fill.nsColor.setFill()
        NSBezierPath(roundedRect: highlightRect, xRadius: NoteRadius.medium, yRadius: NoteRadius.medium).fill()
    }

    override func drawBackground(in dirtyRect: NSRect) {
        guard isHovered, !isSelected, isSelectableRow else { return }
        NoteColor.hoverBackground.nsColor.setFill()
        NSBezierPath(roundedRect: highlightRect, xRadius: NoteRadius.medium, yRadius: NoteRadius.medium).fill()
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

    /// 窗口到前台、后台时图标颜色要变（docs/04 第 3.7 节）
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            windowObservers.append(
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.updateCellState()
                        self?.needsDisplay = true
                    }
                })
        }
    }

    func updateCellState() {
        guard numberOfColumns > 0, let cell = view(atColumn: 0) as? SidebarCellView else { return }
        cell.applyState(selected: isSelected, windowIsKey: window?.isKeyWindow ?? false)
    }
}

/// 侧栏一行的内容：折叠箭头、图标（标签是 `#`）、名字、篇数；分组标题行是标题和 ＋。
final class SidebarCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("SidebarCell")

    private let disclosure = NSButton()
    private let icon = NSImageView()
    private let hashLabel = NSTextField(labelWithString: "#")
    private let title = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let addButton = NSButton()
    private var leading: NSLayoutConstraint?
    private var titleAfterIcon: NSLayoutConstraint?
    private var titleAtIcon: NSLayoutConstraint?
    private var kind: SidebarItem.Kind = .spacer
    private var symbol: String?
    private var onToggle: (() -> Void)?
    private var onAdd: (() -> Void)?
    private var isSelected = false
    private var windowIsKey = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setUp()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SidebarCellView 不支持 NSCoder")
    }

    private func setUp() {
        disclosure.isBordered = false
        disclosure.imagePosition = .imageOnly
        disclosure.setButtonType(.momentaryChange)
        disclosure.target = self
        disclosure.action = #selector(toggle)
        disclosure.contentTintColor = NoteColor.tertiaryText.nsColor
        disclosure.refusesFirstResponder = true

        icon.imageScaling = .scaleNone
        icon.setAccessibilityElement(false)

        hashLabel.font = NoteFont.headline.nsFont
        hashLabel.textColor = NoteColor.accent.nsColor
        hashLabel.alignment = .center
        hashLabel.setAccessibilityElement(false)

        title.font = NoteFont.body.nsFont
        title.textColor = NoteColor.primaryText.nsColor
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textField = title

        countLabel.font = NoteFont.caption.nsFont.monospacedDigitVariant
        countLabel.textColor = NoteColor.secondaryText.nsColor
        countLabel.alignment = .right
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        countLabel.setAccessibilityElement(false)

        addButton.isBordered = false
        addButton.imagePosition = .imageOnly
        addButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "新建笔记本")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        addButton.contentTintColor = NoteColor.tertiaryText.nsColor
        addButton.target = self
        addButton.action = #selector(add)
        addButton.toolTip = "新建笔记本（⇧⌘N）"
        addButton.setAccessibilityLabel("新建笔记本")
        addButton.refusesFirstResponder = true

        for view in [disclosure, icon, hashLabel, title, countLabel, addButton] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        // 底色左边留 11 再放图标、右边留 10 再放数量（docs/04 第 3.5 节）；箭头放在图标左边
        let leading = disclosure.leadingAnchor.constraint(equalTo: leadingAnchor)
        self.leading = leading
        // 分组标题和图标对齐，其他行的名字跟在图标后面
        titleAfterIcon = title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: NoteSpacing.xs)
        titleAtIcon = title.leadingAnchor.constraint(equalTo: icon.leadingAnchor)
        titleAfterIcon?.isActive = true
        NSLayoutConstraint.activate([
            leading,
            disclosure.widthAnchor.constraint(equalToConstant: 12),
            disclosure.heightAnchor.constraint(equalToConstant: 20),
            disclosure.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.leadingAnchor.constraint(equalTo: disclosure.trailingAnchor, constant: NoteSpacing.xs),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            hashLabel.centerXAnchor.constraint(equalTo: icon.centerXAnchor),
            hashLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            countLabel.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: NoteSpacing.xs),
            countLabel.trailingAnchor.constraint(
                equalTo: trailingAnchor, constant: -(SidebarLayout.selectionInset + 10)),
            countLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            addButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(SidebarLayout.selectionInset + 6)),
            addButton.widthAnchor.constraint(equalToConstant: 24),
            addButton.heightAnchor.constraint(equalToConstant: 24),
            addButton.lastBaselineAnchor.constraint(equalTo: title.lastBaselineAnchor),
        ])
    }

    func configure(
        item: SidebarItem, level: Int, isExpandable: Bool, isExpanded: Bool,
        onToggle: @escaping () -> Void, onAdd: @escaping () -> Void
    ) {
        kind = item.kind
        symbol = item.symbol
        self.onToggle = onToggle
        self.onAdd = onAdd
        let isHeader: Bool
        if case .header = item.kind { isHeader = true } else { isHeader = false }
        let isSpacer = item.kind == .spacer

        leading?.constant = SidebarLayout.selectionInset + 2 + CGFloat(level) * SidebarLayout.indentPerLevel
        disclosure.isHidden = !isExpandable
        setExpanded(isExpanded)
        disclosure.setAccessibilityLabel(isExpanded ? "折叠\(item.title)" : "展开\(item.title)")

        let isTag: Bool
        if case .destination(.tag) = item.kind { isTag = true } else { isTag = false }
        hashLabel.isHidden = !isTag
        icon.isHidden = isTag || isHeader || isSpacer || item.symbol == nil

        title.isHidden = isSpacer
        // 先停掉旧的再启用新的，免得两条同时生效
        if isHeader {
            titleAfterIcon?.isActive = false
            titleAtIcon?.isActive = true
        } else {
            titleAtIcon?.isActive = false
            titleAfterIcon?.isActive = true
        }
        if isHeader {
            let attributed = NSAttributedString(
                string: item.title,
                attributes: [
                    .font: NoteFont.groupLabel.nsFont,
                    .foregroundColor: NoteColor.tertiaryText.nsColor,
                    .kern: NoteFont.groupLabel.tracking,
                ])
            title.attributedStringValue = attributed
            title.setAccessibilityLabel(item.title)
            title.setAccessibilityRole(.staticText)
        } else {
            title.stringValue = item.title
            title.setAccessibilityLabel(item.count > 0 ? "\(item.title)，\(item.count) 篇" : item.title)
        }
        countLabel.isHidden = isHeader || isSpacer || item.count == 0
        countLabel.stringValue = item.count > 0 ? "\(item.count)" : ""
        addButton.isHidden = item.kind != .header(.notebooks)
        applyState(selected: isSelected, windowIsKey: windowIsKey)
    }

    func setExpanded(_ expanded: Bool) {
        disclosure.image = NSImage(
            systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil
        )?
        .withSymbolConfiguration(.init(pointSize: 9, weight: .bold))
    }

    /// 选中和窗口前后台下的图标颜色、字重（docs/04 第 3.7、4.1 节）。文字颜色始终是墨色。
    func applyState(selected: Bool, windowIsKey: Bool) {
        isSelected = selected
        self.windowIsKey = windowIsKey
        if case .header = kind { return }
        let iconColor: NoteColor = selected && windowIsKey ? .accent : .secondaryText
        if let symbol {
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        }
        icon.contentTintColor = iconColor.nsColor
        title.font = selected ? NoteFont.body.nsFont.semiboldVariant : NoteFont.body.nsFont
        title.textColor = NoteColor.primaryText.nsColor
    }

    @objc private func toggle() { onToggle?() }
    @objc private func add() { onAdd?() }
}

/// 用闭包响应的菜单项。
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, keyEquivalent: String = "", handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: keyEquivalent)
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("ClosureMenuItem 不支持 NSCoder")
    }

    @objc private func run() { handler() }
}

extension NSFont {
    /// 同一个字号的中粗（侧栏选中行的文字）。
    var semiboldVariant: NSFont {
        let descriptor = fontDescriptor.addingAttributes([
            .traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.semibold]
        ])
        return NSFont(descriptor: descriptor, size: pointSize) ?? self
    }

    /// 数字等宽（篇数）。
    var monospacedDigitVariant: NSFont {
        let descriptor = fontDescriptor.addingAttributes([
            .featureSettings: [
                [
                    NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                    NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector,
                ]
            ]
        ])
        return NSFont(descriptor: descriptor, size: pointSize) ?? self
    }
}
