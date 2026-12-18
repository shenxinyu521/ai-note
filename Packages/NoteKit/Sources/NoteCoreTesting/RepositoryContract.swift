import Foundation
import NoteCore

/// `NoteRepository` 的契约检查。任何实现都要通过全部检查。
///
/// 用法（Swift Testing）：
///
/// ```swift
/// @Test(arguments: RepositoryContract.checks)
/// func contract(_ check: RepositoryContract.Check) async throws {
///     try await check.run(MyRepository(inMemory: true))   // 每项检查传一个全新的空仓库
/// }
/// ```
///
/// 新增契约条款时，在 Services.swift 写清文档注释，并在这里加一项检查。
public enum RepositoryContract {
    public struct Check: Sendable, CustomStringConvertible {
        public let name: String
        public let run: @Sendable (any NoteRepository) async throws -> Void
        public var description: String { name }
    }

    public struct Violation: Error, CustomStringConvertible {
        public let description: String
    }

    public static let checks: [Check] = [
        Check(name: "新建后能读回笔记和块，块 version 为 1", run: createAndRead),
        Check(name: "新建时块不属于该笔记则拒绝，且不写入", run: createRejectsMismatch),
        Check(name: "新建和修改时规范化标签", run: tagsAreNormalized),
        Check(name: "修改笔记保留 createdAt 和 deletedAt", run: updatePreservesFields),
        Check(name: "apply：新块 version 1，旧块 version 加 1", run: applyVersions),
        Check(name: "apply：校验失败时什么都不改", run: applyIsAtomic),
        Check(name: "apply：删除块时连同子块一起删除", run: applyDeletesDescendants),
        Check(name: "apply：笔记不存在时抛出 notFound", run: applyUnknownNote),
        Check(name: "apply：更新笔记的 updatedAt", run: applyTouchesNote),
        Check(name: "父块属于其它笔记时拒绝，父块未到时允许", run: rejectsForeignParent),
        Check(name: "废纸篓：移入、查询、恢复", run: trashAndRestore),
        Check(name: "永久删除后读不到笔记和块", run: deletePermanently),
        Check(name: "按笔记本查询（含子笔记本）", run: queryByNotebook),
        Check(name: "按标签查询包含子标签", run: queryByTag),
        Check(name: "置顶优先、类型筛选、排序", run: queryPinnedKindsSort),
        Check(name: "笔记本按 sortKey 排序且不含已删除的", run: notebooksSorted),
        Check(name: "反向链接排除自链接、废纸篓和已删除的块", run: backlinks),
        Check(name: "observeNotes 先推送当前结果，变化后再推送", run: observeNotes),
        Check(name: "observeBlocks 跟随编辑，永久删除后推送空数组", run: observeBlocks),
        Check(name: "observeBlocks：永久删除没有块的笔记也会推送", run: observeBlocksOfEmptyNote),
        Check(name: "列表卡片：和 notes(in:) 同样的笔记和顺序，能分页", run: listItemsMatchNotes),
        Check(name: "列表卡片：摘要按块的顺序，去掉格式，空白变成一个空格", run: listSummaryRules),
        Check(name: "列表卡片：摘要最多 summaryLength 个字符，不以空格结尾", run: listSummaryLength),
        Check(name: "列表卡片：第一张图片和手写画布按块的顺序", run: listMedia),
        Check(name: "列表卡片：编辑、删块后预览跟着变，废纸篓里也有预览", run: listPreviewFollowsEdits),
        Check(name: "列表卡片：加密笔记没有预览，解密后恢复", run: listPreviewOfLockedNotes),
        Check(name: "篇数：全部、置顶、废纸篓、笔记本和标签都和查询的篇数一致", run: noteCounts),
        Check(name: "observeListItems 先推送当前结果，改正文后推送新摘要", run: observeListItems),
        Check(name: "observeNoteCounts 先推送当前篇数，变化后推送新值", run: observeNoteCounts),
    ]

    // MARK: - 检查项

    static func createAndRead(_ repo: any NoteRepository) async throws {
        let (note, blocks) = try await makeNote(repo, blockTexts: ["第一段", "第二段", "第三段"])
        let stored = try await repo.note(note.id)
        try expect(stored?.title == note.title, "读回的标题不一致")
        try expect(stored?.createdAt == note.createdAt, "createdAt 应保留传入值")
        let storedBlocks = try await repo.blocks(of: note.id)
        try expect(storedBlocks.map(\.id) == blocks.map(\.id), "块顺序应按 sortKey 升序")
        try expect(storedBlocks.allSatisfy { $0.version == 1 }, "新建块的 version 应为 1")
    }

    static func createRejectsMismatch(_ repo: any NoteRepository) async throws {
        let nb = try await makeNotebook(repo)
        let note = Note(notebookID: nb.id, title: "坏数据")
        let stray = Block(noteID: UUID(), sortKey: "V", content: .paragraph("不属于这篇笔记"))
        try await expectThrows("块不属于该笔记时应抛错") {
            try await repo.create(note, blocks: [stray])
        }
        try expect(try await repo.note(note.id) == nil, "抛错后不应写入笔记")
    }

