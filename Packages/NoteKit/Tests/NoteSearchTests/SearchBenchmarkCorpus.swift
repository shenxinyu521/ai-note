import Foundation
import NoteCore

/// 语料里的一篇笔记：标题，正文一段一行（写进笔记库时一段一个块）。
struct CorpusDocument: Sendable {
    var noteID: NoteID
    var title: String
    var body: String

    var paragraphs: [String] { body.components(separatedBy: "\n") }
}

/// 确定性伪随机数生成器（SplitMix64），保证 1 万篇中英混合语料跨平台、跨次运行完全一致。
struct SeededRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(in range: Range<Int>) -> Int {
        precondition(!range.isEmpty)
        let span = UInt64(range.count)
        return range.lowerBound + Int(next() % span)
    }

    mutating func chance(_ percent: Int) -> Bool {
        int(in: 0..<100) < percent
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[int(in: 0..<items.count)]
    }

    mutating func deterministicUUID() -> UUID {
        let hi = next()
        let lo = next()
        return UUID(
            uuid: (
                UInt8((hi >> 56) & 0xFF), UInt8((hi >> 48) & 0xFF),
                UInt8((hi >> 40) & 0xFF), UInt8((hi >> 32) & 0xFF),
                UInt8((hi >> 24) & 0xFF), UInt8((hi >> 16) & 0xFF),
                UInt8(((hi >> 8) & 0x0F) | 0x40), UInt8(hi & 0xFF),
                UInt8(((lo >> 56) & 0x3F) | 0x80), UInt8((lo >> 48) & 0xFF),
                UInt8((lo >> 40) & 0xFF), UInt8((lo >> 32) & 0xFF),
                UInt8((lo >> 24) & 0xFF), UInt8((lo >> 16) & 0xFF),
                UInt8((lo >> 8) & 0xFF), UInt8(lo & 0xFF)
            )
        )
    }
}

/// 标准评测查询类别。
enum EvaluationCategory: String, CaseIterable {
    case commonTwoChar = "常见2字词"
    case singleChar = "单字查询"
    case longPhrase = "3-4字及以上词组"
    case domainTerms = "新词/专有名词"
    case englishAndPrefix = "英文与前缀"
    case mixedCJKLatin = "中英混合"
    case multiTermAND = "多词组合AND"
}

/// 带客观真值判定函数的评测查询项。
struct EvaluationQuery {
    let category: EvaluationCategory
    let text: String
    /// 客观真值判定：不依赖任何分词器，直接按文档原文判定该文档是否相关。
    let isRelevant: @Sendable (CorpusDocument) -> Bool
    /// 期望在高亮子串中出现的规范化匹配检查。
    let highlightMatches: @Sendable ([String]) -> Bool
}

/// 1 万篇中英混合笔记语料生成器与标准评测集。
enum SearchBenchmarkCorpus {
    static let defaultSeed: UInt64 = 0x2026_0202_C4B7_9001

    private static let titlePrefixes = [
        "架构评审", "迭代复盘", "技术调研", "读书心得", "需求梳理", "周会记录",
        "设计草稿", "故障排查", "性能剖析", "版本规划", "产品思考", "方案对比",
    ]

    private static let titleTopics = [
        "macOS 原生体验", "全文检索管线", "存储引擎演进", "排版与输入法", "知识图谱连接",
        "端侧智能助手", "云端增量同步", "手写与画布渲染", "离线缓存策略", "多端数据一致性",
        "工程质量门禁", "团队协作规范",
    ]

