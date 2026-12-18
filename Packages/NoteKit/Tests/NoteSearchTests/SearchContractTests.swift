import NoteCoreTesting
import NoteSearch
import NoteStore
import Testing

@Suite("FTSSearchService 契约")
struct FTSSearchContractTests {
    @Test(arguments: SearchServiceContract.checks)
    func contract(_ check: SearchServiceContract.Check) async throws {
        let repository = try GRDBNoteRepository.inMemory(extensions: [FTSSearchService.storeExtension])
        // 后台写索引等很久：搜索前会先排空队列，结果照样是最新的
        let search = FTSSearchService(repository: repository, indexingDelay: .seconds(3600))
        try await check.run(repository, search)
    }
}
