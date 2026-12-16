import CryptoKit
import Foundation
import NoteCore

/// `AttachmentStore` 的契约检查。任何实现都要通过全部检查。
///
/// 用法（Swift Testing）：
///
/// ```swift
/// @Test(arguments: AttachmentStoreContract.checks)
/// func contract(_ check: AttachmentStoreContract.Check) async throws {
///     try await check.run(MyAttachmentStore(...))   // 每项检查传一个全新的空存储
/// }
/// ```
///
/// 新增契约条款时，在 Services.swift 写清文档注释，并在这里加一项检查。
public enum AttachmentStoreContract {
    public struct Check: Sendable, CustomStringConvertible {
        public let name: String
        public let run: @Sendable (any AttachmentStore) async throws -> Void
        public var description: String { name }
    }

    public struct Violation: Error, CustomStringConvertible {
        public let description: String
    }

    public static let checks: [Check] = [
        Check(name: "同一文件导入两次只存一份，返回同一个 ref", run: importTwiceDeduplicates),
        Check(name: "文件名不同、内容相同：sha256 相同，fileName 和 mimeType 取这次的", run: sameContentDifferentNames),
        Check(name: "importFile 和 importData 内容相同时去重", run: fileAndDataDeduplicate),
        Check(name: "url(for:) 读回的字节完全一致，sha256 和 byteCount 正确", run: readBackIsExact),
        Check(name: "跨多个读块的文件读回一致", run: largeFileReadBack),
        Check(name: "空数据和空文件也能导入和读回", run: emptyContent),
        Check(name: "按扩展名推断 MIME，推断不出时用 application/octet-stream", run: mimeTypeFromExtension),
        Check(name: "同样内容并发导入：都成功，只存一份完整内容", run: concurrentImports),
        Check(name: "附件不存在时 url(for:) 抛出 attachmentNotFound", run: missingAttachment),
        Check(name: "sha256 格式不对时 url(for:) 抛出 invalid", run: malformedHash),
        Check(name: "导入不存在的文件时抛错", run: importMissingFile),
    ]

    // MARK: - 检查项

    static func importTwiceDeduplicates(_ store: any AttachmentStore) async throws {
        try await withScratchDirectory { dir in
            let data = sampleBytes(count: 10_000, seed: 1)
            let file = try write(data, to: dir, name: "照片.jpg")
            let first = try await store.importFile(at: file)
            let second = try await store.importFile(at: file)
            try expect(first == second, "同一文件两次导入应返回相同的 ref")
            let firstURL = try await store.url(for: first)
            let secondURL = try await store.url(for: second)
            try expect(firstURL == secondURL, "内容相同应只存一份（url 相同）")
            try expect(try Data(contentsOf: firstURL) == data, "读回的内容不一致")
        }
    }

    static func sameContentDifferentNames(_ store: any AttachmentStore) async throws {
        try await withScratchDirectory { dir in
            let data = sampleBytes(count: 4_096, seed: 2)
            let png = try await store.importFile(at: try write(data, to: dir, name: "截图.png"))
            let jpeg = try await store.importFile(at: try write(data, to: dir, name: "Copy of IMG_0001.jpeg"))
            try expect(png.sha256 == jpeg.sha256, "内容相同时 sha256 应相同")
            try expect(png.byteCount == jpeg.byteCount, "内容相同时 byteCount 应相同")
            try expect(png.fileName == "截图.png" && jpeg.fileName == "Copy of IMG_0001.jpeg", "fileName 应取这次导入的名字")
            try expect(png.mimeType == "image/png" && jpeg.mimeType == "image/jpeg", "mimeType 应按这次的扩展名推断")
            let pngURL = try await store.url(for: png)
            let jpegURL = try await store.url(for: jpeg)
            try expect(pngURL == jpegURL, "内容相同应只存一份（url 相同）")
        }
    }