    // 背景段落：不包含评测关键词，用于构成真实的文档长度与词频分布
    private static let neutralParagraphs = [
        "今天下午和研发与设计团队沟通了本季度重点交付目标，大家对核心交互细节达成一致，决定优先保障稳定性与响应速度，把次要装饰性功能延后到下个里程碑处理。",
        "在日常知识整理过程中，良好的目录层级与清晰的标签体系能够显著降低回顾成本。对于长期维护的资料库，建议定期归档陈旧草稿并补充摘要段落。",
        "性能调优的第一步永远是建立可复现的基准测试，而不是凭直觉猜测瓶颈。通过采集冷启动耗时、内存峰值与磁盘读写延迟，可以直观定位热点路径。",
        "桌面端原生应用需要重点关注键盘导航、快捷键一致性以及深色模式下的对比度。细节打磨到位后，高频使用的顺手程度会明显高于网页套壳方案。",
        "为了防止异常断电或进程强退造成未保存内容损坏，所有关键状态变更都应放在原子事务中提交，并保留每日自动快照以便在误操作后快速恢复。",
        "代码结构方面坚持清晰的模块边界：契约层只暴露稳定的数据模型与协议，界面层通过依赖注入获取服务，既方便单元测试也利于后续演进。",
        "本周阅读了关于软件工程与系统架构的几篇长文，核心收获是在早期原型阶段用最小成本验证高风险假设，避免在未经实证的方案上投入过多开发周期。",
        "在多设备办公场景下，网络波动和离线编辑是常态。客户端应该始终把本地落盘作为第一优先级，后台队列负责指数退避重试与状态汇报。",
        "测试覆盖率不仅要看行覆盖，更要覆盖边界条件：空输入、超长段落、特殊符号、全角字符以及并发读写竞争，这些往往是线上崩溃的主要来源。",
        "整理完本轮实验数据后，需要把关键结论沉淀为简明文档，写清楚备选方案的取舍依据、实测指标和潜在风险，方便后续成员快速理解历史决策。",
    ]

    // 常见2字词自然语境（含复合词，真实反映中文构词）
    private static let twoCharSnippets: [String: [String]] = [
        "笔记": [
            "这款原生笔记应用把文字、手写与画布统一放进同一个本地库。",
            "整理完读书笔记后，顺手把关键摘录归档到个人知识库。",
            "换了一台新款笔记本电脑进行真机编译和续航测试。",
            "在纸质笔记本上画完草图后，拍照导入到系统里统一管理。",
        ],
        "搜索": [
            "用户希望在万篇资料里输入关键词就能瞬间完成全文搜索。",
            "顶部搜索框支持快捷键呼出，输入拼音首字母也能平滑响应。",
            "对比本地轻量方案与外部搜索引擎的维护成本和内存占用。",
        ],
        "会议": [
            "上午的产品会议确定了 M0 阶段所有技术验证的验收标准。",
            "预订了三楼会议室，准备演示本周完成的原型效果。",
            "会后同步了本次会议的行动项清单和负责人。",
        ],
        "项目": [
            "当前项目采用 Swift 6 严格并发模式，所有警告一律视为错误。",
            "在项目管理看板中把阻塞任务标红并拆分为更小的工作项。",
            "整个项目仓库结构清晰，前后端模块依赖由脚本自动守卫。",
        ],
    ]

    // 常见2字词的拆字干扰句（包含两个单字但不相邻，专门检测伪命中）
    private static let twoCharDistractors = [
        "桌子上放着一支铅笔，旁边是刚刚记录下来的零散灵感与待办。",  // 笔...记
        "花了半小时搜集行业公开报告，顺便梳理了关键线索。",  // 搜...索
        "这次交流会围绕开放协议与生态合作展开了深入讨论。",  // 会...议
        "我们拆分出多项可量化目标，逐一核对交付清单。",  // 项...目
    ]

    // 3-4字及以上词组及其拆词干扰句
    private static let longPhraseSnippets: [String: [String]] = [
        "会议纪要": [
            "每次评审结束后十分钟内输出会议纪要并关联对应任务编号。",
            "这份季度复盘会议纪要记录了所有架构取舍和遗留问题。",
        ],
        "手写笔迹": [
            "在触控板和数位板上采集手写笔迹的压感与倾角采样点。",
            "手写笔迹渲染需要控制延迟在 20 毫秒以内以保证跟手。",
        ],
        "本地优先架构": [
            "系统坚持本地优先架构，断网状态下依然支持完整编辑与检索。",
            "采用本地优先架构后，冷启动和列表切换几乎感受不到等待。",
        ],
        "数据库迁移方案": [
            "每次表结构变更都要编写可回溯的数据库迁移方案并做升级测试。",
            "评审通过了 v2 版本的数据库迁移方案，严禁修改已发布迁移。",
        ],
    ]

