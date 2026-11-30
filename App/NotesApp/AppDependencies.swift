import NoteCore
import SwiftUI

/// App 用到的全部服务，在这里统一组装（依赖注入）。负责人：Claude。
///
/// 界面代码只通过 `@Environment(\.dependencies)` 拿到 NoteCore 里的协议，
/// 不知道背后是内存实现还是 GRDB 实现。后端模块完成后，只需要改 `make()`。
struct AppDependencies: Sendable {
    var repository: any NoteRepository
    var search: any SearchService
    var attachments: any AttachmentStore
    var ink: any InkStore

    static func make() async -> AppDependencies {
        // TODO(G-01)：换成 NoteStore 的 GRDB 实现
        // TODO(G-02)：换成 NoteSearch 的 FTS5 实现
        // TODO(G-04)：换成 NoteStore 的附件存储
        let repository = await InMemoryRepository.withSampleData()
        return AppDependencies(
            repository: repository,
            search: InMemorySearchService(repository: repository),
            attachments: InMemoryAttachmentStore(),
            ink: InMemoryInkStore()
        )
    }

    /// SwiftUI 预览用
    static func preview() async -> AppDependencies { await make() }
}

extension EnvironmentValues {
    @Entry var dependencies: AppDependencies? = nil
}
