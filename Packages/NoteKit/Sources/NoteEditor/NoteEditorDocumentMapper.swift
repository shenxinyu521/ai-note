import AppKit
import Foundation
import NoteCore
import NoteDesign

/// 需要跨往返保留的块级扩展元数据（如父块 ID、代码块语言、提示图标及非文本占位块载荷）。
public struct PreservedBlockMetadata: Equatable, Sendable {
    public var parentID: BlockID?
    public var calloutIcon: String?
    public var codeLanguage: String?
    public var opaqueContent: BlockContent?

    public init(
        parentID: BlockID? = nil,
        calloutIcon: String? = nil,
        codeLanguage: String? = nil,
        opaqueContent: BlockContent? = nil
    ) {
        self.parentID = parentID
        self.calloutIcon = calloutIcon
        self.codeLanguage = codeLanguage
        self.opaqueContent = opaqueContent
    }
}

/// 文档末尾空行（位于最后一个 `\n` 之后或空文档）对应的块状态。
public struct TrailingEmptyBlockState: Equatable, Sendable {
    public var id: BlockID
    public var kind: EditorBlockKind
    public var listNumber: Int
    /// 列表缩进级别（0 是顶格）
    public var level: Int
    /// 实际的缩进级别（`ListStructureWalker` 按前面的列表算出来的，可能比 `level` 浅），画装饰时按它定位
    public var displayLevel: Int

    public init(id: BlockID, kind: EditorBlockKind, listNumber: Int = 1, level: Int = 0) {
        self.id = id
        self.kind = kind
        self.listNumber = listNumber
        self.level = kind.isListLike ? level : 0
        self.displayLevel = self.level
    }
}

/// 列表的层级和序号：按文档顺序一段一段喂进来，算出每段实际的缩进级别、有序列表的序号和父块。
///
/// - 不是列表的段落把列表断开，序号从 1 重新数。
/// - 缩进最多比上一个列表项深一级（第一个列表项只能顶格），超出的按能到的最深一级算。
/// - 序号按级别分开数：缩进进去的子列表从 1 数，回到上一级接着数；同一级中间夹着无序列表或待办时重新数。
struct ListStructureWalker {
    struct Item: Equatable {
        let level: Int
        let number: Int
        /// 父块（上一级最近的列表项）在喂进来的顺序里的下标
        let parentIndex: Int?
    }

    /// 每一级最近的列表项的下标，和这一级的有序列表数到几了
    private var levels: [(index: Int, count: Int)] = []

    mutating func next(index: Int, kind: EditorBlockKind, requestedLevel: Int) -> Item {
        guard kind.isListLike else {
            levels.removeAll()
            return Item(level: 0, number: 1, parentIndex: nil)
        }
        let level = min(max(requestedLevel, 0), levels.count, EditorMetrics.maxIndentLevel)
        let previousCount = level < levels.count ? levels[level].count : 0
        levels.removeSubrange(level..<levels.count)
        let count = kind == .numberedItem ? previousCount + 1 : 0
        levels.append((index, count))
        return Item(level: level, number: max(count, 1), parentIndex: level > 0 ? levels[level - 1].index : nil)
    }
}

/// 双向链接 URL 编解码器（`ainote://note/<noteID>[#<blockID>]`）。
public enum EditorNoteLinkCodec {
    public static let scheme = "ainote"
    public static let host = "note"

    public static func encodeTarget(noteID: NoteID, blockID: BlockID?) -> String {
        if let blockID {
            return "\(noteID.uuidString)#\(blockID.uuidString)"
        }
        return noteID.uuidString
    }

    public static func decodeTarget(_ raw: String) -> (noteID: NoteID, blockID: BlockID?)? {
        let parts = raw.split(separator: "#", maxSplits: 1).map(String.init)
        guard let first = parts.first, let noteID = UUID(uuidString: first) else { return nil }
        let blockID = parts.count > 1 ? UUID(uuidString: parts[1]) : nil
        return (noteID, blockID)
    }

    public static func url(for noteID: NoteID, blockID: BlockID? = nil) -> URL? {
        var string = "\(scheme)://\(host)/\(noteID.uuidString)"
        if let blockID {
            string += "#\(blockID.uuidString)"
        }
        return URL(string: string)
    }