    static func fileAndDataDeduplicate(_ store: any AttachmentStore) async throws {
        try await withScratchDirectory { dir in
            let data = sampleBytes(count: 2_000, seed: 3)
            let fromFile = try await store.importFile(at: try write(data, to: dir, name: "a.bin"))
            let fromData = try await store.importData(data, fileName: "粘贴的图片", mimeType: "image/heic")
            try expect(fromFile.sha256 == fromData.sha256, "importFile 和 importData 内容相同时 sha256 应相同")
            try expect(
                fromData.fileName == "粘贴的图片" && fromData.mimeType == "image/heic",
                "importData 应原样保留 fileName 和 mimeType")
            let fileURL = try await store.url(for: fromFile)
            let dataURL = try await store.url(for: fromData)
            try expect(fileURL == dataURL, "内容相同应只存一份（url 相同）")
        }
    }

    static func readBackIsExact(_ store: any AttachmentStore) async throws {
        try await withScratchDirectory { dir in
            let fileBytes = sampleBytes(count: 65_537, seed: 4)
            let fromFile = try await store.importFile(at: try write(fileBytes, to: dir, name: "数据.dat"))
            let dataBytes = sampleBytes(count: 777, seed: 5)
            let fromData = try await store.importData(
                dataBytes, fileName: "x.bin", mimeType: "application/octet-stream")
            for (ref, bytes) in [(fromFile, fileBytes), (fromData, dataBytes)] {
                try expect(ref.sha256 == hex(bytes), "sha256 应是内容的 SHA-256（十六进制小写）")
                try expect(ref.byteCount == Int64(bytes.count), "byteCount 应等于内容长度")
                try expect(try Data(contentsOf: try await store.url(for: ref)) == bytes, "读回的字节不一致")
            }
            try expect(fromFile.sha256 != fromData.sha256, "内容不同 sha256 应不同")
            // url(for:) 只看 sha256
            var renamed = fromData
            renamed.fileName = "别的名字.png"
            renamed.mimeType = "image/png"
            let renamedURL = try await store.url(for: renamed)
            let originalURL = try await store.url(for: fromData)
            try expect(renamedURL == originalURL, "url(for:) 应只看 sha256")
        }
    }

    static func largeFileReadBack(_ store: any AttachmentStore) async throws {
        try await withScratchDirectory { dir in
            // 3 MiB 多一点，且不是 2 的幂：实现按块流式读写时，最后一块不满。
            let data = sampleBytes(count: 3 * 1_048_576 + 12_345, seed: 6)
            let ref = try await store.importFile(at: try write(data, to: dir, name: "视频.mov"))
            try expect(ref.sha256 == hex(data) && ref.byteCount == Int64(data.count), "大文件的 sha256 或 byteCount 不对")
            try expect(try Data(contentsOf: try await store.url(for: ref)) == data, "大文件读回的字节不一致")
        }
    }

    static func emptyContent(_ store: any AttachmentStore) async throws {
        try await withScratchDirectory { dir in
            let emptyHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
            let fromData = try await store.importData(Data(), fileName: "空.txt", mimeType: "text/plain")
            let fromFile = try await store.importFile(at: try write(Data(), to: dir, name: "empty.txt"))
            for ref in [fromData, fromFile] {
                try expect(ref.sha256 == emptyHash && ref.byteCount == 0, "空内容的 sha256 或 byteCount 不对")
                try expect(try Data(contentsOf: try await store.url(for: ref)).isEmpty, "空内容读回应为空")
            }
        }
    }

    static func mimeTypeFromExtension(_ store: any AttachmentStore) async throws {
        try await withScratchDirectory { dir in
            let cases = [
                ("图.PNG", "image/png"), ("a.pdf", "application/pdf"), ("说明.txt", "text/plain"),
                ("x.unknownext123", "application/octet-stream"), ("没有扩展名", "application/octet-stream"),
            ]
            for (offset, (name, mime)) in cases.enumerated() {
                let ref = try await store.importFile(
                    at: try write(sampleBytes(count: 10, seed: 100 + offset), to: dir, name: name))
                try expect(ref.fileName == name, "fileName 应为文件名：\(name)")
                try expect(ref.mimeType == mime, "\(name) 的 mimeType 应为 \(mime)，实际是 \(ref.mimeType)")
            }
        }
    }