    static func tagsAreNormalized(_ repo: any NoteRepository) async throws {
        let nb = try await makeNotebook(repo)
        var note = Note(notebookID: nb.id, title: "标签", tags: ["#Work/ProjectA", " 读书 ", "#", "a//b/"])
        try await repo.create(note, blocks: [])
        try expect(try await repo.note(note.id)?.tags == ["work/projecta", "读书", "a/b"], "新建时标签未规范化")
        note.tags = ["##New"]
        try await repo.update(note)
        try expect(try await repo.note(note.id)?.tags == ["new"], "修改时标签未规范化")
    }

    static func updatePreservesFields(_ repo: any NoteRepository) async throws {
        let (note, _) = try await makeNote(repo)
        try await repo.moveToTrash(note.id)
        var changed = note
        changed.title = "新标题"
        changed.createdAt = Date(timeIntervalSince1970: 0)
        changed.deletedAt = nil
        try await repo.update(changed)
        let stored = try await repo.note(note.id)
        try expect(stored?.title == "新标题", "标题没有更新")
        try expect(stored?.createdAt == note.createdAt, "update 不应修改 createdAt")
        try expect(stored?.deletedAt != nil, "update 不应修改 deletedAt（恢复要用 restore）")
        try await expectThrows("修改不存在的笔记应抛错") {
            try await repo.update(Note(notebookID: note.notebookID, title: "不存在"))
        }
    }

    static func applyVersions(_ repo: any NoteRepository) async throws {
        let (note, blocks) = try await makeNote(repo, blockTexts: ["a"])
        var edited = blocks[0]
        edited.content = .paragraph("a 改过了")
        let added = Block(noteID: note.id, sortKey: SortKey.between(edited.sortKey, nil), content: .paragraph("b"))
        try await repo.apply(BlockChangeSet(upserts: [edited, added]), to: note.id)
        let stored = try await repo.blocks(of: note.id)
        try expect(stored.count == 2, "应有 2 个块")
        try expect(stored.first { $0.id == edited.id }?.version == 2, "修改过的块 version 应为 2")
        try expect(stored.first { $0.id == edited.id }?.content == .paragraph("a 改过了"), "内容没有更新")
        try expect(stored.first { $0.id == added.id }?.version == 1, "新块 version 应为 1")
    }

    static func applyIsAtomic(_ repo: any NoteRepository) async throws {
        let (note, blocks) = try await makeNote(repo, blockTexts: ["原文"])
        var edited = blocks[0]
        edited.content = .paragraph("不该生效")
        let stray = Block(noteID: UUID(), sortKey: "z", content: .paragraph("别的笔记的块"))
        try await expectThrows("包含不匹配的块时应抛错") {
            try await repo.apply(BlockChangeSet(upserts: [edited, stray], deletions: []), to: note.id)
        }
        let stored = try await repo.blocks(of: note.id)
        try expect(stored.map(\.content) == [.paragraph("原文")], "校验失败后不应有任何改动")
        try expect(stored.first?.version == 1, "校验失败后 version 不应变化")

        // 别的笔记已有的块，也不能通过这篇笔记修改
        let (other, otherBlocks) = try await makeNote(repo, blockTexts: ["别人的"])
        var hijack = otherBlocks[0]
        hijack.noteID = note.id
        try await expectThrows("修改其它笔记的块应抛错") {
            try await repo.apply(BlockChangeSet(upserts: [hijack]), to: note.id)
        }
        try expect(try await repo.blocks(of: other.id).count == 1, "其它笔记的块不应被移走")
    }

    static func applyDeletesDescendants(_ repo: any NoteRepository) async throws {
        let (note, blocks) = try await makeNote(repo, blockTexts: ["父", "兄弟"])
        let parent = blocks[0]
        let child = Block(noteID: note.id, parentID: parent.id, sortKey: "V", content: .bulletItem("子"))
        let grandchild = Block(noteID: note.id, parentID: child.id, sortKey: "V", content: .bulletItem("孙"))
        try await repo.apply(BlockChangeSet(upserts: [child, grandchild]), to: note.id)
        try await repo.apply(BlockChangeSet(deletions: [parent.id, UUID()]), to: note.id)
        let remaining = try await repo.blocks(of: note.id).map(\.id)
        try expect(remaining == [blocks[1].id], "删除父块后，子块和孙块也应被删除；不存在的 id 应被忽略")
    }

    static func applyUnknownNote(_ repo: any NoteRepository) async throws {
        try await expectThrows("笔记不存在时应抛出 notFound") {
            try await repo.apply(BlockChangeSet(deletions: [UUID()]), to: UUID())
        }
    }

    static func applyTouchesNote(_ repo: any NoteRepository) async throws {
        let (note, blocks) = try await makeNote(repo, blockTexts: ["a"])
        let before = try await repo.note(note.id)!.updatedAt
        try await Task.sleep(for: .milliseconds(5))
        var edited = blocks[0]
        edited.content = .paragraph("b")
        try await repo.apply(BlockChangeSet(upserts: [edited]), to: note.id)
        let after = try await repo.note(note.id)!.updatedAt
        try expect(after > before, "apply 后笔记的 updatedAt 应更新")
    }

