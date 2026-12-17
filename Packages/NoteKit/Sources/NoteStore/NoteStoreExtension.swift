import GRDB

/// 别的后端模块挂到笔记库数据库上的东西。
///
/// NoteStore 不能 import NoteSearch 这些模块（docs/02-技术架构.md 第 2 节）。它们要在同一个 `library.sqlite`
/// 里建自己的表时，由 App 在打开笔记库时把扩展传进来（`NoteLibrary.open(at:extensions:)`）：
///
/// - `prepareDatabase`：每个数据库连接打开时执行，读写连接都会执行，比如注册 FTS5 分词器。
/// - `migrations`：这个模块自己的表结构迁移，排在 NoteStore 自己的迁移后面，按数组顺序执行。
///   规则和 NoteStore 的迁移一样：发布以后不能修改，名字在整个库里不能重复，名字写清用途。
///   扩展的迁移只能建自己的表、索引和触发器，不改 NoteStore 的表，所以迁移时外键是开着的，
///   不做整库的外键检查（库里万一有旧的外键问题，也不会因为加一个扩展就打不开）。
///
/// 同一个笔记库每次打开都要传同一组扩展。少传了，库里就有不认识的迁移，`NoteLibrary.open` 会当成
/// 更新版本的库报错（不改文件）。
public struct NoteStoreExtension: Sendable {
    public struct Migration: Sendable {
        public let identifier: String
        public let migrate: @Sendable (Database) throws -> Void

        public init(_ identifier: String, migrate: @escaping @Sendable (Database) throws -> Void) {
            self.identifier = identifier
            self.migrate = migrate
        }
    }

    public let prepareDatabase: @Sendable (Database) throws -> Void
    public let migrations: [Migration]

    public init(
        prepareDatabase: @escaping @Sendable (Database) throws -> Void = { _ in },
        migrations: [Migration] = []
    ) {
        self.prepareDatabase = prepareDatabase
        self.migrations = migrations
    }
}