    public static func noteID(from url: URL) -> NoteID? {
        guard url.scheme == scheme, url.host == host else { return nil }
        return UUID(uuidString: url.lastPathComponent)
    }
}

/// 编辑器文档映射结果。
public struct MappedEditorDocument {
    public let attributedString: NSAttributedString
    public let metadata: [BlockID: PreservedBlockMetadata]
    public let trailingEmptyBlock: TrailingEmptyBlockState?
}

/// `[NoteCore.Block]` 与 TextKit 2 `NSAttributedString` 的双向映射及最小 `BlockChangeSet` 差分计算。
@MainActor
public enum NoteEditorDocumentMapper {
    static let dividerPlaceholder = "\u{200B}"
    private static let codeLineSeparator = "\u{2028}"
    private static let attachmentCharacter: unichar = 0xFFFC

    /// 把有序的 `[Block]` 批量构造成单份 `NSAttributedString`，复用缓存样式表以保证 5000 段加载速度。
    public static func buildDocument(
        from blocks: [Block],
        palette: EditorStylePalette = .shared,
        attachmentStore: (any AttachmentStore)? = nil,
        resolvedImages: [String: NSImage] = [:]
    ) -> MappedEditorDocument {
        let output = NSMutableAttributedString()
        output.beginEditing()

        // 父块在前、紧跟着子块（和存储层、列表预览的顺序一样）
        let blocks = NoteListPreview.documentOrder(blocks, id: \.id, parentID: \.parentID, sortKey: \.sortKey)
        var metadata: [BlockID: PreservedBlockMetadata] = [:]
        metadata.reserveCapacity(blocks.count)

        var walker = ListStructureWalker()
        var listLevels: [BlockID: Int] = [:]
        var trailingEmpty: TrailingEmptyBlockState?

        for (index, block) in blocks.enumerated() {
            let kind = EditorBlockKind.from(block.content)
            // 列表项的父块也是列表项时，缩进一级
            let requestedLevel = block.parentID.flatMap { listLevels[$0] }.map { $0 + 1 } ?? 0
            let list = walker.next(index: index, kind: kind, requestedLevel: requestedLevel)
            if kind.isListLike { listLevels[block.id] = list.level }

            var blockMeta = PreservedBlockMetadata(parentID: block.parentID)
            var baseAttrs = palette.baseAttributes(for: kind, level: list.level)
            baseAttrs[.noteBlockID] = block.id.uuidString
            if kind == .numberedItem {
                baseAttrs[.noteListNumber] = list.number
            }
            if case .callout(let icon, _) = block.content {
                blockMeta.calloutIcon = icon
                baseAttrs[.noteCalloutIcon] = icon
            }
            if case .code(let language, _) = block.content {
                blockMeta.codeLanguage = language
            }

            let isLast = index == blocks.count - 1
            let startLength = output.length

            switch block.content {
            case .paragraph(let richText),
                .heading(_, let richText),
                .bulletItem(let richText),
                .numberedItem(let richText),
                .todo(_, let richText),
                .quote(let richText),
                .callout(_, let richText),
                .toggle(let richText):
                appendRichText(richText, baseAttributes: baseAttrs, kind: kind, palette: palette, to: output)

            case .code(_, let text):
                let safeText = text.replacingOccurrences(of: "\n", with: codeLineSeparator)
                if !safeText.isEmpty {
                    output.append(NSAttributedString(string: safeText, attributes: baseAttrs))
                }

            case .math(let latex):
                if !latex.isEmpty {
                    output.append(NSAttributedString(string: latex, attributes: baseAttrs))
                }

            case .divider:
                output.append(NSAttributedString(string: dividerPlaceholder, attributes: baseAttrs))

            case .image(let ref, let width):
                let attachment = NoteImageTextAttachment(
                    attachmentRef: ref,
                    preferredWidth: width,
                    resolvedImage: resolvedImages[ref.sha256],
                    attachmentStore: attachmentStore
                )
                let attachmentString = NSMutableAttributedString(attachment: attachment)
                attachmentString.addAttributes(baseAttrs, range: NSRange(location: 0, length: attachmentString.length))
                output.append(attachmentString)

            case .file(let ref):
                blockMeta.opaqueContent = block.content
                output.append(NSAttributedString(string: "📎 \(ref.fileName)", attributes: baseAttrs))

            case .ink(let ref):
                blockMeta.opaqueContent = block.content
                let label = "✏️ 手写块（\(Int(ref.width))×\(Int(ref.height))，\(ref.paper.rawValue)）"
                output.append(NSAttributedString(string: label, attributes: baseAttrs))

            case .embed(let targetNoteID):
                blockMeta.opaqueContent = block.content
                output.append(
                    NSAttributedString(string: "🔗 嵌入笔记（\(targetNoteID.uuidString.prefix(8))）", attributes: baseAttrs)
                )

            case .table(let columns):
                blockMeta.opaqueContent = block.content
                output.append(NSAttributedString(string: "▦ 表格（\(columns) 列，M2 接入）", attributes: baseAttrs))
            }

            if blockMeta.parentID != nil || blockMeta.calloutIcon != nil || blockMeta.codeLanguage != nil
                || blockMeta.opaqueContent != nil
            {
                metadata[block.id] = blockMeta
            }

            let addedLength = output.length - startLength
            if isLast && addedLength == 0 {
                trailingEmpty = TrailingEmptyBlockState(
                    id: block.id,
                    kind: kind,
                    listNumber: list.number,
                    level: list.level
                )
            }

            if !isLast {
                output.append(NSAttributedString(string: "\n", attributes: baseAttrs))
            }
        }

        applyItalicCJKSlant(in: output, range: NSRange(location: 0, length: output.length))
        output.endEditing()
        return MappedEditorDocument(
            attributedString: output,
            metadata: metadata,
            trailingEmptyBlock: trailingEmpty
        )
    }