    static func rejectsForeignParent(_ repo: any NoteRepository) async throws {
        let (a, aBlocks) = try await makeNote(repo, blockTexts: ["甲的块"])
        let (b, bBlocks) = try await makeNote(repo, blockTexts: ["乙的块"])
        let stray = Block(noteID: b.id, parentID: aBlocks[0].id, sortKey: "z", content: .bulletItem("挂错了"))
        try await expectThrows("apply：父块属于其它笔记时应抛错") {
            try await repo.apply(BlockChangeSet(upserts: [stray]), to: b.id)
        }
        try expect(try await repo.blocks(of: b.id).map(\.id) == [bBlocks[0].id], "抛错后乙不应多出块")

        let c = Note(notebookID: a.notebookID, title: "丙")
        let strayInCreate = Block(noteID: c.id, parentID: aBlocks[0].id, sortKey: "V", content: .bulletItem("挂错了"))
        try await expectThrows("create：父块属于其它笔记时应抛错") {
            try await repo.create(c, blocks: [strayInCreate])
        }
        try expect(try await repo.note(c.id) == nil, "抛错后不应写入笔记")

        // 父块还没到（同步乱序）是允许的；父块在同一批里也允许
        let orphan = Block(noteID: b.id, parentID: UUID(), sortKey: "y", content: .bulletItem("父块未到"))
        let parent = Block(noteID: b.id, sortKey: "x", content: .bulletItem("新父块"))
        let child = Block(noteID: b.id, parentID: parent.id, sortKey: "V", content: .bulletItem("新子块"))
        try await repo.apply(BlockChangeSet(upserts: [orphan, child, parent]), to: b.id)
        try expect(try await repo.blocks(of: b.id).count == 4, "父块未到或在同一批里时应写入成功")
    }

    static func trashAndRestore(_ repo: any NoteRepository) async throws {
        let (note, _) = try await makeNote(repo)
        try await repo.moveToTrash(note.id)
        try expect(try await repo.note(note.id)?.isTrashed == true, "应在废纸篓里")
        try expect(try await repo.notes(in: NoteQuery()).isEmpty, ".all 不应包含废纸篓里的笔记")
        try expect(try await repo.notes(in: NoteQuery(scope: .trash)).map(\.id) == [note.id], ".trash 应包含它")
        try await repo.restore(note.id)
        try expect(try await repo.notes(in: NoteQuery()).map(\.id) == [note.id], "恢复后应回到 .all")
        try expect(try await repo.notes(in: NoteQuery(scope: .trash)).isEmpty, "恢复后废纸篓应为空")
    }

    static func deletePermanently(_ repo: any NoteRepository) async throws {
        let (note, _) = try await makeNote(repo, blockTexts: ["x"])
        try await repo.deletePermanently(note.id)
        try expect(try await repo.note(note.id) == nil, "永久删除后应读不到笔记")
        try await expectThrows("永久删除后读块应抛出 notFound") {
            _ = try await repo.blocks(of: note.id)
        }
    }

    static func queryByNotebook(_ repo: any NoteRepository) async throws {
        let parent = try await makeNotebook(repo, name: "父")
        let child = try await makeNotebook(repo, name: "子", parent: parent.id)
        let (inParent, _) = try await makeNote(repo, notebook: parent)
        let (inChild, _) = try await makeNote(repo, notebook: child)
        let direct = try await repo.notes(in: NoteQuery(scope: .notebook(parent.id, includeDescendants: false)))
        try expect(direct.map(\.id) == [inParent.id], "不含子笔记本时只应返回父笔记本里的笔记")
        let all = try await repo.notes(in: NoteQuery(scope: .notebook(parent.id, includeDescendants: true)))
        try expect(Set(all.map(\.id)) == [inParent.id, inChild.id], "含子笔记本时应返回两篇")
    }

    static func queryByTag(_ repo: any NoteRepository) async throws {
        let nb = try await makeNotebook(repo)
        let a = Note(notebookID: nb.id, title: "a", tags: ["工作"])
        let b = Note(notebookID: nb.id, title: "b", tags: ["工作/项目A"])
        let c = Note(notebookID: nb.id, title: "c", tags: ["工作室"])
        for note in [a, b, c] { try await repo.create(note, blocks: []) }
        let hits = try await repo.notes(in: NoteQuery(scope: .tag("#工作")))
        try expect(Set(hits.map(\.id)) == [a.id, b.id], "“工作”应匹配“工作/项目a”，不应匹配“工作室”")
    }

