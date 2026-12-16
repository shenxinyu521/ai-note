import Foundation
import NoteCore
import Observation
import PencilKit

/// 手写数据的读写入口，包在 `InkStore` 外面，由 App 创建一份、所有手写画布共用。
///
/// - 保存按调用顺序串行执行；同一份数据排队期间又有新的保存，旧的直接跳过，新数据永远不会被旧数据覆盖。
/// - 还没写完的数据留在内存里（`pending`）。切走再切回来时先读这份，不会读到存储里的旧版本，也不用等写完。
/// - 存储里没有这份数据（`notFound`）视为新的空白画布；数据损坏则报错，调用方不能把它当空白画布覆盖掉。
@MainActor
@Observable
public final class InkLibrary {
    @ObservationIgnored public let store: any InkStore
    /// 最近一次保存失败的原因；之后保存成功会清掉
    public private(set) var lastSaveError: String?
    /// 还没写完的数据份数（诊断用，不触发界面刷新）
    @ObservationIgnored public private(set) var pendingSaveCount = 0

    @ObservationIgnored private var pending: [UUID: (drawing: PKDrawing, generation: UInt64)] = [:]
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var tail: Task<Void, Never>?

    public init(store: any InkStore) {
        self.store = store
    }

    /// 读一份手写数据。
    public func load(_ drawingID: UUID) async throws -> PKDrawing {
        if let entry = pending[drawingID] { return entry.drawing }
        let data: Data
        do {
            data = try await store.load(drawingID)
        } catch let error as NoteCoreError {
            if let entry = pending[drawingID] { return entry.drawing }
            if case .notFound = error { return PKDrawing() }
            throw error
        }
        // 等待读取期间可能又保存过，以内存里较新的为准
        if let entry = pending[drawingID] { return entry.drawing }
        return try InkDrawingCodec.decode(data)
    }

    /// 排队保存。立即返回；写入在后台按顺序进行。
    public func save(_ drawing: PKDrawing, for drawingID: UUID) {
        generation += 1
        let myGeneration = generation
        pending[drawingID] = (drawing, myGeneration)
        pendingSaveCount = pending.count
        let previous = tail
        tail = Task { [weak self] in
            await previous?.value
            await self?.performSave(drawingID: drawingID, generation: myGeneration)
        }
    }

    /// 等所有排队的保存写完。
    public func flush() async {
        await tail?.value
    }

    public func hasPendingSave(for drawingID: UUID) -> Bool {
        pending[drawingID] != nil
    }

    private func performSave(drawingID: UUID, generation myGeneration: UInt64) async {
        // 排队期间又有新的保存：跳过，让新的那次去写
        guard let entry = pending[drawingID], entry.generation == myGeneration else { return }
        let drawing = entry.drawing
        // 序列化放到后台线程（500 笔 × 60 点约 2 ms，进程里第一次约 11 ms），不占主线程
        let data = await Task.detached(priority: .utility) { InkDrawingCodec.encode(drawing) }.value
        do {
            try await store.save(drawingID, data: data)
            if pending[drawingID]?.generation == myGeneration {
                pending[drawingID] = nil
            }
            lastSaveError = nil
        } catch {
            // 写失败时数据留在内存里，之后的读取仍然能拿到，下次保存会再试
            lastSaveError = "手写保存失败：\(error.localizedDescription)"
        }
        pendingSaveCount = pending.count
    }
}