    /// 从编辑器当前的 `NSAttributedString` 提取 `[Block]` 并计算相对 `baseline` 的最小 `BlockChangeSet`。
    /// 斜体里的中日韩文字直接设成倾斜的回退字体（`NoteFont.editorObliqueFallback`），别的字用斜体字体本身。
    /// macOS 26 的 Core Text 回退时不认 cascadeList 里描述带的矩阵，只能这样；换下来的斜体字体记在
    /// `.noteItalicFont` 里，这些字以后不是中文了（比如在中文后面接着打英文）换回来。不是斜体的字去掉这个记号。
    /// 只改显示用的字体，存的时候只看格式记号，不受影响。
    public static func applyItalicCJKSlant(in text: NSMutableAttributedString, range: NSRange) {
        let range = NSIntersectionRange(range, NSRange(location: 0, length: text.length))
        guard range.length > 0 else { return }
        let string = text.string as NSString
        var fonts: [(range: NSRange, font: NSFont, italicFont: NSFont?)] = []
        var cleared: [NSRange] = []
        text.enumerateAttributes(in: range) { attrs, runRange, _ in
            let remembered = attrs[.noteItalicFont] as? NSFont
            guard (attrs[.noteItalic] as? Bool) == true, let italic = remembered ?? (attrs[.font] as? NSFont) else {
                if remembered != nil { cleared.append(runRange) }
                return
            }
            var cursor = runRange.location
            let end = NSMaxRange(runRange)
            while cursor < end {
                let found = string.rangeOfCharacter(
                    from: cjkCharacters, range: NSRange(location: cursor, length: end - cursor))
                let cjkStart = found.location == NSNotFound ? end : found.location
                if cjkStart > cursor {
                    fonts.append((NSRange(location: cursor, length: cjkStart - cursor), italic, nil))
                }
                guard found.location != NSNotFound else { break }
                var cjkEnd = NSMaxRange(found)
                while cjkEnd < end {
                    let next = string.rangeOfCharacter(
                        from: cjkCharacters, options: .anchored, range: NSRange(location: cjkEnd, length: end - cjkEnd))
                    guard next.location != NSNotFound else { break }
                    cjkEnd = NSMaxRange(next)
                }
                let segment = NSRange(location: cjkStart, length: cjkEnd - cjkStart)
                if let slanted = NoteFont.editorObliqueFallback(for: italic, text: string.substring(with: segment)) {
                    fonts.append((segment, slanted, italic))
                } else {
                    fonts.append((segment, italic, nil))
                }
                cursor = cjkEnd
            }
        }
        for range in cleared { text.removeAttribute(.noteItalicFont, range: range) }
        for item in fonts {
            var effective = NSRange()
            let current = text.attribute(.font, at: item.range.location, effectiveRange: &effective) as? NSFont
            let currentItalic = text.attribute(.noteItalicFont, at: item.range.location, effectiveRange: nil) as? NSFont
            if current == item.font, currentItalic == item.italicFont, NSMaxRange(effective) >= NSMaxRange(item.range) {
                continue
            }
            text.addAttribute(.font, value: item.font, range: item.range)
            if let italicFont = item.italicFont {
                text.addAttribute(.noteItalicFont, value: italicFont, range: item.range)
            } else {
                text.removeAttribute(.noteItalicFont, range: item.range)
            }
        }
    }

