import AppKit
import Foundation
import NoteCore
import PencilKit
import XCTest

@testable import NoteInk

/// 把画布放进一个离屏窗口，用合成的 NSEvent 驱动。
@MainActor
final class CanvasHarness {
    let window: NSWindow
    let canvas: InkCanvasView
    let documentID = UUID()
    private(set) var changes: [(UUID, PKDrawing)] = []

    init(
        viewSize: NSSize = NSSize(width: 400, height: 550),
        configuration: InkCanvasView.Configuration = InkCanvasView.Configuration(),
        drawing: PKDrawing = PKDrawing()
    ) {
        canvas = InkCanvasView(frame: NSRect(origin: .zero, size: viewSize), configuration: configuration)
        window = NSWindow(
            contentRect: NSRect(origin: .zero, size: viewSize), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        canvas.onDrawingChange = { [unowned self] id, drawing in
            changes.append((id, drawing))
        }
        canvas.load(drawing, documentID: documentID, canvasSize: CGSize(width: 800, height: 1100), paper: .lined)
        canvas.layoutSubtreeIfNeeded()
    }

    /// 视图坐标（y 向下）处的鼠标事件。时间戳默认取当前时刻，和真实事件同一时基。
    func mouseEvent(
        _ type: NSEvent.EventType, at viewPoint: CGPoint, pressure: Float = 1, timestamp: TimeInterval? = nil
    ) -> NSEvent {
        let windowPoint = canvas.convert(viewPoint, to: nil)
        return NSEvent.mouseEvent(
            with: type, location: windowPoint, modifierFlags: [],
            timestamp: timestamp ?? ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: pressure)!
    }

    /// 数位板事件：鼠标事件 + subtype tabletPoint + 压感/倾斜字段（和数位板驱动发出的结构相同）。
    func tabletEvent(
        _ type: NSEvent.EventType, at viewPoint: CGPoint, pressure: Double, tilt: CGPoint = .zero
    ) -> NSEvent {
        let base = mouseEvent(type, at: viewPoint, pressure: Float(pressure))
        let cgEvent = base.cgEvent!.copy()!
        cgEvent.setIntegerValueField(.mouseEventSubtype, value: Int64(CGEventMouseSubtype.tabletPoint.rawValue))
        cgEvent.setDoubleValueField(.mouseEventPressure, value: pressure)
        cgEvent.setDoubleValueField(.tabletEventPointPressure, value: pressure)
        cgEvent.setDoubleValueField(.tabletEventTiltX, value: Double(tilt.x))
        cgEvent.setDoubleValueField(.tabletEventTiltY, value: Double(tilt.y))
        return NSEvent(cgEvent: cgEvent)!
    }

    /// 接近事件：pointerType 1 = 笔尖，3 = 橡皮擦（`NSPointingDeviceType` 的取值）。
    func proximityEvent(pointerType: Int64, entering: Bool) -> NSEvent? {
        guard let cgEvent = CGEvent(source: nil) else { return nil }
        cgEvent.type = .tabletProximity
        cgEvent.setIntegerValueField(.tabletProximityEventPointerType, value: pointerType)
        cgEvent.setIntegerValueField(.tabletProximityEventEnterProximity, value: entering ? 1 : 0)
        cgEvent.setIntegerValueField(.tabletProximityEventDeviceID, value: 7)
        cgEvent.setIntegerValueField(.tabletProximityEventCapabilityMask, value: 0x0F)
        return NSEvent(cgEvent: cgEvent)
    }

    /// 用鼠标画一笔。
    func drawMouseStroke(_ points: [CGPoint]) {
        guard let first = points.first else { return }
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: first))
        for point in points.dropFirst() {
            canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: point))
        }
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: points.last!, pressure: 0))
    }

    static func wavePoints(count: Int, origin: CGPoint = CGPoint(x: 20, y: 60), length: CGFloat = 340) -> [CGPoint] {
        (0..<count).map { index in
            let t = CGFloat(index) / CGFloat(max(count - 1, 1))
            return CGPoint(x: origin.x + t * length, y: origin.y + sin(t * .pi * 6) * 30)
        }
    }
}

