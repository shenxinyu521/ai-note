# ADR-12：Swift 6 严格并发

> 状态：已接受　提出：2026-11-30　定稿：2026-12-16　验证：CI 编译检查

## 背景

数据库、同步、AI 都是异步的，界面要随时响应。数据竞争很难靠测试发现。

## 决策

- 全部代码开启 Swift 6 严格并发检查。
- 数据库访问全部走 `async`。
- 界面状态用 `@Observable`。

## 理由

在编译期发现数据竞争。

## 放弃的方案

无。

## 验证

- `Packages/NoteKit/Package.swift` 用 Swift 6 语言模式（tools-version 6.2，默认就是完整的并发检查），本包所有 target 警告视为错误。
- App 工程设置 `SWIFT_VERSION: 6.0`、`SWIFT_STRICT_CONCURRENCY: complete`，App 自己的代码警告视为错误。
- `make ci` 和 GitHub CI 都要求零警告。

## 实现注意

- 不要用 `@unchecked Sendable` 或 `nonisolated(unsafe)` 绕过检查；确实需要时在 PR 里说明理由（`AGENTS.md` 第 8 节）。
- 没有可变状态的类型不必做成 actor。比如 `FileAttachmentStore` 是 struct，做成 actor 反而会让大文件导入挡住其他调用（G-04）。
- 已知取舍：阻塞式文件读写目前跑在协作线程池上，批量导入时要挪到专门的队列（见 `docs/03` 第 4 节）。

## 相关

ADR-03。
