import Foundation
import NoteCore

/// `InkStore` 的契约检查。任何实现都要通过全部检查。
///
/// 用法（Swift Testing）：
///
/// ```swift
/// @Test(arguments: InkStoreContract.checks)
/// func contract(_ check: InkStoreContract.Check) async throws {
///     try await check.run(MyInkStore(...))   // 每项检查传一个全新的空存储
/// }
/// ```
///
/// 存储只管字节：`PKDrawing.dataRepresentation()` 的内容对它来说是不透明的，这里用任意字节检查。
/// 新增契约条款时，在 Services.swift 写清文档注释，并在这里加一项检查。
public enum InkStoreContract {
    public struct Check: Sendable, CustomStringConvertible {
        public let name: String
        public let run: @Sendable (any InkStore) async throws -> Void
        public var description: String { name }
    }

    public struct Violation: Error, CustomStringConvertible {
        public let description: String
    }

    public static let checks: [Check] = [
        Check(name: "保存后读出的字节完全一致", run: readBackIsExact),
        Check(name: "空数据也能保存和读回", run: emptyData),
        Check(name: "可以覆盖保存，读出最后一次的内容（变短也一致）", run: overwrite),
        Check(name: "不存在时 load 抛出 notFound，带上请求的 id", run: missingDrawing),
        Check(name: "不同 drawingID 互不影响", run: independentDrawings),
        Check(name: "并发保存不同的 id：都成功，各自读回一致", run: concurrentSavesOfDifferentDrawings),
        Check(name: "并发保存同一个 id：都成功，读出的是其中某一次的完整内容", run: concurrentSavesOfSameDrawing),
    ]

    // MARK: - 检查项

    static func readBackIsExact(_ store: any InkStore) async throws {
        // 1 字节、普通大小、跨 1 MiB 且不是 2 的幂
        for (offset, count) in [1, 48_213, 1_048_576 + 4_099].enumerated() {
            let id = UUID()
            let data = AttachmentStoreContract.sampleBytes(count: count, seed: 200 + offset)
            try await store.save(id, data: data)
            try expect(try await store.load(id) == data, "\(count) 字节的数据读回不一致")
        }
    }

    static func emptyData(_ store: any InkStore) async throws {
        let id = UUID()
        try await store.save(id, data: Data())
        try expect(try await store.load(id).isEmpty, "保存空数据后应读回空数据")
    }

    static func overwrite(_ store: any InkStore) async throws {
        let id = UUID()
        let long = AttachmentStoreContract.sampleBytes(count: 100_000, seed: 210)
        let short = AttachmentStoreContract.sampleBytes(count: 37, seed: 211)
        let longer = AttachmentStoreContract.sampleBytes(count: 250_000, seed: 212)
        try await store.save(id, data: long)
        try await store.save(id, data: short)
        try expect(try await store.load(id) == short, "覆盖成更短的数据后读回不一致（可能留着旧数据的尾巴）")
        try await store.save(id, data: longer)
        try expect(try await store.load(id) == longer, "再次覆盖后读回不一致")
        try await store.save(id, data: Data())
        try expect(try await store.load(id).isEmpty, "覆盖成空数据后应读回空数据")
    }

    static func missingDrawing(_ store: any InkStore) async throws {
        let missing = UUID()
        try await store.save(UUID(), data: Data([1, 2, 3]))  // 存储里有别的数据也一样
        do {
            _ = try await store.load(missing)
        } catch NoteCoreError.notFound(let id) {
            try expect(id == missing, "notFound 应带上请求的 id")
            return
        } catch {
            throw Violation(description: "不存在时应抛出 notFound，实际抛出 \(error)")
        }
        throw Violation(description: "不存在时应抛出 notFound，实际没有抛错")
    }

    static func independentDrawings(_ store: any InkStore) async throws {
        let a = UUID()
        let b = UUID()
        let dataA = AttachmentStoreContract.sampleBytes(count: 5_000, seed: 220)
        let dataB = AttachmentStoreContract.sampleBytes(count: 6_000, seed: 221)
        try await store.save(a, data: dataA)
        try await store.save(b, data: dataB)
        try await store.save(a, data: dataB)
        try expect(try await store.load(a) == dataB, "覆盖 a 后 a 应是新内容")
        try expect(try await store.load(b) == dataB, "b 的内容不对")
        try await store.save(b, data: dataA)
        try expect(try await store.load(a) == dataB, "保存 b 不应影响 a")
    }

    static func concurrentSavesOfDifferentDrawings(_ store: any InkStore) async throws {
        let items = (0..<16).map { i in (UUID(), AttachmentStoreContract.sampleBytes(count: 20_000 + i, seed: 230 + i))
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (id, data) in items {
                group.addTask { try await store.save(id, data: data) }
            }
            try await group.waitForAll()
        }
        for (id, data) in items {
            try expect(try await store.load(id) == data, "并发保存后 \(id) 读回不一致")
        }
    }

    static func concurrentSavesOfSameDrawing(_ store: any InkStore) async throws {
        let id = UUID()
        // 长度各不相同：读出的如果是两次保存拼起来的，长度或内容一定对不上
        let versions = (0..<12).map { AttachmentStoreContract.sampleBytes(count: 300_000 + $0 * 1_001, seed: 250 + $0) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for data in versions {
                group.addTask { try await store.save(id, data: data) }
            }
            try await group.waitForAll()
        }
        let stored = try await store.load(id)
        try expect(versions.contains(stored), "并发保存同一个 id 后，读出的不是其中任何一次的完整内容")
    }

    // MARK: - 工具

    static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw Violation(description: message) }
    }
}
