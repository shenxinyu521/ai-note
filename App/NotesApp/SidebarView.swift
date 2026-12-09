import NoteCore
import SwiftUI

struct SidebarView: View {
    @Bindable var model: AppShellModel

    var body: some View {
        List(selection: $model.selection) {
            Section {
                Label("全部笔记", systemImage: "tray.full")
                    .badge(model.allActiveNotes.count)
                    .tag(SidebarDestination.all)

                Label("置顶", systemImage: "pin")
                    .badge(model.pinnedCount)
                    .tag(SidebarDestination.pinned)

                Label("废纸篓", systemImage: "trash")
                    .badge(model.trashedNotes.count)
                    .tag(SidebarDestination.trash)
            }

            Section {
                OutlineGroup(model.notebookTree, children: \.children) { node in
                    Label(node.notebook.name, systemImage: "folder")
                        .badge(model.noteCount(in: node.id))
                        .tag(SidebarDestination.notebook(node.id))
                        .contextMenu {
                            Button("新建子笔记本…") {
                                model.newNotebookParentID = node.id
                                model.isPresentingNewNotebook = true
                            }
                        }
                }
            } header: {
                HStack {
                    Text("笔记本")
                    Spacer()
                    Button {
                        model.newNotebookParentID = nil
                        model.isPresentingNewNotebook = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.plain)
                    .help("新建笔记本")
                }
            }

            if !model.tagTree.isEmpty {
                Section("标签") {
                    OutlineGroup(model.tagTree, children: \.children) { node in
                        Label(node.name, systemImage: "number")
                            .badge(node.count)
                            .tag(SidebarDestination.tag(node.id))
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 300)
    }
}
