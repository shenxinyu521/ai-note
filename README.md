# 笔记应用（代号待定）

Mac 原生全功能笔记：文字、手写、白板在同一个库里，可以互相引用、统一搜索。本地优先，AI 辅助整理和检索。首版只做 macOS，架构为 iPadOS/iOS 预留。

## 文档

| 文档 | 内容 | 主要读者 |
|---|---|---|
| [01-产品规划](docs/01-产品规划.md) | 定位、原则、完整功能清单与优先级、不做什么 | 全员 |
| [02-技术架构](docs/02-技术架构.md) | 关键技术决策、模块划分、数据模型、接口契约 | G 老师、A 老师 |
| [03-分工与里程碑](docs/03-分工与里程碑.md) | 角色分工、协作流程、里程碑、M0 任务卡 | 全员 |
| [AGENTS.md](AGENTS.md) | 所有 Agent 的共同工作规则（Git、审阅、契约、汇报） | 全部 Agent |
| [给 G 老师](docs/协作/给G老师.md)、[给 A 老师](docs/协作/给A老师.md) | 开工提示词，作为 Agent 新会话的第一条消息 | 项目负责人 |

## 快速开始

需要 Xcode 27（macOS 26 SDK 及以上）和 Homebrew。

```bash
make bootstrap   # 安装 XcodeGen，生成 App/NotesApp.xcodeproj
make run         # 编译并打开 App（目前用内存示例数据）
make ci          # 提交前跑一遍：依赖检查、格式、测试、编译
```

`.xcodeproj` 是生成的，不提交；要改工程设置就改 `App/project.yml`，然后运行 `make project`。

## 代码结构

```
App/                      Xcode 工程（XcodeGen 生成）
  NotesApp/               App 入口、依赖注入组装（AppDependencies.swift）
Packages/NoteKit/         除 App 外壳以外的全部代码
  Sources/NoteCore/       数据模型 + 接口协议 + 内存实现 + 示例数据（契约层）
  Sources/NoteCoreTesting/  契约测试：任何 NoteRepository 实现都要通过
  Sources/Note*/          各模块，负责人和任务编号写在每个模块的占位文件里
Tools/                    模块依赖检查等工具
docs/                     规划与架构文档
```

**前端开工**：直接用 `InMemoryRepository.withSampleData()` 和 `InMemorySearchService`，不用等后端。
**后端开工**：实现 `NoteRepository`，然后打开 `Tests/NoteStoreTests` 里的契约测试（去掉 `.disabled`），18 项全部通过即符合契约。

## 分工

三位都是 AI Agent，各自在独立的 git worktree 里工作，规则见 [AGENTS.md](AGENTS.md)：

- **Claude**（总设计 / 统筹）：`AI·Note`，负责架构、`NoteCore` 接口契约、任务拆分、合并和验收
- **G 老师**（后端 + 代码审阅）：`AI·Note-G`，负责存储、搜索、同步、AI、导入导出，并审阅所有 PR
- **A 老师**（前端）：`AI·Note-A`，负责 App 界面、编辑器、手写、白板、设计系统
