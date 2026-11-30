import Foundation

// 数据模型。说明见 docs/02-技术架构.md 第 4 节；两者不一致时以本文件为准。
// 修改本文件需要 Claude 审批（CODEOWNERS）。
//
// 约定：
// - 所有 ID 都是客户端生成的 UUID，离线也能创建，便于同步。
// - 删除一律是软删除：写 deletedAt（墓碑），由存储层在 30 天后清理。
// - 同级元素用 sortKey（分数索引，见 SortKey.swift）排序。

public typealias NotebookID = UUID
public typealias NoteID = UUID
public typealias BlockID = UUID

// MARK: - 笔记本

public struct Notebook: Identifiable, Hashable, Sendable, Codable {
    public var id: NotebookID
    /// 上级笔记本；nil 表示顶层
    public var parentID: NotebookID?
    public var name: String
    public var sortKey: String
    public var updatedAt: Date
    public var deletedAt: Date?

    public init(
        id: NotebookID = UUID(),
        parentID: NotebookID? = nil,
        name: String,
        sortKey: String,
        updatedAt: Date = .now,
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.sortKey = sortKey
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }
}

// MARK: - 笔记

public enum NoteKind: String, Hashable, Sendable, Codable, CaseIterable {
    /// 文字笔记，可内嵌手写块、图片、表格等
    case document
    /// 整页手写
    case handwriting
    /// 白板
    case whiteboard
}

public struct Note: Identifiable, Hashable, Sendable, Codable {
    public var id: NoteID
    public var notebookID: NotebookID
    public var kind: NoteKind
    public var title: String
    /// 规范化后的标签，层级用 "/" 分隔，例如 "工作/项目A"。见 Tag.normalize
    public var tags: Set<String>
    public var isPinned: Bool
    /// 加密笔记：不进入搜索索引，不发送给 AI
    public var isLocked: Bool
    public var createdAt: Date
    public var updatedAt: Date
    /// 非 nil 表示在废纸篓里
    public var deletedAt: Date?

    public init(
        id: NoteID = UUID(),
        notebookID: NotebookID,
        kind: NoteKind = .document,
        title: String,
        tags: Set<String> = [],
        isPinned: Bool = false,
        isLocked: Bool = false,
        createdAt: Date = .now,
        updatedAt: Date = .now,
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.notebookID = notebookID
        self.kind = kind
        self.title = title
        self.tags = tags
        self.isPinned = isPinned
        self.isLocked = isLocked
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    public var isTrashed: Bool { deletedAt != nil }
}

public enum Tag {
    /// 去掉首尾空白和开头的 "#"，去掉多余的 "/"，统一小写（只影响拉丁字母）。
    /// 返回 nil 表示不是有效标签。
    public static func normalize(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("#") { s.removeFirst() }
        let parts = s.split(separator: "/").map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }

    /// `tag` 是否等于 `ancestor` 或在它下面。例如 "工作/项目a" 属于 "工作"。
    public static func tag(_ tag: String, isWithin ancestor: String) -> Bool {
        tag == ancestor || tag.hasPrefix(ancestor + "/")
    }
}

// MARK: - 块

public struct Block: Identifiable, Hashable, Sendable, Codable {
    public var id: BlockID
    public var noteID: NoteID
    /// 父块：列表嵌套、折叠块的内容、表格单元格
    public var parentID: BlockID?
    public var sortKey: String
    public var content: BlockContent
    /// 由存储层维护，调用方不需要设置
    public var updatedAt: Date
    /// 由存储层在每次修改时加 1，同步用来检测冲突
    public var version: Int64
    public var deletedAt: Date?