/// 手写画布：输入、增量绘制、撤销与切换
@MainActor
final class InkCanvasTests: XCTestCase {
    /// 鼠标画一笔：生成一个 PKStroke，坐标换算成画布坐标，抬笔后实时图层清空并通知变更
    func testMouseStrokeCreatesPKStroke() throws {
        let harness = CanvasHarness()
        let canvas = harness.canvas
        XCTAssertEqual(canvas.displayScale, 0.5, accuracy: 0.001)  // 400 点宽的视图显示 800 点宽的画布

        let points = CanvasHarness.wavePoints(count: 60)
        canvas.mouseDown(with: harness.mouseEvent(.leftMouseDown, at: points[0]))
        for point in points.dropFirst() {
            canvas.mouseDragged(with: harness.mouseEvent(.leftMouseDragged, at: point))
        }
        XCTAssertTrue(canvas.isTracking)
        XCTAssertGreaterThanOrEqual(canvas.liveChunkCount, 2)  // 59 段，每 24 段一个图层
        canvas.mouseUp(with: harness.mouseEvent(.leftMouseUp, at: points.last!, pressure: 0))

        XCTAssertFalse(canvas.isTracking)
        XCTAssertEqual(canvas.liveChunkCount, 0)
        XCTAssertNil(canvas.predictionPath)
        XCTAssertEqual(canvas.drawing.strokes.count, 1)
        let stroke = try XCTUnwrap(canvas.drawing.strokes.first)
        // 鼠标没有压感：宽度固定为笔刷宽度
        let size = PencilKitInkMetrics.pointSize(forRenderedWidth: canvas.configuration.brush.width)
        XCTAssertTrue(stroke.path.allSatisfy { abs($0.size.width - size) < 0.01 })
        // 起点在视图 (20, 60) → 画布 (40, 120)
        XCTAssertEqual(stroke.path[0].location.x, 40, accuracy: 0.5)
        XCTAssertEqual(stroke.path[0].location.y, 120, accuracy: 0.5)
        XCTAssertEqual(harness.changes.count, 1)
        XCTAssertEqual(harness.changes.first?.0, harness.documentID)
        XCTAssertNotNil(canvas.committedImage)
        XCTAssertEqual(canvas.latency.records.count, points.count)
        XCTAssertEqual(canvas.latency.report().untrustedEventTimeCount, 0)
        // 抬笔后测量面板仍然显示最近一次的设备读数
        XCTAssertEqual(canvas.status.lastSample?.pointer, .mouse)
    }

    /// 鼠标事件合并：画布在窗口里时关闭（不在每一笔切换，切一次要 4～5 ms），离开窗口后恢复
    func testMouseCoalescingFollowsWindowMembership() {
        let initial = NSEvent.isMouseCoalescingEnabled
        NSEvent.isMouseCoalescingEnabled = true
        defer { NSEvent.isMouseCoalescingEnabled = initial }

        let harness = CanvasHarness()
        XCTAssertFalse(NSEvent.isMouseCoalescingEnabled)
        harness.drawMouseStroke(CanvasHarness.wavePoints(count: 10))
        XCTAssertFalse(NSEvent.isMouseCoalescingEnabled)  // 抬笔后不恢复，避免每笔都切换

        // 两个画布同时在窗口里：先移走一个，仍保持关闭；都移走后才恢复
        let second = CanvasHarness()
        harness.window.contentView = nil
        XCTAssertFalse(NSEvent.isMouseCoalescingEnabled)
        second.window.contentView = nil
        XCTAssertTrue(NSEvent.isMouseCoalescingEnabled)
    }

    /// 时间戳不可信的事件（自动化注入等）：延迟统计不计入“事件→”各项，笔画时间改用到达时刻
    func testUntrustedEventTimestampsAreIgnored() throws {
        let harness = CanvasHarness()
        let canvas = harness.canvas
        let points = CanvasHarness.wavePoints(count: 12)
        // 实测电脑操控注入的事件，时间戳比处理时刻早约 5.7 小时
        let bogus = ProcessInfo.processInfo.systemUptime - 20_000
        canvas.mouseDown(with: harness.mouseEvent(.leftMouseDown, at: points[0], timestamp: bogus))
        for point in points.dropFirst() {
            canvas.mouseDragged(with: harness.mouseEvent(.leftMouseDragged, at: point, timestamp: bogus))
        }
        canvas.mouseUp(with: harness.mouseEvent(.leftMouseUp, at: points.last!, timestamp: bogus))

        let report = canvas.latency.report()
        XCTAssertEqual(report.untrustedEventTimeCount, points.count)
        XCTAssertEqual(report.delivery.count, 0)
        XCTAssertEqual(report.processing.count, points.count)
        XCTAssertEqual(report.eventRate, 0)
        XCTAssertTrue(report.text.contains("时间戳不可信"))

        let stroke = try XCTUnwrap(canvas.drawing.strokes.first)
        // 笔画时间用到达时刻：创建时间接近现在，timeOffset 单调不减
        XCTAssertLessThan(abs(stroke.path.creationDate.timeIntervalSinceNow), 5)
        let offsets = stroke.path.map(\.timeOffset)
        XCTAssertEqual(offsets, offsets.sorted())
    }