    /// 中日韩文字和全角标点（苹方、冬青黑体这类没有斜体的字体显示的字）
    private static let cjkCharacters: CharacterSet = {
        var set = CharacterSet()
        let ranges: [ClosedRange<UInt32>] = [
            0x2E80...0x2FDF, 0x3000...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF,
            0xFE30...0xFE4F, 0xFF00...0xFFEF, 0x20000...0x2FA1F,
        ]
        for range in ranges {
            if let lower = Unicode.Scalar(range.lowerBound), let upper = Unicode.Scalar(range.upperBound) {
                set.insert(charactersIn: lower...upper)
            }
        }
        return set
    }()

    public static func extractBlocksAndChangeSet(
        from attributedString: NSAttributedString,
        noteID: NoteID,
        baseline: [Block],
        metadata: [BlockID: PreservedBlockMetadata],
        trailingEmptyBlock: TrailingEmptyBlockState? = nil,
        palette: EditorStylePalette = .shared
    ) -> (blocks: [Block], changeSet: BlockChangeSet) {
        let extracted = extractRawDescriptors(
            from: attributedString,
            baseline: baseline,
            metadata: metadata,
            trailingEmptyBlock: trailingEmptyBlock,
            palette: palette
        )

        let baselineByID = Dictionary(uniqueKeysWithValues: baseline.map { ($0.id, $0) })
        let sortKeys = assignMinimalSortKeys(for: extracted.map(\.id), baselineByID: baselineByID)

        var blocks: [Block] = []
        blocks.reserveCapacity(extracted.count)

        var upserts: [Block] = []
        var keptIDs: Set<BlockID> = []
        keptIDs.reserveCapacity(extracted.count)

        for (index, item) in extracted.enumerated() {
            let sortKey = sortKeys[index]
            let existing = baselineByID[item.id]
            let block = Block(
                id: item.id,
                noteID: noteID,
                parentID: item.parentID,
                sortKey: sortKey,
                content: item.content,
                updatedAt: existing?.updatedAt ?? .now,
                version: existing?.version ?? 0
            )
            blocks.append(block)
            keptIDs.insert(block.id)

            if let existing {
                if existing.content != block.content
                    || existing.sortKey != block.sortKey
                    || existing.parentID != block.parentID
                {
                    upserts.append(block)
                }
            } else {
                upserts.append(block)
            }
        }

        var deletions: Set<BlockID> = []
        for old in baseline where !keptIDs.contains(old.id) {
            deletions.insert(old.id)
        }

        return (blocks, BlockChangeSet(upserts: upserts, deletions: deletions))
    }

    // MARK: - 内部实现

    private struct ExtractedDescriptor {
        let id: BlockID
        let content: BlockContent
        let parentID: BlockID?
    }

    private static func appendRichText(
        _ richText: RichText,
        baseAttributes: [NSAttributedString.Key: Any],
        kind: EditorBlockKind,
        palette: EditorStylePalette,
        to output: NSMutableAttributedString
    ) {
        for run in richText.runs where !run.text.isEmpty {
            if run.marks.isEmpty {
                output.append(NSAttributedString(string: run.text, attributes: baseAttributes))
                continue
            }
            var attrs = baseAttributes
            palette.applyMarks(run.marks, kind: kind, to: &attrs)
            output.append(NSAttributedString(string: run.text, attributes: attrs))
        }
    }

