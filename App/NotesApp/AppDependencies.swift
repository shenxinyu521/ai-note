import NoteCore
import NoteStore
import SwiftUI

/// App 用到的全部服务，在这里统一组装（依赖注入）。
///
/// 界面代码只通过 `@Environment(\.dependencies)` 拿到 NoteCore 里的协议，
/// 不知道背后是内存实现还是 GRDB 实现。只有 App 层能 import NoteStore。
struct AppDependencies: Sendable {
    var repository: any NoteRepository
    var search: any SearchService
    var attachments: any AttachmentStore
    var ink: any InkStore

    /// 真实的笔记库：沙盒容器里的 `library.sqlite`、`attachments/`、`ink/`（docs/02 第 5 节）。
    static func live(_ library: NoteLibrary) -> AppDependencies {
        AppDependencies(
            repository: library.repository,
            // TODO(C-12)：换成 NoteSearch 的 FTS5 实现
            search: InMemorySearchService(repository: library.repository),
            attachments: library.attachments,
            ink: library.ink
        )
    }

    /// 内存实现 + 示例数据，退出就没了。只给 SwiftUI 预览和测试用，App 运行时不用。
    static func preview() async -> AppDependencies {
        let repository = await InMemoryRepository.withSampleData()
        return AppDependencies(
            repository: repository,
            search: InMemorySearchService(repository: repository),
            attachments: InMemoryAttachmentStore(),
            ink: InMemoryInkStore()
        )
    }
}

extension EnvironmentValues {
    @Entry var dependencies: AppDependencies? = nil
    @Entry var shellModelRegistry: ShellModelRegistry? = nil
}