    /// 单击画出一个点
    func testTapCreatesDot() {
        let harness = CanvasHarness()
        harness.drawMouseStroke([CGPoint(x: 100, y: 100)])
        XCTAssertEqual(harness.canvas.drawing.strokes.count, 1)
        XCTAssertEqual(harness.canvas.drawing.strokes.first?.path.count, 1)
        XCTAssertGreaterThan(harness.canvas.drawing.bounds.width, 0)
    }

    /// 数位板事件：读到压感和倾斜，压感换算成 PKStrokePoint 的 force 和 size
    func testTabletEventsCarryPressureAndTilt() throws {
        let harness = CanvasHarness(configuration: .init(smoothing: .off))
        let canvas = harness.canvas
        let reader = InkEventReader()

        let probe = harness.tabletEvent(
            .leftMouseDragged, at: CGPoint(x: 50, y: 50), pressure: 0.8, tilt: CGPoint(x: 0.5, y: -0.25))
        XCTAssertTrue(InkEventReader.isTabletEvent(probe))
        let sample = reader.sample(from: probe, at: .zero, time: probe.timestamp)
        XCTAssertEqual(sample.pressure ?? 0, 0.8, accuracy: 0.01)
        XCTAssertEqual(sample.tilt?.x ?? 0, 0.5, accuracy: 0.01)
        XCTAssertEqual(sample.tilt?.y ?? 0, -0.25, accuracy: 0.01)
        XCTAssertEqual(sample.pointer, .unknownTablet)  // 没收到接近事件

        let points = CanvasHarness.wavePoints(count: 30)
        let pressures = (0..<points.count).map { 0.1 + 0.8 * Double($0) / Double(points.count - 1) }
        canvas.mouseDown(with: harness.tabletEvent(.leftMouseDown, at: points[0], pressure: pressures[0]))
        for index in 1..<points.count {
            canvas.mouseDragged(
                with: harness.tabletEvent(.leftMouseDragged, at: points[index], pressure: pressures[index]))
        }
        // 抬笔事件压感为 0，不能让末端变细
        canvas.mouseUp(with: harness.tabletEvent(.leftMouseUp, at: points.last!, pressure: 0))

        let stroke = try XCTUnwrap(canvas.drawing.strokes.first)
        let first = stroke.path[0]
        let last = stroke.path[stroke.path.count - 1]
        XCTAssertEqual(first.force, 0.1 * InkStrokeConverter.maximumForce, accuracy: 0.05)
        XCTAssertEqual(last.force, 0.9 * InkStrokeConverter.maximumForce, accuracy: 0.05)
        XCTAssertGreaterThan(last.size.width, first.size.width * 1.5)
    }

    /// 接近事件：区分笔尖和橡皮擦端，记录设备 ID
    func testProximityIdentifiesPointer() throws {
        let harness = CanvasHarness()
        var reader = InkEventReader()
        let pen = try XCTUnwrap(harness.proximityEvent(pointerType: 1, entering: true))
        XCTAssertTrue(InkEventReader.isProximityEvent(pen))
        reader.noteProximity(pen)
        XCTAssertEqual(reader.proximity.pointer, .pen)
        XCTAssertTrue(reader.proximity.isInProximity)
        XCTAssertEqual(reader.proximity.deviceID, 7)

        let eraser = try XCTUnwrap(harness.proximityEvent(pointerType: 3, entering: true))
        reader.noteProximity(eraser)
        XCTAssertEqual(reader.proximity.pointer, .eraser)

        // 画布收到接近事件后，后续数位板点标成笔尖
        harness.canvas.tabletProximity(with: pen)
        harness.canvas.mouseDown(with: harness.tabletEvent(.leftMouseDown, at: CGPoint(x: 10, y: 10), pressure: 0.5))
        XCTAssertEqual(harness.canvas.status.lastSample?.pointer, .pen)
        harness.canvas.cancelActiveStroke()
    }