    static func queryPinnedKindsSort(_ repo: any NoteRepository) async throws {
        let nb = try await makeNotebook(repo)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let older = Note(notebookID: nb.id, title: "B", createdAt: t0)
        let newer = Note(notebookID: nb.id, title: "A", createdAt: t0.addingTimeInterval(100))
        let pinned = Note(notebookID: nb.id, title: "C", isPinned: true, createdAt: t0.addingTimeInterval(-100))
        let board = Note(notebookID: nb.id, kind: .whiteboard, title: "D", createdAt: t0.addingTimeInterval(50))
        for note in [older, newer, pinned, board] { try await repo.create(note, blocks: []) }

        let byCreated = try await repo.notes(in: NoteQuery(sort: .createdDescending))
        try expect(byCreated.map(\.id) == [pinned.id, newer.id, board.id, older.id], "置顶优先，其余按创建时间倒序")
        let byTitle = try await repo.notes(in: NoteQuery(sort: .titleAscending, pinnedFirst: false))
        try expect(byTitle.map(\.title) == ["A", "B", "C", "D"], "按标题升序")
        let boards = try await repo.notes(in: NoteQuery(kinds: [.whiteboard]))
        try expect(boards.map(\.id) == [board.id], "类型筛选")
        let pinnedOnly = try await repo.notes(in: NoteQuery(scope: .pinned))
        try expect(pinnedOnly.map(\.id) == [pinned.id], ".pinned 只返回置顶笔记")
    }

    static func notebooksSorted(_ repo: any NoteRepository) async throws {
        let keys = SortKey.sequence(count: 3)
        let c = Notebook(name: "c", sortKey: keys[2])
        let a = Notebook(name: "a", sortKey: keys[0])
        let gone = Notebook(name: "已删除", sortKey: keys[1], deletedAt: Date())
        for nb in [c, a, gone] { try await repo.save(nb) }
        try expect(try await repo.notebooks().map(\.name) == ["a", "c"], "应按 sortKey 排序并排除已删除的")
    }

    static func backlinks(_ repo: any NoteRepository) async throws {
        let (target, targetBlocks) = try await makeNote(repo, blockTexts: ["目标"])
        let nb = try await makeNotebook(repo)
        func linking(_ to: NoteID, block: BlockID? = nil) -> BlockContent {
            .paragraph(RichText(runs: [TextRun("见 "), TextRun("链接", marks: [.noteLink(to, blockID: block)])]))
        }
        // 1. 正常链接（块引用）
        let source = Note(notebookID: nb.id, title: "来源")
        let linkBlock = Block(noteID: source.id, sortKey: "V", content: linking(target.id, block: targetBlocks[0].id))
        try await repo.create(source, blocks: [linkBlock])
        // 2. 自己链接自己
        let selfLink = Block(noteID: target.id, sortKey: "z", content: linking(target.id))
        try await repo.apply(BlockChangeSet(upserts: [selfLink]), to: target.id)
        // 3. 废纸篓里的笔记
        let trashed = Note(notebookID: nb.id, title: "废纸篓")
        try await repo.create(trashed, blocks: [Block(noteID: trashed.id, sortKey: "V", content: linking(target.id))])
        try await repo.moveToTrash(trashed.id)
        // 4. 已删除的块
        let deleted = Note(notebookID: nb.id, title: "删块")
        let deletedBlock = Block(noteID: deleted.id, sortKey: "V", content: linking(target.id))
        try await repo.create(deleted, blocks: [deletedBlock])
        try await repo.apply(BlockChangeSet(deletions: [deletedBlock.id]), to: deleted.id)

        let hits = try await repo.backlinks(to: target.id)
        try expect(hits.count == 1, "应只有 1 条反向链接，实际 \(hits.count) 条")
        try expect(hits.first?.sourceBlock == linkBlock.id, "反向链接的来源块不对")
        try expect(hits.first?.targetBlock == targetBlocks[0].id, "块引用的目标块不对")
        try expect(hits.first?.context == "见 链接", "上下文应为来源块的纯文本")
    }

    static func observeNotes(_ repo: any NoteRepository) async throws {
        let (existing, _) = try await makeNote(repo)
        let stream = repo.observeNotes(NoteQuery())
        try await firstValue(of: stream, "初始推送应包含已有笔记") { $0.map(\.id) == [existing.id] }
        let (added, _) = try await makeNote(repo)
        try await firstValue(of: stream, "新建笔记后应推送") { Set($0.map(\.id)) == [existing.id, added.id] }
        try await repo.moveToTrash(existing.id)
        try await firstValue(of: stream, "移入废纸篓后应推送") { $0.map(\.id) == [added.id] }
    }

    static func observeBlocks(_ repo: any NoteRepository) async throws {
        let (note, blocks) = try await makeNote(repo, blockTexts: ["a"])
        let stream = repo.observeBlocks(of: note.id)
        try await firstValue(of: stream, "初始推送应包含已有块") { $0.map(\.id) == [blocks[0].id] }
        var edited = blocks[0]
        edited.content = .paragraph("b")
        try await repo.apply(BlockChangeSet(upserts: [edited]), to: note.id)
        try await firstValue(of: stream, "编辑后应推送新内容") { $0.first?.content == .paragraph("b") }
        try await repo.deletePermanently(note.id)
        try await firstValue(of: stream, "永久删除后应推送空数组") { $0.isEmpty }
    }

