import Darwin
import Foundation
import OSLog

/// 附件和手写文件共用的落盘工具：先写临时文件，落盘后再原子改名到最终路径。
///
/// **落盘顺序**：macOS 上普通的 `fsync` 只把数据交给磁盘，不冲刷磁盘自己的写缓存，磁盘可以打乱写入顺序。
/// 断电时可能出现“数据库里的引用已经落盘、它指向的文件还没有”。所以这里用 `fcntl(fd, F_BARRIERFSYNC)`：
/// 它先做 `fsync`，再给磁盘发一个屏障，屏障之前写下的东西一定先于之后的写入落盘。
/// 文件写完、改名、目录项落盘之后才返回，之后数据库里写的引用就排在屏障后面。
/// 文件系统不支持屏障时退回 `F_FULLFSYNC`（更慢，但同样保证顺序），再不行才用普通的 `fsync`。
enum DurableFile {
    private static let logger = Logger(subsystem: "NoteStore", category: "DurableFile")

    /// 在 `directory` 里新建一个空的临时文件（`<UUID>.tmp`），目录不存在时一并创建。
    static func makeTemporaryFile(in directory: URL) throws -> URL {
        try createDirectory(directory)
        let temp = directory.appending(component: "\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temp.path])
        }
        return temp
    }

    /// 把写完整的临时文件落盘，原子地改名到 `destination`（替换原有的普通文件或符号链接），再让目录项落盘。
    /// 临时文件和目标必须在同一个卷上；`destination` 所在目录不存在时一并创建。
    static func install(_ temp: URL, at destination: URL) throws {
        let parent = destination.deletingLastPathComponent()
        try createDirectory(parent)
        try synchronize(temp)
        try rename(temp, to: destination)
        try synchronize(parent, directory: true)
    }

    /// 创建目录（含缺少的上级目录），并让每个新建目录的目录项落盘，保证断电后新目录也还在。
    static func createDirectory(_ url: URL) throws {
        var created: [URL] = []
        var current = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: current.path), current.pathComponents.count > 1 {
            created.append(current)
            current = current.deletingLastPathComponent()
        }
        guard !created.isEmpty else { return }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for directory in created { try synchronize(directory.deletingLastPathComponent(), directory: true) }
    }

    /// 让文件（或目录项）落盘，并保证它先于之后的写入落盘。见类型说明。
    static func synchronize(_ url: URL, directory: Bool = false) throws {
        let (fd, openErrno) = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return (Int32(-1), EINVAL) }
            let fd = open(path, directory ? O_RDONLY | O_DIRECTORY : O_WRONLY)
            return (fd, errno)
        }
        guard fd >= 0 else { throw posixError("open", url, openErrno) }
        defer { close(fd) }
        if fcntl(fd, F_BARRIERFSYNC) == 0 { return }
        if fcntl(fd, F_FULLFSYNC) == 0 { return }
        guard fsync(fd) == 0 else { throw posixError("fsync", url, errno) }
    }

    static func rename(_ from: URL, to: URL) throws {
        let (result, renameErrno) = from.withUnsafeFileSystemRepresentation { fromPath in
            to.withUnsafeFileSystemRepresentation { toPath in
                guard let fromPath, let toPath else { return (Int32(-1), EINVAL) }
                let result = Darwin.rename(fromPath, toPath)
                return (result, errno)
            }
        }
        guard result == 0 else { throw posixError("rename", to, renameErrno) }
    }

    /// 普通文件的大小；不存在、不是普通文件（目录、符号链接等）时为 nil。不跟随符号链接。
    static func regularFileSize(at url: URL) -> Int64? {
        guard let info = linkStatus(at: url), info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Int64(info.st_size)
    }

    /// `lstat` 的结果；路径不存在等情况为 nil。
    static func linkStatus(at url: URL) -> stat? {
        var info = stat()
        let found = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return lstat(path, &info) == 0
        }
        return found ? info : nil
    }

    /// 删掉 `directory` 里修改时间早于 `cutoff` 的临时文件（进程崩溃后留下的）。
    /// 只删名字以 `.tmp` 结尾的普通文件，别的东西不认识，一律不动。返回删掉的个数；目录不存在时为 0。
    @discardableResult
    static func removeStaleTemporaryFiles(in directory: URL, olderThan cutoff: Date) -> Int {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: Array(keys))
        else { return 0 }
        var removed = 0
        for entry in entries where entry.pathExtension == "tmp" {
            guard let values = try? entry.resourceValues(forKeys: keys),
                values.isRegularFile == true, values.isSymbolicLink != true,
                let modified = values.contentModificationDate, modified < cutoff
            else { continue }
            do {
                try FileManager.default.removeItem(at: entry)
                removed += 1
            } catch {
                logger.error("清理临时文件失败：\(entry.path, privacy: .public)：\(error.localizedDescription)")
            }
        }
        return removed
    }

    static func posixError(_ call: String, _ url: URL, _ code: Int32) -> Error {
        POSIXError(
            POSIXErrorCode(rawValue: code) ?? .EIO,
            userInfo: [NSFilePathErrorKey: url.path, NSLocalizedFailureReasonErrorKey: "\(call) 失败"])
    }
}
