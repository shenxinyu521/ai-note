import AppKit
import NoteCore
import SwiftUI

@main
struct NotesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            LibraryGate(library: appDelegate.library)
                .frame(minWidth: 900, minHeight: 600)
        }
        .commands {
            AppShellCommands()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let library = LibraryController()
    private var isPreparingToTerminate = false

    /// 退出（⌘Q、菜单、注销关机）前先把所有窗口还在防抖里的正文和标题、排队中的写入和手写全部写完，
    /// 写完再退出。有没存上的（写失败、等了太久），先问一下。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard case .ready = library.state else { return .terminateNow }
        guard !isPreparingToTerminate else { return .terminateCancel }
        isPreparingToTerminate = true
        Task {
            let unsaved = await library.registry.flushAll(timeout: .seconds(10))
            let shouldQuit = unsaved.isEmpty || Self.confirmQuitDiscarding(unsaved)
            isPreparingToTerminate = false
            sender.reply(toApplicationShouldTerminate: shouldQuit)
        }
        return .terminateLater
    }

    private static func confirmQuitDiscarding(_ unsaved: [String]) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "有修改还没存上"
        alert.informativeText =
            "\(unsaved.joined(separator: "、"))没能存进笔记库。现在退出，这些修改会丢失；"
            + "不退出的话，它们还在窗口里，可以稍后再试。"
        alert.addButton(withTitle: "不退出")
        let quit = alert.addButton(withTitle: "仍然退出")
        quit.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}

/// 按笔记库的状态显示：正在打开、主界面，或者打不开时的错误页。
private struct LibraryGate: View {
    let library: LibraryController

    var body: some View {
        Group {
            switch library.state {
            case .opening:
                ProgressView("正在打开笔记库…")
            case .ready(let dependencies):
                RootView()
                    .environment(\.dependencies, dependencies)
                    .environment(\.shellModelRegistry, library.registry)
            case .failed(let error):
                LibraryErrorView(error: error)
            }
        }
        .task { await library.open() }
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