    /// 撤销 / 重做：恢复上一份 drawing，每次都通知变更；换文档后历史清空
    func testUndoRedo() {
        let harness = CanvasHarness()
        let canvas = harness.canvas
        harness.drawMouseStroke(CanvasHarness.wavePoints(count: 20))
        harness.drawMouseStroke(CanvasHarness.wavePoints(count: 20, origin: CGPoint(x: 20, y: 200)))
        XCTAssertEqual(canvas.drawing.strokes.count, 2)
        XCTAssertTrue(canvas.canUndo)

        canvas.undo(nil)
        XCTAssertEqual(canvas.drawing.strokes.count, 1)
        XCTAssertTrue(canvas.canRedo)
        canvas.undo(nil)
        XCTAssertTrue(canvas.drawing.strokes.isEmpty)
        canvas.redo(nil)
        canvas.redo(nil)
        XCTAssertEqual(canvas.drawing.strokes.count, 2)
        XCTAssertEqual(harness.changes.count, 6)
        XCTAssertEqual(harness.changes.last?.1, canvas.drawing)

        // 菜单项校验跟随撤销栈
        let undoItem = NSMenuItem(title: "撤销", action: #selector(InkCanvasView.undo(_:)), keyEquivalent: "z")
        XCTAssertTrue(canvas.validateMenuItem(undoItem))

        canvas.load(PKDrawing(), documentID: UUID(), canvasSize: CGSize(width: 800, height: 1100), paper: .blank)
        XCTAssertFalse(canvas.canUndo)
        XCTAssertFalse(canvas.validateMenuItem(undoItem))
    }

    /// 写到一半切换文档：这一笔存进原来的文档，不会串到新文档
    func testSwitchingDocumentsMidStrokeCommitsToOldDocument() {
        let harness = CanvasHarness()
        let canvas = harness.canvas
        let points = CanvasHarness.wavePoints(count: 15)
        canvas.mouseDown(with: harness.mouseEvent(.leftMouseDown, at: points[0]))
        for point in points.dropFirst() {
            canvas.mouseDragged(with: harness.mouseEvent(.leftMouseDragged, at: point))
        }
        let other = UUID()
        canvas.load(PKDrawing(), documentID: other, canvasSize: CGSize(width: 800, height: 1100), paper: .grid)

        XCTAssertEqual(harness.changes.count, 1)
        XCTAssertEqual(harness.changes.first?.0, harness.documentID)
        XCTAssertEqual(harness.changes.first?.1.strokes.count, 1)
        XCTAssertEqual(canvas.documentID, other)
        XCTAssertTrue(canvas.drawing.strokes.isEmpty)
        // 切换后的拖动事件不会画到新文档
        canvas.mouseDragged(with: harness.mouseEvent(.leftMouseDragged, at: CGPoint(x: 200, y: 200)))
        XCTAssertTrue(canvas.drawing.strokes.isEmpty)
    }

    /// 只读（废纸篓里的笔记）不接受书写；Esc 取消当前笔画
    func testReadOnlyAndCancel() throws {
        let harness = CanvasHarness()
        let canvas = harness.canvas
        canvas.isEditable = false
        harness.drawMouseStroke(CanvasHarness.wavePoints(count: 10))
        XCTAssertTrue(canvas.drawing.strokes.isEmpty)

        canvas.isEditable = true
        canvas.mouseDown(with: harness.mouseEvent(.leftMouseDown, at: CGPoint(x: 10, y: 10)))
        canvas.mouseDragged(with: harness.mouseEvent(.leftMouseDragged, at: CGPoint(x: 50, y: 50)))
        let escape = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: harness.window.windowNumber, context: nil, characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        canvas.keyDown(with: escape)
        XCTAssertFalse(canvas.isTracking)
        XCTAssertTrue(canvas.drawing.strokes.isEmpty)
        XCTAssertTrue(harness.changes.isEmpty)
    }

    /// 打开已有内容会整张渲染；深色模式下缓存位图和实时墨水都换成浅色，存进去的仍是黑色
    func testLoadingAndDarkMode() throws {
        let drawing = PKDrawing(strokes: [
            InkFixtures.stroke(InkFixtures.wave(withPressure: false), brush: InkBrush(width: 6))
        ])
        let harness = CanvasHarness(drawing: drawing)
        let canvas = harness.canvas
        // 不依赖系统外观：先固定成浅色
        canvas.appearance = NSAppearance(named: .aqua)
        canvas.viewDidChangeEffectiveAppearance()
        let light = try XCTUnwrap(AlphaBitmap(image: try XCTUnwrap(canvas.committedImage)).firstOpaquePixel)
        XCTAssertTrue(light.0 < 30 && light.1 < 30 && light.2 < 30, "\(light)")

        canvas.appearance = NSAppearance(named: .darkAqua)
        canvas.viewDidChangeEffectiveAppearance()
        let dark = try XCTUnwrap(AlphaBitmap(image: try XCTUnwrap(canvas.committedImage)).firstOpaquePixel)
        XCTAssertTrue(dark.0 > 225 && dark.1 > 225 && dark.2 > 225, "\(dark)")

        canvas.mouseDown(with: harness.mouseEvent(.leftMouseDown, at: CGPoint(x: 10, y: 10)))
        let liveColor = try XCTUnwrap(canvas.liveInkColor?.components)
        XCTAssertTrue(liveColor.prefix(3).allSatisfy { $0 > 0.9 }, "\(liveColor)")
        canvas.cancelActiveStroke()

        harness.drawMouseStroke(CanvasHarness.wavePoints(count: 5))
        let ink = try XCTUnwrap(canvas.drawing.strokes.last?.ink.color.usingColorSpace(.sRGB))
        XCTAssertLessThan(ink.redComponent + ink.greenComponent + ink.blueComponent, 0.01)
    }
}

/// 手写数据读写（InkLibrary）
@MainActor
final class InkLibraryTests: XCTestCase {
    /// 存储里没有这份数据时视为空白画布
    func testNotFoundIsEmptyDrawing() async throws {
        let library = InkLibrary(store: FakeInkStore())
        let drawing = try await library.load(UUID())
        XCTAssertTrue(drawing.strokes.isEmpty)
    }

