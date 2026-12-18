import Foundation
import NoteCore

/// 搜索筛选条上的条件（docs/04 第 5.2 节）。各项之间是“并且”，nil 表示这一项不限。
/// 换成契约里的 `SearchFilter` 见 `AppShellModel.searchQuery(text:now:)`。
struct SearchFilterState: Hashable {
    var notebook: NotebookID?
    var tag: String?
    var kind: NoteKind?
    var date: SearchDatePreset = .any

    var isEmpty: Bool { self == SearchFilterState() }
}

/// 筛选条的“日期”。契约只收时间范围，这里按当前时间换算（`range(now:calendar:)`）。
enum SearchDatePreset: CaseIterable, Hashable {
    case any, today, last7Days, last30Days, thisYear

    var title: String {
        switch self {
        case .any: "任意时间"
        case .today: "今天"
        case .last7Days: "最近 7 天"
        case .last30Days: "最近 30 天"
        case .thisYear: "今年"
        }
    }

    /// 修改时间的范围：从某一天的零点起，没有结尾（别的设备时钟快一点、修改时间在“将来”的笔记也算）。
    /// “最近 7 天”是今天和前 6 天，“最近 30 天”同理。任意时间返回 nil。
    func range(now: Date, calendar: Calendar = .current) -> Range<Date>? {
        let today = calendar.startOfDay(for: now)
        let start: Date?
        switch self {
        case .any: return nil
        case .today: start = today
        case .last7Days: start = calendar.date(byAdding: .day, value: -6, to: today)
        case .last30Days: start = calendar.date(byAdding: .day, value: -29, to: today)
        case .thisYear: start = calendar.dateInterval(of: .year, for: now)?.start
        }
        return (start ?? today)..<Date.distantFuture
    }
}

/// 一段文字和里面要用 `highlight` 底色标出的地方。位置是 UTF-16 的 `NSRange`，直接用在 `NSAttributedString` 上。
struct HighlightedText: Hashable {
    let text: String
    let ranges: [NSRange]

    init(_ text: String, highlights: [Range<String.Index>]) {
        self.text = text
        self.ranges = highlights.map { NSRange($0, in: text) }
    }
}

/// 一条搜索结果在卡片上怎么标（docs/04 第 5.2 节）
struct SearchCardHighlight: Hashable {
    /// 正文命中时的摘要；只有标题命中时是 nil，卡片照常显示正文开头
    let snippet: HighlightedText?
    /// 标题和里面的命中。卡片上的标题和它不一样时（比如正在改标题）不标
    let title: HighlightedText

    init(_ hit: SearchHit) {
        snippet = hit.source == .title ? nil : HighlightedText(hit.snippet, highlights: hit.highlights)
        title = HighlightedText(hit.title, highlights: hit.titleHighlights)
    }
}

/// 筛选条下拉菜单里的一项
struct SearchFilterOption<Value: Hashable>: Identifiable {
    let value: Value
    let title: String
    var id: Value { value }
}

extension AppShellModel {
    /// 正在搜索：搜索词去掉首尾空白后不是空的
    var isSearching: Bool { !trimmedSearchText.isEmpty }

    var trimmedSearchText: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// 搜索框里的词换成契约的查询：筛选条的条件，加上侧栏是不是废纸篓（废纸篓里的只在废纸篓里搜得到）
    func searchQuery(text: String, now: Date) -> SearchQuery {
        let filter = searchFilter
        return SearchQuery(
            text,
            filter: SearchFilter(
                inTrash: activeDestination == .trash, notebook: filter.notebook, tag: filter.tag,
                kinds: filter.kind.map { [$0] }, modified: filter.date.range(now: now)))
    }

    /// 搜索时订阅的列表：搜索结果按笔记 ID 从这里取卡片，所以要包含所有可能搜到的笔记。
    /// 筛选条件可能比侧栏宽（去掉了自动填上的笔记本），所以不用侧栏的范围，取筛选条件里的一个，笔记少一些
    var searchListQuery: NoteQuery {
        let scope: NoteQuery.Scope =
            if activeDestination == .trash {
                .trash
            } else if let notebook = searchFilter.notebook {
                .notebook(notebook, includeDescendants: true)
            } else if let tag = searchFilter.tag {
                .tag(tag)
            } else {
                .all
            }
        return NoteQuery(scope: scope, kinds: searchFilter.kind.map { [$0] }, sort: sort, pinnedFirst: false)
    }

    /// 侧栏选中的笔记本、标签填进筛选条（docs/04 第 5.2 节）：开始搜索时、搜索中换了侧栏时。
    /// 侧栏选的是全部笔记、置顶、废纸篓时两项都清空；类型和日期不动
    func fillSearchFilterFromSidebar() {
        switch activeDestination {
        case .notebook(let id):
            searchFilter.notebook = id
            searchFilter.tag = nil
        case .tag(let tag):
            searchFilter.notebook = nil
            searchFilter.tag = tag
        case .all, .pinned, .trash:
            searchFilter.notebook = nil
            searchFilter.tag = nil
        }
    }

    func clearSearchFilter() {
        searchFilter = SearchFilterState()
    }

    /// esc：清空搜索词，回到搜索前的位置（见 `searchDidEnd`）
    func cancelSearch() {
        searchText = ""
    }

    // MARK: 筛选条的菜单

    /// 笔记本菜单：按侧栏的顺序，子笔记本写成“工作 / 项目 A”
    var notebookFilterOptions: [SearchFilterOption<NotebookID>] {
        var options: [SearchFilterOption<NotebookID>] = []
        func walk(_ nodes: [NotebookNode]) {
            for node in nodes {
                options.append(SearchFilterOption(value: node.id, title: notebookPath(for: node.id)))
                walk(node.children ?? [])
            }
        }
        walk(notebookTree)
        return options
    }

    /// 标签菜单：侧栏标签树里的全部标签（包括只作为上级出现的），按名字排
    var tagFilterOptions: [SearchFilterOption<String>] {
        counts.tags.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { SearchFilterOption(value: $0, title: "#\($0)") }
    }

    /// 类型菜单：白板在 M5 之前不出现（docs/04 第 5.12 节）
    static let kindFilterOptions: [NoteKind] = [.document, .handwriting]

    /// 胶囊上显示的笔记本名：只写它自己的名字
    var searchFilterNotebookName: String? {
        searchFilter.notebook.map { notebookName(for: $0) ?? "笔记本" }
    }
}
