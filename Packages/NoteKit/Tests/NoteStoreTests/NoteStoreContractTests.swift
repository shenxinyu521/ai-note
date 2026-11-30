import NoteCoreTesting
import NoteStore
import Testing

@Suite("NoteStore 契约")
struct NoteStoreContractTests {
    @Test(arguments: RepositoryContract.checks)
    func contract(_ check: RepositoryContract.Check) async throws {
        try await check.run(GRDBNoteRepository.inMemory())
    }
}
