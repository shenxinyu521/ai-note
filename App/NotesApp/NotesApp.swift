import AppKit
import NoteCore
import NoteDesign
import NoteEditor
import SwiftUI

@main
struct NotesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            LibraryGate(library: appDelegate.library)
                .frame(minWidth: 900, minHeight: 600)
        }
        // 第一次打开时三栏都在理想宽度（230 + 330 + 编辑区），窗口最小 900 × 600（docs/04 第 3.5 节）
        .defaultSize(width: 1280, height: 800)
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

/// 菜单栏（docs/04 第 6 节、第 7.2 节）。格式类的菜单和快捷键在 C-13；添加标签、移到笔记本、清空废纸篓在 C-16、C-18。
private struct AppShellCommands: Commands {
    @FocusedValue(\.shellModel) private var model

    var body: some Commands {
        SidebarCommands()
        // 编辑 › 查找（⌘F 在当前笔记里查找、⌘G、⌘E）、拼写、替换、转换
        TextEditingCommands()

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
            .keyboardShortcut("n", modifiers: [.command, .option])
            .disabled(model == nil)

            Divider()

            Button("新建笔记本…") {
                model?.newNotebookParentID = nil
                model?.isPresentingNewNotebook = true
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(model == nil)
        }

        // 编辑 › 查找：⌘F 是系统的“查找…”（在当前笔记里查找），这里加“搜索全部笔记”
        CommandGroup(after: .textEditing) {
            Button("搜索全部笔记") {
                model?.isSearchPresented = true
            }
            .keyboardShortcut("f", modifiers: [.command, .option])
            .disabled(model == nil)
        }

        // 格式（docs/04 第 6 节）：换掉系统的“字体”“文本”子菜单，内容和编辑区工具栏的“格式”菜单一样
        CommandGroup(replacing: .textFormatting) {
            formatMenu
        }

        CommandMenu("笔记") {
            noteMenu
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
            Divider()
            Picker(
                "排序方式",
                selection: Binding(
                    get: { model?.sort ?? .updatedDescending },
                    set: { model?.sort = $0 }
                )
            ) {
                ForEach(NoteSortOption.allCases) { option in
                    Text(option.title).tag(option.sort)
                }
            }
            .disabled(model == nil)
        }

        #if DEBUG
            CommandMenu("调试") {
                Button("新建 5000 段压测笔记") {
                    guard let model else { return }
                    Task { await model.createStressTestNote(paragraphCount: 5000) }
                }
                .disabled(model == nil)
                Button("生成 3000 篇示例笔记…") {
                    guard let model, AppShellModel.confirmSampleNotes(count: 3000) else { return }
                    Task { await model.createSampleNotes(count: 3000) }
                }
                .disabled(model == nil)
                Button("插入示例图片") { model?.send(.insertSampleImage) }
                    .disabled(model?.selectedNote?.kind != .document)
                Toggle(
                    "显示手写测量工具",
                    isOn: Binding(
                        get: { model?.showsInkDebugTools ?? false },
                        set: { model?.showsInkDebugTools = $0 }
                    )
                )
                .noteFillTint()
                .disabled(model == nil)
            }
        #endif
    }

    @ViewBuilder
    private var formatMenu: some View {
        let note = model?.selectedNote
        // 只在正文有焦点时可用：焦点在侧栏、列表、标题里时按 ⌘B 之类不改正文
        let canFormat =
            note?.kind == .document && note?.isTrashed == false && model?.isLoadingSelectedDetail == false
            && EditorFocus.shared.isBodyFocused
        ForEach(Array(EditorFormatCommand.menuSections.enumerated()), id: \.offset) { index, section in
            if index > 0 { Divider() }
            ForEach(section, id: \.self) { command in
                Button(command.title) { BlockTextView.performInKeyWindow(command) }
                    .keyboardShortcut(command.keyboardShortcut)
                    .disabled(!canFormat)
            }
        }
    }

    @ViewBuilder
    private var noteMenu: some View {
        let selected = model?.selectedNotes ?? []
        let inTrash = model?.activeDestination == .trash
        let listFocused = model?.isListFocused ?? false

        Button(model?.shouldPin(selected.map(\.id)) == false ? "取消置顶" : "置顶") {
            guard let model else { return }
            Task { await model.togglePinForSelection() }
        }
        .keyboardShortcut("p", modifiers: [.command, .option])
        .disabled(selected.isEmpty || inTrash)

        Button("插入图片…") { model?.send(.insertImage) }
            .keyboardShortcut("i", modifiers: [.command, .shift])
            .disabled(model?.selectedNote?.kind != .document || model?.selectedNote?.isTrashed == true)

        Divider()

        if inTrash {
            // ⌘⌫ 只在列表有焦点时可用：变灰的菜单项不吃按键，别处的 ⌘⌫ 交回文字系统
            Button("恢复") {
                guard let model else { return }
                Task { await model.restoreSelection() }
            }
            .keyboardShortcut(.delete, modifiers: .command)
            .disabled(selected.isEmpty || !listFocused)

            Button("永久删除…") {
                // 按下去那一刻再读选中：菜单是之前排好的，选中可能已经变了
                guard let model else { return }
                model.requestPermanentDelete(model.selectedNotes.map(\.id))
            }
            .keyboardShortcut(.delete, modifiers: [.command, .option])
            .disabled(selected.isEmpty)
        } else {
            Button("移到废纸篓") {
                guard let model else { return }
                Task { await model.moveSelectionToTrash() }
            }
            .keyboardShortcut(.delete, modifiers: .command)
            .disabled(selected.isEmpty || !listFocused)
        }
    }
}
