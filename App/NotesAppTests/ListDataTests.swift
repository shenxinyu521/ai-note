import AppKit
import Foundation
import NoteCore
import NoteInk
import PencilKit
import Testing

@testable import NotesApp

/// 等到条件成立；超时算失败。观察是异步推送的，不能读一次就判
@MainActor
private func waitUntil(
    _ what: String, timeout: Duration = .seconds(5), sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () -> Bool
) async {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now > deadline {
            Issue.record("等了 \(timeout) 还没有：\(what)", sourceLocation: sourceLocation)
            return
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

private func cards(_ rows: [NoteListRow]) -> [NoteID: NoteCardContent] {
    var result: [NoteID: NoteCardContent] = [:]
    for row in rows {
        if case .note(let content) = row { result[content.note.id] = content }
    }
    return result
}

/// 一张 w × h 的 PNG：左半边红，右半边蓝
private func pngData(width: Int, height: Int) throws -> Data {
    let context = try #require(
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
    context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
    context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
    let image = try #require(context.makeImage())
    return try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
}

private func sampleDrawing() -> PKDrawing {
    let samples = [CGPoint(x: 200, y: 300), CGPoint(x: 400, y: 320), CGPoint(x: 420, y: 500)].enumerated().map {
        InkSample(location: $1, timestamp: Double($0) * 0.01)
    }
    let stroke = InkStrokeConverter.makeStroke(from: samples, brush: InkBrush(), creationDate: .now)
    return PKDrawing(strokes: [stroke].compactMap { $0 })
}

@Suite("列表卡片和侧栏的数据来自存储层（C-22）")
@MainActor
struct ListDataTests {
    let repository = InMemoryRepository()
    let attachments = InMemoryAttachmentStore()
    let ink = InMemoryInkStore()

    private func makeModel() -> AppShellModel {
        AppShellModel(
            dependencies: AppDependencies(
                repository: repository, search: InMemorySearchService(repository: repository),
                attachments: attachments, ink: ink),
            titleDebounceDuration: .milliseconds(10))
    }

    @Test("卡片的摘要、缩略图：文字笔记取正文开头和第一张图，手写写“手写”配画布，加密笔记写“已加密”、没有缩略图")
    func cardsUsePreviews() async throws {
        let notebook = Notebook(name: "工作", sortKey: "M")
        try await repository.save(notebook)
        let image = try await attachments.importData(
            try pngData(width: 40, height: 20), fileName: "a.png", mimeType: "image/png")
        let canvas = InkRef(width: 800, height: 1100)

        let document = Note(notebookID: notebook.id, title: "文字")
        let first = Block(noteID: document.id, sortKey: "a", content: .paragraph(RichText("第一段 正文")))
        try await repository.create(
            document,
            blocks: [first, Block(noteID: document.id, sortKey: "b", content: .image(image, width: nil))])
        let handwriting = Note(notebookID: notebook.id, kind: .handwriting, title: "手写")
        try await repository.create(
            handwriting, blocks: [Block(noteID: handwriting.id, sortKey: "a", content: .ink(canvas))])
        let locked = Note(notebookID: notebook.id, title: "加密", isLocked: true)
        try await repository.create(
            locked,
            blocks: [
                Block(noteID: locked.id, sortKey: "a", content: .paragraph(RichText("不该出现在卡片上"))),
                Block(noteID: locked.id, sortKey: "b", content: .image(image, width: nil)),
            ])
        let empty = Note(notebookID: notebook.id, title: "空的")
        try await repository.create(empty, blocks: [])

        let model = makeModel()
        let list = Task { await model.observeCurrentList() }
        defer { list.cancel() }
        await waitUntil("列表里有 4 篇") { model.notes.count == 4 }

        var byID = cards(model.listRows(now: .now))
        #expect(byID[document.id]?.snippet == "第一段 正文")
        #expect(byID[document.id]?.thumbnail == .image(image))
        #expect(byID[handwriting.id]?.snippet == "手写")
        #expect(byID[handwriting.id]?.thumbnail == .ink(canvas))
        #expect(byID[locked.id]?.snippet == "已加密")
        #expect(byID[locked.id]?.thumbnail == nil)
        #expect(byID[empty.id]?.snippet == nil)
        #expect(byID[empty.id]?.thumbnail == nil)

        // 改了正文，卡片跟着变
        var edited = first
        edited.content = .paragraph(RichText("改过的开头"))
        try await repository.apply(BlockChangeSet(upserts: [edited]), to: document.id)
        await waitUntil("卡片摘要更新") { cards(model.listRows(now: .now))[document.id]?.snippet == "改过的开头" }
        byID = cards(model.listRows(now: .now))
        #expect(byID[document.id]?.thumbnail == .image(image))
    }

    @Test("搜索时卡片摘要用命中的片段，不用正文开头")
    func searchSnippetWins() async throws {
        let notebook = Notebook(name: "工作", sortKey: "M")
        try await repository.save(notebook)
        let note = Note(notebookID: notebook.id, title: "周会")
        try await repository.create(
            note,
            blocks: [
                Block(noteID: note.id, sortKey: "a", content: .paragraph(RichText("开头的一段"))),
                Block(noteID: note.id, sortKey: "b", content: .paragraph(RichText("后面讲到了缩略图"))),
            ])
        let model = makeModel()
        model.searchDebounce = .zero
        model.searchText = "缩略图"
        let list = Task { await model.observeCurrentList() }
        defer { list.cancel() }
        await waitUntil("搜到这篇") { model.notes.count == 1 }
        let snippet = try #require(cards(model.listRows(now: .now))[note.id]?.snippet)
        #expect(snippet.contains("缩略图"))
        #expect(snippet != "开头的一段 后面讲到了缩略图")
    }

    @Test("笔记多的时候限制列表刷新频率：刷完一次先等一会儿，中间的变化合成最新的一次，不会漏")
    func listRefreshIsThrottledForLargeLists() async throws {
        let notebook = Notebook(name: "工作", sortKey: "M")
        try await repository.save(notebook)
        for title in ["甲", "乙"] {
            try await repository.create(Note(notebookID: notebook.id, title: title), blocks: [])
        }
        let model = makeModel()
        model.listRefreshThrottleCount = 2
        model.listRefreshInterval = .seconds(2)
        let list = Task { await model.observeCurrentList() }
        defer { list.cancel() }
        await waitUntil("第一次刷新马上到") { model.notes.count == 2 }

        for title in ["丙", "丁"] {
            try await repository.create(Note(notebookID: notebook.id, title: title), blocks: [])
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.notes.count == 2, "还在等的时候不刷新")
        await waitUntil("等完拿到最新的", timeout: .seconds(6)) { model.notes.count == 4 }
    }

    @Test("等的时候选中了列表里还没有的笔记：下一次刷新不把选中挪走（那次的结果可能比选中旧）")
    func selectionMadeWhileWaitingSurvivesStaleRefresh() async throws {
        let work = Notebook(name: "工作", sortKey: "M")
        let other = Notebook(name: "个人", sortKey: "N")
        try await repository.save(work)
        try await repository.save(other)
        let first = Note(notebookID: work.id, title: "甲")
        try await repository.create(first, blocks: [])
        try await repository.create(Note(notebookID: work.id, title: "乙"), blocks: [])
        let elsewhere = Note(notebookID: other.id, title: "别处")
        try await repository.create(elsewhere, blocks: [])

        let model = makeModel()
        model.listRefreshThrottleCount = 2
        model.listRefreshInterval = .milliseconds(500)
        model.selection = .notebook(work.id)
        let list = Task { await model.observeCurrentList() }
        defer { list.cancel() }
        await waitUntil("第一次刷新") { model.notes.count == 2 }

        // 等的时候：列表里又变了一次（留在 AsyncStream 里），同时选中换成了列表里没有的笔记
        var renamed = first
        renamed.title = "甲改"
        try await repository.update(renamed)
        model.selectedNoteID = elsewhere.id
        await waitUntil("等完刷新") { model.notes.contains { $0.title == "甲改" } }
        #expect(model.selectedNoteID == elsewhere.id, "这次刷新不挪走选中")

        // 再刷新一次（这次的结果比选中新）：找不到就照常挪到第一篇
        var renamedAgain = renamed
        renamedAgain.title = "甲又改"
        try await repository.update(renamedAgain)
        await waitUntil("再刷新一次", timeout: .seconds(3)) { model.notes.contains { $0.title == "甲又改" } }
        #expect(model.selectedNoteID == model.notes.first?.id)
    }

    /// 开着限频的模型，列表、全部笔记、废纸篓都订阅上，等第一次刷新完
    private func throttledModel(expecting count: Int) async -> (AppShellModel, [Task<Void, Never>]) {
        let model = makeModel()
        model.listRefreshThrottleCount = 2
        model.listRefreshInterval = .seconds(60)
        let tasks = [
            Task { await model.observeCurrentList() }, Task { await model.observeAllActive() },
            Task { await model.observeTrash() },
        ]
        await waitUntil("第一次刷新") { model.notes.count == count && model.allActiveNotes.count == count }
        return (model, tasks)
    }

    @Test("限制刷新频率时，标题存好以后标题框和卡片还是新标题，不退回列表里的旧标题，也不会被写回去")
    func savedTitleSurvivesThrottledList() async throws {
        let notebook = Notebook(name: "工作", sortKey: "M")
        try await repository.save(notebook)
        let note = Note(notebookID: notebook.id, title: "旧标题")
        try await repository.create(note, blocks: [])
        try await repository.create(Note(notebookID: notebook.id, title: "乙"), blocks: [])
        let (model, tasks) = await throttledModel(expecting: 2)
        defer { tasks.forEach { $0.cancel() } }
        model.selectedNoteID = note.id

        // 按 ↩ 确认标题：存上了、草稿清掉了，列表还在等（60 秒）没刷新
        await model.commitTitle(of: note.id, to: "新标题")
        #expect(model.pendingTitleDrafts[note.id] == nil)
        #expect(model.notes.first { $0.id == note.id }?.title == "旧标题")
        #expect(model.displayTitle(for: try #require(model.selectedNote)) == "新标题")
        #expect(cards(model.listRows(now: .now))[note.id]?.title == "新标题")

        // 全部笔记推来新标题以后，列表还没跟上，卡片也不退回去
        await waitUntil("全部笔记跟上") { model.allActiveNotes.contains { $0.title == "新标题" } }
        #expect(model.displayTitle(for: try #require(model.selectedNote)) == "新标题")
        #expect(cards(model.listRows(now: .now))[note.id]?.title == "新标题")

        // 标题框里是新标题，再按一次 ↩ 不会把旧标题写回去
        await model.commitTitle(of: note.id, to: model.displayTitle(for: try #require(model.selectedNote)))
        #expect(try await repository.note(note.id)?.title == "新标题")
    }

    @Test("限制刷新频率时，在列表末尾连着移到废纸篓：选中跳过刚移走、列表里还留着的那篇")
    func consecutiveTrashAtListEnd() async throws {
        let notebook = Notebook(name: "工作", sortKey: "M")
        try await repository.save(notebook)
        for title in ["甲", "乙", "丙"] {
            try await repository.create(Note(notebookID: notebook.id, title: title), blocks: [])
        }
        let (model, tasks) = await throttledModel(expecting: 3)
        defer { tasks.forEach { $0.cancel() } }
        let order = model.notes.map(\.id)
        model.selectNotes([order[2]], primary: order[2])

        await model.moveSelectionToTrash()
        #expect(model.selectedNoteID == order[1])
        #expect(model.notes.count == 3, "列表还在等，刚移走的那篇还在里面")

        await model.moveSelectionToTrash()
        #expect(model.selectedNoteID == order[0], "不选回第一次移走的那篇")
        #expect(model.selectedNote?.isTrashed == false)
    }

    @Test("侧栏选中的标签没有笔记了：退到还在的上级标签，都没有就退到全部笔记")
    func missingTagFallsBack() async throws {
        let notebook = Notebook(name: "工作", sortKey: "M")
        try await repository.save(notebook)
        let weekly = Note(notebookID: notebook.id, title: "周报", tags: ["工作/周报"])
        let project = Note(notebookID: notebook.id, title: "项目", tags: ["工作/项目a"])
        try await repository.create(weekly, blocks: [])
        try await repository.create(project, blocks: [])
        let model = makeModel()
        let counts = Task { await model.observeCounts() }
        defer { counts.cancel() }
        await waitUntil("篇数") { model.counts.tags["工作/周报"] == 1 }
        model.selection = .tag("工作/周报")

        try await repository.moveToTrash(weekly.id)
        await waitUntil("退到上级标签") { model.selection == .tag("工作") }
        try await repository.moveToTrash(project.id)
        await waitUntil("退到全部笔记") { model.selection == .all }
    }

    @Test("永久删除排到的时候笔记已经不在废纸篓里（比如刚被恢复）：不删")
    func permanentDeleteRechecksTrash() async throws {
        let notebook = Notebook(name: "工作", sortKey: "M")
        try await repository.save(notebook)
        let note = Note(notebookID: notebook.id, title: "甲")
        try await repository.create(note, blocks: [])
        let model = makeModel()
        await model.deletePermanently([note.id])
        #expect(try await repository.note(note.id) != nil)

        try await repository.moveToTrash(note.id)
        await model.deletePermanently([note.id])
        #expect(try await repository.note(note.id) == nil)
    }

    @Test("笔记少的时候不限制，改了马上刷新")
    func smallListsRefreshImmediately() async throws {
        let notebook = Notebook(name: "工作", sortKey: "M")
        try await repository.save(notebook)
        try await repository.create(Note(notebookID: notebook.id, title: "甲"), blocks: [])
        let model = makeModel()
        model.listRefreshThrottleCount = 100
        model.listRefreshInterval = .seconds(60)
        let list = Task { await model.observeCurrentList() }
        defer { list.cancel() }
        await waitUntil("第一次刷新") { model.notes.count == 1 }
        try await repository.create(Note(notebookID: notebook.id, title: "乙"), blocks: [])
        await waitUntil("第二次刷新", timeout: .seconds(3)) { model.notes.count == 2 }
    }

    @Test("侧栏篇数和标签树取自存储层的篇数：上级标签也有自己的篇数，篇数是 0 的笔记本显示 0")
    func sidebarUsesCounts() async throws {
        let work = Notebook(name: "工作", sortKey: "M")
        let empty = Notebook(name: "空的", sortKey: "N")
        try await repository.save(work)
        try await repository.save(empty)
        for (title, tags, pinned) in [
            ("甲", Set(["工作/项目a"]), true), ("乙", Set(["工作/周报", "会议"]), false), ("丙", Set<String>(), false),
        ] {
            try await repository.create(
                Note(notebookID: work.id, title: title, tags: tags, isPinned: pinned), blocks: [])
        }
        let trashed = Note(notebookID: work.id, title: "丁", tags: ["旅行"])
        try await repository.create(trashed, blocks: [])
        try await repository.moveToTrash(trashed.id)

        let model = makeModel()
        await model.loadNotebooks()
        let counts = Task { await model.observeCounts() }
        defer { counts.cancel() }
        await waitUntil("篇数到了") { model.counts.all == 3 }

        let snapshot = model.sidebarSnapshot
        #expect(snapshot.allCount == 3)
        #expect(snapshot.pinnedCount == 1)
        #expect(snapshot.trashCount == 1)
        #expect(snapshot.notebooks.map(\.count) == [3, 0])
        // 只在废纸篓里的笔记带着的标签不出现
        let tags = Dictionary(uniqueKeysWithValues: snapshot.tags.map { ($0.title, $0) })
        #expect(Set(tags.keys) == ["工作", "会议"])
        #expect(tags["工作"]?.count == 2)
        // 子标签按 Finder 的规则排（localizedStandardCompare）。顺序跟系统语言有关：中文环境按拼音，
        // 项目在周报前面；英文环境（CI）按码位，周报在前面。所以期望值也按同样的规则算
        let children = try #require(tags["工作"]?.children)
        #expect(children.map(\.title) == ["周报", "项目a"].sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        #expect(children.map(\.count) == [1, 1])
        #expect(
            Dictionary(uniqueKeysWithValues: children.map { ($0.title, $0.destination) }) == [
                "项目a": .tag("工作/项目a"), "周报": .tag("工作/周报"),
            ])
        #expect(tags["会议"]?.count == 1)
    }

    @Test("卡片高度：有缩略图时摘要最多两行，只有图片的卡片放得下缩略图；列表窄的时候不显示缩略图")
    func cardHeightsWithThumbnail() throws {
        let notebook = NotebookID()
        let image = AttachmentRef(
            sha256: String(repeating: "a", count: 64), mimeType: "image/png", fileName: "a.png", byteCount: 1)
        let long = String(repeating: "很长的摘要", count: 40)
        let withImage = NoteCardContent(
            note: Note(notebookID: notebook, title: "甲"), title: "甲", notebookName: nil, snippet: long,
            thumbnail: .image(image), date: .now)
        let onlyImage = NoteCardContent(
            note: Note(notebookID: notebook, title: "乙"), title: "乙", notebookName: nil, snippet: nil,
            thumbnail: .image(image), date: .now)
        let measurer = NoteCardMeasurer()
        #expect(measurer.snippetLines(for: withImage, tableWidth: 330, compact: false) == 2)
        let minimum = NoteCardLayout.thumbnailSize + 2 * (NoteCardLayout.verticalInset + NoteCardLayout.padding)
        #expect(measurer.rowHeight(for: onlyImage, tableWidth: 330, compact: false) >= minimum)
        #expect(!NoteCardMeasurer.showsThumbnail(withImage, compact: true))
        #expect(measurer.rowHeight(for: onlyImage, tableWidth: 260, compact: true) < minimum)

        // 摆出来：缩略图在右上，文字不压到缩略图上
        let cell = NoteCardCellView(frame: .zero)
        let lines = measurer.snippetLines(for: withImage, tableWidth: 330, compact: false)
        cell.configure(withImage, now: .now, snippetLines: lines, thumbnail: .image(image), thumbnailImage: nil)
        cell.frame = NSRect(
            x: 0, y: 0, width: 330, height: measurer.rowHeight(for: withImage, tableWidth: 330, compact: false))
        cell.layoutSubtreeIfNeeded()
        let thumbnailView = try #require(cell.subviews.first { $0 is NoteThumbnailView })
        #expect(!thumbnailView.isHidden)
        #expect(thumbnailView.frame.size == NSSize(width: 52, height: 52))
        for view in cell.subviews where view !== thumbnailView && !view.isHidden {
            #expect(view.frame.maxX <= thumbnailView.frame.minX, "\(view)")
        }
    }

    @Test("图片缩略图：等比缩小再从中间裁成正方形，只解 104 像素")
    func squareImageThumbnail() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("thumb-\(UUID().uuidString).png")
        try pngData(width: 400, height: 200).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try #require(NoteThumbnailCache.squareThumbnail(of: url, side: 104))
        #expect(image.width == 104 && image.height == 104)
        // 中间裁：左边还是红的，右边还是蓝的
        let rep = NSBitmapImageRep(cgImage: image)
        let left = try #require(rep.colorAt(x: 10, y: 52)?.usingColorSpace(.sRGB))
        let right = try #require(rep.colorAt(x: 94, y: 52)?.usingColorSpace(.sRGB))
        #expect(left.redComponent > 0.8 && left.blueComponent < 0.2)
        #expect(right.blueComponent > 0.8 && right.redComponent < 0.2)
    }

    @Test("手写缩略图：从笔迹左上角取一块，深浅色各画一张，没有笔迹时是空白纸")
    func inkThumbnail() throws {
        let drawing = sampleDrawing()
        let rect = try #require(NoteThumbnailCache.inkCropRect(for: drawing))
        #expect(rect.minX <= drawing.bounds.minX && rect.minY <= drawing.bounds.minY)
        #expect(rect.width == rect.height && rect.width >= 160 && rect.width <= 480)
        #expect(NoteThumbnailCache.inkCropRect(for: PKDrawing()) == nil)

        let light = try #require(NoteThumbnailCache.inkThumbnail(drawing, isDark: false))
        #expect(light.size == NSSize(width: 52, height: 52))
        let rep = try #require(light.representations.first as? NSBitmapImageRep)
        #expect(rep.pixelsWide == 104)
        #expect(NoteThumbnailCache.inkThumbnail(PKDrawing(), isDark: true) != nil)
    }

    @Test("手写缩略图铺满整块：从左上角到右下角的一笔，缩略图两头都有笔迹（不能挤在左下角）")
    func inkThumbnailFillsSquare() throws {
        let samples = [CGPoint(x: 100, y: 100), CGPoint(x: 400, y: 400)].enumerated().map {
            InkSample(location: $1, timestamp: Double($0) * 0.01)
        }
        let stroke = try #require(InkStrokeConverter.makeStroke(from: samples, brush: InkBrush(), creationDate: .now))
        let image = try #require(NoteThumbnailCache.inkThumbnail(PKDrawing(strokes: [stroke]), isDark: false))
        let rep = try #require(image.representations.first as? NSBitmapImageRep)
        // 一块 9×9 像素里最暗的点：浅色外观下纸是白的，笔迹是黑的
        func darkest(aroundX x: Int, y: Int) -> CGFloat {
            var result: CGFloat = 1
            for dy in -4...4 {
                for dx in -4...4 {
                    // 圆角外面是透明的，不算
                    guard let color = rep.colorAt(x: x + dx, y: y + dy)?.usingColorSpace(.sRGB),
                        color.alphaComponent > 0.5
                    else { continue }
                    result = min(result, (color.redComponent + color.greenComponent + color.blueComponent) / 3)
                }
            }
            return result
        }
        let side = rep.pixelsWide
        #expect(darkest(aroundX: side * 15 / 100, y: side * 15 / 100) < 0.5, "左上角有笔迹")
        #expect(darkest(aroundX: side * 85 / 100, y: side * 85 / 100) < 0.5, "右下角有笔迹")
        #expect(darkest(aroundX: side * 75 / 100, y: side * 25 / 100) > 0.8, "右上方是空白纸")
    }

    @Test("缩略图缓存：第一次返回空并开始加载，加载好后通知，再取就有；手写画布改过后重画")
    func thumbnailCacheLoadsAndInvalidates() async throws {
        let library = InkLibrary(store: ink)
        let cache = NoteThumbnailCache(attachments: attachments, inkLibrary: library)
        var loaded: [NoteThumbnail] = []
        cache.onLoad = { loaded.append($0) }

        let image = try await attachments.importData(
            try pngData(width: 300, height: 300), fileName: "b.png", mimeType: "image/png")
        #expect(cache.image(for: .image(image), isDark: false) == nil)
        await waitUntil("图片缩略图加载好") { loaded.contains(.image(image)) }
        #expect(cache.image(for: .image(image), isDark: false) != nil)

        let canvas = InkRef(width: 800, height: 1100)
        try await ink.save(canvas.drawingID, data: InkDrawingCodec.encode(sampleDrawing()))
        #expect(cache.image(for: .ink(canvas), isDark: true) == nil)
        await waitUntil("手写缩略图加载好") { loaded.count == 2 }
        let before = try #require(cache.image(for: .ink(canvas), isDark: true))

        try await ink.save(canvas.drawingID, data: InkDrawingCodec.encode(PKDrawing()))
        cache.invalidate(canvas.drawingID)
        // 重画期间还是旧的，不闪占位
        #expect(cache.image(for: .ink(canvas), isDark: true) === before)
        await waitUntil("手写缩略图重画") { loaded.count == 3 }
        #expect(cache.image(for: .ink(canvas), isDark: true) !== before)
    }
}
