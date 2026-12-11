import Foundation
import NoteCore
import NoteDesign

/// NoteEditor —— 基于 TextKit 2 的单视图块式文字编辑器模块（ADR-05 / A-02 Spike）。
///
/// 仅依赖 `NoteCore` 与 `NoteDesign`，不依赖任何存储实现。
public enum NoteEditorModule {
    public static let version = "0.2.0-spike"

    /// 生成指定段落数的中英混合长文档测试块（含标题、正文、无序/有序列表、待办），用于 5000 段压测。
    public static func makeStressTestBlocks(noteID: NoteID, count: Int = 5000) -> [Block] {
        let keys = SortKey.sequence(count: count)
        var blocks: [Block] = []
        blocks.reserveCapacity(count)

        for index in 0..<count {
            let content: BlockContent =
                switch index % 20 {
                case 0:
                    .heading(level: 1, text: RichText("第 \(index / 20 + 1) 章：TextKit 2 长文档压测"))
                case 5:
                    .heading(level: 2, text: RichText("小节 \(index)：视口懒布局与块映射验证"))
                case 8, 9:
                    .bulletItem(RichText("无序列表条目 #\(index)：支持跨块选择与拼音/五笔输入法组合态保护。"))
                case 11, 12:
                    .numberedItem(RichText("有序列表步骤 #\(index)：验证连续编号与增量 BlockChangeSet。"))
                case 14:
                    .todo(
                        checked: index % 40 == 14,
                        text: RichText("待办事项 #\(index)：点击左侧自定义 Fragment 勾选框切换状态")
                    )
                default:
                    .paragraph(
                        RichText(
                            "第 \(index + 1) 段正文：这是一段用于测试 5000 段落打开耗时的中英混合文本（TextKit 2 viewport layout benchmark）。"
                        )
                    )
                }
            blocks.append(Block(noteID: noteID, sortKey: keys[index], content: content))
        }
        return blocks
    }
}
