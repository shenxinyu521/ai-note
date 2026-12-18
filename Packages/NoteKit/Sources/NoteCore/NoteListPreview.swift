import Foundation

// 列表卡片上从正文算出来的东西，以及算法。修改本文件需要 Claude 审批（CODEOWNERS）。
//
// 存储层在保存块时按这里的规则算好存起来，列表查询直接读（`NoteRepository.listItems`）。
// 内存实现和存储层用同一份规则，所以两边的结果一样。

/// 笔记列表卡片上的摘要、第一张图片和手写画布。
///
/// 这是从块算出来的显示用数据，不是笔记的一部分，不保存、不同步（保存和同步的单位是 `Note` 和 `Block`）。
public struct NoteListPreview: Hashable, Sendable {
    /// 摘要最多多少个字符（`Character`）。卡片最多显示三行，按最宽的列表栏估算，够用还有富余。
    public static let summaryLength = 150

    /// 什么都没有：没有正文的笔记、加密笔记
    public static let empty = NoteListPreview()

    /// 正文开头的纯文本（各块的 `BlockContent.plainText`）：去掉格式，块和块之间、换行、制表符和连续的空白
    /// 都变成一个空格，去掉首尾空白，最多 `summaryLength` 个字符，不会以空格结尾。
    public var summary: String
    /// 第一个图片块（`.image`）的附件
    public var firstImage: AttachmentRef?
    /// 第一个手写块（`.ink`）的画布。整页手写笔记（`NoteKind.handwriting`）就是它那一张画布
    public var ink: InkRef?

    public init(summary: String = "", firstImage: AttachmentRef? = nil, ink: InkRef? = nil) {
        self.summary = summary
        self.firstImage = firstImage
        self.ink = ink
    }

    /// 从一篇笔记的未删除块算出预览。块的顺序不限：按 `documentOrder` 排好后，交给 `Builder` 逐块处理。
    public init(blocks: [Block]) {
        var builder = Builder()
        for block in Self.documentOrder(blocks, id: \.id, parentID: \.parentID, sortKey: \.sortKey) {
            if builder.isComplete { break }
            builder.add(block.content)
        }
        self = builder.preview
    }

    /// 块在笔记里的先后顺序：块树的先序遍历（父块在前，紧跟着它的子块），同级按 (sortKey, id) 升序，
    /// id 按 `uuidString` 比较（和存储层按 16 字节比较的顺序相同）。
    ///
    /// - 父块不在 `items` 里的块（父块还没同步到、已经删除）当作顶层块。
    /// - 父链成环的块（同步出错才会有）没有哪个顶层块能走到，排在最后，同样按先序。
    public static func documentOrder<Item>(
        _ items: [Item], id: (Item) -> BlockID, parentID: (Item) -> BlockID?, sortKey: (Item) -> String
    ) -> [Item] {
        let ids = items.map(id)
        let keys = items.map(sortKey)
        let sorted = items.indices.sorted { a, b in
            keys[a] != keys[b] ? keys[a] < keys[b] : precedes(ids[a], ids[b])
        }
        let present = Set(ids)

        var children: [BlockID: [Int]] = [:]
        var roots: [Int] = []
        for index in sorted {
            if let parent = parentID(items[index]), present.contains(parent) {
                children[parent, default: []].append(index)
            } else {
                roots.append(index)
            }
        }

        var visited = [Bool](repeating: false, count: items.count)
        var result: [Item] = []
        result.reserveCapacity(items.count)
        for start in roots + sorted where !visited[start] {
            var stack = [start]
            while let index = stack.popLast() {
                guard !visited[index] else { continue }
                visited[index] = true
                result.append(items[index])
                if let kids = children[ids[index]] { stack.append(contentsOf: kids.reversed()) }
            }
        }
        return result
    }

    /// 按 16 个字节逐个比较，和按 `uuidString` 比较的结果一样（十六进制大写，连字符在固定位置）。
    private static func precedes(_ a: UUID, _ b: UUID) -> Bool {
        withUnsafeBytes(of: a.uuid) { a in
            withUnsafeBytes(of: b.uuid) { b in a.lexicographicallyPrecedes(b) }
        }
    }

