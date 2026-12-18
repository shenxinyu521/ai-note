// swift-tools-version: 6.2
//
// NoteKit：笔记应用除 App 外壳之外的全部代码。
// 模块划分和依赖规则见 docs/02-技术架构.md 第 2 节；
// Tools/check_module_deps.py 会在 CI 里检查依赖是否越界。

import PackageDescription

let package = Package(
    name: "NoteKit",
    platforms: [.macOS(.v26)],
    products: [
        // 契约层（Claude）
        .library(name: "NoteCore", targets: ["NoteCore"]),
        .library(name: "NoteCoreTesting", targets: ["NoteCoreTesting"]),
        // 后端（G 老师）
        .library(name: "NoteStore", targets: ["NoteStore"]),
        .library(name: "NoteSearch", targets: ["NoteSearch"]),
        .library(name: "NoteSync", targets: ["NoteSync"]),
        .library(name: "NoteAI", targets: ["NoteAI"]),
        .library(name: "NoteIO", targets: ["NoteIO"]),
        // 前端（A 老师）
        .library(name: "NoteDesign", targets: ["NoteDesign"]),
        .library(name: "NoteEditor", targets: ["NoteEditor"]),
        .library(name: "NoteInk", targets: ["NoteInk"]),
        .library(name: "NoteCanvas", targets: ["NoteCanvas"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.0")
    ],
    targets: [
        // MARK: 契约层
        .target(name: "NoteCore"),
        // 契约测试：任何 NoteRepository 实现都要通过同一套检查
        .target(name: "NoteCoreTesting", dependencies: ["NoteCore"]),

        // MARK: 后端
        .target(name: "NoteStore", dependencies: ["NoteCore", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(
            name: "NoteSearch",
            dependencies: ["NoteCore", "NoteStore", .product(name: "GRDB", package: "GRDB.swift")]
        ),
        .target(name: "NoteSync", dependencies: ["NoteCore", "NoteStore"]),
        .target(name: "NoteAI", dependencies: ["NoteCore", "NoteStore"]),
        .target(name: "NoteIO", dependencies: ["NoteCore", "NoteStore"]),

        // MARK: 前端
        .target(name: "NoteDesign"),
        .target(name: "NoteEditor", dependencies: ["NoteCore", "NoteDesign"]),
        .target(name: "NoteInk", dependencies: ["NoteCore", "NoteDesign"]),
        .target(name: "NoteCanvas", dependencies: ["NoteCore", "NoteDesign", "NoteInk"]),

        // MARK: 测试
        .testTarget(name: "NoteCoreTests", dependencies: ["NoteCore", "NoteCoreTesting"]),
        .testTarget(
            name: "NoteStoreTests",
            dependencies: ["NoteStore", "NoteCore", "NoteCoreTesting", .product(name: "GRDB", package: "GRDB.swift")]
        ),
        .testTarget(
            name: "NoteSearchTests",
            dependencies: [
                "NoteSearch", "NoteCore", "NoteCoreTesting", "NoteStore", .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .testTarget(name: "NoteDesignTests", dependencies: ["NoteDesign"]),
        .testTarget(name: "NoteEditorTests", dependencies: ["NoteEditor", "NoteCore", "NoteDesign"]),
        .testTarget(name: "NoteInkTests", dependencies: ["NoteInk", "NoteCore", "NoteDesign"]),
    ]
)

// 本包自有的 target 一律把警告当错误（含测试 target）。
// 只作用于本包，不会传给 GRDB 等远程依赖：Xcode 会给远程依赖加 -suppress-warnings，
// 和全局的 -warnings-as-errors 冲突（见 PR 说明）。新增 target 自动生效。
for target in package.targets {
    target.swiftSettings = (target.swiftSettings ?? []) + [.treatAllWarnings(as: .error)]
}
