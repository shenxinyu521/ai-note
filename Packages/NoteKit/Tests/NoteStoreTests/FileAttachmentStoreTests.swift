import CryptoKit
import Darwin
import Foundation
import NoteCore
import NoteCoreTesting
import NoteStore
import Testing

@Suite("FileAttachmentStore")
struct FileAttachmentStoreTests {
    private func withLibrary(_ run: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(component: "Attachments-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await run(directory)
    }

    @Test(arguments: AttachmentStoreContract.checks)
    func contract(_ check: AttachmentStoreContract.Check) async throws {
        try await withLibrary { library in
            try await check.run(FileAttachmentStore(libraryDirectory: library))
            // 不管哪项检查，结束后都不应留下临时文件
            #expect(try incomingFiles(library).isEmpty)
        }
    }

    @Test func layoutAndDeduplicationOnDisk() async throws {
        try await withLibrary { library in
            let store = FileAttachmentStore(libraryDirectory: library)
            let data = Data((0..<50_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            let source = library.appending(component: "源文件.png")
            try data.write(to: source)
            let a = try await store.importFile(at: source)
            let b = try await store.importFile(at: source)
            let c = try await store.importData(data, fileName: "粘贴.png", mimeType: "image/png")
            #expect(a == b && a.sha256 == c.sha256)
            let expected = library.appending(path: "attachments/\(a.sha256.prefix(2))/\(a.sha256)")
            #expect(try await store.url(for: a).standardizedFileURL == expected.standardizedFileURL)
            #expect(store.directory.standardizedFileURL == library.appending(path: "attachments").standardizedFileURL)
            #expect(try storedFiles(library) == ["\(a.sha256.prefix(2))/\(a.sha256)"])
            #expect(try incomingFiles(library).isEmpty)

            // 重开同一个库也能找到
            let reopened = FileAttachmentStore(libraryDirectory: library)
            #expect(try Data(contentsOf: try await reopened.url(for: c)) == data)
        }
    }

    @Test func repairsCorruptFileWithWrongSize() async throws {
        try await withLibrary { library in
            let store = FileAttachmentStore(libraryDirectory: library)
            let data = Data(repeating: 0xAB, count: 300_000)
            let source = library.appending(component: "a.jpg")
            try data.write(to: source)
            let ref = try await store.importFile(at: source)
            let stored = try await store.url(for: ref)

            // 模拟以前写了一半：截断
            try data.prefix(1_000).write(to: stored)
            await #expect(throws: NoteCoreError.attachmentNotFound(sha256: ref.sha256)) {
                try await store.url(for: ref)
            }
            // 再导入一次就修好
            #expect(try await store.importFile(at: source) == ref)
            #expect(try Data(contentsOf: try await store.url(for: ref)) == data)

            // 变长了也算坏文件；importData 同样会修
            try (data + Data([1, 2, 3])).write(to: stored)
            await #expect(throws: NoteCoreError.attachmentNotFound(sha256: ref.sha256)) {
                try await store.url(for: ref)
            }
            _ = try await store.importData(data, fileName: "x", mimeType: "image/jpeg")
            #expect(try Data(contentsOf: try await store.url(for: ref)) == data)

            // 最终路径被符号链接占了（即使指向内容正确的文件）：不信任，用正确内容替换
            try FileManager.default.removeItem(at: stored)
            try FileManager.default.createSymbolicLink(at: stored, withDestinationURL: source)
            await #expect(throws: NoteCoreError.attachmentNotFound(sha256: ref.sha256)) {
                try await store.url(for: ref)
            }
            _ = try await store.importFile(at: source)
            let values = try stored.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            #expect(values.isSymbolicLink == false && values.isRegularFile == true)
            #expect(try Data(contentsOf: stored) == data)
            #expect(try storedFiles(library).count == 1)
            #expect(try incomingFiles(library).isEmpty)
        }
    }

    @Test func directoryAtDestinationIsLeftAloneAndImportThrows() async throws {
        try await withLibrary { library in
            let store = FileAttachmentStore(libraryDirectory: library)
            let data = Data("被目录占住的附件".utf8)
            let sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let occupied = library.appending(path: "attachments/\(sha256.prefix(2))/\(sha256)/里面的东西.txt")
            try FileManager.default.createDirectory(
                at: occupied.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("别删我".utf8).write(to: occupied)

            await #expect(throws: (any Error).self) {
                try await store.importData(data, fileName: "a.txt", mimeType: "text/plain")
            }
            let ref = AttachmentRef(
                sha256: sha256, mimeType: "text/plain", fileName: "a.txt", byteCount: Int64(data.count))
            await #expect(throws: NoteCoreError.attachmentNotFound(sha256: sha256)) { try await store.url(for: ref) }
            #expect(try Data(contentsOf: occupied) == Data("别删我".utf8))
            #expect(try incomingFiles(library).isEmpty)
        }
    }

