# ADR-07：白板用自研无限画布

> 状态：已接受　提出：2026-11-30　定稿：2026-12-16　验证：还没有，M5 实现时验证

## 背景

白板要支持无限画布、形状、连线、手写、嵌入笔记，并且以后在 iPad 上复用。

## 决策

自己实现无限画布：Core Animation 图层 + 四叉树空间索引；性能不够时换 Metal。画布里的手写复用 `NoteInk`。

## 理由

符合 ADR-01 的全原生；同一个引擎可以复用到 iPad。

## 放弃的方案

嵌入 Excalidraw / tldraw：要用 WebView，违反 ADR-01。

## 验证

M0 没有安排这项的 Spike，到现在也没有发现和它冲突的结论。M5 实现时，按 `docs/02` 第 13 节的指标（1000 个元素 60 帧）验证；达不到时回到本 ADR 修改。

## 实现注意

- 依赖规则允许 `NoteCanvas` 依赖 `NoteInk`（`Tools/check_module_deps.py`）。
- 截至 M0，`NoteCanvas` 只有占位文件。

## 相关

ADR-01、ADR-06、`docs/02` 第 9 节。
