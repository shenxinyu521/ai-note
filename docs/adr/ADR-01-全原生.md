# ADR-01：全原生，不用 WebView

> 状态：已接受　提出：2026-11-30　定稿：2026-12-16　验证：A-01（#3）、A-02（#10）、A-03（#12）

## 背景

笔记应用的核心体验是打字、手写和找东西。中文输入法、压感、系统集成（Spotlight、服务、分享、快捷指令）这几项，网页技术都做不到原生的水平。

## 决策

全部用 Swift 6 + SwiftUI + AppKit 开发，不嵌 WebView，不用 Electron / Tauri。

## 理由

- 中文输入法的组合态、候选框由系统处理，不用自己模拟。
- 性能、内存占用、手写压感、系统集成都是原生最好。
- 代码以后可以复用到 iPad 和 iPhone。

## 放弃的方案

- Electron / Tauri：开发快，但输入法和手写体验差，和系统集成不深。
- WebView 编辑器（TipTap 等）：同上，而且编辑器和其他原生界面之间要来回桥接。

## 验证

- A-01：三栏外壳用 SwiftUI `NavigationSplitView` 实现。
- A-02：文字编辑器用 TextKit 2，见 ADR-05。
- A-03：手写画布用 AppKit 自研，见 ADR-06。
- 到 M0 结束，仓库里没有任何 WebView。

## 实现注意

- 界面放不下原生控件时，宁可自己画，也不要嵌网页。
- C-08 定稿（`docs/04` 第 4 节）：外壳还是 `NavigationSplitView`，侧栏和笔记列表的内容改用 AppKit 的 `NSOutlineView`、`NSTableView`，因为 SwiftUI `List` 的选中高亮去不掉，没法画成设计稿的选中态。
- 原生的代价是输入法相关的细节要自己保证：凡是涉及文字输入的改动，都要测拼音、五笔、手写（`AGENTS.md` 第 8 节）。

## 相关

ADR-05、ADR-06、ADR-07。
