# A-02 · TextKit 2 块式编辑器 Spike 报告

> 任务：A-02　日期：2026-12-11　验证目标：ADR-05（基于 TextKit 2 `NSTextView` 的单视图块式笔记编辑器）
> 测试环境：Apple M4 Pro · macOS 27.2.1 (Build 26B131) · Xcode 27.2 · Swift 6.4.2 · Debug 构建

## 1. 一句话结论

**验证通过，继续维持 ADR-05**：基于单视图 TextKit 2（`NSTextContentStorage` + `NSTextLayoutManager` + `NSTextView`）实现块式笔记编辑器完全可行。在正确托管 `NSScrollView` 视口懒布局并缓存样式表后，打开 **5000 段落**中英混合长笔记实测仅耗时 **25.5 ms**（视口仅排版 **17 个**布局片段，远优于 < 300 ms 指标）；自定义 `NSTextLayoutFragment` 绘制列表/待办勾选框、`NSTextAttachmentViewProvider` 嵌入图片卡片、中文输入法组合态保护与 `NSUndoManager` 撤销/重做均稳定可控。**表格块建议在 M2 采用“附件容器 + 单活跃单元格编辑器（Single Active Field Editor）”方案落地，不采用 `NSTextTable`。**

---

## 2. 方案对比

### 2.1 编辑器整体架构对比

| 维度 | 方案 A：单 `NSTextView`（TextKit 2，ADR-05） | 方案 B：每块一个 `NSTextView`（SwiftUI/NSStackView 拼接） | 方案 C：自研排版与输入引擎 |
|---|---|---|---|
| 跨块选择 / 复制 / 拖拽 | 原生开箱即用 | 极难（需跨视图接管选区与剪贴板） | 需全部自研 |
| 中文输入法（拼音/五笔/手写） | 系统原生 `NSTextInputClient` 完整支持 | 跨块光标移动与选词边界脆弱 | 候选框定位与手写组合态极易出 bug |
| 5000 段落打开性能 | **25.5 ms**（视口仅排 ~17 片段） | 需虚拟化容器 + 大量视图复用管理 | 取决于自研质量，工期不可控 |
| 无障碍 / 查找栏 / 撤销 | 原生支持（需用 `breakUndoCoalescing` 分组） | 撤销栈跨块协调复杂 | 需全部自研 |
| 结论 | **采用（已验证）** | 放弃 | 放弃 |

### 2.2 列表标记与待办勾选框实现对比

| 维度 | 自定义 `NSTextLayoutFragment`（本原型采用） | 行首内联 `NSTextAttachment` |
|---|---|---|
| 文本流纯净度 | 不占 `\u{FFFC}` 字符，段落文本即真实内容 | 每行首多出不可见附件字符 |
| 退格 / 光标 / 全选体验 | 行首退格自然降级为正文；双选/复制无脏字符 | 易误删附件字符或卡住行首光标 |
| 中文输入法兼容 | 行首组合态零干扰 | 行首 `markedRange` 容易偏移到附件前 |
| 点击命中测试 | `textLayoutFragment(for:)` + `checkboxHitRect()` 精准命中 | 依赖字符索引反查，边缘点击不稳定 |
| 结论 | **采用**（已通过命中测试、深浅色渲染与撤销回归验证） | 放弃 |

### 2.3 表格方案评估（M2 专项预研）

ADR-05 与 `docs/02-技术架构.md` 第 7、14 节将表格列为编辑器最难模块，本次 Spike 对三种主流原生表格方案做了架构评估：

