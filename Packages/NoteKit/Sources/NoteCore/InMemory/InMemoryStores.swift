import CryptoKit
import Foundation

/// 内存版附件存储。附件写到一个临时目录（`url(for:)` 需要返回真实文件），进程退出后由系统清理。
/// `importFile` 会把整个文件读进内存，只适合开发和测试；真正的实现是 NoteStore 的 `FileAttachmentStore`。
public actor InMemoryAttachmentStore: AttachmentStore {
    private let directory: URL
    private var known: Set<String> = []

    public init() {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NoteKit-InMemory-\(UUID().uuidString)", isDirectory: true)
    }

    public func importFile(at url: URL) async throws -> AttachmentRef {
        let data = try Data(contentsOf: url)
        let mime = AttachmentRef.mimeType(forFileExtension: url.pathExtension)
        return try await importData(data, fileName: url.lastPathComponent, mimeType: mime)
    }

    public func importData(_ data: Data, fileName: String, mimeType: String) async throws -> AttachmentRef {
        let hash = AttachmentRef.hexString(SHA256.hash(data: data))
        if !known.contains(hash) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent(hash), options: .atomic)
            known.insert(hash)
        }
        return AttachmentRef(sha256: hash, mimeType: mimeType, fileName: fileName, byteCount: Int64(data.count))
    }

    public func url(for ref: AttachmentRef) async throws -> URL {
        guard AttachmentRef.isValidSHA256(ref.sha256) else {
            throw NoteCoreError.invalid("附件 sha256 格式不对：\(ref.sha256)")
        }
        guard known.contains(ref.sha256) else { throw NoteCoreError.attachmentNotFound(sha256: ref.sha256) }
        return directory.appendingPathComponent(ref.sha256)
    }
}

/// 内存版手写数据存储。
public actor InMemoryInkStore: InkStore {
    private var drawings: [UUID: Data] = [:]

    public init() {}

    public func load(_ drawingID: UUID) async throws -> Data {
        guard let data = drawings[drawingID] else { throw NoteCoreError.notFound(drawingID) }
        return data
    }

    public func save(_ drawingID: UUID, data: Data) async throws {
        drawings[drawingID] = data
    }
}

/// 内存版搜索：逐篇做不区分大小写的子串匹配，只适合开发和测试。
/// 真正的实现（FTS5 + 中文分词）在 NoteSearch 模块。
public struct InMemorySearchService: SearchService {
    private let repository: any NoteRepository

    public init(repository: any NoteRepository) {
        self.repository = repository
    }

    public func search(_ query: SearchQuery) async throws -> [SearchHit] {
        let needle = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        let notes = try await repository.notes(in: NoteQuery(scope: query.scope, kinds: query.kinds))

        var hits: [SearchHit] = []
        for note in notes where !note.isLocked {
            if let hit = Self.match(needle, in: note.title, note: note.id, block: nil, source: .title, score: 2) {
                hits.append(hit)
            }
            for block in try await repository.blocks(of: note.id) {
                if let hit = Self.match(
                    needle, in: block.content.plainText, note: note.id, block: block.id, source: .body, score: 1)
                {
                    hits.append(hit)
                }
            }
        }
        return Array(hits.sorted { $0.score > $1.score }.prefix(query.limit))
    }

    private static func match(
        _ needle: String, in text: String, note: NoteID, block: BlockID?, source: SearchHit.Source, score: Double
    ) -> SearchHit? {
        guard let range = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) else {
            return nil
        }
        // 命中处前后各取 30 个字符作为摘要
        let start = text.index(range.lowerBound, offsetBy: -30, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: 30, limitedBy: text.endIndex) ?? text.endIndex
        let snippet = String(text[start..<end])
        let offset = text.distance(from: start, to: range.lowerBound)
        let lower = snippet.index(snippet.startIndex, offsetBy: offset)
        let upper = snippet.index(lower, offsetBy: text.distance(from: range.lowerBound, to: range.upperBound))
        return SearchHit(
            noteID: note, blockID: block, source: source, snippet: snippet, highlights: [lower..<upper], score: score)
    }
}
