import AppKit
import NoteCore
import NoteDesign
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
            let result = await library.registry.flushAll(timeout: Self.quitFlushTimeout)
            let shouldQuit = result.isClean || Self.confirmQuit(despite: result)
            isPreparingToTerminate = false
            sender.reply(toApplicationShouldTerminate: shouldQuit)
        }
        return .terminateLater
    }

    static let quitFlushTimeout: Duration = .seconds(10)

    private static func confirmQuit(despite result: QuitFlushResult) -> Bool {
        let text = quitConfirmationText(for: result)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = text.title
        alert.informativeText = text.message
        alert.addButton(withTitle: "不退出")
        let quit = alert.addButton(withTitle: "仍然退出")
        quit.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// 退出确认弹窗的文字。只写确实成立的：开着的窗口里内容还看得到；关掉的窗口已经不在了；
    /// 写失败的不会自动重写；等超时的写入还在后台接着写。
    static func quitConfirmationText(for result: QuitFlushResult) -> (title: String, message: String) {
        let seconds = quitFlushTimeout.components.seconds
        let failed = !result.unsavedInOpenWindows.isEmpty || !result.unsavedInClosedWindows.isEmpty
        var sentences: [String] = []
        if !result.unsavedInOpenWindows.isEmpty {
            sentences.append(
                "\(result.unsavedInOpenWindows.joined(separator: "、"))没能存进笔记库，现在退出就找不回来了；"
                    + "不退出的话，窗口里还看得到这些内容，可以先另外留一份。")
        }
        if !result.unsavedInClosedWindows.isEmpty {
            sentences.append("\(result.unsavedInClosedWindows.joined(separator: "、"))没能存进笔记库。")
        }
        if result.timedOut {
            sentences.append(
                failed
                    ? "另外还有修改等了 \(seconds) 秒没写完，不退出的话会在后台接着写。"
                    : "等了 \(seconds) 秒，还有修改没写进笔记库。现在退出，它们可能会丢失；"
                        + "不退出的话，会在后台接着写，过一会儿再退出就行。")
        }
        return (failed ? "有修改没能存进笔记库" : "还有修改没写完", sentences.joined())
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
        // 固定的赭红强调色：普通按钮的文字、输入框的选中底色和插入点都跟它（docs/04 第 3.2 节）
        .tint(NoteColor.accent.color)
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