    private static let longPhraseDistractors = [
        "整理完今天的会议记录，把重点结论汇总成一份简短纪要。",  // 会议...纪要
        "先用钢笔手写草稿，再扫描保存这些珍贵的笔迹样本。",  // 手写...笔迹
        "本地缓存读取很快，我们优先保障核心架构的简洁性。",  // 本地...优先...架构
        "升级底层数据库版本之前，必须评估历史数据迁移的完整方案。",  // 数据库...迁移...方案
    ]

    // 新词 / 专有名词 / 领域组合词（含复合语境与拆词干扰）
    private static let domainTermSnippets: [String: [String]] = [
        "向量检索": [
            "语义搜索阶段通过本地向量检索召回 Top-K 相关片段。",
            "十万条以内直接用 Accelerate 暴力算余弦完成向量检索。",
        ],
        "分数索引": [
            "块树排序采用分数索引，拖拽重排时无需批量改写兄弟节点。",
            "基于分数索引实现的列表插入在并发同步时冲突更少。",
        ],
        "双链": [
            "双向链接简称双链，可以把零散想法编织成网状知识结构。",
            "右侧面板展示当前文档的双链图谱与全部反向引用上下文。",
        ],
        "块引用": [
            "块引用允许把另一篇文档中的单个段落嵌入到当前页面。",
            "启用块引用功能后，删除源段落时要保留墓碑避免引用悬空。",
        ],
        "离线优先": [
            "桌面端生产力工具必须做到离线优先，所有写操作先落本地库。",
            "离线优先设计让我们在高铁和飞机上也能安心写作。",
        ],
        "端侧模型": [
            "默认调用苹果端侧模型完成摘要与改写，保护隐私且零网络依赖。",
            "端侧模型推理配合本地检索就能实现基础的知识库问答。",
        ],
    ]

    private static let domainTermDistractors = [
        "把文本切块转换成向量表示，同时保留传统关键词检索入口。",  // 向量...检索
        "按综合分数排序后，再建立辅助索引提升过滤效率。",  // 分数...索引
        "这里维护了双向队列和链表结构，用来处理后台同步任务。",  // 双...链
    ]

    // 英文技术词（大小写混合）
    private static let englishSnippets: [String: [String]] = [
        "SwiftUI": [
            "主窗口三栏布局使用 SwiftUI 编写，配合 @Observable 驱动状态刷新。",
            "在 swiftui 列表虚拟化场景下需要避免频繁重建复杂子视图。",
        ],
        "TextKit": [
            "编辑器核心基于 TextKit 2 构建，天然兼容系统中文输入法与撤销栈。",
            "调研了 textkit 布局片段的自定义绘制方式与滚动性能。",
        ],
        "GRDB": [
            "底层存储选用 GRDB.swift 封装 SQLite WAL 连接池与迁移管理。",
            "通过 grdb 的 ValueObservation 实现数据变更自动推送到界面。",
        ],
        "iCloud": [
            "跨设备同步依托 Apple 官方 iCloud 私有数据库，无需自建服务器。",
            "测试了 icloud 账号切换与弱网重连场景下的数据完整性。",
        ],
        "TextKit2Extra": [
            "对比 TextKit2 与旧版排版引擎在五千段长文下的帧率表现。",
            "在 TextLayoutFragment 中嵌入非文字块附件视图。",
        ],
        "SwiftExtra": [
            "开启 Swift 6 严格并发检查后，编译期即可拦截潜在数据竞争。",
            "使用 SwiftFormat 和 SwiftTesting 统一代码风格与测试写法。",
        ],
    ]