| 评估维度 | 方案 T1：`NSTextAttachmentViewProvider` 嵌网格 + 每格一个 `NSTextView` | 方案 T2：`NSTextAttachmentViewProvider` 嵌网格 + 单活跃单元格编辑器（推荐） | 方案 T3：TextKit 传统 `NSTextTable` / `NSTextTableBlock` | 方案 T4：跳出单 `NSTextView`，文档拆为多段视图 + 独立表格视图 |
|---|---|---|---|---|
| **跨块选择** | 外部选中表格作为整块附件；格内独立选中 | 同 T1，且支持 Shift 跨格选区（由网格控制器维护单元格范围） | 理论支持跨格选，但 TextKit 2 对 `NSTextTable` 兼容极差且常触发降级 TextKit 1 | 跨表格与正文连续选择断裂，破坏 ADR-05 核心优势 |
| **光标导航** | Tab/方向键需在 N 个 firstResponder 间手动转发 | 网格视图统一处理方向键 / Tab / ⇧Tab / 回车，并把边界导航交还外层 `BlockTextView` | 方向键跳格不可预测，增删行列极易错乱 | 需跨多层容器协调焦点 |
| **中文 IME 兼容性** | 每个单元格都有独立 `NSTextView`，焦点频繁切换时组合态边界多 | **最好**：非编辑态用轻量绘制/CoreText 渲染单元格，仅当前焦点单元格挂载 1 个标准 `NSTextView`（同 `NSTableView` Field Editor 模式），组合态完全隔离且不打断候选窗 | `NSTextTable` 属性编辑易与 `markedText` 冲突 | 焦点管理复杂 |
| **大表格性能** | 20×10 表格即创建 200 个 `NSTextView`，内存与布局开销大 | **优秀**：任意规模表格同时仅存在 **1 个**活跃 `NSTextView`，其余单元格轻量绘制 | 中等，但触发 TextKit 1 降级会拖垮 5000 段长文 | 中等 |
| **与 `NoteCore` 数据模型契合度** | 高（表格块为父块，单元格为子块 `parentID`） | **高**：单元格按 `sortKey` 映射为子块，编辑结束直接产出细粒度单元格 `BlockChangeSet` | 低（表格结构强耦合到 `NSParagraphStyle.textBlocks`，难以按单元格增量同步） | 高，但破坏正文连续编辑 |
| **工程复杂度** | 中高（焦点与撤销同步繁琐） | **中等可控**（复用 AppKit Field Editor 成熟范式） | 高且风险不可控（依赖遗留 TextKit 1 路径） | 极高（重写整篇文档容器） |

**M2 明确建议**：**采用方案 T2（`NSTextAttachmentViewProvider` 承载自绘网格视图 + 单活跃单元格 Field Editor）**，**坚决放弃 `NSTextTable`**（防止触碰 TextKit 1 降级红线）。同时约束外层编辑器与表格之间的三项边界：
1. 焦点进入表格时由网格接管 Tab / ⇧Tab / 方向键；在首行按 `↑` 或末行按 `↓` 时将光标交还外层 `BlockTextView` 的前后段落。
2. 表格内编辑走独立单元格事务，失焦或防抖 300 ms 后按单元格子块 ID 产出 `BlockChangeSet`，与 ADR-04 块树同步契约一致。
3. 单元格高度变化时通知 `NSTextLayoutManager.invalidateLayout(for:)` 更新附件 bounds，确保多行中文自动撑高。

---

## 3. 实测数据

以下数据来自本分支 `Packages/NoteKit/Tests/NoteEditorTests/NoteEditorTests.swift` 与 `App/NotesAppTests/AppShellModelTests.swift` 的真实运行结果（Apple M4 Pro，macOS 27.2.1，Debug 构建，视口尺寸 `760 × 800`）：

### 3.1 5000 段落长笔记打开性能（指标：< 300 ms）

| 测试场景 | 构造 5000 个 `[Block]` | `[Block]` → `NSAttributedString` | 写入 `NSTextContentStorage` | 排版耗时 | **打开总耗时** | 实际排版片段数 | 达标情况 |
|---|---|---|---|---|---|---|---|
| **优化方案（TextKit 2 视口懒布局 + 缓存样式表 + 批量事务）** | 42.2 ms | 21.9 ms | 0.7 ms | 2.8 ms（`layoutViewport`） | **25.5 ms**（含构造 67.7 ms） | **17 / 5000** | **通过（优于目标 11.7×）** |
| **对照方案（强制全量布局 `ensureLayout(for: documentRange)`）** | — | 21.9 ms | 0.7 ms | ~261.8 ms | **284.4 ms** | 5000 / 5000 | 逼近 300 ms 红线（慢 **10.5×**） |

