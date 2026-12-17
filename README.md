# 笔记应用（代号待定）

Mac 原生全功能笔记：文字、手写、白板在同一个库里，可以互相引用、统一搜索。本地优先，AI 辅助整理和检索。首版只做 macOS，架构为 iPadOS/iOS 预留。

## 文档

| 文档 | 内容 |
|---|---|
| [01-产品规划](docs/01-产品规划.md) | 定位、原则、完整功能清单与优先级、不做什么 |
| [02-技术架构](docs/02-技术架构.md) | 关键技术决策、模块划分、数据模型、接口契约 |
| [03-分工与里程碑](docs/03-分工与里程碑.md) | 角色、开发流程、里程碑、M0 任务卡与进度 |
| [04-界面与交互](docs/04-界面与交互.md) | 界面效果图、视觉规范、交互表和快捷键 |
| [AGENTS.md](AGENTS.md) | 开发规则（会话分工、Git、审阅、契约、汇报） |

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

**界面开发**：可以直接用 `InMemoryRepository.withSampleData()` 和 `InMemorySearchService`，不依赖真实存储。
**存储实现**：任何 `NoteRepository` 实现都要通过 `NoteCoreTesting` 里的 `RepositoryContract` 全部契约检查。

## 开发方式

由 Claude 独自开发全部代码：一个协调会话负责规划、审阅和合并，每个任务开一个任务会话在独立 worktree 里做。项目负责人定方向、拍板并批准合并，规则见 [AGENTS.md](AGENTS.md)。2026-12-09 之前是三个 AI Agent 分工协作（Claude 统筹、G 老师后端与审阅、A 老师前端），旧任务编号保留用于追溯。
