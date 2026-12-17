import NoteCore
import NoteDesign
import SwiftUI

/// 侧栏（docs/04 第 2 节）：全部笔记、置顶、笔记本树、标签树、废纸篓。行是 AppKit 的 `NSOutlineView`（`SidebarOutline`）。
struct SidebarView: View {
    @Bindable var model: AppShellModel

    var body: some View {
        SidebarOutline(
            snapshot: model.sidebarSnapshot,
            selection: model.selection,
            onSelect: { model.selection = $0 },
            onNewNotebook: { parentID in
                model.newNotebookParentID = parentID
                model.isPresentingNewNotebook = true
            },
            onNewNote: { notebookID in
                model.selection = .notebook(notebookID)
                Task { await model.createNote(kind: .document) }
            }
        )
        .background(NoteColor.sidebarBackground)
        .navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 300)
        // 效果图里侧栏上方没有按钮；显示、隐藏侧栏用 ⌃⌘S 或“显示”菜单（docs/04 第 8 节第 6 条）
        .toolbar(removing: .sidebarToggle)
    }
}
