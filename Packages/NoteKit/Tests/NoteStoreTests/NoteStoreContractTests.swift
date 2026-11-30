import NoteCore
import NoteCoreTesting
import NoteStore
import Testing

// G-01：GRDB 版仓库完成后，去掉 .disabled，把 InMemoryRepository() 换成真实实现
// （建议用内存数据库，例如 GRDBNoteRepository(inMemory: true)）。
// 它必须通过和 InMemoryRepository 完全相同的契约检查。
@Suite("NoteStore 契约", .disabled("等待 G-01：GRDB 实现"))
struct NoteStoreContractTests {
    @Test(arguments: RepositoryContract.checks)
    func contract(_ check: RepositoryContract.Check) async throws {
        try await check.run(InMemoryRepository())
    }
}