    static func observeBlocksOfEmptyNote(_ repo: any NoteRepository) async throws {
        let (note, _) = try await makeNote(repo)
        let stream = repo.observeBlocks(of: note.id)
        try await firstValue(of: stream, "初始推送应为空数组") { $0.isEmpty }
        try await repo.deletePermanently(note.id)
        try await firstValue(of: stream, "永久删除没有块的笔记后，也应再推送一次空数组") { $0.isEmpty }
    }

    // MARK: - 列表卡片和篇数

    static func listItemsMatchNotes(_ repo: any NoteRepository) async throws {
        let parent = try await makeNotebook(repo, name: "父")
        let child = try await makeNotebook(repo, name: "子", parent: parent.id)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let notes = [
            Note(notebookID: parent.id, title: "甲", tags: ["工作"], isPinned: true, createdAt: t0),
            Note(notebookID: child.id, title: "乙", tags: ["工作/项目A"], createdAt: t0.addingTimeInterval(10)),
            Note(notebookID: child.id, kind: .handwriting, title: "丙", createdAt: t0.addingTimeInterval(20)),
            Note(notebookID: parent.id, title: "丁", tags: ["生活"], createdAt: t0.addingTimeInterval(30)),
            Note(notebookID: parent.id, title: "戊", createdAt: t0.addingTimeInterval(40)),
            Note(notebookID: parent.id, title: "已删", tags: ["工作"], createdAt: t0.addingTimeInterval(50)),
        ]
        for note in notes {
            let block = Block(noteID: note.id, sortKey: "V", content: .paragraph(RichText("\(note.title)的正文")))
            try await repo.create(note, blocks: [block])
        }
        try await repo.moveToTrash(notes[5].id)

        let queries = [
            NoteQuery(), NoteQuery(scope: .pinned), NoteQuery(scope: .trash),
            NoteQuery(scope: .notebook(parent.id, includeDescendants: true)),
            NoteQuery(scope: .notebook(parent.id, includeDescendants: false)), NoteQuery(scope: .tag("工作")),
            NoteQuery(scope: .tag("#")), NoteQuery(kinds: [.handwriting]),
            NoteQuery(sort: .createdDescending), NoteQuery(sort: .titleAscending, pinnedFirst: false),
        ]
        for query in queries {
            let expected = try await repo.notes(in: query)
            let items = try await repo.listItems(in: query, offset: 0, limit: nil)
            try expect(items.map(\.note) == expected, "\(query) 的卡片应和 notes(in:) 一致")
            for item in items {
                let preview = NoteListPreview(blocks: try await repo.blocks(of: item.id))
                try expect(item.preview == preview, "\(item.note.title) 的预览应按 NoteListPreview(blocks:) 的规则算")
            }
        }

        let all = try await repo.notes(in: NoteQuery()).map(\.id)
        try expect(all.count == 5, "应有 5 篇未删除的笔记")
        var paged: [NoteID] = []
        for offset in stride(from: 0, to: 6, by: 2) {
            paged += try await repo.listItems(in: NoteQuery(), offset: offset, limit: 2).map(\.id)
        }
        try expect(paged == all, "每页 2 篇依次取完，应和不分页的结果一致")
        try expect(
            try await repo.listItems(in: NoteQuery(), offset: 3, limit: nil).map(\.id) == Array(all[3...]),
            "limit 为 nil 时取到最后")
        try expect(try await repo.listItems(in: NoteQuery(), offset: 5, limit: 2).isEmpty, "offset 超出范围应返回空数组")
        try expect(try await repo.listItems(in: NoteQuery(), offset: 0, limit: 0).isEmpty, "limit 为 0 应返回空数组")
        try expect(try await repo.listItems(in: NoteQuery()).map(\.id) == all, "不带分页参数时返回全部")
        try await expectThrows("offset 是负数时应抛错") {
            _ = try await repo.listItems(in: NoteQuery(), offset: -1, limit: nil)
        }
        try await expectThrows("limit 是负数时应抛错") {
            _ = try await repo.listItems(in: NoteQuery(), offset: 0, limit: -1)
        }
    }

