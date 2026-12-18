import Darwin
import Foundation
import GRDB
import NoteCore
import OSLog

/// 一个打开了的笔记库：库目录里的数据库、附件和手写数据（布局见 docs/02-技术架构.md 第 5 节）。
///
/// ```
/// <库目录>/
/// ├── library.sqlite          GRDBNoteRepository
/// ├── attachments/            FileAttachmentStore
/// └── ink/<drawingID>.drawing FileInkStore
/// ```
///
/// 用 `NoteLibrary.open(at:)` 打开，每个库目录在进程里只打开一次，三个存储都复用这一份。
public struct NoteLibrary: Sendable {
    public let directory: URL
    public let repository: GRDBNoteRepository
    public let attachments: FileAttachmentStore
    public let ink: FileInkStore

    public var databaseURL: URL { Self.databaseURL(in: directory) }

    /// 崩溃留下的临时文件放多久后清理
    public static let staleTemporaryFileAge: TimeInterval = 24 * 60 * 60

    private static let logger = Logger(subsystem: "NoteStore", category: "NoteLibrary")

    /// App 的笔记库目录：`Application Support/Library/`。开了沙盒时在
    /// `~/Library/Containers/<bundle-id>/Data/Library/Application Support/Library/`。
    public static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appending(component: "Library", directoryHint: .isDirectory)
    }

    public static func databaseURL(in directory: URL) -> URL {
        directory.appending(component: "library.sqlite", directoryHint: .notDirectory)
    }

    /// 打开库目录里的笔记库。
    ///
    /// - **还没有库**（`library.sqlite` 和 `library.sqlite-wal` 都不存在）：第一次启动，新建一个空库。
    ///   建不成时抛 `NoteLibraryOpenError.cannotCreate`。
    /// - **库在但打不开**（文件损坏、没有权限、版本比 App 新、只剩 `-wal`……）：抛 `cannotOpen` 或
    ///   `newerVersion`，**绝不新建空库**，也不迁移、不修改原来的文件。调用方应该显示错误并停下。
    /// - **库能读、写不进去**（文件或磁盘只读、系统不让这个版本的 App 改它）：抛 `readOnly`，不返回一个
    ///   只能读的库，免得用户以为存上了。调用方同样显示错误并停下。
    ///
    /// 打开成功后清理 `attachments/.incoming/`、`ink/.incoming/` 里超过 `staleTemporaryFileAge` 的临时文件。
    /// 会读写磁盘、跑迁移，不要在主线程上调。
    ///
    /// - Parameter extensions: 其它后端模块（比如 NoteSearch 的全文索引）挂到库上的分词器和迁移，
    ///   见 `NoteStoreExtension`。同一个库每次打开都要传同一组，少传了会当成更新版本的库（`newerVersion`）。
    public static func open(
        at directory: URL, now: Date = .now, extensions: [NoteStoreExtension] = []
    ) throws(NoteLibraryOpenError) -> NoteLibrary {
        let database = databaseURL(in: directory)
        let wal = directory.appending(component: "library.sqlite-wal", directoryHint: .notDirectory)

        let repository: GRDBNoteRepository
        switch (presence(of: database), presence(of: wal)) {
        case (.absent, .absent):
            // 第一次启动
            do {
                try DurableFile.createDirectory(directory)
                repository = try GRDBNoteRepository(databaseURL: database, extensions: extensions)
            } catch {
                throw .cannotCreate(directory: directory, reason: describe(error))
            }
            logger.info("新建了笔记库：\(directory.path, privacy: .public)")
        case (.absent, .present):
            // -wal 里可能有还没写进主文件的修改，新建空库会把它当成坏文件丢掉
            throw .cannotOpen(database: database, reason: "找不到 library.sqlite，但还有 library.sqlite-wal")
        case (.unknown(let code), _), (.absent, .unknown(let code)):
            throw .cannotOpen(database: database, reason: describe(POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)))
        case (.present, _):
            do {
                repository = try GRDBNoteRepository(databaseURL: database, extensions: extensions)
            } catch let error as UnknownMigrationsError {
                throw .newerVersion(database: database, unknownMigrations: error.identifiers)
            } catch let error as DatabaseError where error.resultCode == .SQLITE_READONLY {
                // 打开失败时连接已经关了，这时再试着读写打开文件，看看是哪个文件、为什么写不了
                let denied = [database, wal].lazy.compactMap(writeAccessProblem(of:)).first
                throw .readOnly(
                    database: database, reason: [describe(error), denied].compactMap(\.self).joined(separator: "\n"))
            } catch {
                throw .cannotOpen(database: database, reason: describe(error))
            }
        }

        let library = NoteLibrary(
            directory: directory, repository: repository,
            attachments: FileAttachmentStore(libraryDirectory: directory),
            ink: FileInkStore(libraryDirectory: directory))
        let cutoff = now.addingTimeInterval(-staleTemporaryFileAge)
        let removed =
            library.attachments.removeStaleTemporaryFiles(olderThan: cutoff)
            + library.ink.removeStaleTemporaryFiles(olderThan: cutoff)
        if removed > 0 { logger.info("清理了 \(removed) 个崩溃留下的临时文件") }
        return library
    }

    private enum Presence {
        case present
        /// `lstat` 报 ENOENT：路径上确实什么都没有
        case absent
        /// 没有权限、上级不是目录等：说不清有没有，宁可报打不开，也不新建
        case unknown(errno: Int32)
    }

    private static func presence(of url: URL) -> Presence {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return .unknown(errno: EINVAL) }
            var info = stat()
            if lstat(path, &info) == 0 { return .present }
            let code = errno
            return code == ENOENT ? .absent : .unknown(errno: code)
        }
    }

    /// 试着读写打开文件（不写任何东西），打不开时说明是哪个文件、为什么，比如系统不让写是 `EPERM`，
    /// 文件权限只读是 `EACCES`，磁盘只读是 `EROFS`。文件不存在时返回 nil。
    ///
    /// 只能在库的连接都关掉以后调用：进程关掉一个文件的任何一个描述符，都会放掉 SQLite 在这个文件上的锁。
    private static func writeAccessProblem(of url: URL) -> String? {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return nil }
            let descriptor = Darwin.open(path, O_RDWR | O_CLOEXEC)
            if descriptor >= 0 {
                Darwin.close(descriptor)
                return nil
            }
            let code = errno
            guard code != ENOENT else { return nil }
            return "\(url.lastPathComponent)：\(describe(POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)))"
        }
    }

    /// 给人看的技术细节，放进错误页里可以复制的那一段。
    static func describe(_ error: any Error) -> String {
        if let error = error as? DatabaseError {
            return "SQLite 错误 \(error.resultCode.rawValue)：\(error.message ?? "\(error.resultCode)")"
        }
        let nsError = error as NSError
        return "\(nsError.localizedDescription)（\(nsError.domain) \(nsError.code)）"
    }
}

