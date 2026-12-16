# ADR-06：手写用 AppKit 自研输入和渲染，数据存成 `PKDrawing`

> 状态：已接受　提出：2026-11-30　定稿：2026-12-16　验证：Spike A-03（#12，报告 `docs/spikes/A-03-mac-ink.md`）

## 背景

macOS 的 AppKit 里没有 `PKCanvasView` 和 `PKToolPicker`，但 PencilKit 的数据模型（`PKDrawing`、`PKStroke`）可以用。将来要做 iPad 版，同一份手写数据最好两边都能编辑。

## 决策

Mac 端自己写手写画布：读鼠标、数位板的事件，自己画实时笔迹。数据存成 PencilKit 的 `PKDrawing`。

## 理由

存成 `PKDrawing` 后，iPad 版可以直接用 `PKCanvasView` 编辑同一份数据。

## 放弃的方案

自定义笔迹格式：和 iPad 不互通。

## 验证

A-03 结论：可行，维持本决策。

- `PKDrawing` 在 macOS 上能创建、序列化、反序列化、渲染，往返无损；PencilKit 渲染结果和我们自己画的实时笔迹交并比 0.999。
- App 内从收到事件到提交笔画不到 1 毫秒。
- **还没实测**：压感、倾斜（只用合成事件验证过）；端到端延迟（60 Hz 屏上估算 20～50 毫秒）。都要等硬件，见报告附录 H-0～H-8，其中 H-0 用真鼠标，在开发机上就能做。
- `docs/02` 第 13 节的质量指标“手写延迟 < 20 毫秒”：项目负责人 2026-12-16 决定先不改，等硬件实测后再看。

## 实现注意

- 创建笔画的进程必须有 Bundle ID，否则直接崩溃。SwiftPM 跑 Swift Testing 的宿主进程没有 Bundle ID，所以凡是创建笔画的测试一律用 XCTest；以后的命令行工具要嵌入 Info.plist。
- `dataRepresentation()` 的字节不稳定，不要比较字节，比较 `PKDrawing` 本身（`==`）。
- 钢笔墨水完全忽略 `force`，压感要换算成线宽写进 `size`。实测实际线宽 = 2 × `size` − 4，`size` ≤ 2 时什么都画不出来。
- iPad 上用新墨水（`requiredContentVersion` 更高）写的内容，Mac 端不支持时只读显示，不能覆盖保存。
- 切换鼠标事件合并（`NSEvent.isMouseCoalescingEnabled`）每次约 4.7 毫秒，所以改成画布进入窗口时关闭、离开时恢复，不在每一笔切换。

## 相关

ADR-01、ADR-07（白板复用手写引擎）、`docs/02` 第 8 节。