    static func listSummaryRules(_ repo: any NoteRepository) async throws {
        let nb = try await makeNotebook(repo)
        let note = Note(notebookID: nb.id, title: "摘要")
        let heading = RichText(runs: [TextRun("  项目 "), TextRun("计划", marks: [.bold, .italic])])
        let parent = Block(noteID: note.id, sortKey: "3", content: .bulletItem("要点"))
        // 子块的 sortKey 比前面的块都小：按 sortKey 平铺会排到最前，按块树它在父块后面
        let blocks = [
            Block(noteID: note.id, sortKey: "1", content: .heading(level: 1, text: heading)),
            Block(noteID: note.id, sortKey: "2", content: .paragraph("第一行\n第二行\t\t末尾  ")),
            parent,
            Block(noteID: note.id, parentID: parent.id, sortKey: "0", content: .bulletItem("子项")),
            Block(noteID: note.id, sortKey: "4", content: .divider),
            Block(noteID: note.id, sortKey: "5", content: .todo(checked: true, text: "待办\r\n")),
            Block(noteID: note.id, sortKey: "6", content: .code(language: "swift", text: "let x = 1")),
            Block(noteID: note.id, sortKey: "7", content: .paragraph("")),
            Block(noteID: note.id, sortKey: "8", content: .quote("结尾\u{3000}")),
        ]
        try await repo.create(note, blocks: blocks.reversed())
        let item = try await listItem(repo, note.id)
        try expect(
            item.preview.summary == "项目 计划 第一行 第二行 末尾 要点 子项 待办 let x = 1 结尾",
            "摘要不对：“\(item.preview.summary)”")
        try expect(item.preview.firstImage == nil && item.preview.ink == nil, "没有图片和手写块时两个引用都是 nil")

        let empty = Note(notebookID: nb.id, title: "空")
        try await repo.create(empty, blocks: [Block(noteID: empty.id, sortKey: "V", content: .paragraph(" \n "))])
        try expect(try await listItem(repo, empty.id).preview == .empty, "只有空白的笔记没有摘要")
    }

    static func listSummaryLength(_ repo: any NoteRepository) async throws {
        let limit = NoteListPreview.summaryLength
        let nb = try await makeNotebook(repo)
        let long = Note(notebookID: nb.id, title: "长")
        let text = String(repeating: "字", count: limit + 50)
        try await repo.create(long, blocks: [Block(noteID: long.id, sortKey: "V", content: .paragraph(RichText(text)))])
        try expect(
            try await listItem(repo, long.id).preview.summary == String(repeating: "字", count: limit),
            "超长的正文应截成 \(limit) 个字符")

        // 第 limit 个字符正好是空格：不能以空格结尾
        let spaced = Note(notebookID: nb.id, title: "空格")
        let words = String(repeating: "a", count: limit - 1) + " bcd"
        try await repo.create(
            spaced, blocks: [Block(noteID: spaced.id, sortKey: "V", content: .paragraph(RichText(words)))])
        try expect(
            try await listItem(repo, spaced.id).preview.summary == String(repeating: "a", count: limit - 1),
            "放不下“空格 + 下一个字”时应停在空格前")

        // 一个字符由多个 Unicode 标量组成时按一个算
        let emoji = Note(notebookID: nb.id, title: "表情")
        try await repo.create(
            emoji,
            blocks: [
                Block(
                    noteID: emoji.id, sortKey: "V",
                    content: .paragraph(RichText(String(repeating: "👨‍👩‍👧", count: limit + 1))))
            ])
        try expect(
            try await listItem(repo, emoji.id).preview.summary.count == limit, "按 Character 计数，组合表情算一个字符")
    }

    static func listMedia(_ repo: any NoteRepository) async throws {
        let nb = try await makeNotebook(repo)
        let note = Note(notebookID: nb.id, title: "图文")
        let early = AttachmentRef(
            sha256: String(repeating: "a", count: 64), mimeType: "image/png", fileName: "早.png", byteCount: 1)
        let late = AttachmentRef(
            sha256: String(repeating: "b", count: 64), mimeType: "image/jpeg", fileName: "晚.jpg", byteCount: 2)
        let file = AttachmentRef(
            sha256: String(repeating: "c", count: 64), mimeType: "application/pdf", fileName: "报告.pdf", byteCount: 3)
        let firstInk = InkRef(width: 300, height: 200, paper: .grid)
        let toggle = Block(noteID: note.id, sortKey: "2", content: .toggle("折叠"))
        let blocks = [
            Block(noteID: note.id, sortKey: "1", content: .file(file)),
            toggle,
            // 子块排在后面的顶层块之前
            Block(noteID: note.id, parentID: toggle.id, sortKey: "9", content: .image(early, width: 200)),
            Block(noteID: note.id, parentID: toggle.id, sortKey: "A", content: .ink(firstInk)),
            Block(noteID: note.id, sortKey: "3", content: .image(late, width: nil)),
            Block(noteID: note.id, sortKey: "4", content: .ink(InkRef(width: 10, height: 10))),
        ]
        try await repo.create(note, blocks: blocks)
        let preview = try await listItem(repo, note.id).preview
        try expect(preview.firstImage == early, "第一张图片应按块树的先序取，不按 sortKey 平铺")
        try expect(preview.ink == firstInk, "手写画布应取第一个手写块")
        try expect(preview.summary == "报告.pdf 折叠", "文件块的文字是文件名：“\(preview.summary)”")

        let canvas = InkRef(width: 800, height: 1100, paper: .lined)
        let sketch = Note(notebookID: nb.id, kind: .handwriting, title: "手写")
        try await repo.create(sketch, blocks: [Block(noteID: sketch.id, sortKey: "V", content: .ink(canvas))])
        try expect(
            try await listItem(repo, sketch.id).preview == NoteListPreview(ink: canvas),
            "整页手写笔记：只有手写画布，没有摘要和图片")
    }

