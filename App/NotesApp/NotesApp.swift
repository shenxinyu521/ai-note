import NoteCore
import SwiftUI

@main
struct NotesApp: App {
    @State private var dependencies: AppDependencies?

    var body: some Scene {
        WindowGroup {
            Group {
                if let dependencies {
                    RootView()
                        .environment(\.dependencies, dependencies)
                } else {
                    ProgressView()
                }
            }
            .frame(minWidth: 900, minHeight: 600)
            .task {
                if dependencies == nil {
                    dependencies = await AppDependencies.make()
                }
            }
        }
        .commands {
            AppShellCommands()
        }
    }
}

private struct AppShellCommands: Commands {
    @FocusedValue(\.shellModel) private var model

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("新建文字笔记") {
                guard let model else { return }
                Task { await model.createNote(kind: .document) }
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(model == nil)

            Button("新建手写笔记") {
                guard let model else { return }
                Task { await model.createNote(kind: .handwriting) }
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(model == nil)

            Button("新建白板") {
                guard let model else { return }
                Task { await model.createNote(kind: .whiteboard) }
            }
            .keyboardShortcut("n", modifiers: [.command, .option])
            .disabled(model == nil)

            Divider()

            Button("新建笔记本…") {
                model?.newNotebookParentID = nil
                model?.isPresentingNewNotebook = true
            }
            .keyboardShortcut("n", modifiers: [.command, .shift, .option])
            .disabled(model == nil)
        }

        CommandMenu("笔记") {
            let selected = model?.selectedNote

            Button(selected?.isPinned == true ? "取消置顶" : "置顶笔记") {
                guard let model, let selected else { return }
                Task { await model.togglePin(selected.id) }
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(selected == nil || selected?.isTrashed == true)

            if selected?.isTrashed == true {
                Button("恢复笔记") {
                    guard let model, let selected else { return }
                    Task { await model.restore(selected.id) }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])

                Button("永久删除…") {
                    model?.pendingPermanentDelete = selected
                }
            } else {
                Button("移至废纸篓") {
                    guard let model, let selected else { return }
                    Task { await model.moveToTrash(selected.id) }
                }
                .keyboardShortcut(.delete, modifiers: [.command, .shift])
                .disabled(selected == nil)
            }

            Divider()

            Button("搜索笔记") {
                model?.isSearchPresented = true
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(model == nil)
        }

        CommandGroup(after: .sidebar) {
            Divider()
            Button("全部笔记") { model?.selection = .all }
                .keyboardShortcut("1", modifiers: .command)
                .disabled(model == nil)
            Button("置顶") { model?.selection = .pinned }
                .keyboardShortcut("2", modifiers: .command)
                .disabled(model == nil)
            Button("废纸篓") { model?.selection = .trash }
                .keyboardShortcut("3", modifiers: .command)
                .disabled(model == nil)
        }
    }
}
