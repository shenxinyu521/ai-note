import AppKit
import NoteCore
import NoteDesign
import SwiftUI

/// 笔记列表栏：卡片列表（`NoteListTable`）、空状态、栏上方的“排序”“新建”和标题（docs/04 第 2 节）。
struct NoteListView: View {
    @Bindable var model: AppShellModel

    var body: some View {
        VStack(spacing: 0) {
            // 筛选条只在搜索时出现，平时不占地方（docs/04 第 5.2 节）
            if model.isSearching { SearchFilterBar(model: model) }
            list
                .overlay {
                    if model.notes.isEmpty { emptyState }
                }
        }
        .background(NoteColor.listBackground)
        .navigationTitle(listTitle)
        .navigationSubtitle(listSubtitle)
        .toolbar { listToolbar }
    }

    private var list: some View {
        // 每分钟刷新一次“18 分钟前”这类时间
        TimelineView(.everyMinute) { context in
            NoteListTable(
                rows: model.listRows(now: context.date),
                selection: model.selectedNoteIDs,
                primary: model.selectedNoteID,
                now: context.date,
                onSelectionChange: { ids, primary in model.selectNotes(ids, primary: primary) },
                onFocusChange: { focused in
                    if model.isListFocused != focused { model.isListFocused = focused }
                },
                onDeleteKey: {
                    guard model.activeDestination != .trash else { return }
                    Task { await model.moveSelectionToTrash() }
                },
                onReturnKey: { model.send(.focus) },
                onFindKey: { model.send(.find) },
                onEscapeKey: {
                    guard model.isSearching else { return false }
                    model.cancelSearch()
                    return true
                },
                menuItems: contextMenuItems,
                thumbnails: model.thumbnails
            )
        }
    }

    private var trimmedSearch: String { model.trimmedSearchText }

    private var listTitle: String {
        trimmedSearch.isEmpty ? model.navigationTitle : "搜索“\(trimmedSearch)”"
    }

    /// 搜索时写一共搜到几篇；结果只列最相关的前 `SearchQuery.limit` 篇，搜到的更多时写明只列了几篇
    private var listSubtitle: String {
        guard !trimmedSearch.isEmpty else { return "\(model.notes.count) 篇" }
        let shown = model.notes.count
        let total = max(model.searchTotalCount, shown)
        return total > shown ? "找到 \(total) 篇，显示前 \(shown) 篇" : "找到 \(total) 篇"
    }

    // MARK: 工具栏

    @ToolbarContentBuilder
    private var listToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                Picker("排序方式", selection: $model.sort) {
                    ForEach(NoteSortOption.allCases) { option in
                        Text(option.title).tag(option.sort)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Label("排序", systemImage: "arrow.up.arrow.down")
            }
            .help("排序方式")

            Menu {
                Button("文字笔记", systemImage: NoteKind.document.systemImage) {
                    Task { await model.createNote(kind: .document) }
                }
                Button("手写笔记", systemImage: NoteKind.handwriting.systemImage) {
                    Task { await model.createNote(kind: .handwriting) }
                }
            } label: {
                Label("新建", systemImage: "square.and.pencil")
            } primaryAction: {
                Task { await model.createNote(kind: .document) }
            }
            .help("新建文字笔记（⌘N）")
        }
    }

    // MARK: 右键菜单

    private func contextMenuItems(for ids: [NoteID]) -> [NSMenuItem] {
        if model.activeDestination == .trash {
            return [
                ClosureMenuItem(title: "恢复") { Task { await model.restoreFromList(ids) } },
                ClosureMenuItem(title: "永久删除…") { model.requestPermanentDelete(ids) },
            ]
        }
        let pin = model.shouldPin(ids)
        return [
            ClosureMenuItem(title: pin ? "置顶" : "取消置顶") { Task { await model.togglePin(ids) } },
            .separator(),
            ClosureMenuItem(title: "移到废纸篓") { Task { await model.moveToTrashFromList(ids) } },
        ]
    }

    // MARK: 空状态（docs/04 第 5.8 节）

    @ViewBuilder
    private var emptyState: some View {
        if !trimmedSearch.isEmpty {
            if model.searchFilter.isEmpty {
                ListEmptyState(
                    symbol: "magnifyingglass", title: "没有找到“\(trimmedSearch)”", message: "换个说法试试。")
            } else {
                ListEmptyState(
                    symbol: "magnifyingglass", title: "没有找到“\(trimmedSearch)”", message: "换个说法试试，或者清除筛选条件再搜。",
                    action: ("清除筛选", { model.clearSearchFilter() }))
            }
        } else {
            switch model.activeDestination {
            case .trash:
                ListEmptyState(symbol: "trash", title: "废纸篓是空的", message: "删除的笔记会放在这里，恢复后可以接着编辑。")
            case .pinned:
                ListEmptyState(
                    symbol: "pin", title: "没有置顶的笔记", message: "在笔记上右键选“置顶”，或者按 ⌥⌘P。")
            default:
                ListEmptyState(
                    symbol: "square.and.pencil", title: "还没有笔记", message: "按 ⌘N 新建一篇。",
                    action: ("新建笔记", { Task { await model.createNote(kind: .document) } }))
            }
        }
    }
}

/// 排序菜单里的选项
enum NoteSortOption: CaseIterable, Identifiable {
    case updated, created, title

    var id: Self { self }

    var sort: NoteQuery.Sort {
        switch self {
        case .updated: .updatedDescending
        case .created: .createdDescending
        case .title: .titleAscending
        }
    }

    var title: String {
        switch self {
        case .updated: "修改时间"
        case .created: "创建时间"
        case .title: "标题"
        }
    }
}

/// 列表栏正中的空状态：56pt 的 `accentBackground` 圆底配 `accent` 图标、14pt 中粗标题、12pt 说明、小号突出按钮。
struct ListEmptyState: View {
    let symbol: String
    let title: String
    let message: String
    var action: (title: String, run: () -> Void)?

    var body: some View {
        VStack(spacing: NoteSpacing.sm) {
            Image(systemName: symbol)
                .resizable()
                .scaledToFit()
                .fontWeight(.light)
                .frame(width: 24, height: 24)
                .foregroundStyle(NoteColor.accent)
                .frame(width: 56, height: 56)
                .background(Circle().fill(NoteColor.accentBackground))
                .padding(.bottom, NoteSpacing.xs)
                .accessibilityHidden(true)
            Text(title)
                .font(NoteFont.headline.font)
                .foregroundStyle(NoteColor.primaryText)
                .multilineTextAlignment(.center)
            Text(message)
                .font(NoteFont.callout.font)
                .foregroundStyle(NoteColor.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 230)
            if let action {
                Button(action.title, action: action.run)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .noteFillTint()
                    .padding(.top, NoteSpacing.xs)
            }
        }
        .padding(NoteSpacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}