> 关键发现：如果把 `NSTextView` 错误地嵌进 SwiftUI `ScrollView` 并让其撑开全部内容高度，会等价于强制全量布局（284 ms+，在更低配机型或含图文档上必超 300 ms）。因此 `NoteEditorView` 必须自行托管 `NSScrollView`，禁止套在外层 SwiftUI `ScrollView` 内。

### 3.2 5000 段落增量差分（`BlockChangeSet`）优化实测

在 5000 段长笔记中仅勾选 1 个待办块并计算 `BlockChangeSet`（产出 `upserts = 1, deletions = 0`）：

| 版本 | 5000 段全量提取 + LIS `SortKey` 差分耗时 | 优化手段 |
|---|---|---|
| 初版 | 105.4 ms | 每 run 访问 `NSFont.fontDescriptor` + 逐字符过滤 |
| 优化版 | **73.6 ms**（降幅 30.2%） | 基础字体指针相等短路跳过 `fontDescriptor`、无特殊标量跳过过滤；常规打字 O(1) 检查相邻 `BlockID` + 300 ms 防抖（逐键不阻塞输入） |

### 3.3 自动化测试与实机验证记录

- `make check-deps`：通过（14 个 target，确认 `NoteEditor` 仅依赖 `NoteCore` 与 `NoteDesign`）。
- `make lint`：通过（`swift format lint --strict` 零格式问题）。
- `NoteEditorTests`（12/12 全部通过，总耗时 < 1 s）：
  - TextKit 2 管线验证（`textLayoutManager != nil`、`textContentStorage != nil`）。
  - 11 种块与行内 `Mark` 往返无损 + `InMemoryRepository.apply` 契约闭环。
  - 7 种行首 Markdown 快捷语法转换 + 回车续行/空行退列表/行首退格降级。
  - 中文拼音 & 五笔 `NSTextInputClient`（`setMarkedText` / `insertText`）组合态严格保护。
  - 自定义 `BlockTextLayoutFragment` 待办勾选框几何命中测试与视觉删除线隔离。
  - `NoteImageTextAttachment` + `NoteImageAttachmentViewProvider` 视图创建、bounds 计算与异步加载。
  - `NSUndoManager` 独立分组撤销/重做（Markdown 转换、待办切换、图片插入）。
  - 5000 段性能压测与视口懒布局 vs 全量布局 A/B 对比。
  - 浅色（`.aqua`）与深色（`.darkAqua`）离屏位图渲染验证。
- `NotesAppTests`（11/11 全部通过）+ 实机编译启动 `NotesApp.app`（正常启动运行并干净退出，无崩溃日志；实机视图树测试覆盖 `NoteDetailView` 切换文字/手写/白板/废纸篓/5000 段笔记、输入、撤销重做与深浅色渲染）。

---

## 4. 风险

1. **AppKit SDK 在 Swift 6 严格并发下的标注缺口**：`NSTextAttachmentViewProvider.loadView()` 在 macOS 26/27 SDK 中未标注 `@MainActor`，而其内部必须构造 `@MainActor` 的 `NSView`。当前在 `NoteImageAttachmentViewProvider.loadView()` 内使用单处局部 `nonisolated(unsafe) let provider = self` 配合 `MainActor.assumeIsolated` 做运行期主线程断言（未对任何类型使用 `@unchecked Sendable`）。后续 SDK 补齐标注后可直接移除。
2. **`NSUndoManager(groupsByEvent: true)` 与 `NSTextView` 合并撤销状态机敏感**：在 `didChangeText()` 中直接调用 `endUndoGrouping()` 若未先调用 `breakUndoCoalescing()` 或破坏了调用前后 `groupingLevel` 守恒，会触发 AppKit `_registerUndoObject` 异常。已在 `BlockTextView.performDiscreteUndoAction` 中固化守恒规则并由单元测试覆盖。
3. **超长文档（5000+ 段）防抖结束时的差分耗时**：当前 300 ms 防抖结束后仍扫描全文档 5000 段（~73 ms），虽不影响逐键流畅度，但在 10,000+ 段场景下防抖落盘瞬间可能掉帧。M1 应演进为按脏区（`editedRange`）增量提取 `BlockChangeSet`。
4. **外层 SwiftUI 布局重入陷阱**：若在 `NSViewRepresentable.makeNSView`/`updateNSView` 内同步触发 `layoutViewport()` 并同步回调修改 SwiftUI `@State`，会引起 AppKit 布局递归警告。需通过异步主线程任务延迟上报指标。
5. **中文手写输入法（触控板手写 / 随航 Apple Pencil）**：系统手写输入法的候选取词、抬笔自动上屏与连续手写替换行为无法在无硬件自动化测试中完全模拟，必须在真机上按下方清单回归。

