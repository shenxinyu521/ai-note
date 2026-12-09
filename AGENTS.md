# AGENTS.md：开发规则

本项目由 **Claude 独自开发**全部代码，项目负责人（人类）定产品方向、做最终决定、批准合并。**开工前先读完本文件。** 有冲突时，本文件优先于工具的默认习惯。

> 2026-12-09 起停用原来的三 Agent 分工（Claude 统筹、G 老师后端与审阅、A 老师前端）。旧任务编号（`G-xx`、`A-xx`、`C-xx`）保留，只用来追溯历史。

## 1. 项目一句话

Mac 原生的全功能笔记应用：文字、手写、白板放在同一个库里，可以互相链接、统一搜索。全部用 Swift 6 + SwiftUI + AppKit，不用 WebView。最低系统 macOS 26。

必读文档：`README.md` → `docs/02-技术架构.md` → `docs/03-分工与里程碑.md`。

## 2. 开发方式

- 工作目录：`~/Documents/my_code/AI·Note`，不再使用其它 worktree。
- 一个人开发，但**模块边界照旧**：前端模块不能 import 后端模块，所有跨模块交互都走 `NoteCore` 契约。CI 的依赖检查会拦下越界的 import。
- 任务按里程碑推进（见 `docs/03-分工与里程碑.md` 第 4 节），新任务用 `C-xx` 编号。

## 3. Git 规则

仓库：https://github.com/shenxinyu521/ai-note （私有），`gh` 已登录。

1. **不要直接提交到 `main`**，不要 force push。
2. **一个任务一个分支**，从最新的 `main` 拉：
   ```bash
   git fetch origin && git switch -c feat/C-06-cjk-search origin/main
   ```
3. **已经推送的分支不要改写历史**（不 rebase、不 amend、不 force push）。要跟上 `main` 就把 `origin/main` merge 进来，反正合并时是 squash。
4. **提交信息**用中文，格式为 `<任务编号>: 做了什么`，例如 `C-06: 实现中文分词器`。
5. **提交前必须本地通过 `make ci`**：依赖检查、格式检查、测试和编译，不允许有警告。格式问题用 `make format` 修。
6. **开 PR**：`gh pr create`，标题为 `[C-06] 简述`，正文按 `.github/pull_request_template.md` 填写。一个 PR 只做一件事，尽量少于 500 行。

## 4. 审阅与合并

没有第二个审阅者，所以审阅靠自审和实机验证：

1. 开 PR 后，**像第一次看这段代码一样**把整个 diff 从头审一遍，重点看 PR 模板里的审阅清单（并发、数据安全、迁移、测试）。
2. **改了界面就实机操作 App**：把改动涉及的点击、切换、输入都走一遍。单元测试抓不到的问题，比如 SwiftUI 重新求值时的越界崩溃，只有实机能发现。
3. 审阅结论用 `gh pr comment` 写进 PR，**第一行写 `结论：通过` 或 `结论：需修改`**，后面列出看过什么、发现并修了什么、怎么验证的。
4. 自审通过、CI 全绿，**项目负责人同意后**，再 squash 合并。合并前核对 CI 跑的是 PR 的最新提交。

## 5. 接口契约（NoteCore）

`Packages/NoteKit/Sources/NoteCore/` 是前后端之间唯一的接口。

- 改契约时，同一个 PR 里同步改 `InMemoryRepository`、`RepositoryContract` 契约测试和 `docs/02-技术架构.md` 第 6 节。
- `RepositoryContract` 是所有实现的验收标准。不能为了让某个实现通过而放宽测试；契约本身要变，就在 PR 里写清楚理由。

## 6. 必须停下来问项目负责人的情况

- 合并 PR 到 `main`
- 引入第三方依赖。GRDB.swift 已经批准，可以直接用
- 技术验证的结论推翻了 `docs/02-技术架构.md` 里的某个决策
- 需要删除用户数据，或改写已经推送的 git 历史
- 需要账号、密钥、证书、签名等凭证（比如 Apple 开发者账号）
- 同一个问题尝试了 3 种方法还解决不了

## 7. 每次结束工作时的汇报格式

```
【汇报】
任务：C-06　状态：完成 / 进行中 / 受阻
做了什么：……
PR / issue：#编号（链接）
怎么验证的：……
需要你做什么：……（没有就写“无”）
下一步：……
```

## 8. 技术底线

- **数据安全第一**：删除一律软删除；表结构变更必须写迁移，已发布的迁移不能修改；冲突时不能静默丢数据。
- **中文输入法必须完全正常**：凡是涉及文字输入，都要测拼音、五笔、手写输入。
- **Swift 6 严格并发**：不要用 `@unchecked Sendable` 或 `nonisolated(unsafe)` 绕过检查，确实需要时在 PR 里说明理由。
- **技术验证报告**放在 `docs/spikes/<编号>-<主题>.md`，格式为：一句话结论 → 方案对比 → 实测数据 → 风险 → 建议。

## 9. 常用命令

```bash
make bootstrap   # 第一次：安装 XcodeGen、生成 Xcode 工程
make run         # 编译并打开 App
make ci          # 提交前必跑
make format      # 自动格式化
```
