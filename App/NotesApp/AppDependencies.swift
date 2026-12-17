import Foundation
import NoteCore
import NoteSearch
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

    /// 打开笔记库时带上的扩展：全文索引的分词器和 `fts-index` 迁移（NoteStore 不能 import NoteSearch，
    /// 由这里组装）。同一个库每次打开都要带上同一组，少了会被当成更新版本的库。
    static let storeExtensions: [NoteStoreExtension] = [FTSSearchService.storeExtension]

    /// 打开笔记库，规则见 `NoteLibrary.open(at:)`。App 里打开笔记库都走这里。
    static func openLibrary(at directory: URL) throws(NoteLibraryOpenError) -> NoteLibrary {
        try NoteLibrary.open(at: directory, extensions: storeExtensions)
    }

    /// 真实的笔记库：沙盒容器里的 `library.sqlite`、`attachments/`、`ink/`（docs/02 第 5 节）。
    /// `library` 要用 `openLibrary(at:)` 打开。
    static func live(_ library: NoteLibrary) -> AppDependencies {
        AppDependencies(
            repository: library.repository,
            search: FTSSearchService(library: library),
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