    /// 按块在笔记里的顺序（`documentOrder`）一块一块喂进来，算出预览。
    ///
    /// 存储层可以边读边算：`isComplete` 以后的块不用再看；`needsText` 为 false 以后，只有可能是图片、手写的块
    /// 才需要解码。
    public struct Builder: Sendable {
        private var text = ""
        private var length = 0
        private var pendingSpace = false
        private var isFull = false
        private var firstImage: AttachmentRef?
        private var ink: InkRef?

        public init() {}

        /// 摘要还没满
        public var needsText: Bool { !isFull }
        /// 还没遇到图片块
        public var needsImage: Bool { firstImage == nil }
        /// 还没遇到手写块
        public var needsInk: Bool { ink == nil }
        /// 后面的块都不会再改变结果了
        public var isComplete: Bool { !needsText && !needsImage && !needsInk }

        public var preview: NoteListPreview { NoteListPreview(summary: text, firstImage: firstImage, ink: ink) }

        public mutating func add(_ content: BlockContent) {
            switch content {
            case .image(let ref, _) where firstImage == nil: firstImage = ref
            case .ink(let ref) where ink == nil: ink = ref
            default: break
            }
            if !isFull { appendText(content.plainText) }
        }

        /// 空白（含换行）只记下“这里该有一个空格”，等到下一个非空白字符时再写；块和块之间也算空白。
        /// 放不下“空格 + 下一个字符”时就满了，所以摘要不会以空格结尾。
        private mutating func appendText(_ plain: String) {
            for character in plain {
                if character.isWhitespace {
                    pendingSpace = length > 0
                    continue
                }
                let needed = pendingSpace ? 2 : 1
                guard length + needed <= NoteListPreview.summaryLength else {
                    isFull = true
                    return
                }
                if pendingSpace { text.append(" ") }
                text.append(character)
                length += needed
                pendingSpace = false
                if length == NoteListPreview.summaryLength {
                    isFull = true
                    return
                }
            }
            if length > 0 { pendingSpace = true }
        }
    }
}

// MARK: - 列表卡片

/// 笔记列表里的一张卡片：笔记，加上从正文算出来的摘要、第一张图片和手写画布。
/// 只用来显示；要改笔记，改 `note` 以后照常调 `update`。
public struct NoteListItem: Identifiable, Hashable, Sendable {
    public var note: Note
    /// 加密笔记是 `NoteListPreview.empty`
    public var preview: NoteListPreview

    public var id: NoteID { note.id }

    public init(note: Note, preview: NoteListPreview) {
        self.note = note
        self.preview = preview
    }
}

// MARK: - 侧栏篇数

/// 侧栏每一行的篇数。除了 `trash`，都不含废纸篓里的笔记；都不分笔记类型。
public struct NoteCounts: Hashable, Sendable {
    /// 全部笔记，等于 `.all` 查到的篇数
    public var all: Int
    /// 置顶，等于 `.pinned` 查到的篇数
    public var pinned: Int
    /// 废纸篓，等于 `.trash` 查到的篇数
    public var trash: Int
    /// 每个未删除的笔记本的篇数，含子笔记本里的，等于 `.notebook(id, includeDescendants: true)` 查到的篇数。
    /// 篇数是 0 的笔记本不在里面，取的时候用 `notebooks[id, default: 0]`。
    public var notebooks: [NotebookID: Int]
    /// 每个标签的篇数，含子标签，等于 `.tag(标签)` 查到的篇数：一篇笔记同时带“工作”和“工作/项目a”，
    /// “工作”只算它一次。键是规范化后的标签，也包括只作为上级出现的标签（只有“工作/项目a”时也有“工作”），
    /// 所以侧栏的标签树可以直接用这些键搭。只有废纸篓里的笔记带着的标签不在里面。
    public var tags: [String: Int]

    public init(
        all: Int = 0, pinned: Int = 0, trash: Int = 0, notebooks: [NotebookID: Int] = [:], tags: [String: Int] = [:]
    ) {
        self.all = all
        self.pinned = pinned
        self.trash = trash
        self.notebooks = notebooks
        self.tags = tags
    }
}
