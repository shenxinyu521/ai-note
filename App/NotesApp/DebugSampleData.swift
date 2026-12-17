#if DEBUG
    import Foundation
    import NoteCore

    /// 调试菜单：生成一批示例笔记，用来实机看列表分组、几千篇时的滚动、侧栏的层级。只在 Debug 编译里有。
    extension AppShellModel {
        func createSampleNotes(count: Int) async {
            let repository = dependencies.repository
            do {
                func notebook(_ name: String, parent: NotebookID?, after: String?) async throws -> Notebook {
                    let notebook = Notebook(parentID: parent, name: name, sortKey: SortKey.between(after, nil))
                    try await repository.save(notebook)
                    return notebook
                }
                let lastTopKey = notebooks.filter { $0.parentID == nil }.last?.sortKey
                let work = try await notebook("工作", parent: nil, after: lastTopKey)
                let project = try await notebook("项目 A", parent: work.id, after: nil)
                let meeting = try await notebook("周会", parent: work.id, after: project.sortKey)
                let personal = try await notebook("个人", parent: nil, after: work.sortKey)
                let reading = try await notebook("读书", parent: nil, after: personal.sortKey)
                let books = [project, meeting, personal, reading, work]
                let tags = ["会议", "想法", "读书", "旅行", "工作/项目a", "工作/周报"]
                let titles = [
                    "项目 A 需求评审", "周会纪要", "竞品调研：中文搜索体验", "读书笔记：《如何阅读一本书》", "京都五日行程",
                    "首页结构草图", "Swift 并发的几个坑", "下周计划", "灵感随手记", "TextKit 2 排版测试",
                ]
                let sentences = [
                    "本次评审的目标是确定 M1 的范围：编辑器、搜索、快速记录三块必须在月底前完成。",
                    "上周完成：设计变量接入、附件存储。本周重点：接入真实存储，周五前出界面设计稿。",
                    "对比了五款笔记软件：大部分把“笔记”拆成两个单字去搜，结果噪音很大。",
                    "检视阅读：先花十五分钟看目录、序言和索引，判断这本书值不值得精读。",
                    "Mixed 中英文 content to check line wrapping in the list card snippet.",
                ]
                let now = Date.now
                for index in 0..<count {
                    // 越往后越旧：前几篇是今天，接着是本周，其余散在过去几个月
                    let age: TimeInterval =
                        index < 3 ? Double(index) * 1500 : index < 8 ? Double(index) * 36000 : Double(index) * 5400
                    let date = now.addingTimeInterval(-age)
                    let kind: NoteKind = index % 17 == 5 ? .handwriting : .document
                    let note = Note(
                        notebookID: books[index % books.count].id,
                        kind: kind,
                        title: "\(titles[index % titles.count]) \(index + 1)",
                        tags: index % 3 == 0 ? [tags[(index / 3) % tags.count]] : [],
                        isPinned: index == 1 || index == 9,
                        createdAt: date,
                        updatedAt: date
                    )
                    let key = SortKey.between(nil, nil)
                    let blocks: [Block] =
                        switch kind {
                        case .handwriting:
                            [
                                Block(
                                    noteID: note.id, sortKey: key,
                                    content: .ink(InkRef(width: 800, height: 1100, paper: .lined)))
                            ]
                        default:
                            [
                                Block(
                                    noteID: note.id, sortKey: key,
                                    content: .paragraph(RichText(sentences[index % sentences.count])))
                            ]
                        }
                    try await repository.create(note, blocks: blocks)
                }
                await loadNotebooks()
            } catch {
                errorMessage = "示例笔记没生成完：\(error.localizedDescription)"
            }
        }
    }
#endif
