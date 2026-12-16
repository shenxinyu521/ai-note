import CryptoKit
import Foundation
import NoteCore

/// 磁盘上的附件存储，按内容寻址：附件放在 `<库目录>/attachments/<sha256 前两位>/<sha256>`，
/// 内容相同的文件只存一份（见 docs/02-技术架构.md 第 5 节）。
///
/// **写入规则**：内容先完整写进 `attachments/.incoming/` 下的临时文件，fsync 后再用 `rename(2)`
/// 原子地放到最终路径，所以最终路径上永远不会出现写了一半的文件。临时目录和最终目录在同一个卷上，
/// 改名一定是原子的。（要等内容读完才知道 sha256，没法提前写进最终所在的子目录。）
///
/// **并发**：没有可变状态，同一个库可以同时导入多个文件。同样的内容并发导入时，每次导入各写各的临时文件，
/// 最后的改名谁先谁后都只是用完整的同样内容替换完整的同样内容，所以都成功、只留一份。
/// 不用 actor：大文件导入要读写几百 MB，放在 actor 上会让 `url(for:)` 排在后面等。
///
/// **坏文件**：最终路径上已有文件、但大小和内容长度不一致时，当作坏文件：导入时用这次的内容替换，
/// `url(for:)` 按不存在处理（抛 `attachmentNotFound`）。只比较大小，不重新计算已有文件的哈希。
/// 符号链接同样当作坏文件替换；最终路径被目录占了时导入抛错，不认识的东西不删。
///
/// 不做删除和垃圾回收：以后要配合引用计数和软删除规则一起做。进程崩溃时 `.incoming/` 里可能
/// 留下临时文件，它们从不被引用，以后做清理时可以直接删除。
public struct FileAttachmentStore: AttachmentStore {
    /// `<库目录>/attachments`
    public let directory: URL
    /// 导入用的临时文件目录
    let incomingDirectory: URL

    /// 每次读写的块大小。导入时内存里最多只有一块。
    static let chunkSize = 1 << 20

    /// - Parameter libraryDirectory: 库目录（`library.sqlite` 所在的目录）。`attachments/` 在第一次导入时创建。
    public init(libraryDirectory: URL) {
        directory = libraryDirectory.appending(component: "attachments", directoryHint: .isDirectory)
        incomingDirectory = directory.appending(component: ".incoming", directoryHint: .isDirectory)
    }

