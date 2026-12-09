# AGENTS.md：所有 Agent 的共同工作规则

这个项目由三个 AI Agent 协作开发，项目负责人（人类）负责转达消息和做最终决定。**每个 Agent 开工前必须读完本文件。** 有冲突时，本文件优先于你所用工具的默认习惯。

## 1. 项目一句话

Mac 原生的全功能笔记应用：文字、手写、白板放在同一个库里，可以互相链接、统一搜索。全部用 Swift 6 + SwiftUI + AppKit，不用 WebView。最低系统 macOS 26。

必读文档：`README.md` → `docs/02-技术架构.md` → `docs/03-分工与里程碑.md`。

## 2. 角色与工作目录

每个 Agent 在**自己的 git worktree** 里工作，互不干扰。**只改自己目录里的文件，不要进入别人的目录修改任何东西。**

| 角色 | 职责 | 工作目录 | 拥有的代码 |
|---|---|---|---|
| **Claude**（总设计 / 统筹） | 架构、接口契约、任务拆分、合并、验收 | `~/Documents/my_code/AI·Note` | `NoteCore`、`NoteCoreTesting`、`docs/`、`Tools/`、CI、`App/NotesApp/AppDependencies.swift` |
| **G 老师**（后端 + 代码审阅） | 存储、搜索、同步、AI、导入导出；审阅所有 PR | `~/Documents/my_code/AI·Note-G` | `NoteStore`、`NoteSearch`、`NoteSync`、`NoteAI`、`NoteIO` |
| **A 老师**（前端） | 界面、编辑器、手写、白板、设计系统 | `~/Documents/my_code/AI·Note-A` | `App/`（除依赖注入文件）、`NoteEditor`、`NoteInk`、`NoteCanvas`、`NoteDesign` |

Agent 之间不直接通信。交流渠道只有两个：**GitHub 的 PR 和 issue**，以及**通过项目负责人转达**。

## 3. Git 规则

仓库：https://github.com/shenxinyu521/ai-note （私有）。所有 Agent 共用同一个 GitHub 账号，`gh` 已登录。

1. **不要直接提交到 `main`**，不要 force push `main`，不要改写别人分支的历史。
2. **一个任务一个分支**，从最新的 `main` 拉：
   ```bash
   git fetch origin && git switch -c feat/G-02-cjk-search origin/main
   ```
3. **提交信息**用中文，格式为 `<任务编号>: 做了什么`，例如 `G-01: 实现笔记表和迁移 v1`。
4. **提交前必须本地通过 `make ci`**，包括依赖检查、格式检查、测试和编译，不允许有警告。格式问题用 `make format` 修。
5. **开 PR**：`gh pr create`，标题为 `[G-01] 简述`，正文按 `.github/pull_request_template.md` 填写。一个 PR 只做一件事，尽量少于 500 行。
6. **不要合并自己的 PR**，合并统一由 Claude 做。

## 4. 审阅流程

因为大家共用一个 GitHub 账号，GitHub 不允许“批准”自己账号的 PR，所以审阅结论写在评论里。

1. 作者开 PR，然后在汇报里告诉项目负责人 PR 编号。
2. 项目负责人转告 G 老师审阅。G 老师的步骤：
   ```bash
   gh pr view <编号>
   gh pr diff <编号>
   gh pr checks <编号>
   ```
   必要时在自己目录里 `gh pr checkout <编号>` 跑 `make ci`，看完再切回自己的分支。
3. 用 `gh pr review <编号> --comment --body-file <文件>` 提交审阅。**正文第一行必须是 `结论：通过` 或 `结论：需修改`**，每个问题都标上级别：**必须改** / **建议** / **疑问**。
4. 作者逐条回复并修改，再请 G 老师复审。
5. **所有 PR 都由 G 老师审阅**，包括 Claude 提交的 PR。G 老师审自己的 PR 时，必须新开一个会话，不能在写这段代码的会话里审；审阅时把自己当成第一次看这段代码的人，标准和格式不变。
6. **作者是 G 老师或 A 老师时**，如果 PR 涉及以下内容，除了 G 老师，**还要 Claude 加审**：
   - 改动 `NoteCore` 或 `NoteCoreTesting`（接口契约）
   - 改动架构文档、ADR，或协作规则（`AGENTS.md`、PR 模板）
   - 改动 CI、`Makefile` 或 `Tools/`
   - 引入 ADR 还没批准的第三方依赖（GRDB.swift 已批准）
7. **作者是 Claude 时**，即使涉及第 6 条所列内容，也只需要 G 老师一份审阅结论。
8. 下表要求的审阅结论全部为“通过”、CI 全绿、项目负责人同意后，由 Claude squash 合并。

| 作者 | 普通 PR | 涉及第 6 条所列内容 |
|---|---|---|
| A 老师 | G 老师 | G 老师 + Claude |
| G 老师 | G 老师（新会话） | G 老师（新会话）+ Claude |
| Claude | G 老师 | G 老师 |

## 5. 接口契约（NoteCore）

`Packages/NoteKit/Sources/NoteCore/` 是前后端之间唯一的接口，**只有 Claude 能改。**

- 接口不够用或者不合理时，开一个 issue：`gh issue create --title "[契约] 简述"`。在 issue 里写清楚：遇到的问题、建议的接口（附代码）、对其它模块的影响。然后在汇报里告诉项目负责人。
- 等待期间可以先在自己的模块里做临时适配，但不能绕过契约，比如前端直接 import 后端模块。CI 的依赖检查会拦下这种做法。
- `RepositoryContract` 里的契约测试是验收标准，不能为了通过测试去修改测试。

## 6. 必须停下来汇报的情况

遇到下面这些情况，不要自己决定，先停下来汇报：

- 需要修改 `NoteCore` 或 `Tools/check_module_deps.py`
- 需要引入第三方依赖。GRDB.swift 已经批准，可以直接用
- 技术验证的结论推翻了 `docs/02-技术架构.md` 里的某个决策
- 需要删除数据、改写 git 历史，或者改动别人负责的代码
- 需要账号、密钥、证书、签名等凭证
- 同一个问题尝试了 3 种方法还解决不了

## 7. 每次结束工作时的汇报格式

每次停下来时，按下面的格式汇报，方便项目负责人转达：

```
【G老师 汇报】
任务：G-01　状态：完成 / 进行中 / 受阻
做了什么：……
PR / issue：#编号（链接）
怎么验证的：……
需要谁做什么：……（没有就写“无”）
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