    private static func extractRawDescriptors(
        from attributedString: NSAttributedString,
        baseline: [Block],
        metadata: [BlockID: PreservedBlockMetadata],
        trailingEmptyBlock: TrailingEmptyBlockState?,
        palette: EditorStylePalette
    ) -> [ExtractedDescriptor] {
        let nsString = attributedString.string as NSString
        let totalLength = nsString.length

        if totalLength == 0 {
            if let trailing = trailingEmptyBlock {
                let meta = metadata[trailing.id]
                let content = emptyContent(for: trailing.kind, metadata: meta)
                return [ExtractedDescriptor(id: trailing.id, content: content, parentID: nil)]
            }
            if baseline.isEmpty {
                return []
            }
            let fallbackID = baseline.first?.id ?? UUID()
            return [ExtractedDescriptor(id: fallbackID, content: .paragraph(""), parentID: nil)]
        }

        // 按 '\n' 切分段落，每个段落返回 (内容范围, 含换行符范围)
        var paragraphs: [(contentRange: NSRange, fullRange: NSRange)] = []
        var cursor = 0
        while cursor < totalLength {
            let searchRange = NSRange(location: cursor, length: totalLength - cursor)
            let newlineRange = nsString.range(of: "\n", options: [], range: searchRange)
            if newlineRange.location == NSNotFound {
                let contentRange = NSRange(location: cursor, length: totalLength - cursor)
                paragraphs.append((contentRange, contentRange))
                cursor = totalLength
            } else {
                let contentRange = NSRange(location: cursor, length: newlineRange.location - cursor)
                let fullRange = NSRange(location: cursor, length: newlineRange.location - cursor + 1)
                paragraphs.append((contentRange, fullRange))
                cursor = newlineRange.location + 1
                if cursor == totalLength {
                    // 末尾 '\n' 之后的空段落
                    let emptyRange = NSRange(location: totalLength, length: 0)
                    paragraphs.append((emptyRange, emptyRange))
                }
            }
        }

        var collected: [(id: BlockID, kind: EditorBlockKind, level: Int, content: BlockContent)] = []
        collected.reserveCapacity(paragraphs.count)
        var seenIDs: Set<BlockID> = []
        seenIDs.reserveCapacity(paragraphs.count)

        for (contentRange, fullRange) in paragraphs {
            let blockID: BlockID
            let kind: EditorBlockKind
            let level: Int
            let calloutIconAttr: String?

            if fullRange.length > 0 {
                let attrs = attributedString.attributes(at: fullRange.location, effectiveRange: nil)
                let rawID = (attrs[.noteBlockID] as? String).flatMap(UUID.init(uuidString:))
                if let rawID, !seenIDs.contains(rawID) {
                    blockID = rawID
                } else {
                    blockID = UUID()
                }
                kind = EditorBlockKind.decode(attrs[.noteBlockKind] as? String)
                level = (attrs[.noteIndentLevel] as? Int) ?? 0
                calloutIconAttr = attrs[.noteCalloutIcon] as? String
            } else if let trailing = trailingEmptyBlock, !seenIDs.contains(trailing.id) {
                blockID = trailing.id
                kind = trailing.kind
                level = trailing.level
                calloutIconAttr = nil
            } else {
                blockID = UUID()
                kind = trailingEmptyBlock?.kind ?? .paragraph
                level = trailingEmptyBlock?.level ?? 0
                calloutIconAttr = nil
            }
            seenIDs.insert(blockID)

            let content = extractContent(
                kind: kind,
                contentRange: contentRange,
                attributedString: attributedString,
                calloutIconAttr: calloutIconAttr,
                metadata: metadata[blockID],
                palette: palette
            )
            collected.append((blockID, kind, level, content))
        }

        // 父块：缩进的列表项挂在上一级最近的列表项下面。别的块只有原来的父块还在这篇文档里、而且是能装子块的
        // 折叠块、表格时才保留，其余一律改回顶层：存储层删块时顺着 parentID 连子块一起删，
        // 挂在正文、标题或者已经删掉的块下面，删掉上一行就会把它也带走。
        let containerIDs = Set(collected.lazy.filter { $0.kind.canContainChildBlocks }.map(\.id))
        var walker = ListStructureWalker()
        var results: [ExtractedDescriptor] = []
        results.reserveCapacity(collected.count)
        for (index, item) in collected.enumerated() {
            let list = walker.next(index: index, kind: item.kind, requestedLevel: item.level)
            let parentID: BlockID?
            if let parentIndex = list.parentIndex {
                parentID = collected[parentIndex].id
            } else if let preserved = metadata[item.id]?.parentID, containerIDs.contains(preserved) {
                parentID = preserved
            } else {
                parentID = nil
            }
            results.append(ExtractedDescriptor(id: item.id, content: item.content, parentID: parentID))
        }
        return results
    }