    // 中英混合语境（既有无空格紧邻，也有空格分隔）
    private static let mixedSnippets: [String: [String]] = [
        "Swift并发": [
            "全面启用 Swift并发 严格检查，杜绝数据库回调中的数据竞争。",
            "这篇文章总结了 Swift 并发模型中 Actor 与 Sendable 的最佳实践。",
        ],
        "iCloud同步": [
            "M4 里程碑重点攻关 iCloud同步，基于 CKSyncEngine 实现块级增量上传。",
            "开启 iCloud 同步前会先验证本地事务与版本快照机制。",
        ],
        "TextKit排版": [
            "验证 TextKit排版 在中文拼音、五笔和手写输入法下的组合态表现。",
            "针对长文档优化 TextKit 排版缓存，保证打开五千段低于 300 毫秒。",
        ],
        "GRDB迁移": [
            "通过 GRDB迁移 机制管理每次表结构演进，禁止修改已发布的 v1 脚本。",
            "在单元测试里反复验证 GRDB 迁移从旧版数据库平滑升级的能力。",
        ],
    ]

    private static let mixedDistractors = [
        "我们用 Swift 编写核心框架，并在后台队列中处理并发网络请求。",  // Swift ... 并发 (不相邻)
        "账号已经登录 iCloud 服务，稍后检查本地数据与远端的同步状态。",  // iCloud ... 同步 (不相邻)
        "研究 TextKit 文本容器属性，随后调整中文段落的整体排版样式。",  // TextKit ... 排版 (不相邻)
        "项目引入了 GRDB 作为持久层，未来考虑平滑迁移旧版备份文件。",  // GRDB ... 迁移 (不相邻)
    ]

    /// 生成 `count` 篇可复现的中英混合笔记。
    static func generateCorpus(count: Int, seed: UInt64 = defaultSeed) -> [CorpusDocument] {
        var rng = SeededRNG(seed: seed)
        var documents: [CorpusDocument] = []
        documents.reserveCapacity(count)

        let twoCharKeys = ["笔记", "搜索", "会议", "项目"]
        let longPhraseKeys = ["会议纪要", "手写笔迹", "本地优先架构", "数据库迁移方案"]
        let domainKeys = ["向量检索", "分数索引", "双链", "块引用", "离线优先", "端侧模型"]
        let englishKeys = ["SwiftUI", "TextKit", "GRDB", "iCloud", "TextKit2Extra", "SwiftExtra"]
        let mixedKeys = ["Swift并发", "iCloud同步", "TextKit排版", "GRDB迁移"]

        for i in 0..<count {
            let noteID = rng.deterministicUUID()
            var title = "\(rng.pick(titlePrefixes))·\(rng.pick(titleTopics)) #\(i)"
            var paragraphs: [String] = []
            paragraphs.reserveCapacity(6)

            // 2~3 段中性背景段落，保证每篇文档长度接近真实笔记（350~650 字）
            let neutralCount = rng.int(in: 2..<4)
            for _ in 0..<neutralCount {
                paragraphs.append(rng.pick(neutralParagraphs))
            }

            // 按真实比例注入各类目标词与干扰句
            // 1. 常见 2 字词（每类约 4% 命中率）
            for key in twoCharKeys where rng.chance(4) {
                let snippet = rng.pick(twoCharSnippets[key]!)
                paragraphs.append(snippet)
                if rng.chance(25) {
                    title = "\(key)专题：\(title)"
                }
            }
            if rng.chance(8) {
                paragraphs.append(rng.pick(twoCharDistractors))
            }

            // 2. 3-4 字及以上词组（每类约 2% 命中率）
            for key in longPhraseKeys where rng.chance(2) {
                paragraphs.append(rng.pick(longPhraseSnippets[key]!))
            }
            if rng.chance(6) {
                paragraphs.append(rng.pick(longPhraseDistractors))
            }

            // 3. 新词 / 专有名词（每类约 2.5% -> 整数 2% 或 3%）
            for key in domainKeys where rng.chance(2) {
                paragraphs.append(rng.pick(domainTermSnippets[key]!))
            }
            if rng.chance(5) {
                paragraphs.append(rng.pick(domainTermDistractors))
            }

            // 4. 英文技术词（每类约 3%）
            for key in englishKeys where rng.chance(3) {
                paragraphs.append(rng.pick(englishSnippets[key]!))
            }

            // 5. 中英混合词（每类约 2%）
            for key in mixedKeys where rng.chance(2) {
                paragraphs.append(rng.pick(mixedSnippets[key]!))
            }
            if rng.chance(5) {
                paragraphs.append(rng.pick(mixedDistractors))
            }

            // 6. 少量特定单字（如 "锁"）覆盖单字查询场景
            if rng.chance(2) {
                paragraphs.append("启用文件锁和隐私锁保护敏感草稿，加锁后的内容不会进入搜索索引。")
            }

            // 确保语料中少量特定组合词有足够样本
            if i % 80 == 0 {
                paragraphs.append("在架构评审会议上重点讨论了本地搜索与 SwiftUI 性能优化路径。")
            }
            if i % 100 == 0 {
                paragraphs.append("通过 iCloud 同步多端变更时，冲突副本会被安全保存在版本历史里。")
            }

            // 确定性打乱段落顺序（Fisher-Yates）
            for j in stride(from: paragraphs.count - 1, through: 1, by: -1) {
                let k = rng.int(in: 0..<(j + 1))
                if j != k { paragraphs.swapAt(j, k) }
            }

            documents.append(
                CorpusDocument(
                    noteID: noteID,
                    title: title,
                    body: paragraphs.joined(separator: "\n")
                )
            )
        }

        return documents
    }