    static func listPreviewFollowsEdits(_ repo: any NoteRepository) async throws {
        let nb = try await makeNotebook(repo)
        let note = Note(notebookID: nb.id, title: "会变的")
        let image = AttachmentRef(
            sha256: String(repeating: "d", count: 64), mimeType: "image/png", fileName: "图.png", byteCount: 1)
        var first = Block(noteID: note.id, sortKey: "1", content: .paragraph("旧的开头"))
        let picture = Block(noteID: note.id, sortKey: "2", content: .image(image, width: nil))
        let rest = Block(noteID: note.id, sortKey: "3", content: .paragraph("后文"))
        try await repo.create(note, blocks: [first, picture, rest])
        try expect(
            try await listItem(repo, note.id).preview == NoteListPreview(summary: "旧的开头 后文", firstImage: image),
            "新建后的预览不对")

        first.content = .paragraph("新的开头")
        let inserted = Block(noteID: note.id, sortKey: "0", content: .heading(level: 2, text: "插在最前"))
        try await repo.apply(BlockChangeSet(upserts: [first, inserted]), to: note.id)
        try expect(try await listItem(repo, note.id).preview.summary == "插在最前 新的开头 后文", "改块、插块后摘要应更新")

        try await repo.apply(BlockChangeSet(deletions: [picture.id]), to: note.id)
        try expect(try await listItem(repo, note.id).preview.firstImage == nil, "删掉图片块后不应再有图片")

        try await repo.moveToTrash(note.id)
        let trashed = try await repo.listItems(in: NoteQuery(scope: .trash), offset: 0, limit: nil)
        try expect(trashed.first?.preview.summary == "插在最前 新的开头 后文", "废纸篓里的卡片也有摘要")
        try await repo.restore(note.id)

        try await repo.apply(BlockChangeSet(deletions: [first.id, inserted.id, rest.id]), to: note.id)
        try expect(try await listItem(repo, note.id).preview == .empty, "块都删掉后预览为空")
    }

    static func listPreviewOfLockedNotes(_ repo: any NoteRepository) async throws {
        let nb = try await makeNotebook(repo)
        var note = Note(notebookID: nb.id, title: "秘密", isLocked: true)
        let image = AttachmentRef(
            sha256: String(repeating: "e", count: 64), mimeType: "image/png", fileName: "图.png", byteCount: 1)
        let ink = InkRef(width: 100, height: 100)
        var text = Block(noteID: note.id, sortKey: "1", content: .paragraph("不能露出来的字"))
        try await repo.create(
            note,
            blocks: [
                text, Block(noteID: note.id, sortKey: "2", content: .image(image, width: nil)),
                Block(noteID: note.id, sortKey: "3", content: .ink(ink)),
            ])
        try expect(try await listItem(repo, note.id).preview == .empty, "加密笔记新建后没有预览")

        text.content = .paragraph("加密时改的字")
        try await repo.apply(BlockChangeSet(upserts: [text]), to: note.id)
        try expect(try await listItem(repo, note.id).preview == .empty, "加密笔记改了正文也没有预览")

        note.isLocked = false
        try await repo.update(note)
        try expect(
            try await listItem(repo, note.id).preview
                == NoteListPreview(summary: "加密时改的字", firstImage: image, ink: ink),
            "解密后应按现在的正文恢复预览")

        note.isLocked = true
        try await repo.update(note)
        try expect(try await listItem(repo, note.id).preview == .empty, "重新加密后预览应清空")
    }

    static func noteCounts(_ repo: any NoteRepository) async throws {
        let keys = SortKey.sequence(count: 5)
        let a = Notebook(name: "A", sortKey: keys[0])
        let b = Notebook(parentID: a.id, name: "B", sortKey: keys[1])
        let c = Notebook(parentID: b.id, name: "C", sortKey: keys[2])
        let gone = Notebook(parentID: a.id, name: "已删", sortKey: keys[3], deletedAt: Date())
        let empty = Notebook(name: "空", sortKey: keys[4])
        for notebook in [a, b, c, gone, empty] { try await repo.save(notebook) }

        let notes = [
            Note(notebookID: a.id, title: "置顶", isPinned: true),
            Note(notebookID: b.id, title: "两级标签", tags: ["工作", "工作/项目a"]),
            Note(notebookID: c.id, kind: .handwriting, title: "手写", tags: ["工作/项目b/细节"]),
            Note(notebookID: gone.id, title: "在已删笔记本里"),
            Note(notebookID: UUID(), kind: .whiteboard, title: "笔记本不存在", tags: ["生活"]),
            Note(notebookID: a.id, title: "废纸篓", tags: ["旧", "工作"], isPinned: true),
            // “工作-旧”不在“工作”下面；“工作/项目b”自己和它的子标签贴在不同的笔记上
            Note(notebookID: b.id, title: "相近的标签", tags: ["工作-旧", "工作/项目b"]),
        ]
        for note in notes { try await repo.create(note, blocks: []) }
        try await repo.moveToTrash(notes[5].id)

        let counts = try await repo.noteCounts()
        try expect(counts.all == 6 && counts.pinned == 1 && counts.trash == 1, "全部、置顶、废纸篓的篇数不对：\(counts)")
        try expect(counts.notebooks == [a.id: 4, b.id: 3, c.id: 1], "笔记本篇数应含子笔记本，不含已删除的笔记本：\(counts.notebooks)")
        try expect(
            counts.tags == [
                "工作": 3, "工作/项目a": 1, "工作/项目b": 2, "工作/项目b/细节": 1, "工作-旧": 1, "生活": 1,
            ],
            "标签篇数应含子标签、按笔记去重，不含只在废纸篓里的标签：\(counts.tags)")

        // 和查询的篇数逐项对照
        try expect(counts.all == (try await repo.notes(in: NoteQuery())).count, "all 应等于 .all 的篇数")
        try expect(
            counts.pinned == (try await repo.notes(in: NoteQuery(scope: .pinned))).count, "pinned 应等于 .pinned 的篇数")
        try expect(counts.trash == (try await repo.notes(in: NoteQuery(scope: .trash))).count, "trash 应等于 .trash 的篇数")
        for notebook in try await repo.notebooks() {
            let queried = try await repo.notes(in: NoteQuery(scope: .notebook(notebook.id, includeDescendants: true)))
            try expect(counts.notebooks[notebook.id, default: 0] == queried.count, "笔记本“\(notebook.name)”的篇数应等于查询的篇数")
        }
        for (tag, count) in counts.tags {
            try expect(count == (try await repo.notes(in: NoteQuery(scope: .tag(tag)))).count, "标签“\(tag)”的篇数应等于查询的篇数")
        }
    }