    private static func emptyContent(for kind: EditorBlockKind, metadata: PreservedBlockMetadata?) -> BlockContent {
        switch kind {
        case .paragraph: .paragraph(RichText())
        case .heading(let level): .heading(level: level, text: RichText())
        case .bulletItem: .bulletItem(RichText())
        case .numberedItem: .numberedItem(RichText())
        case .todo(let checked): .todo(checked: checked, text: RichText())
        case .quote: .quote(RichText())
        case .callout: .callout(icon: metadata?.calloutIcon ?? "💡", text: RichText())
        case .toggle: .toggle(RichText())
        case .code: .code(language: metadata?.codeLanguage ?? "", text: "")
        case .math: .math(latex: "")
        case .divider: .divider
        default: metadata?.opaqueContent ?? .paragraph(RichText())
        }
    }

    private static func extractContent(
        kind: EditorBlockKind,
        contentRange: NSRange,
        attributedString: NSAttributedString,
        calloutIconAttr: String?,
        metadata: PreservedBlockMetadata?,
        palette: EditorStylePalette
    ) -> BlockContent {
        switch kind {
        case .image:
            if contentRange.length > 0 {
                var foundAttachment: NoteImageTextAttachment?
                attributedString.enumerateAttribute(.attachment, in: contentRange, options: []) { value, _, stop in
                    if let imageAttachment = value as? NoteImageTextAttachment {
                        foundAttachment = imageAttachment
                        stop.pointee = true
                    }
                }
                if let attachment = foundAttachment {
                    return .image(attachment.attachmentRef, width: attachment.preferredWidth)
                }
            }
            return .paragraph(
                extractRichText(from: attributedString, range: contentRange, kind: .paragraph, palette: palette))

        case .divider:
            return .divider

        case .file, .ink, .embed, .table:
            if let opaque = metadata?.opaqueContent {
                return opaque
            }
            return .paragraph(
                extractRichText(from: attributedString, range: contentRange, kind: .paragraph, palette: palette))

        case .code:
            let raw = (attributedString.string as NSString).substring(with: contentRange)
            let restored = raw.replacingOccurrences(of: codeLineSeparator, with: "\n")
            return .code(language: metadata?.codeLanguage ?? "", text: restored)

        case .math:
            let raw = (attributedString.string as NSString).substring(with: contentRange)
            return .math(latex: raw)

        case .paragraph:
            return .paragraph(
                extractRichText(from: attributedString, range: contentRange, kind: kind, palette: palette))
        case .heading(let level):
            return .heading(
                level: level,
                text: extractRichText(from: attributedString, range: contentRange, kind: kind, palette: palette)
            )
        case .bulletItem:
            return .bulletItem(
                extractRichText(from: attributedString, range: contentRange, kind: kind, palette: palette))
        case .numberedItem:
            return .numberedItem(
                extractRichText(from: attributedString, range: contentRange, kind: kind, palette: palette))
        case .todo(let checked):
            return .todo(
                checked: checked,
                text: extractRichText(from: attributedString, range: contentRange, kind: kind, palette: palette)
            )
        case .quote:
            return .quote(extractRichText(from: attributedString, range: contentRange, kind: kind, palette: palette))
        case .callout:
            let icon = calloutIconAttr ?? metadata?.calloutIcon ?? "💡"
            return .callout(
                icon: icon,
                text: extractRichText(from: attributedString, range: contentRange, kind: kind, palette: palette)
            )
        case .toggle:
            return .toggle(extractRichText(from: attributedString, range: contentRange, kind: kind, palette: palette))
        }
    }

