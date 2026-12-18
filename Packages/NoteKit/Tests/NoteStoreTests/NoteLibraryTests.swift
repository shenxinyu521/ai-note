import Foundation
import GRDB
import NoteCore
import NoteStore
import Testing

@Suite("NoteLibrary 打开笔记库")
struct NoteLibraryTests {
    /// 一个还不存在的库目录（上级目录是空的临时目录）
    private func withLibraryDirectory(_ run: (URL) async throws -> Void) async throws {
        let parent = FileManager.default.temporaryDirectory.appending(component: "NoteLibrary-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        try await run(parent.appending(path: "Application Support/Library", directoryHint: .isDirectory))
    }

    @Test func firstLaunchCreatesLibraryAndDataSurvivesReopen() async throws {
        try await withLibraryDirectory { directory in
            let book = Notebook(name: "收件箱", sortKey: "V")
            let note = Note(notebookID: book.id, kind: .handwriting, title: "第一篇")
            let drawingID = UUID()
            do {
                let library = try NoteLibrary.open(at: directory)
                #expect(library.databaseURL.lastPathComponent == "library.sqlite")
                #expect(FileManager.default.fileExists(atPath: library.databaseURL.path))
                try await library.repository.save(book)
                let ink = Block(
                    noteID: note.id, sortKey: "V", content: .ink(InkRef(drawingID: drawingID, width: 800, height: 1100))
                )
                try await library.repository.create(note, blocks: [ink])
                try await library.ink.save(drawingID, data: Data("笔迹".utf8))
                _ = try await library.attachments.importData(Data("图".utf8), fileName: "a.png", mimeType: "image/png")
            }
            let reopened = try NoteLibrary.open(at: directory)
            #expect(try await reopened.repository.notebooks().map(\.id) == [book.id])
            #expect(try await reopened.repository.note(note.id)?.title == "第一篇")
            #expect(try await reopened.ink.load(drawingID) == Data("笔迹".utf8))
            for name in ["library.sqlite", "attachments", "ink"] {
                #expect(FileManager.default.fileExists(atPath: directory.appending(path: name).path), "\(name)")
            }
        }
    }

    @Test func corruptDatabaseIsNotReplaced() async throws {
        try await withLibraryDirectory { directory in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let database = NoteLibrary.databaseURL(in: directory)
            let garbage = Data((0..<8_192).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })
            try garbage.write(to: database)

            #expect {
                try NoteLibrary.open(at: directory)
            } throws: { error in
                guard case NoteLibraryOpenError.cannotOpen(let url, let reason) = error else { return false }
                return url == database && reason.contains("SQLite")
            }
            #expect(try Data(contentsOf: database) == garbage, "打不开的库文件一个字节都不能动")
        }
    }

    @Test func libraryFromNewerVersionIsNotMigratedOrModified() async throws {
        try await withLibraryDirectory { directory in
            let note = Note(notebookID: UUID(), title: "新版本写的")
            do {
                let library = try NoteLibrary.open(at: directory)
                try await library.repository.create(note, blocks: [])
            }
            // 模拟更新版本的 App 加过一个迁移
            let database = NoteLibrary.databaseURL(in: directory)
            do {
                let queue = try DatabaseQueue(path: database.path)
                try await queue.write { db in
                    try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v99-未来的迁移')")
                }
            }

            #expect(throws: NoteLibraryOpenError.newerVersion(database: database, unknownMigrations: ["v99-未来的迁移"])) {
                try NoteLibrary.open(at: directory)
            }
            // 数据和迁移记录都还在，没有被改动
            let queue = try DatabaseQueue(path: database.path)
            let (migrations, titles) = try await queue.read { db in
                (
                    try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier"),
                    try String.fetchAll(db, sql: "SELECT title FROM notes")
                )
            }
            #expect(migrations == ["note-list-preview", "v1", "v99-未来的迁移"])
            #expect(titles == ["新版本写的"])
        }
    }

    @Test func walWithoutDatabaseIsNotTreatedAsFirstLaunch() async throws {
        try await withLibraryDirectory { directory in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let wal = directory.appending(component: "library.sqlite-wal")
            try Data("最近的修改".utf8).write(to: wal)
            #expect(throws: NoteLibraryOpenError.self) { try NoteLibrary.open(at: directory) }
            #expect(!FileManager.default.fileExists(atPath: NoteLibrary.databaseURL(in: directory).path))
            #expect(try Data(contentsOf: wal) == Data("最近的修改".utf8))
        }
    }

    @Test func directoryInPlaceOfDatabaseIsLeftAlone() async throws {
        try await withLibraryDirectory { directory in
            let database = NoteLibrary.databaseURL(in: directory)
            try FileManager.default.createDirectory(at: database, withIntermediateDirectories: true)
            let inside = database.appending(component: "别删我.txt")
            try Data("x".utf8).write(to: inside)
            #expect {
                try NoteLibrary.open(at: directory)
            } throws: { error in
                if case NoteLibraryOpenError.cannotOpen = error { return true }
                return false
            }
            #expect(FileManager.default.fileExists(atPath: inside.path))
        }
    }

    @Test func unreadableDatabaseIsReportedNotRecreated() async throws {
        try await withLibraryDirectory { directory in
            do { _ = try NoteLibrary.open(at: directory) }
            let database = NoteLibrary.databaseURL(in: directory)
            let before = try Data(contentsOf: database)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: database.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: database.path) }
            #expect {
                try NoteLibrary.open(at: directory)
            } throws: { error in
                if case NoteLibraryOpenError.cannotOpen = error { return true }
                return false
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: database.path)
            #expect(try Data(contentsOf: database) == before)
        }
    }

    /// 怎么把库弄成写不进去的样子。沙盒不让写时，SQLite 读写打开库文件和 -wal 都被拒，和这里文件只读的效果一样：
    /// 悄悄退成只读打开，要等第一次写才报错（C-24）。
    enum ReadOnlySetup: String, CaseIterable, CustomTestStringConvertible {
        /// 上一次没正常退出，最近的修改还在 -wal 里。这时只试开写事务（BEGIN IMMEDIATE）发现不了只读
        case databaseWithWAL = "库文件只读，-wal 还在"
        case databaseWithoutWAL = "库文件只读，没有 -wal"
        case everything = "库目录和库文件、-wal、-shm 都只读"

        var testDescription: String { rawValue }
    }

    @Test(arguments: ReadOnlySetup.allCases)
    func readOnlyLibraryIsReportedNotOpened(_ setup: ReadOnlySetup) async throws {
        try await withLibraryDirectory { source in
            let manager = FileManager.default
            let directory = source.deletingLastPathComponent().appending(component: "只读的库", directoryHint: .isDirectory)
            let names = ["library.sqlite", "library.sqlite-wal", "library.sqlite-shm"]
            do {
                let library = try NoteLibrary.open(at: source)
                try await library.repository.create(Note(notebookID: UUID(), title: "之前写的"), blocks: [])
                // 库还开着时抄一份：最近的修改还在 -wal 里，相当于进程被杀掉时留下的样子
                try manager.createDirectory(at: directory, withIntermediateDirectories: false)
                for name in setup == .databaseWithoutWAL ? ["library.sqlite"] : names {
                    try manager.copyItem(
                        at: source.appending(component: name), to: directory.appending(component: name))
                }
            }
            defer {
                try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
                for name in names {
                    try? manager.setAttributes(
                        [.posixPermissions: 0o644], ofItemAtPath: directory.appending(path: name).path)
                }
            }
            let readOnly = setup == .everything ? names : ["library.sqlite"]
            for name in readOnly where manager.fileExists(atPath: directory.appending(component: name).path) {
                try manager.setAttributes(
                    [.posixPermissions: 0o444], ofItemAtPath: directory.appending(component: name).path)
            }
            if setup == .everything {
                try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
            }
            // -shm 只是 -wal 的索引，SQLite 打开时会重建，不算数据
            let before = try ["library.sqlite", "library.sqlite-wal"]
                .filter { manager.fileExists(atPath: directory.appending(component: $0).path) }
                .map { ($0, try Data(contentsOf: directory.appending(component: $0))) }

            let database = NoteLibrary.databaseURL(in: directory)
            #expect {
                try NoteLibrary.open(at: directory)
            } throws: { error in
                guard case NoteLibraryOpenError.readOnly(let url, let reason) = error else { return false }
                // 技术细节里有 SQLite 的错误，还有是哪个文件、为什么写不了
                return url == database && reason.contains("SQLite 错误 8") && reason.contains("library.sqlite：")
            }
            for (name, data) in before {
                #expect(try Data(contentsOf: directory.appending(component: name)) == data, "\(name) 一个字节都不能动")
            }
        }
    }

    @Test func cannotCreateWhenParentIsReadOnly() async throws {
        try await withLibraryDirectory { directory in
            // 上级目录只读：第一次启动建不了库目录
            let parent = directory.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path) }
            #expect {
                try NoteLibrary.open(at: directory)
            } throws: { error in
                guard case NoteLibraryOpenError.cannotCreate(let url, _) = error else { return false }
                return url == directory
            }
            #expect(!FileManager.default.fileExists(atPath: directory.path))
        }
    }

    @Test func fileInPlaceOfLibraryDirectoryIsNotFirstLaunch() async throws {
        try await withLibraryDirectory { directory in
            // 库目录的位置上是一个普通文件：说不清库在不在，报打不开，不动这个文件
            try FileManager.default.createDirectory(
                at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("占位".utf8).write(to: directory)
            #expect {
                try NoteLibrary.open(at: directory)
            } throws: { error in
                if case NoteLibraryOpenError.cannotOpen = error { return true }
                return false
            }
            #expect(try Data(contentsOf: directory) == Data("占位".utf8))
        }
    }

    @Test func openingRemovesOnlyStaleTemporaryFiles() async throws {
        try await withLibraryDirectory { directory in
            do { _ = try NoteLibrary.open(at: directory) }
            let now = Date.now
            var stale: [URL] = []
            var kept: [URL] = []
            for folder in ["attachments/.incoming", "ink/.incoming"] {
                let incoming = directory.appending(path: folder, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
                stale.append(try makeFile(in: incoming, named: "崩溃留下.tmp", modified: now.addingTimeInterval(-90_000)))
                kept.append(try makeFile(in: incoming, named: "正在写.tmp", modified: now.addingTimeInterval(-3_600)))
                kept.append(try makeFile(in: incoming, named: "不认识", modified: now.addingTimeInterval(-900_000)))
            }
            _ = try NoteLibrary.open(at: directory, now: now)
            for url in stale { #expect(!FileManager.default.fileExists(atPath: url.path), "\(url.path)") }
            for url in kept { #expect(FileManager.default.fileExists(atPath: url.path), "\(url.path)") }
        }
    }
}
