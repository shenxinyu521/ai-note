import Darwin
import Foundation
import NoteCore

/// 磁盘上的手写数据存储：每份 `PKDrawing.dataRepresentation()` 存成 `<库目录>/ink/<drawingID>.drawing`
/// （见 docs/02-技术架构.md 第 5 节）。
///
/// **写入规则**：和附件一样，先完整写进 `ink/.incoming/` 下的临时文件，用 `F_BARRIERFSYNC` 落盘，
/// 再用 `rename(2)` 原子地替换最终文件，最后让目录项落盘（见 `DurableFile`）。所以最终路径上要么是旧的
/// 完整数据，要么是新的完整数据，不会是写了一半的。
///
/// **并发**：没有可变状态。同一份数据并发保存时各写各的临时文件，最后一次改名的那份留下，读出的总是
/// 其中某一次的完整内容；保存的先后顺序由调用方（`NoteInk` 的 `InkLibrary`）保证。
///
/// **读不了的文件**：最终路径上是目录、符号链接等不是普通文件的东西时，`load` 抛 `NoteCoreError.invalid`，
/// 不当作不存在：调用方遇到 `notFound` 会当成空白画布，之后的保存会盖掉原来的东西。保存时符号链接
/// 会被替换成普通文件（改名替换的是链接本身），目录则保存失败，不删不认识的东西。
public struct FileInkStore: InkStore {
    /// `<库目录>/ink`
    public let directory: URL
    /// 保存用的临时文件目录
    let incomingDirectory: URL

    /// - Parameter libraryDirectory: 库目录（`library.sqlite` 所在的目录）。`ink/` 在第一次保存时创建。
    public init(libraryDirectory: URL) {
        directory = libraryDirectory.appending(component: "ink", directoryHint: .isDirectory)
        incomingDirectory = directory.appending(component: ".incoming", directoryHint: .isDirectory)
    }

    public func load(_ drawingID: UUID) async throws -> Data {
        let url = fileURL(for: drawingID)
        guard let info = DurableFile.linkStatus(at: url) else { throw NoteCoreError.notFound(drawingID) }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw NoteCoreError.invalid("手写数据 \(drawingID) 的位置上不是普通文件：\(url.path)")
        }
        return try Data(contentsOf: url)
    }

    public func save(_ drawingID: UUID, data: Data) async throws {
        let temp = try DurableFile.makeTemporaryFile(in: incomingDirectory)
        do {
            try data.write(to: temp)
            try DurableFile.install(temp, at: fileURL(for: drawingID))
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    /// 删掉 `.incoming/` 里修改时间早于 `cutoff` 的临时文件（进程崩溃后留下的），返回删掉的个数。
    @discardableResult
    public func removeStaleTemporaryFiles(olderThan cutoff: Date) -> Int {
        DurableFile.removeStaleTemporaryFiles(in: incomingDirectory, olderThan: cutoff)
    }

    /// 某份手写数据的文件位置（不管存不存在）。
    public func fileURL(for drawingID: UUID) -> URL {
        directory.appending(component: "\(drawingID.uuidString).drawing", directoryHint: .notDirectory)
    }
}