    static func concurrentImports(_ store: any AttachmentStore) async throws {
        try await withScratchDirectory { dir in
            let data = sampleBytes(count: 1_048_576 + 3, seed: 7)
            let files = try (0..<4).map { try write(data, to: dir, name: "副本\($0).bin") }
            let refs = try await withThrowingTaskGroup(of: AttachmentRef.self) { group in
                for i in 0..<12 {
                    if i % 3 == 0 {
                        group.addTask { try await store.importData(data, fileName: "粘贴\(i)", mimeType: "image/png") }
                    } else {
                        group.addTask { try await store.importFile(at: files[i % files.count]) }
                    }
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            try expect(refs.count == 12, "并发导入应全部成功")
            try expect(Set(refs.map(\.sha256)) == [hex(data)], "并发导入同样内容 sha256 应相同")
            var urls: Set<URL> = []
            for ref in refs { urls.insert(try await store.url(for: ref)) }
            try expect(urls.count == 1, "并发导入同样内容应只存一份")
            try expect(try Data(contentsOf: urls.first!) == data, "并发导入后内容不完整")
        }
    }

    static func missingAttachment(_ store: any AttachmentStore) async throws {
        let missing = hex(sampleBytes(count: 32, seed: 8))
        let ref = AttachmentRef(sha256: missing, mimeType: "image/png", fileName: "还没同步.png", byteCount: 32)
        do {
            _ = try await store.url(for: ref)
        } catch NoteCoreError.attachmentNotFound(let sha256) {
            try expect(sha256 == missing, "attachmentNotFound 应带上请求的 sha256")
            return
        } catch {
            throw Violation(description: "附件不存在时应抛出 attachmentNotFound，实际抛出 \(error)")
        }
        throw Violation(description: "附件不存在时应抛出 attachmentNotFound，实际没有抛错")
    }

    static func malformedHash(_ store: any AttachmentStore) async throws {
        let stored = try await store.importData(sampleBytes(count: 64, seed: 9), fileName: "a", mimeType: "image/png")
        let bad = [
            "", "../../etc/passwd", stored.sha256.uppercased(), String(stored.sha256.dropLast()),
            stored.sha256 + "0", "../" + stored.sha256.dropFirst(3), String(repeating: "g", count: 64),
        ]
        for sha256 in bad {
            var ref = stored
            ref.sha256 = sha256
            do {
                _ = try await store.url(for: ref)
            } catch NoteCoreError.invalid {
                continue
            } catch {
                throw Violation(description: "sha256 为 \(sha256) 时应抛出 invalid，实际抛出 \(error)")
            }
            throw Violation(description: "sha256 为 \(sha256) 时应抛出 invalid，实际没有抛错")
        }
    }

    static func importMissingFile(_ store: any AttachmentStore) async throws {
        try await withScratchDirectory { dir in
            try await expectThrows("导入不存在的文件应抛错") {
                _ = try await store.importFile(at: dir.appending(component: "不存在.png"))
            }
        }
    }

    // MARK: - 工具

    /// 确定性的伪随机字节，不同 seed 内容不同。
    static func sampleBytes(count: Int, seed: Int) -> Data {
        var state = UInt64(truncatingIfNeeded: seed) &* 0x9E37_79B9_7F4A_7C15 | 1
        var data = Data(count: count)
        data.withUnsafeMutableBytes { buffer in
            for i in buffer.indices {
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                buffer[i] = UInt8(truncatingIfNeeded: state)
            }
        }
        return data
    }

    static func hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func write(_ data: Data, to directory: URL, name: String) throws -> URL {
        let url = directory.appending(component: name)
        try data.write(to: url)
        return url
    }

    static func withScratchDirectory(_ body: (URL) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(component: "AttachmentStoreContract-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await body(dir)
    }

    static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw Violation(description: message) }
    }

    static func expectThrows(_ message: String, _ body: () async throws -> Void) async throws {
        do {
            try await body()
        } catch {
            return
        }
        throw Violation(description: message)
    }
}
