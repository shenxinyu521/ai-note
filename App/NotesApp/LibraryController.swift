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
            return .success(try NoteLibrary.open(at: NoteLibrary.defaultDirectory))
        } catch {
            return .failure(error)
        }
    }
}

/// 所有窗口的 `AppShellModel`。退出前要等每个窗口的写入都完成，包括已经关掉、但还没写完的窗口。
@MainActor
final class ShellModelRegistry {
    private var models: [ObjectIdentifier: AppShellModel] = [:]
    /// 窗口还开着的
    private var visible: Set<ObjectIdentifier> = []

    func register(_ model: AppShellModel) {
        models[ObjectIdentifier(model)] = model
        visible.insert(ObjectIdentifier(model))
    }

    /// 窗口关掉了：把它还没写完的写完再放掉。写失败的留着，退出时再提示。
    func windowClosed(_ model: AppShellModel) {
        let id = ObjectIdentifier(model)
        visible.remove(id)
        Task {
            let unsaved = await model.flushPendingWrites()
            if unsaved.isEmpty, !visible.contains(id) { models[id] = nil }
        }
    }

    /// 退出前调用：让所有窗口结束编辑（标题框提交、正文编辑器冲刷防抖），再等所有窗口的写入完成。
    /// - Returns: 没存上的内容（给人看的名字）；等了 `timeout` 还没写完也算没存上。空数组表示全部存上了。
    func flushAll(timeout: Duration) async -> [String] {
        // 失去焦点时，标题框提交正在编辑的标题，正文编辑器立刻发出还在防抖里的变更（BlockTextView.resignFirstResponder）
        for window in NSApp.windows { window.makeFirstResponder(nil) }
        let models = Array(models.values)
        let (results, continuation) = AsyncStream<[String]>.makeStream()
        // 超时后写入照常在后台继续
        Task {
            var unsaved: [String] = []
            for model in models {
                for item in await model.flushPendingWrites() where !unsaved.contains(item) { unsaved.append(item) }
            }
            continuation.yield(unsaved)
        }
        let timer = Task {
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            continuation.yield(["还在写入的内容（等了 \(timeout.components.seconds) 秒还没写完）"])
        }
        var iterator = results.makeAsyncIterator()
        let first = await iterator.next() ?? []
        continuation.finish()
        timer.cancel()
        return first
    }
}