---

## 5. 建议

1. **维持 ADR-05 不变**：正式以 `Packages/NoteKit/Sources/NoteEditor/` 的 TextKit 2 架构作为 M1 文字编辑器的基础继续迭代。
2. **M1 编辑器演进重点**：
   - 将 `BlockChangeSet` 提取升级为脏段增量追踪（只重解析受编辑影响的段落范围，把 5000 段差分降到 < 5 ms）。
   - 补齐行内富文本快捷键（⌘B / ⌘I / ⌘U / 行内代码）、`[[` 双向链接联想弹窗、拖拽重排块与图片拖拽缩放。
   - 接入 `NoteStore`（GRDB）真实持久化与外部同步局部块更新（按 `BlockID` 局部替换范围，不重置整篇文档与光标）。
3. **M2 表格攻关**：按第 2.3 节推荐的 **方案 T2（`NSTextAttachmentViewProvider` + 单活跃单元格 Field Editor）** 立项实现，不引入 `NSTextTable`。
4. **建立中文输入法回归门禁**：每个涉及 `NoteEditor` 文本输入的 PR 都保留自动化 `setMarkedText`/`insertText` 测试，并在关键里程碑前跑一次下方手写输入法真机清单。

---

## 附：中文手写输入法真机手测清单（需人类在真机执行）

前置准备：运行 `make run` 启动 `NotesApp`，开启系统「简体中文 - 触控板手写」（或使用随航 + Apple Pencil 手写），新建一篇文字笔记并点击正文编辑区。

- [ ] **用例 H-1（基础手写输入与选词）**：激活触控板手写（⌃⇧Space），连续手写“你好世界”，观察组合态下划线与候选词栏位置是否精准跟随光标，无跳动或错位；选词上屏后文字完整无重复、无吞字。
- [ ] **用例 H-2（行首触发词组合态保护）**：新起一行，先在手写/拼音组合态下写出 `#` 或 `-`（未确认上屏前观察文本仍带组合态下划线），确认**不会**在未上屏时提前触发标题或无序列表转换；确认上屏后再输入空格，确认正常转换为一级标题 / 无序列表。
- [ ] **用例 H-3（标题与待办块内手写输入）**：在 H1 标题行和待办事项行内激活手写输入汉字，确认手写组合态期间字体大小、缩进与左侧待办勾选框稳定不闪烁，上屏后仍保留标题 / 待办样式。
- [ ] **用例 H-4（待办勾选框点击与手写协同）**：手写输入一条待办后点击左侧勾选框，确认正常勾选并出现删除线；按 `⌘Z` 撤销勾选、`⇧⌘Z` 重做勾选均正常。
- [ ] **用例 H-5（组合态期间快速切换笔记）**：在笔记 A 正文手写输入处于未上屏组合态时，点击左侧列表切换到笔记 B，再切回笔记 A，确认无崩溃、无旧组合态残留串入笔记 B。
- [ ] **用例 H-6（5000 段长文与深色模式手写）**：点击编辑区工具栏「5000 段压测」按钮打开长笔记，滚动到中部后激活手写输入中文，确认无明显卡顿；切换系统外观为深色模式，确认文字、待办勾选框、图片附件边框与手写下划线清晰可读。