    @Test func refWithWrongByteCountIsNotFound() async throws {
        try await withLibrary { library in
            let store = FileAttachmentStore(libraryDirectory: library)
            var ref = try await store.importData(Data("你好".utf8), fileName: "a.txt", mimeType: "text/plain")
            ref.byteCount += 1
            await #expect(throws: NoteCoreError.attachmentNotFound(sha256: ref.sha256)) {
                try await store.url(for: ref)
            }
        }
    }

    @Test func concurrentImportsOfSameLargeContent() async throws {
        try await withLibrary { library in
            let store = FileAttachmentStore(libraryDirectory: library)
            let data = Data((0..<(4 * 1_048_576 + 17)).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 7) })
            let sources = try (0..<4).map { i in
                let url = library.appending(component: "副本 \(i).mov")
                try data.write(to: url)
                return url
            }
            let refs = try await withThrowingTaskGroup(of: AttachmentRef.self) { group in
                for i in 0..<16 {
                    group.addTask {
                        i.isMultiple(of: 4)
                            ? try await store.importData(data, fileName: "粘贴 \(i)", mimeType: "video/quicktime")
                            : try await store.importFile(at: sources[i % sources.count])
                    }
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            #expect(refs.count == 16)
            #expect(Set(refs.map(\.sha256)).count == 1)
            #expect(try storedFiles(library).count == 1)
            #expect(try incomingFiles(library).isEmpty)
            #expect(try Data(contentsOf: try await store.url(for: refs[0])) == data)
        }
    }

    @Test func failedImportLeavesNothingBehind() async throws {
        try await withLibrary { library in
            let store = FileAttachmentStore(libraryDirectory: library)
            await #expect(throws: (any Error).self) {
                try await store.importFile(at: library.appending(component: "不存在.png"))
            }
            // 读一个目录会失败
            let folder = library.appending(component: "文件夹", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            await #expect(throws: (any Error).self) { try await store.importFile(at: folder) }
            #expect(try storedFiles(library).isEmpty)
            #expect(try incomingFiles(library).isEmpty)
        }
    }

    @Test func cancelledImportLeavesNothingBehind() async throws {
        try await withLibrary { library in
            let store = FileAttachmentStore(libraryDirectory: library)
            let source = library.appending(component: "大文件.bin")
            try Data(count: 8 * 1_048_576).write(to: source)
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await store.importFile(at: source)
            }
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(try storedFiles(library).isEmpty)
            #expect(try incomingFiles(library).isEmpty)
        }
    }

    /// 流式导入不把整个文件读进内存。默认不跑：`NOTE_STORE_BENCHMARK=1 swift test --filter streamingImport`
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NOTE_STORE_BENCHMARK"] == "1"))
    func streamingImportKeepsMemoryFlat() async throws {
        try await withLibrary { library in
            let size: UInt64 = 512 * 1_048_576
            let source = library.appending(component: "huge.bin")
            #expect(FileManager.default.createFile(atPath: source.path, contents: nil))
            let handle = try FileHandle(forWritingTo: source)
            let block = Data((0..<1_048_576).map { UInt8(truncatingIfNeeded: $0 &* 131 >> 3) })
            for _ in 0..<(size / 1_048_576) { try handle.write(contentsOf: block) }
            try handle.close()

            let store = FileAttachmentStore(libraryDirectory: library)
            let before = peakResidentBytes()
            let clock = ContinuousClock()
            var ref: AttachmentRef?
            let elapsed = try await clock.measure { ref = try await store.importFile(at: source) }
            let growth = peakResidentBytes() - before
            #expect(ref?.byteCount == Int64(size))
            #expect(growth < 64 * 1_048_576, "峰值内存增长 \(growth / 1_048_576) MB")
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            print(
                "G-04 / 导入 512 MB / 耗时 \(elapsed) / \(Int(Double(size) / 1_048_576 / seconds)) MB/s"
                    + " / 峰值内存增长 \(growth / 1_048_576) MB")
        }
    }

    // MARK: - 工具

    /// attachments/ 下所有普通文件（不含 .incoming），相对路径。
    private func storedFiles(_ library: URL) throws -> [String] {
        let root = library.appending(path: "attachments")
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.subpathsOfDirectory(atPath: root.path).filter { path in
            guard !path.hasPrefix(".incoming") else { return false }
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: root.appending(path: path).path, isDirectory: &isDirectory)
            return !isDirectory.boolValue
        }.sorted()
    }

    private func incomingFiles(_ library: URL) throws -> [String] {
        let incoming = library.appending(path: "attachments/.incoming")
        guard FileManager.default.fileExists(atPath: incoming.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: incoming.path)
    }

    private func peakResidentBytes() -> Int {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return usage.ru_maxrss  // macOS 上单位是字节
    }
}