    public init(
        id: BlockID = UUID(),
        noteID: NoteID,
        parentID: BlockID? = nil,
        sortKey: String,
        content: BlockContent,
        updatedAt: Date = .now,
        version: Int64 = 0,
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.noteID = noteID
        self.parentID = parentID
        self.sortKey = sortKey
        self.content = content
        self.updatedAt = updatedAt
        self.version = version
        self.deletedAt = deletedAt
    }
}

public enum BlockContent: Hashable, Sendable, Codable {
    case paragraph(RichText)
    case heading(level: Int, text: RichText)
    case bulletItem(RichText)
    case numberedItem(RichText)
    case todo(checked: Bool, text: RichText)
    case quote(RichText)
    case callout(icon: String, text: RichText)
    /// 折叠块；内容是子块
    case toggle(RichText)
    case code(language: String, text: String)
    case math(latex: String)
    /// 表格；单元格是子块，按 sortKey 逐行排列
    case table(columns: Int)
    case image(AttachmentRef, width: Double?)
    case file(AttachmentRef)
    case ink(InkRef)
    /// 嵌入另一篇笔记或白板
    case embed(NoteID)
    case divider

    /// 块里的富文本（没有则为 nil）
    public var richText: RichText? {
        switch self {
        case .paragraph(let t), .bulletItem(let t), .numberedItem(let t),
            .quote(let t), .toggle(let t):
            return t
        case .heading(_, let t), .todo(_, let t), .callout(_, let t):
            return t
        default:
            return nil
        }
    }

    /// 用于搜索和预览的纯文本
    public var plainText: String {
        switch self {
        case .code(_, let text): return text
        case .math(let latex): return latex
        case .file(let ref): return ref.fileName
        default: return richText?.plainText ?? ""
        }
    }
}

// MARK: - 富文本

/// 富文本 = 一串带样式的文本片段
public struct RichText: Hashable, Sendable, Codable, ExpressibleByStringLiteral {
    public var runs: [TextRun]

    public init(runs: [TextRun] = []) { self.runs = runs }
    public init(_ plain: String) { self.runs = plain.isEmpty ? [] : [TextRun(plain)] }
    public init(stringLiteral value: String) { self.init(value) }

    public var plainText: String { runs.map(\.text).joined() }

    /// 文本里所有指向其它笔记的链接
    public var noteLinks: [(note: NoteID, block: BlockID?)] {
        runs.flatMap { run in
            run.marks.compactMap { mark -> (NoteID, BlockID?)? in
                if case .noteLink(let note, let block) = mark { return (note, block) }
                return nil
            }
        }
    }
}

public struct TextRun: Hashable, Sendable, Codable {
    public var text: String
    public var marks: Set<Mark>

    public init(_ text: String, marks: Set<Mark> = []) {
        self.text = text
        self.marks = marks
    }
}

public enum Mark: Hashable, Sendable, Codable {
    case bold, italic, underline, strikethrough, code
    case highlight(color: String)
    case link(URL)
    /// [[双向链接]]；blockID 非 nil 时是块引用
    case noteLink(NoteID, blockID: BlockID?)
    case tag(String)
}

// MARK: - 附件与手写

public struct AttachmentRef: Hashable, Sendable, Codable {
    /// 内容的 SHA-256（十六进制小写），同样的文件只存一份
    public var sha256: String
    public var mimeType: String
    public var fileName: String
    public var byteCount: Int64

    public init(sha256: String, mimeType: String, fileName: String, byteCount: Int64) {
        self.sha256 = sha256
        self.mimeType = mimeType
        self.fileName = fileName
        self.byteCount = byteCount
    }
}

public enum PaperStyle: String, Hashable, Sendable, Codable, CaseIterable {
    case blank, lined, grid, dotted
}

public struct InkRef: Hashable, Sendable, Codable {
    /// 对应 InkStore 里的一份 PKDrawing 数据
    public var drawingID: UUID
    public var width: Double
    public var height: Double
    public var paper: PaperStyle

    public init(drawingID: UUID = UUID(), width: Double, height: Double, paper: PaperStyle = .blank) {
        self.drawingID = drawingID
        self.width = width
        self.height = height
        self.paper = paper
    }
}
