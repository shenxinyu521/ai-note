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

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(model: model)
        } content: {
            NoteListView(model: model)
        } detail: {
            NoteDetailView(model: model)
        }
        .searchable(text: $model.searchText, isPresented: $model.isSearchPresented, prompt: "搜索笔记")
        .toolbar { shellToolbar }
        .focusedSceneValue(\.shellModel, model)
        .task { await model.loadNotebooks() }
        .task { await model.observeAllActive() }
        .task { await model.observeTrash() }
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
            "永久删除笔记？",
            isPresented: Binding(
                get: { model.pendingPermanentDelete != nil },
                set: { if !$0 { model.pendingPermanentDelete = nil } }
            ),
            presenting: model.pendingPermanentDelete
        ) { note in
            Button("取消", role: .cancel) {}
            Button("永久删除", role: .destructive) {
                Task { await model.deletePermanently(note.id) }
            }
        } message: { note in
            Text("“\(note.title.isEmpty ? "未命名笔记" : note.title)”将被永久删除，且无法恢复。")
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

    @ToolbarContentBuilder
    private var shellToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                Button("新建文字笔记", systemImage: NoteKind.document.systemImage) {
                    Task { await model.createNote(kind: .document) }
                }
                Button("新建手写笔记", systemImage: NoteKind.handwriting.systemImage) {
                    Task { await model.createNote(kind: .handwriting) }
                }
                Button("新建白板", systemImage: NoteKind.whiteboard.systemImage) {
                    Task { await model.createNote(kind: .whiteboard) }
                }
            } label: {
                Label("新建笔记", systemImage: "square.and.pencil")
            } primaryAction: {
                Task { await model.createNote(kind: .document) }
            }
            .help("新建文字笔记（⌘N）")

            Menu {
                Section("排序") {
                    Picker("排序", selection: $model.sort) {
                        Text("按更新时间").tag(NoteQuery.Sort.updatedDescending)
                        Text("按创建时间").tag(NoteQuery.Sort.createdDescending)
                        Text("按标题").tag(NoteQuery.Sort.titleAscending)
                    }
                }
                Section("类型筛选") {
                    Picker("类型筛选", selection: $model.kindFilter) {
                        Text("全部类型").tag(NoteKind?.none)
                        ForEach(NoteKind.allCases, id: \.self) { kind in
                            Text(kind.displayName).tag(NoteKind?.some(kind))
                        }
                    }
                }
            } label: {
                Label("排序与筛选", systemImage: "line.3.horizontal.decrease.circle")
            }
            .help("排序与筛选")

            if let note = model.selectedNote {
                if note.isTrashed {
                    Button {
                        Task { await model.restore(note.id) }
                    } label: {
                        Label("恢复", systemImage: "arrow.uturn.backward")
                    }
                    .help("从废纸篓恢复（⇧⌘R）")
                } else {
                    Button {
                        Task { await model.togglePin(note.id) }
                    } label: {
                        Label(note.isPinned ? "取消置顶" : "置顶", systemImage: note.isPinned ? "pin.slash" : "pin")
                    }
                    .help(note.isPinned ? "取消置顶（⇧⌘P）" : "置顶（⇧⌘P）")

                    Button(role: .destructive) {
                        Task { await model.moveToTrash(note.id) }
                    } label: {
                        Label("移至废纸篓", systemImage: "trash")
                    }
                    .help("移至废纸篓（⇧⌘⌫）")
                }
            }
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
