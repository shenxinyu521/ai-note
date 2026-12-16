# ADR-05：编辑器基于 TextKit 2

> 状态：已接受　提出：2026-11-30　定稿：2026-12-16　验证：Spike A-02（#10，报告 `docs/spikes/A-02-textkit2-editor.md`）

## 背景

文字编辑器是用得最多的部分。输入法、拼写检查、无障碍、撤销这些功能，自己写最容易出问题。

## 决策

编辑器用一个基于 TextKit 2 的 `NSTextView`（`NSTextContentStorage` + `NSTextLayoutManager`）承载整篇笔记。图片、表格、手写、公式这些非文字的块，用 `NSTextAttachmentViewProvider` 嵌进去。

## 理由

输入法、拼写检查、无障碍、撤销由系统负责；一个视图承载整篇，跨块选择、复制天然可用。

## 放弃的方案

- 从零写排版引擎：工作量巨大。
- 每个块一个 `NSTextView`：跨块选择很难做。

## 验证

A-02 结论：可行，维持本决策。

- 打开 5000 段的中英混合长笔记 25.5 毫秒，视口里只排版 17 个布局片段（指标是 < 300 毫秒）。
- 列表、待办勾选框用自定义 `NSTextLayoutFragment` 绘制；图片卡片用 `NSTextAttachmentViewProvider` 嵌入。
- 中文输入法组合态保护、`NSUndoManager` 撤销重做都稳定。
- **还没做完**：中文手写输入法的真机清单（报告里的 H-1～H-6）还没有测过的记录，要项目负责人在真机上走一遍。

## 实现注意

- 编辑器**不能**嵌在外层 SwiftUI `ScrollView` 里，否则视口懒布局失效，长笔记会变慢。
- 表格在 M2 用“附件容器 + 单活跃单元格编辑器”实现，不用 `NSTextTable`。
- A-04 实机发现：待办的勾选框压在文字上，留给 M1（见 `docs/03` 第 4 节）。

## 相关

ADR-01、ADR-04、`docs/02` 第 7 节。