    private static func extractRichText(
        from attributedString: NSAttributedString,
        range: NSRange,
        kind: EditorBlockKind,
        palette: EditorStylePalette
    ) -> RichText {
        guard range.length > 0 else { return RichText() }
        let nsString = attributedString.string as NSString

        var runs: [TextRun] = []
        attributedString.enumerateAttributes(in: range, options: []) { attrs, subRange, _ in
            let rawSegment = nsString.substring(with: subRange)
            let cleaned: String
            if rawSegment.unicodeScalars.contains(where: { $0.value == 0xFFFC || $0.value == 0x200B }) {
                cleaned = rawSegment.filter { $0 != "\u{FFFC}" && $0 != "\u{200B}" }
            } else {
                cleaned = rawSegment
            }
            guard !cleaned.isEmpty else { return }

            let marks = EditorStylePalette.marks(from: attrs)
            if var last = runs.last, last.marks == marks {
                last.text += cleaned
                runs[runs.count - 1] = last
            } else {
                runs.append(TextRun(cleaned, marks: marks))
            }
        }
        return RichText(runs: runs)
    }

    /// 用最长递增子序列（LIS）保留尽可能多的既有 `sortKey`，仅对新增或乱序块生成区间 `SortKey`。
    private static func assignMinimalSortKeys(
        for ids: [BlockID],
        baselineByID: [BlockID: Block]
    ) -> [String] {
        guard !ids.isEmpty else { return [] }

        // 收集在 baseline 中存在且 sortKey 合法的候选锚点
        var candidates: [(position: Int, key: String)] = []
        candidates.reserveCapacity(ids.count)
        for (pos, id) in ids.enumerated() {
            if let existing = baselineByID[id], SortKey.isValid(existing.sortKey) {
                candidates.append((pos, existing.sortKey))
            }
        }

        // 求按 key 严格递增的最长子序列，确定不变锚点
        let anchorIndices = longestIncreasingKeyAnchors(candidates)
        var result = Array(repeating: "", count: ids.count)
        for (pos, key) in anchorIndices {
            result[pos] = key
        }

        // 为相邻锚点之间的非锚点段批量生成 SortKey.sequence
        var sortedAnchors = anchorIndices
        sortedAnchors.sort { $0.position < $1.position }

        var prevPos = -1
        var prevKey: String?
        for (anchorPos, anchorKey) in sortedAnchors {
            let gapCount = anchorPos - prevPos - 1
            if gapCount > 0 {
                let generated = SortKey.sequence(count: gapCount, between: prevKey, and: anchorKey)
                for offset in 0..<gapCount {
                    result[prevPos + 1 + offset] = generated[offset]
                }
            }
            prevPos = anchorPos
            prevKey = anchorKey
        }

        let tailCount = ids.count - prevPos - 1
        if tailCount > 0 {
            let generated = SortKey.sequence(count: tailCount, between: prevKey, and: nil)
            for offset in 0..<tailCount {
                result[prevPos + 1 + offset] = generated[offset]
            }
        }

        return result
    }

    private static func longestIncreasingKeyAnchors(
        _ candidates: [(position: Int, key: String)]
    ) -> [(position: Int, key: String)] {
        guard !candidates.isEmpty else { return [] }
        var tailIndices: [Int] = []
        tailIndices.reserveCapacity(candidates.count)
        var previous = Array(repeating: -1, count: candidates.count)

        for i in candidates.indices {
            let key = candidates[i].key
            // 二分查找第一个 >= key 的位置（严格递增）
            var low = 0
            var high = tailIndices.count
            while low < high {
                let mid = (low + high) / 2
                if candidates[tailIndices[mid]].key < key {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            if low > 0 {
                previous[i] = tailIndices[low - 1]
            }
            if low == tailIndices.count {
                tailIndices.append(i)
            } else {
                tailIndices[low] = i
            }
        }

        var anchors: [(position: Int, key: String)] = []
        var curr = tailIndices.last ?? -1
        while curr != -1 {
            anchors.append(candidates[curr])
            curr = previous[curr]
        }
        anchors.reverse()
        return anchors
    }
}
