import AppKit
import NoteCore
import NoteStore
import Observation

/// 笔记库的打开状态。App 启动时打开沙盒容器里的笔记库（`NoteLibrary.defaultDirectory`），
/// 打不开时停在错误页，绝不新建空库盖掉原来的文件（规则在 `NoteLibrary.open(at:)`）。
@MainActor
@Observable
final class LibraryController {
    enum State {
        case opening
        case ready(AppDependencies)
        case failed(NoteLibraryOpenError)
    }

    private(set) var state: State = .opening
    let registry = ShellModelRegistry()
    @ObservationIgnored private var openTask: Task<Void, Never>?

    /// 打开笔记库。只打开一次，多个窗口同时调用也只打开一次。
    /// App 作为单元测试的宿主运行时不打开：测试自己建临时库，不碰用户真实的笔记库。
    func open() async {
        guard !Self.isTestHost else { return }
        if openTask == nil {
            openTask = Task {
                // 打开库要读写磁盘、跑迁移，放到主线程外
                let result = await Task.detached(priority: .userInitiated) { Self.openDefaultLibrary() }.value
                switch result {
                case .success(let library): state = .ready(.live(library))
                case .failure(let error): state = .failed(error)
                }
            }
        }
        await openTask?.value
    }

    private static var isTestHost: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    private nonisolated static func openDefaultLibrary() -> Result<NoteLibrary, NoteLibraryOpenError> {
        do {
            return .success(try AppDependencies.openLibrary(at: NoteLibrary.defaultDirectory))
        } catch {
            return .failure(error)
        }
    }
}

/// 退出前把所有窗口写完的结果。
struct QuitFlushResult: Equatable {
    /// 还开着的窗口里没存上的修改（给人看的名字）。内容还在窗口里。
    var unsavedInOpenWindows: [String] = []
    /// 已经关掉的窗口里没存上的修改。窗口已经不在了。
    var unsavedInClosedWindows: [String] = []
    /// 等了太久还没写完；写入还在后台接着进行
    var timedOut = false

    var isClean: Bool { unsavedInOpenWindows.isEmpty && unsavedInClosedWindows.isEmpty && !timedOut }
}

/// 所有窗口的 `AppShellModel`。退出前要等每个窗口的写入都完成，包括已经关掉、但还没写完的窗口。
@MainActor
final class ShellModelRegistry {
    private final class WeakModel {
        weak var model: AppShellModel?
        init(_ model: AppShellModel) { self.model = model }
    }

    /// 窗口还开着的
    private var openModels: [ObjectIdentifier: AppShellModel] = [:]
    /// 窗口关掉了的，只弱引用。还有写入在排队时，写入任务持有模型，模型就还在，退出时照样等它写完；
    /// 都写完了就释放，不会越积越多。
    private var closedModels: [ObjectIdentifier: WeakModel] = [:]
    /// 关掉的窗口里没存上的修改。窗口已经不在，没地方提示，退出时一起报。
    private var unsavedInClosedWindows: [String] = []

    func register(_ model: AppShellModel) {
        let id = ObjectIdentifier(model)
        openModels[id] = model
        closedModels[id] = nil
        model.onWriteFailed = { [weak self] model in self?.writeFailed(in: model) }
    }

    /// 窗口关掉了：把它还没写完的写完，没存上的记下来，退出时提示。
    ///
    /// 窗口拆掉时编辑器和画布还会冲刷一次防抖，这些写入可能排在这次冲刷之后，甚至在它结束之后才到：
    /// 冲刷会一直等到队列空了才结束；结束之后才到的写入，写入任务会持有模型，退出时照样等；
    /// 写失败了由 `onWriteFailed` 记下来。
    @discardableResult
    func windowClosed(_ model: AppShellModel) -> Task<Void, Never> {
        let id = ObjectIdentifier(model)
        openModels[id] = nil
        closedModels[id] = WeakModel(model)
        // 任务持有模型，写完之前模型不会释放
        return Task {
            let unsaved = await model.flushPendingWrites()
            if openModels[id] == nil { recordUnsavedInClosedWindow(unsaved) }
        }
    }

    /// 退出前调用：让所有窗口结束编辑（标题框提交、正文编辑器冲刷防抖），再等所有窗口（包括关掉了、
    /// 还在写的）的写入完成。等了 `timeout` 还没写完就先返回，写入照常在后台继续。
    func flushAll(timeout: Duration) async -> QuitFlushResult {
        // 失去焦点时，标题框提交正在编辑的标题，正文编辑器立刻发出还在防抖里的变更（BlockTextView.resignFirstResponder）
        for window in NSApp.windows { window.makeFirstResponder(nil) }
        closedModels = closedModels.filter { $0.value.model != nil }
        let open = Array(openModels.values)
        let closed = closedModels.values.compactMap(\.model)
        let (results, continuation) = AsyncStream<QuitFlushResult>.makeStream()
        Task {
            var unsavedInOpenWindows: [String] = []
            for model in open {
                for item in await model.flushPendingWrites() where !unsavedInOpenWindows.contains(item) {
                    unsavedInOpenWindows.append(item)
                }
            }
            for model in closed { recordUnsavedInClosedWindow(await model.flushPendingWrites()) }
            continuation.yield(
                QuitFlushResult(
                    unsavedInOpenWindows: unsavedInOpenWindows, unsavedInClosedWindows: unsavedInClosedWindows))
        }
        let timer = Task {
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            continuation.yield(QuitFlushResult(unsavedInClosedWindows: unsavedInClosedWindows, timedOut: true))
        }
        var iterator = results.makeAsyncIterator()
        let first = await iterator.next() ?? QuitFlushResult()
        continuation.finish()
        timer.cancel()
        return first
    }

    private func writeFailed(in model: AppShellModel) {
        // 开着的窗口自己会提示（errorMessage）；退出时冲刷期间的失败由 flushPendingWrites 报
        guard openModels[ObjectIdentifier(model)] == nil else { return }
        recordUnsavedInClosedWindow([AppShellModel.unsavedNoteChanges])
    }

    private func recordUnsavedInClosedWindow(_ items: [String]) {
        for item in items.map({ "关掉的窗口里\($0)" }) where !unsavedInClosedWindows.contains(item) {
            unsavedInClosedWindows.append(item)
        }
    }
}