    static func observeListItems(_ repo: any NoteRepository) async throws {
        let (note, blocks) = try await makeNote(repo, blockTexts: ["原来的开头"])
        let stream = repo.observeListItems(NoteQuery())
        try await firstValue(of: stream, "初始推送应包含已有笔记和它的摘要") {
            $0.map(\.id) == [note.id] && $0.first?.preview.summary == "原来的开头"
        }
        var edited = blocks[0]
        edited.content = .paragraph("改过的开头")
        try await repo.apply(BlockChangeSet(upserts: [edited]), to: note.id)
        try await firstValue(of: stream, "改正文后应推送新摘要") { $0.first?.preview.summary == "改过的开头" }
        let (added, _) = try await makeNote(repo, blockTexts: ["第二篇"])
        try await firstValue(of: stream, "新建笔记后应推送") { Set($0.map(\.id)) == [note.id, added.id] }
    }

    static func observeNoteCounts(_ repo: any NoteRepository) async throws {
        let (note, _) = try await makeNote(repo)
        let stream = repo.observeNoteCounts()
        try await firstValue(of: stream, "初始推送应是当前篇数") { $0.all == 1 && $0.trash == 0 }
        var tagged = note
        tagged.tags = ["新标签/子"]
        try await repo.update(tagged)
        try await firstValue(of: stream, "改标签后应推送") { $0.tags == ["新标签": 1, "新标签/子": 1] }
        try await repo.moveToTrash(note.id)
        try await firstValue(of: stream, "移入废纸篓后应推送") { $0.all == 0 && $0.trash == 1 && $0.tags.isEmpty }
    }

    // MARK: - 工具

    /// 一篇笔记的列表卡片（不管在不在废纸篓）
    static func listItem(_ repo: any NoteRepository, _ id: NoteID) async throws -> NoteListItem {
        guard let note = try await repo.note(id) else { throw Violation(description: "笔记 \(id) 不存在") }
        let scope: NoteQuery.Scope = note.isTrashed ? .trash : .all
        guard let item = try await repo.listItems(in: NoteQuery(scope: scope)).first(where: { $0.id == id }) else {
            throw Violation(description: "列表里没有笔记“\(note.title)”")
        }
        return item
    }

    static func makeNotebook(
        _ repo: any NoteRepository, name: String = "测试", parent: NotebookID? = nil
    ) async throws -> Notebook {
        let nb = Notebook(parentID: parent, name: name, sortKey: SortKey.between(nil, nil))
        try await repo.save(nb)
        return nb
    }

    @discardableResult
    static func makeNote(
        _ repo: any NoteRepository, notebook: Notebook? = nil, blockTexts: [String] = []
    ) async throws -> (Note, [Block]) {
        let nb: Notebook
        if let notebook { nb = notebook } else { nb = try await makeNotebook(repo) }
        let note = Note(notebookID: nb.id, title: "笔记 \(UUID().uuidString.prefix(4))")
        let blocks = zip(SortKey.sequence(count: blockTexts.count), blockTexts).map {
            Block(noteID: note.id, sortKey: $0, content: .paragraph(RichText($1)))
        }
        try await repo.create(note, blocks: blocks)
        return (note, blocks)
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

    /// 读取 stream，直到出现满足条件的值；2 秒内没有出现则失败。
    static func firstValue<T: Sendable>(
        of stream: AsyncStream<T>, _ message: String, where predicate: @escaping @Sendable (T) -> Bool
    ) async throws {
        let found = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await value in stream where predicate(value) { return true }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        if !found { throw Violation(description: message + "（2 秒内没有收到）") }
    }
}
