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
/// 真正的实现（FTS5 + 中文分词）在 NoteSearch 模块。排序只看命中次数（标题算两次），够测试和预览用。
public struct InMemorySearchService: SearchService {
    private let repository: any NoteRepository

    public init(repository: any NoteRepository) {
        self.repository = repository
    }

    public func search(_ query: SearchQuery) async throws -> SearchResults {
        // 和全文索引一样，只认有字母、数字、汉字的词，纯标点的词不算
        let terms = query.text.split(whereSeparator: \.isWhitespace)
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "*")) }
            .filter { $0.contains { $0.isLetter || $0.isNumber } }
        guard query.limit > 0, !terms.isEmpty else { return .empty }
        let filter = query.filter
        let matches = filter.matcher(notebooks: try await repository.notebooks())
        let notes = try await repository.notes(
            in: NoteQuery(scope: filter.inTrash ? .trash : .all, kinds: filter.kinds))

        var hits: [(hit: SearchHit, updatedAt: Date)] = []
        for note in notes where !note.isLocked && matches(note) {
            // 正文一块一行，和全文索引一样
            var lines: [String] = []
            var lineBlocks: [BlockID] = []
            for block in try await repository.blocks(of: note.id) {
                let text = block.content.plainText.replacing(/\R/, with: " ")
                guard !text.isEmpty else { continue }
                lines.append(text)
                lineBlocks.append(block.id)
            }
            let body = lines.joined(separator: "\n")
            let titleHits = Self.ranges(of: terms, in: note.title)
            let bodyHits = Self.ranges(of: terms, in: body)
            let allFound = terms.allSatisfy { term in
                !Self.ranges(of: [term], in: note.title).isEmpty || !Self.ranges(of: [term], in: body).isEmpty
            }
            guard allFound else { continue }
            let score = Double(2 * titleHits.count + bodyHits.count)
            let hit: SearchHit
            if bodyHits.isEmpty {
                hit = SearchHit(
                    noteID: note.id, blockID: nil, source: .title, snippet: note.title, highlights: titleHits,
                    title: note.title, titleHighlights: titleHits, score: score)
            } else {
                let excerpt = SearchSnippet.excerpt(of: body, hits: bodyHits)
                hit = SearchHit(
                    noteID: note.id, blockID: excerpt.line.map { lineBlocks[$0] }, source: .body,
                    snippet: excerpt.text, highlights: excerpt.highlights, title: note.title,
                    titleHighlights: titleHits, score: score)
            }
            hits.append((hit, note.updatedAt))
        }
        let ranked = hits.sorted { a, b in
            if a.hit.score != b.hit.score { return a.hit.score > b.hit.score }
            if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
            return a.hit.noteID.uuidString < b.hit.noteID.uuidString
        }
        return SearchResults(hits: ranked.prefix(query.limit).map(\.hit), totalCount: ranked.count)
    }

    /// 每个词在文字里出现的所有位置，按先后排好、重叠的合并
    private static func ranges(of terms: [String], in text: String) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = []
        for term in terms {
            var searchStart = text.startIndex
            while let range = text.range(
                of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                range: searchStart..<text.endIndex)
            {
                found.append(range)
                searchStart = range.upperBound
            }
        }
        var merged: [Range<String.Index>] = []
        for range in found.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}
