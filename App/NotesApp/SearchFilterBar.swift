import NoteCore
import NoteDesign
import SwiftUI

/// 搜索时列表顶上的筛选条（docs/04 第 5.2 节）：笔记本、标签、类型、日期四个下拉按钮。
/// 选了值的条件是 `accentBackground` 底的胶囊，右边有 × 单独去掉；有条件时最右边是“清除筛选”。
struct SearchFilterBar: View {
    @Bindable var model: AppShellModel

    var body: some View {
        let filter = model.searchFilter
        VStack(spacing: 0) {
            FilterBarLayout(spacing: NoteSpacing.sm, lineSpacing: NoteSpacing.sm, trailsLast: !filter.isEmpty) {
                FilterChip(
                    symbol: "folder", placeholder: "笔记本", value: model.searchFilterNotebookName,
                    clear: { model.searchFilter.notebook = nil }
                ) {
                    Picker("笔记本", selection: $model.searchFilter.notebook) {
                        Text("所有笔记本").tag(NotebookID?.none)
                        ForEach(model.notebookFilterOptions) { option in
                            Text(option.title).tag(Optional(option.value))
                        }
                    }
                }
                FilterChip(
                    symbol: "number", placeholder: "标签", value: filter.tag,
                    clear: { model.searchFilter.tag = nil }
                ) {
                    Picker("标签", selection: $model.searchFilter.tag) {
                        Text("所有标签").tag(String?.none)
                        ForEach(model.tagFilterOptions) { option in
                            Text(option.title).tag(Optional(option.value))
                        }
                    }
                }
                FilterChip(
                    symbol: filter.kind?.systemImage ?? "doc.on.doc", placeholder: "类型",
                    value: filter.kind.map { $0.displayName + "笔记" }, clear: { model.searchFilter.kind = nil }
                ) {
                    Picker("类型", selection: $model.searchFilter.kind) {
                        Text("所有类型").tag(NoteKind?.none)
                        ForEach(AppShellModel.kindFilterOptions, id: \.self) { kind in
                            Label(kind.displayName + "笔记", systemImage: kind.systemImage).tag(Optional(kind))
                        }
                    }
                }
                FilterChip(
                    symbol: "calendar", placeholder: "日期", value: filter.date == .any ? nil : filter.date.title,
                    clear: { model.searchFilter.date = .any }
                ) {
                    Picker("日期", selection: $model.searchFilter.date) {
                        ForEach(SearchDatePreset.allCases, id: \.self) { preset in
                            Text(preset.title).tag(preset)
                        }
                    }
                }
                if !filter.isEmpty {
                    Button("清除筛选") { model.clearSearchFilter() }
                        .buttonStyle(.plain)
                        .font(NoteFont.callout.font)
                        .foregroundStyle(NoteColor.accent)
                        .frame(height: filterChipHeight)
                        .contentShape(Rectangle())
                        .help("去掉全部筛选条件")
                }
            }
            .padding(.horizontal, NoteSpacing.md)
            .padding(.vertical, NoteSpacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)

            Rectangle()
                .fill(NoteColor.separator)
                .frame(height: 1)
        }
        .background(NoteColor.listBackground)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("搜索筛选")
    }
}

/// 筛选条里胶囊和“清除筛选”的高度（布局尺寸）
private let filterChipHeight: CGFloat = 24

/// 筛选条里的一个条件。没选值时是描边的下拉按钮（“# 标签 ⌄”），选了值是 `accentBackground` 底的胶囊，
/// 写着选的值，右边有 ×。点按钮或胶囊都弹出菜单，可以换一个值。
private struct FilterChip<Options: View>: View {
    let symbol: String
    /// 没选值时按钮上的字
    let placeholder: String
    /// 选的值，nil 表示没选
    let value: String?
    let clear: () -> Void
    @ViewBuilder let options: () -> Options

    private var isActive: Bool { value != nil }

    var body: some View {
        HStack(spacing: NoteSpacing.xs) {
            Menu {
                options()
                    .pickerStyle(.inline)
                    .labelsHidden()
            } label: {
                HStack(spacing: NoteSpacing.xs) {
                    Image(systemName: symbol)
                        .imageScale(.small)
                    Text(value ?? placeholder)
                        .lineLimit(1)
                    if !isActive {
                        Image(systemName: "chevron.down")
                            .imageScale(.small)
                            .font(NoteFont.caption.font)
                    }
                }
                .contentShape(Capsule())
                // 图标、字、箭头合成一个元素，不然旁白把每个都读成一个菜单按钮
                .accessibilityElement(children: .combine)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(isActive ? "\(placeholder)：\(value ?? "")，点按更换" : "按\(placeholder)筛选")
            .accessibilityLabel(isActive ? "\(placeholder)：\(value ?? "")" : "按\(placeholder)筛选")

            if isActive {
                Button(action: clear) {
                    Image(systemName: "xmark")
                        .imageScale(.small)
                        .font(NoteFont.caption.font)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("去掉这个条件")
                .accessibilityLabel("去掉\(placeholder)条件")
            }
        }
        .font(NoteFont.callout.font)
        .foregroundStyle(isActive ? NoteColor.accent : NoteColor.secondaryText)
        .padding(.horizontal, NoteSpacing.sm)
        .frame(height: filterChipHeight)
        .background(Capsule().fill(isActive ? NoteColor.accentBackground : NoteColor.cardBackground))
        .overlay(Capsule().strokeBorder(isActive ? NoteColor.selectedBorder : NoteColor.separator))
    }
}

/// 筛选条的排法：从左往右排，排不下就换行。`trailsLast` 时最后一个（“清除筛选”）靠右放在最后一行，
/// 那一行放不下就另起一行靠右（设计稿：第二行左边是“最近 30 天”，右边是“清除筛选”）。
struct FilterBarLayout: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat
    var trailsLast: Bool

    private struct Placement {
        var origin: CGPoint
        var size: CGSize
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let placements = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = placements.map { $0.origin.x + $0.size.width }.max() ?? 0
        let height = placements.map { $0.origin.y + $0.size.height }.max() ?? 0
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let placements = arrange(width: bounds.width, subviews: subviews)
        for (subview, placement) in zip(subviews, placements) {
            subview.place(
                at: CGPoint(x: bounds.minX + placement.origin.x, y: bounds.minY + placement.origin.y),
                proposal: ProposedViewSize(placement.size))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Placement] {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        var placements: [Placement] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        let flowing = trailsLast ? sizes.dropLast() : sizes[...]
        for size in flowing {
            if x > 0, x + size.width > width {
                y += rowHeight + lineSpacing
                x = 0
                rowHeight = 0
            }
            placements.append(Placement(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        if trailsLast, let last = sizes.last {
            // 靠右；这一行放不下就另起一行
            if x > 0, x + last.width > width {
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            let right = width.isFinite ? width - last.width : x
            placements.append(Placement(origin: CGPoint(x: max(right, 0), y: y), size: last))
            rowHeight = max(rowHeight, last.height)
        }
        // 同一行里高度不一样的，竖直居中
        var rows: [CGFloat: CGFloat] = [:]
        for placement in placements {
            rows[placement.origin.y] = max(rows[placement.origin.y] ?? 0, placement.size.height)
        }
        return placements.map { placement in
            var centered = placement
            centered.origin.y += ((rows[placement.origin.y] ?? 0) - placement.size.height) / 2
            return centered
        }
    }
}