    /// 流式导入：边读边算 SHA-256 边写临时文件，内存里最多只有一块（1 MiB），几百 MB 的文件也没问题。
    ///
    /// 沙盒里用户选的文件（安全作用域 URL）由调用方负责：调用前 `url.startAccessingSecurityScopedResource()`，
    /// 本方法返回（或抛错）后再 `stopAccessingSecurityScopedResource()`。本方法不会打开或关闭安全作用域。
    ///
    /// 任务被取消时抛出 `CancellationError`，不留下任何文件。
    public func importFile(at url: URL) async throws -> AttachmentRef {
        let temp = try makeTemporaryFile()
        do {
            let (sha256, byteCount) = try Self.copyAndHash(from: url, to: temp)
            try install(temp, sha256: sha256, byteCount: byteCount)
            return AttachmentRef(
                sha256: sha256, mimeType: AttachmentRef.mimeType(forFileExtension: url.pathExtension),
                fileName: url.lastPathComponent, byteCount: byteCount)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    public func importData(_ data: Data, fileName: String, mimeType: String) async throws -> AttachmentRef {
        let ref = AttachmentRef(
            sha256: AttachmentRef.hexString(SHA256.hash(data: data)), mimeType: mimeType, fileName: fileName,
            byteCount: Int64(data.count))
        // 已经有完好的一份就不用再写
        if Self.regularFileSize(at: fileURL(for: ref.sha256)) == ref.byteCount { return ref }
        let temp = try makeTemporaryFile()
        do {
            try data.write(to: temp)
            try install(temp, sha256: ref.sha256, byteCount: ref.byteCount)
            return ref
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    /// 附件文件的位置。文件不存在、或者大小和 `ref.byteCount` 不一致（坏文件）时抛出 `attachmentNotFound`。
    public func url(for ref: AttachmentRef) async throws -> URL {
        guard AttachmentRef.isValidSHA256(ref.sha256) else {
            throw NoteCoreError.invalid("附件 sha256 格式不对：\(ref.sha256)")
        }
        let url = fileURL(for: ref.sha256)
        guard Self.regularFileSize(at: url) == ref.byteCount else {
            throw NoteCoreError.attachmentNotFound(sha256: ref.sha256)
        }
        return url
    }

    // MARK: - 实现

    /// sha256 必须已经校验过（或是自己算出来的）。
    func fileURL(for sha256: String) -> URL {
        directory.appending(component: String(sha256.prefix(2)), directoryHint: .isDirectory)
            .appending(component: sha256, directoryHint: .notDirectory)
    }

    private func makeTemporaryFile() throws -> URL {
        try Self.createDirectoryDurably(incomingDirectory)
        let temp = incomingDirectory.appending(component: "\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temp.path])
        }
        return temp
    }

    /// 把写完整的临时文件放到最终路径。已经有完好的一份时删掉临时文件；
    /// 没有、或者已有的大小不对时，fsync 临时文件后原子地改名替换，再 fsync 所在目录，保证断电后改名也还在。
    /// （库里的块引用附件前，附件必须已经落盘：否则断电后数据库里有引用、磁盘上却没有文件。）
    private func install(_ temp: URL, sha256: String, byteCount: Int64) throws {
        let destination = fileURL(for: sha256)
        if Self.regularFileSize(at: destination) == byteCount {
            try? FileManager.default.removeItem(at: temp)
            return
        }
        let shard = destination.deletingLastPathComponent()
        try Self.createDirectoryDurably(shard)
        try Self.synchronize(temp)
        try Self.rename(temp, to: destination)
        try Self.synchronize(shard, directory: true)
    }

    private static func copyAndHash(from source: URL, to temp: URL) throws -> (sha256: String, byteCount: Int64) {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: temp)
        defer { try? output.close() }
        var hasher = SHA256()
        var byteCount: Int64 = 0
        while true {
            try Task.checkCancellation()
            // 读出的块可能挂在自动释放池里，每块用完就放掉，避免整个文件堆在内存里。
            let done = try autoreleasepool {
                guard let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty else { return true }
                hasher.update(data: chunk)
                try output.write(contentsOf: chunk)
                byteCount += Int64(chunk.count)
                return false
            }
            if done { break }
        }
        return (AttachmentRef.hexString(hasher.finalize()), byteCount)
    }

    /// 普通文件的大小；不存在、不是普通文件（目录、符号链接等）时为 nil。不跟随符号链接。
    static func regularFileSize(at url: URL) -> Int64? {
        var info = stat()
        let found = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return lstat(path, &info) == 0
        }
        guard found, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Int64(info.st_size)
    }

    /// 创建目录（含缺少的上级目录），并 fsync 每个新建目录的上级，保证断电后新目录的目录项也还在。
    private static func createDirectoryDurably(_ url: URL) throws {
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

    private static func synchronize(_ url: URL, directory: Bool = false) throws {
        let (fd, openErrno) = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return (Int32(-1), EINVAL) }
            let fd = open(path, directory ? O_RDONLY | O_DIRECTORY : O_WRONLY)
            return (fd, errno)
        }
        guard fd >= 0 else { throw posixError("open", url, openErrno) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw posixError("fsync", url, errno) }
    }

    private static func rename(_ from: URL, to: URL) throws {
        let (result, renameErrno) = from.withUnsafeFileSystemRepresentation { fromPath in
            to.withUnsafeFileSystemRepresentation { toPath in
                guard let fromPath, let toPath else { return (Int32(-1), EINVAL) }
                let result = Darwin.rename(fromPath, toPath)
                return (result, errno)
            }
        }
        guard result == 0 else { throw posixError("rename", to, renameErrno) }
    }

    private static func posixError(_ call: String, _ url: URL, _ code: Int32) -> Error {
        POSIXError(
            POSIXErrorCode(rawValue: code) ?? .EIO,
            userInfo: [NSFilePathErrorKey: url.path, NSLocalizedFailureReasonErrorKey: "\(call) 失败"])
    }
}
