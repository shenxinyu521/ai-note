import NoteCore
import NoteCoreTesting
import Testing

@Suite("InMemorySearchService 契约")
struct InMemorySearchContractTests {
    @Test(arguments: SearchServiceContract.checks)
    func contract(_ check: SearchServiceContract.Check) async throws {
        let repository = InMemoryRepository()
        try await check.run(repository, InMemorySearchService(repository: repository))
    }
}