    /// 保存后立即读取（还没写完）拿到的是新内容；写完后存储里也是新内容
    func testLoadSeesPendingSave() async throws {
        let store = FakeInkStore()
        await store.setSaveDelays([.milliseconds(150)])
        let library = InkLibrary(store: store)
        let id = UUID()
        let drawing = PKDrawing(strokes: [InkFixtures.stroke(InkFixtures.wave())])

        library.save(drawing, for: id)
        XCTAssertTrue(library.hasPendingSave(for: id))
        let loaded = try await library.load(id)
        XCTAssertEqual(loaded, drawing)
        let storedBefore = await store.drawings[id]
        XCTAssertNil(storedBefore)

        await library.flush()
        XCTAssertFalse(library.hasPendingSave(for: id))
        let storedAfter = await store.drawings[id]
        let stored = try XCTUnwrap(storedAfter)
        XCTAssertEqual(try InkDrawingCodec.decode(stored), drawing)
    }

    /// 连续保存按顺序执行：旧数据写得慢也不会覆盖新数据，排队中的旧保存直接跳过
    func testSavesAreOrderedAndCoalesced() async throws {
        let store = FakeInkStore()
        await store.setSaveDelays([.milliseconds(120)])
        let library = InkLibrary(store: store)
        let id = UUID()
        let one = PKDrawing(strokes: [InkFixtures.stroke(InkFixtures.wave())])
        let two = one.appending(
            PKDrawing(strokes: [InkFixtures.stroke(InkFixtures.wave(origin: CGPoint(x: 40, y: 300)))]))
        let three = two.appending(
            PKDrawing(strokes: [InkFixtures.stroke(InkFixtures.wave(origin: CGPoint(x: 40, y: 500)))]))

        library.save(one, for: id)
        try await Task.sleep(for: .milliseconds(30))  // 第一次保存已经开始写（慢）
        library.save(two, for: id)
        library.save(three, for: id)
        await library.flush()

        let storedData = await store.drawings[id]
        let stored = try XCTUnwrap(storedData)
        XCTAssertEqual(try InkDrawingCodec.decode(stored), three)
        // 第一次（已开始）和最后一次写入；中间排队的那次被跳过
        let saveCount = await store.saveLog.count
        XCTAssertEqual(saveCount, 2)
    }

    /// 数据损坏时报错，不当成空白画布，存储里的原数据保持不变
    func testMalformedDataIsReported() async {
        let store = FakeInkStore()
        let id = UUID()
        let garbage = Data("not a drawing".utf8)
        await store.put(garbage, for: id)
        let library = InkLibrary(store: store)
        do {
            _ = try await library.load(id)
            XCTFail("坏数据应该报错")
        } catch {
            XCTAssertTrue(error is InkDrawingError)
        }
        let stored = await store.drawings[id]
        XCTAssertEqual(stored, garbage)
    }

    /// 写入失败时数据留在内存里，界面能看到错误；之后保存成功清掉错误
    func testSaveFailureKeepsDataInMemory() async throws {
        let store = FakeInkStore()
        await store.setFailNextSave(true)
        let library = InkLibrary(store: store)
        let id = UUID()
        let drawing = PKDrawing(strokes: [InkFixtures.stroke(InkFixtures.wave())])

        library.save(drawing, for: id)
        await library.flush()
        XCTAssertNotNil(library.lastSaveError)
        XCTAssertTrue(library.hasPendingSave(for: id))
        let loaded = try await library.load(id)
        XCTAssertEqual(loaded, drawing)

        library.save(drawing, for: id)
        await library.flush()
        XCTAssertNil(library.lastSaveError)
        XCTAssertFalse(library.hasPendingSave(for: id))
    }
}
