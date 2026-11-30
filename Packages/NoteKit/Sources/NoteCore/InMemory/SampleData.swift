import Foundation

/// 示例数据，给界面开发、SwiftUI 预览和演示用。
/// 包含多级笔记本、层级标签、置顶、各种块类型、双向链接和一篇在废纸篓里的笔记。
public enum SampleData {
    /// 把示例数据写入仓库，返回写入的笔记，方便预览直接引用。
    @discardableResult
    public static func populate(_ repo: some NoteRepository) async throws -> [Note] {
        let keys = SortKey.sequence(count: 3)
        let work = Notebook(name: "工作", sortKey: keys[0])
        let projectA = Notebook(parentID: work.id, name: "项目 A", sortKey: SortKey.between(nil, nil))
        let personal = Notebook(name: "个人", sortKey: keys[1])
        let inbox = Notebook(name: "收件箱", sortKey: keys[2])
        for notebook in [work, projectA, personal, inbox] {
            try await repo.save(notebook)
        }

        let day: TimeInterval = 86_400
        let base = Date(timeIntervalSince1970: 1_764_460_800)  // 2025-11-30

        let plan = Note(
            notebookID: projectA.id, title: "项目 A 需求评审", tags: ["工作/项目A", "会议"],
            isPinned: true, createdAt: base)
        let reading = Note(
            notebookID: personal.id, title: "读书笔记：设计中的设计", tags: ["读书"],
            createdAt: base.addingTimeInterval(day))
        let idea = Note(
            notebookID: inbox.id, title: "随手记：白板功能的灵感", tags: ["想法"],
            createdAt: base.addingTimeInterval(2 * day))
        let sketch = Note(
            notebookID: personal.id, kind: .handwriting, title: "手写草稿",
            createdAt: base.addingTimeInterval(3 * day))
        let board = Note(
            notebookID: projectA.id, kind: .whiteboard, title: "架构白板",
            tags: ["工作/项目A"], createdAt: base.addingTimeInterval(4 * day))
        let old = Note(notebookID: inbox.id, title: "过期的待办", createdAt: base.addingTimeInterval(-10 * day))

        try await repo.create(
            plan,
            blocks: blocks(
                for: plan.id,
                [
                    .heading(level: 1, text: "需求评审"),
                    .paragraph(
                        RichText(runs: [
                            TextRun("本次评审的目标是确定 "),
                            TextRun("M1", marks: [.bold]),
                            TextRun(" 的范围，参考 "),
                            TextRun("白板灵感", marks: [.noteLink(idea.id, blockID: nil)]),
                            TextRun("。"),
                        ])),
                    .heading(level: 2, text: "待办"),
                    .todo(checked: true, text: "确定三栏布局"),
                    .todo(checked: false, text: "评估 TextKit 2 表格方案"),
                    .todo(checked: false, text: "中文搜索 Spike 报告"),
                    .callout(icon: "💡", text: "所有接口变更先写 ADR。"),
                    .code(language: "swift", text: "let keys = SortKey.sequence(count: 10)"),
                ]))

        try await repo.create(
            reading,
            blocks: blocks(
                for: reading.id,
                [
                    .heading(level: 1, text: "第一章"),
                    .quote("好的设计是尽可能少的设计。"),
                    .bulletItem("少即是多"),
                    .bulletItem("关注本质"),
                    .numberedItem("先做减法"),
                    .numberedItem("再做加法"),
                    .math(latex: "E = mc^2"),
                    .divider,
                    .paragraph("English text mixed in, for testing search."),
                ]))

        try await repo.create(
            idea,
            blocks: blocks(
                for: idea.id,
                [
                    .paragraph("白板里的笔记卡片可以双击打开原笔记。"),
                    .paragraph(
                        RichText(runs: [
                            TextRun("和 "),
                            TextRun("项目 A 需求评审", marks: [.noteLink(plan.id, blockID: nil)]),
                            TextRun(" 一起看。"),
                        ])),
                ]))

        try await repo.create(
            sketch,
            blocks: blocks(for: sketch.id, [.ink(InkRef(width: 800, height: 1100, paper: .lined))]))
        try await repo.create(board, blocks: [])
        try await repo.create(old, blocks: blocks(for: old.id, [.todo(checked: false, text: "已经不需要了")]))
        try await repo.moveToTrash(old.id)

        return [plan, reading, idea, sketch, board, old]
    }

    private static func blocks(for note: NoteID, _ contents: [BlockContent]) -> [Block] {
        zip(SortKey.sequence(count: contents.count), contents).map { key, content in
            Block(noteID: note, sortKey: key, content: content)
        }
    }
}

extension InMemoryRepository {
    /// 一个已经填好示例数据的内存仓库。
    public static func withSampleData() async -> InMemoryRepository {
        let repo = InMemoryRepository()
        do {
            try await SampleData.populate(repo)
        } catch {
            assertionFailure("示例数据写入失败：\(error)")
        }
        return repo
    }
}