    /// 构建覆盖 7 大维度的标准评测查询集。
    static func evaluationQueries() -> [EvaluationQuery] {
        var queries: [EvaluationQuery] = []

        // 1. 常见 2 字词
        for term in ["笔记", "搜索", "会议", "项目"] {
            queries.append(exactChineseQuery(category: .commonTwoChar, term: term))
        }

        // 2. 单字查询
        for ch in ["笔", "链", "锁"] {
            queries.append(exactChineseQuery(category: .singleChar, term: ch))
        }

        // 3. 3-4 字及以上词组
        for phrase in ["会议纪要", "手写笔迹", "本地优先架构", "数据库迁移方案"] {
            queries.append(exactChineseQuery(category: .longPhrase, term: phrase))
        }

        // 4. 新词 / 专有名词 / 领域组合词
        for term in ["向量检索", "分数索引", "双链", "块引用", "离线优先", "端侧模型"] {
            queries.append(exactChineseQuery(category: .domainTerms, term: term))
        }

        // 5. 英文单词（大小写不敏感）与前缀搜索。只有一个英文词时边打边搜按前缀匹配（FTS5QueryBuilder）
        for word in ["SwiftUI", "textkit", "grdb", "iCloud"] {
            let lower = word.lowercased()
            queries.append(
                EvaluationQuery(
                    category: .englishAndPrefix,
                    text: word,
                    isRelevant: { doc in
                        containsASCIIPrefix(doc.title, prefix: lower) || containsASCIIPrefix(doc.body, prefix: lower)
                    },
                    highlightMatches: { subs in
                        subs.contains { $0.lowercased().hasPrefix(lower) }
                    }
                )
            )
        }
        for prefix in ["swift", "text"] {
            queries.append(
                EvaluationQuery(
                    category: .englishAndPrefix,
                    text: "\(prefix)*",
                    isRelevant: { doc in
                        containsASCIIPrefix(doc.title, prefix: prefix) || containsASCIIPrefix(doc.body, prefix: prefix)
                    },
                    highlightMatches: { subs in
                        subs.contains { $0.lowercased().hasPrefix(prefix) }
                    }
                )
            )
        }

        // 6. 中英混合查询（允许中英之间无空格或单空格）
        let mixedPairs: [(String, String)] = [
            ("Swift", "并发"),
            ("iCloud", "同步"),
            ("TextKit", "排版"),
            ("GRDB", "迁移"),
        ]
        for (en, zh) in mixedPairs {
            let enLower = en.lowercased()
            queries.append(
                EvaluationQuery(
                    category: .mixedCJKLatin,
                    text: "\(en)\(zh)",
                    isRelevant: { doc in
                        containsMixedPhrase(doc.title, enLower: enLower, zh: zh)
                            || containsMixedPhrase(doc.body, enLower: enLower, zh: zh)
                    },
                    highlightMatches: { subs in
                        let joined = subs.joined().lowercased()
                        return joined.contains(enLower) && joined.contains(zh)
                    }
                )
            )
        }

        // 7. 多词组合（AND）
        let andPairs: [(String, String, Bool)] = [
            ("笔记", "搜索", false),
            ("SwiftUI", "性能", true),
            ("会议", "架构", false),
            ("iCloud", "冲突", true),
        ]
        for (a, b, aIsEnglish) in andPairs {
            let aLower = a.lowercased()
            queries.append(
                EvaluationQuery(
                    category: .multiTermAND,
                    text: "\(a) \(b)",
                    isRelevant: { doc in
                        let combined = doc.title + "\n" + doc.body
                        let hasA =
                            aIsEnglish
                            ? containsASCIIWord(combined, word: aLower)
                            : combined.contains(a)
                        return hasA && combined.contains(b)
                    },
                    highlightMatches: { subs in
                        let lowered = subs.map { $0.lowercased() }
                        return lowered.contains { $0.contains(aLower) || $0.contains(b) }
                    }
                )
            )
        }

        return queries
    }

