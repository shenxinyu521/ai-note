import CryptoKit
import Foundation
import NoteCore

/// 磁盘上的附件存储，按内容寻址：附件放在 `<库目录>/attachments/<sha256 前两位>/<sha256>`，
/// 内容相同的文件只存一份（见 docs/02-技术架构.md 第 5 节）。
///
/// **写入规则**：内容先完整写进 `attachments/.incoming/` 下的临时文件，落盘后再用 `rename(2)`
/// 原子地放到最终路径，所以最终路径上永远不会出现写了一半的文件。临时目录和最终目录在同一个卷上，
/// 改名一定是原子的。（要等内容读完才知道 sha256，没法提前写进最终所在的子目录。）
/// 落盘用 `F_BARRIERFSYNC`，保证附件先于数据库里引用它的块落盘（见 `DurableFile`）。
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
/// 留下临时文件，它们从不被引用：打开笔记库时 `NoteLibrary` 调 `removeStaleTemporaryFiles(olderThan:)` 清理。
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
        if DurableFile.regularFileSize(at: fileURL(for: ref.sha256)) == ref.byteCount { return ref }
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
        guard DurableFile.regularFileSize(at: url) == ref.byteCount else {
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
        try DurableFile.makeTemporaryFile(in: incomingDirectory)
    }

    /// 删掉 `.incoming/` 里修改时间早于 `cutoff` 的临时文件（进程崩溃后留下的），返回删掉的个数。
    /// 正在导入的文件一直在写，修改时间是新的，所以只要 `cutoff` 够早（比如一天前）就不会误删。
    @discardableResult
    public func removeStaleTemporaryFiles(olderThan cutoff: Date) -> Int {
        DurableFile.removeStaleTemporaryFiles(in: incomingDirectory, olderThan: cutoff)
    }

    /// 把写完整的临时文件放到最终路径。已经有完好的一份时删掉临时文件；
    /// 没有、或者已有的大小不对时，落盘后原子地改名替换，再让所在目录落盘，保证断电后改名也还在。
    /// （库里的块引用附件前，附件必须已经落盘：否则断电后数据库里有引用、磁盘上却没有文件。）
    private func install(_ temp: URL, sha256: String, byteCount: Int64) throws {
        let destination = fileURL(for: sha256)
        if DurableFile.regularFileSize(at: destination) == byteCount {
            try? FileManager.default.removeItem(at: temp)
            return
        }
        try DurableFile.install(temp, at: destination)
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
}