/// 笔记库打不开的原因。
public enum NoteLibraryOpenError: Error, Equatable, CustomStringConvertible {
    /// 第一次启动，新建笔记库失败（比如磁盘满了、没有权限）。原来没有库，不会丢数据。
    case cannotCreate(directory: URL, reason: String)
    /// 笔记库在，但打不开：文件损坏、没有权限等。原来的文件没有动过。
    case cannotOpen(database: URL, reason: String)
    /// 笔记库是更新版本的 App 写的，里面有这个版本不认识的迁移。原来的文件没有动过。
    case newerVersion(database: URL, unknownMigrations: [String])
    /// 笔记库能读，但写不进去：文件或磁盘只读，或者系统不让这个进程写（比如开发版换了签名，见
    /// docs/spikes/C-24-只读笔记库.md）。打开了也存不上，所以不打开。原来的文件没有动过。
    case readOnly(database: URL, reason: String)

    /// 出问题的文件或目录
    public var url: URL {
        switch self {
        case .cannotCreate(let directory, _): directory
        case .cannotOpen(let database, _), .newerVersion(let database, _), .readOnly(let database, _): database
        }
    }

    /// 技术细节（错误码、不认识的迁移名）
    public var reason: String {
        switch self {
        case .cannotCreate(_, let reason), .cannotOpen(_, let reason), .readOnly(_, let reason): reason
        case .newerVersion(_, let unknown): "数据库里有这个版本不认识的迁移：\(unknown.joined(separator: "、"))"
        }
    }

    public var description: String { "\(url.path)\n\(reason)" }
}