    private static func exactChineseQuery(category: EvaluationCategory, term: String) -> EvaluationQuery {
        EvaluationQuery(
            category: category,
            text: term,
            isRelevant: { doc in
                doc.title.contains(term) || doc.body.contains(term)
            },
            highlightMatches: { subs in
                subs.contains { $0 == term }
            }
        )
    }

    /// 精确匹配 ASCII 完整单词（大小写不敏感，要求两侧非 ASCII 字母/数字）。
    static func containsASCIIWord(_ text: String, word lowerWord: String) -> Bool {
        let lower = text.lowercased()
        var searchStart = lower.startIndex
        while let range = lower.range(of: lowerWord, range: searchStart..<lower.endIndex) {
            let leftOK =
                range.lowerBound == lower.startIndex
                || !isASCIIAlnum(lower[lower.index(before: range.lowerBound)])
            let rightOK =
                range.upperBound == lower.endIndex
                || !isASCIIAlnum(lower[range.upperBound])
            if leftOK && rightOK { return true }
            searchStart = range.upperBound
        }
        return false
    }

    /// 精确匹配 ASCII 词前缀（大小写不敏感，要求左侧非 ASCII 字母/数字）。
    static func containsASCIIPrefix(_ text: String, prefix lowerPrefix: String) -> Bool {
        let lower = text.lowercased()
        var searchStart = lower.startIndex
        while let range = lower.range(of: lowerPrefix, range: searchStart..<lower.endIndex) {
            let leftOK =
                range.lowerBound == lower.startIndex
                || !isASCIIAlnum(lower[lower.index(before: range.lowerBound)])
            if leftOK { return true }
            searchStart = range.upperBound
        }
        return false
    }

    /// 匹配中英混合紧邻短语（如 "Swift并发" 或 "Swift 并发"）。
    static func containsMixedPhrase(_ text: String, enLower: String, zh: String) -> Bool {
        let lower = text.lowercased()
        var searchStart = lower.startIndex
        while let range = lower.range(of: enLower, range: searchStart..<lower.endIndex) {
            let leftOK =
                range.lowerBound == lower.startIndex
                || !isASCIIAlnum(lower[lower.index(before: range.lowerBound)])
            if leftOK {
                var after = range.upperBound
                while after < lower.endIndex && lower[after].isWhitespace {
                    after = lower.index(after: after)
                }
                if lower[after...].hasPrefix(zh) {
                    return true
                }
            }
            searchStart = range.upperBound
        }
        return false
    }

    private static func isASCIIAlnum(_ ch: Character) -> Bool {
        guard let ascii = ch.asciiValue else { return false }
        return (ascii >= 0x30 && ascii <= 0x39)
            || (ascii >= 0x41 && ascii <= 0x5A)
            || (ascii >= 0x61 && ascii <= 0x7A)
    }
}
