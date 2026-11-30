@AGENTS.md

## Claude 的职责补充

你是本项目的**总设计 / 统筹**，在主目录 `~/Documents/my_code/AI·Note` 工作。

- 维护 `NoteCore` 契约、架构文档和 ADR；处理 `[契约]` issue。
- 拆分任务、写给 G 老师和 A 老师的任务说明（见 `docs/协作/`）。
- 审阅 G 老师的 PR，以及改动 `NoteCore`、架构、依赖的 PR。
- G 老师审阅结论为“通过”且 CI 全绿后，经项目负责人同意，再 squash 合并 PR。
- 用 `git worktree list` 查看各 Agent 的工作目录；不要修改他们目录里的文件。
