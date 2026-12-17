import Foundation
import NoteCore
import NoteCoreTesting
import Testing

@testable import NoteStore

@Suite("FileInkStore")
struct FileInkStoreTests {
    private func withLibrary(_ run: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(component: "Ink-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await run(directory)
    }

    @Test(arguments: InkStoreContract.checks)
    func contract(_ check: InkStoreContract.Check) async throws {
        try await withLibrary { library in
            try await check.run(FileInkStore(libraryDirectory: library))
            // 不管哪项检查，结束后都不应留下临时文件
            #expect(try incomingFiles(library).isEmpty)
        }
    }

    @Test func layoutOnDiskAndReopen() async throws {
        try await withLibrary { library in
            let store = FileInkStore(libraryDirectory: library)
            let id = UUID()
            let data = Data("手写数据".utf8)
            try await store.save(id, data: data)
            let expected = library.appending(path: "ink/\(id.uuidString).drawing")
            #expect(store.fileURL(for: id).standardizedFileURL == expected.standardizedFileURL)
            #expect(try Data(contentsOf: expected) == data)
            #expect(try storedFiles(library) == ["\(id.uuidString).drawing"])
            #expect(try incomingFiles(library).isEmpty)

            // 重开同一个库也能读到
            #expect(try await FileInkStore(libraryDirectory: library).load(id) == data)
        }
    }

    @Test func directoryAtDestinationIsLeftAloneAndIsNotTreatedAsMissing() async throws {
        try await withLibrary { library in
            let store = FileInkStore(libraryDirectory: library)
            let id = UUID()
            let occupied = store.fileURL(for: id).appending(component: "里面的东西.txt")
            try FileManager.default.createDirectory(
                at: occupied.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("别删我".utf8).write(to: occupied)

            // 不能当成不存在：InkLibrary 遇到 notFound 会当空白画布，之后的保存会盖掉原来的东西
            await #expect {
                try await store.load(id)
            } throws: { error in
                if case NoteCoreError.invalid = error { return true }
                return false
            }
            await #expect(throws: (any Error).self) { try await store.save(id, data: Data([1])) }
            #expect(try Data(contentsOf: occupied) == Data("别删我".utf8))
            #expect(try incomingFiles(library).isEmpty)
        }
    }

    @Test func symlinkAtDestinationIsNotFollowed() async throws {
        try await withLibrary { library in
            let store = FileInkStore(libraryDirectory: library)
            let id = UUID()
            let outside = library.appending(component: "库外的文件")
            try Data("库外".utf8).write(to: outside)
            try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: store.fileURL(for: id), withDestinationURL: outside)

            await #expect {
                try await store.load(id)
            } throws: { error in
                if case NoteCoreError.invalid = error { return true }
                return false
            }
            // 保存替换的是链接本身，库外的文件不变
            try await store.save(id, data: Data("新的".utf8))
            #expect(try await store.load(id) == Data("新的".utf8))
            #expect(try Data(contentsOf: outside) == Data("库外".utf8))
        }
    }

    @Test func failedSaveLeavesNothingBehind() async throws {
        try await withLibrary { library in
            let store = FileInkStore(libraryDirectory: library)
            // ink/ 被一个普通文件占了：建不了目录，保存失败
            try Data("占位".utf8).write(to: store.directory)
            await #expect(throws: (any Error).self) { try await store.save(UUID(), data: Data([1, 2])) }
            #expect(try Data(contentsOf: store.directory) == Data("占位".utf8))
        }
    }

    @Test func removesOnlyStaleTemporaryFiles() async throws {
        try await withLibrary { library in
            let store = FileInkStore(libraryDirectory: library)
            let incoming = store.directory.appending(component: ".incoming")
            try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
            let now = Date.now
            let stale = try makeFile(in: incoming, named: "旧.tmp", modified: now.addingTimeInterval(-2 * 86_400))
            let fresh = try makeFile(in: incoming, named: "新.tmp", modified: now.addingTimeInterval(-60))
            let unknown = try makeFile(in: incoming, named: "不认识.bin", modified: now.addingTimeInterval(-9 * 86_400))
            let folder = incoming.appending(component: "目录.tmp", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)

            #expect(store.removeStaleTemporaryFiles(olderThan: now.addingTimeInterval(-86_400)) == 1)
            #expect(!FileManager.default.fileExists(atPath: stale.path))
            #expect(FileManager.default.fileExists(atPath: fresh.path))
            #expect(FileManager.default.fileExists(atPath: unknown.path))
            #expect(FileManager.default.fileExists(atPath: folder.path))
        }
    }

    @Test func barrierSynchronizeWorksOnFilesAndDirectories() throws {
        let directory = FileManager.default.temporaryDirectory.appending(component: "Sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try DurableFile.makeTemporaryFile(in: directory)
        try DurableFile.synchronize(file)
        try DurableFile.synchronize(directory, directory: true)
        #expect(throws: (any Error).self) {
            try DurableFile.synchronize(directory.appending(component: "不存在"))
        }
    }

    // MARK: - 工具

    /// ink/ 下的普通文件（不含 .incoming）
    private func storedFiles(_ library: URL) throws -> [String] {
        let root = library.appending(path: "ink")
        return try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0 != ".incoming" }.sorted()
    }

    private func incomingFiles(_ library: URL) throws -> [String] {
        let incoming = library.appending(path: "ink/.incoming")
        guard FileManager.default.fileExists(atPath: incoming.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: incoming.path)
    }
}

/// 建一个文件并把修改时间设成 `modified`。
func makeFile(in directory: URL, named name: String, modified: Date) throws -> URL {
    let url = directory.appending(component: name)
    try Data("x".utf8).write(to: url)
    try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    return url
}
