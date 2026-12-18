import NoteCore
import SwiftUI

/// 主窗口根视图：三栏 NavigationSplitView（侧栏 / 笔记列表 / 编辑区）。
struct RootView: View {
    @Environment(\.dependencies) private var dependencies
    @Environment(\.shellModelRegistry) private var registry
    @State private var model: AppShellModel?

    var body: some View {
        Group {
            if let model {
                AppShellView(model: model)
            } else {
                ProgressView("正在加载笔记库…")
            }
        }
        .task {
            if model == nil, let dependencies {
                let created = AppShellModel(dependencies: dependencies)
                registry?.register(created)
                model = created
            }
        }
        // 退出前要等每个窗口写完（AppDelegate.applicationShouldTerminate），关窗口时先把这个窗口的写完
        .onAppear { if let model { registry?.register(model) } }
        .onDisappear { if let model { registry?.windowClosed(model) } }
    }
}

private struct AppShellView: View {
    @Bindable var model: AppShellModel
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var newNotebookName: String = ""

    /// “永久删除“周会纪要”？”或“永久删除这 3 篇笔记？”（docs/04 第 5.7 节：写明篇数和不能撤销）
    private var permanentDeleteTitle: String {
        let notes = model.pendingPermanentDelete
        if notes.count == 1, let note = notes.first {
            return "永久删除“\(note.title.isEmpty ? "未命名笔记" : note.title)”？"
        }
        return "永久删除这 \(notes.count) 篇笔记？"
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(model: model)
                // 栏宽写在这里：写在各栏自己的 body 里时侧栏的宽度不生效（实机看到侧栏只有 145pt）
                .navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 300)
        } content: {
            NoteListView(model: model)
                .navigationSplitViewColumnWidth(min: 250, ideal: 330, max: 420)
        } detail: {
            NoteDetailView(model: model)
                .navigationSplitViewColumnWidth(min: 420, ideal: 700)
        }
        .searchable(text: $model.searchText, isPresented: $model.isSearchPresented, placement: .toolbar, prompt: "搜索")
        .focusedSceneValue(\.shellModel, model)
        .task {
            await model.prepareFirstLaunchIfNeeded()
            await model.loadNotebooks()
        }
        .task { await model.observeAllActive() }
        .task { await model.observeTrash() }
        .task { await model.observeCounts() }
        .task(id: model.scopeTaskKey) { await model.observeCurrentList() }
        .task(id: model.selectedNoteID) { await model.observeSelectedNoteDetail() }
        .onDisappear { model.flushAllPendingTitles() }
        .alert("新建笔记本", isPresented: $model.isPresentingNewNotebook) {
            TextField("笔记本名称", text: $newNotebookName)
            Button("取消", role: .cancel) { newNotebookName = "" }
            Button("创建") {
                let name = newNotebookName
                let parentID = model.newNotebookParentID
                newNotebookName = ""
                Task { await model.createNotebook(name: name, parentID: parentID) }
            }
        } message: {
            if let parentID = model.newNotebookParentID, let parentName = model.notebookName(for: parentID) {
                Text("将创建在“\(parentName)”下。")
            }
        }
        .alert(
            permanentDeleteTitle,
            isPresented: Binding(
                get: { !model.pendingPermanentDelete.isEmpty },
                set: { if !$0 { model.pendingPermanentDelete = [] } }
            )
        ) {
            Button("取消", role: .cancel) {}
            // 点按钮时弹窗先关掉（isPresented 的 set 会清空待删列表），所以要删的笔记在弹窗显示时就记下
            Button("永久删除", role: .destructive) { [targets = model.pendingPermanentDelete] in
                Task { await model.deletePermanentlyFromList(targets.map(\.id)) }
            }
        } message: {
            Text("删除后不能撤销。")
        }
        .alert(
            "操作失败",
            isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } }
            )
        ) {
            Button("好", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

#Preview {
    PreviewHost()
        .frame(width: 1100, height: 700)
}

private struct PreviewHost: View {
    @State private var dependencies: AppDependencies?

    var body: some View {
        Group {
            if let dependencies {
                RootView().environment(\.dependencies, dependencies)
            } else {
                ProgressView()
            }
        }
        .task {
            if dependencies == nil {
                dependencies = await AppDependencies.preview()
            }
        }
    }
}
