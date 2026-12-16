import AppKit
import Foundation
import PencilKit
import QuartzCore
import XCTest

@testable import NoteInk

/// 问题 ③ 的 App 内部分：处理函数开始 → 提交给 Core Animation 的耗时，以及抬笔、整张重画、序列化的耗时。
///
/// 这里用合成事件直接调用处理函数，测不到 WindowServer 转发和上屏，那两段在 App 里实测（见报告）。
/// 断言的阈值比实测宽松很多倍，只用来拦住数量级的退化；具体数字看测试输出里的 [A-03] 行。
@MainActor
final class InkPerformanceTests: XCTestCase {
    /// 每个拖动事件：平滑 + 预测 + 更新图层 + CATransaction.flush，p99 < 4 毫秒
    func testPerEventProcessing() {
        let harness = CanvasHarness()
        // 预热：第一次创建图层、加载 PencilKit
        harness.drawMouseStroke(CanvasHarness.wavePoints(count: 30))
        harness.canvas.latency.reset()

        for row in 0..<10 {
            harness.drawMouseStroke(
                CanvasHarness.wavePoints(count: 100, origin: CGPoint(x: 20, y: 40 + CGFloat(row) * 48)))
        }
        let report = harness.canvas.latency.report()
        print("[A-03] 每事件 处理→提交（1000 个事件，10 笔）：\(report.processing.formatted)")
        print("[A-03] 合成事件 事件→处理（同步调用，接近 0 说明时基一致）：\(report.delivery.formatted)")
        XCTAssertEqual(report.processing.count, 1000)
        XCTAssertLessThan(report.processing.p99, 4)
        XCTAssertLessThan(report.delivery.max, 50)
    }

    /// 长笔画（3000 个点）每事件耗时不随长度增长：分块只重建最后一两块
    func testLongStrokeStaysConstant() {
        let harness = CanvasHarness()
        let canvas = harness.canvas
        harness.drawMouseStroke(CanvasHarness.wavePoints(count: 30))
        canvas.latency.reset()

        // 来回折返的长笔画，覆盖整个画布
        let points = (0..<3000).map { index -> CGPoint in
            let row = index / 150
            let t = CGFloat(index % 150) / 149
            let x = row % 2 == 0 ? 20 + t * 360 : 380 - t * 360
            return CGPoint(x: x, y: 20 + CGFloat(row) * 25 + sin(t * .pi * 8) * 6)
        }
        harness.drawMouseStroke(points)
        let records = canvas.latency.records
        let early = InkLatencySummary(milliseconds: records[50..<550].map { ($0.committed - $0.handlerStart) * 1000 })
        let late = InkLatencySummary(
            milliseconds: records[(records.count - 500)...].map { ($0.committed - $0.handlerStart) * 1000 })
        print("[A-03] 长笔画 前 500 个事件：\(early.formatted)")
        print("[A-03] 长笔画 后 500 个事件：\(late.formatted)")
        print(
            String(
                format: "[A-03] 长笔画 抬笔合并 %.2f ms（%d 个点）", canvas.status.lastCommitMilliseconds,
                canvas.status.lastStrokePointCount))
        XCTAssertLessThan(late.p95, max(early.p95 * 3, 2))
    }

    /// 已有 500 笔时：抬笔合并 < 30 毫秒，撤销整张重画 < 100 毫秒
    func testCommitAndFullRenderWithLargeDrawing() {
        let drawing = InkFixtures.drawing(strokeCount: 500)
        let harness = CanvasHarness(drawing: drawing)
        let canvas = harness.canvas
        print(
            String(
                format: "[A-03] 打开 500 笔整张渲染（显示比例 %.2f × 2x 屏）：%.2f ms", canvas.displayScale,
                canvas.status.lastFullRenderMilliseconds))

        var commits: [Double] = []
        for row in 0..<10 {
            harness.drawMouseStroke(
                CanvasHarness.wavePoints(count: 80, origin: CGPoint(x: 20, y: 30 + CGFloat(row) * 50)))
            commits.append(canvas.status.lastCommitMilliseconds)
        }
        let commit = InkLatencySummary(milliseconds: commits)
        print("[A-03] 500 笔基础上抬笔合并（80 点一笔，10 次）：\(commit.formatted)")

        var renders: [Double] = []
        for _ in 0..<5 {
            canvas.undo(nil)
            renders.append(canvas.status.lastFullRenderMilliseconds)
        }
        let render = InkLatencySummary(milliseconds: renders)
        print("[A-03] 500 笔撤销后整张重画（5 次）：\(render.formatted)")
        XCTAssertEqual(canvas.drawing.strokes.count, 505)
        XCTAssertLessThan(commit.p50, 30)
        XCTAssertLessThan(render.p50, 100)
    }

    /// 抬笔合并的耗时拆分：追加进 PKDrawing / PencilKit 渲染这一笔 / 叠进位图并生成 CGImage
    func testCommitBreakdown() {
        let base = InkFixtures.drawing(strokeCount: 500)
        let stroke = InkFixtures.stroke(InkFixtures.wave(count: 80))
        let canvasSize = CGSize(width: 800, height: 1100)
        let clock = ContinuousClock()
        let cache = InkRenderCache()
        _ = cache.configure(canvasSize: canvasSize, pixelScale: 2, isDark: false)
        cache.renderAll(base)

        var appendTimes: [Double] = []
        var renderTimes: [Double] = []
        var cacheTimes: [Double] = []
        for _ in 0..<10 {
            var start = clock.now
            var drawing = base
            drawing.strokes.append(stroke)
            appendTimes.append((clock.now - start).milliseconds)
            XCTAssertEqual(drawing.strokes.count, 501)

            start = clock.now
            let image = PKDrawing(strokes: [stroke]).image(from: stroke.renderBounds, scale: 2)
            XCTAssertNotNil(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            renderTimes.append((clock.now - start).milliseconds)

            start = clock.now
            cache.append(stroke)
            cacheTimes.append((clock.now - start).milliseconds)
        }
        print(
            "[A-03] 抬笔拆分（已有 500 笔，800×1100 点 @2x）追加进 PKDrawing：\(InkLatencySummary(milliseconds: appendTimes).formatted)"
        )
        print("[A-03] 抬笔拆分 PencilKit 渲染这一笔：\(InkLatencySummary(milliseconds: renderTimes).formatted)")
        print("[A-03] 抬笔拆分 渲染+叠进位图+makeImage：\(InkLatencySummary(milliseconds: cacheTimes).formatted)")
    }

    /// 500 笔 × 60 点：序列化、反序列化的耗时和体积
    func testSerializationCost() throws {
        let drawing = InkFixtures.drawing(strokeCount: 500)
        let clock = ContinuousClock()
        _ = drawing.dataRepresentation()  // 预热

        var encodeTimes: [Double] = []
        var data = Data()
        for _ in 0..<5 {
            let start = clock.now
            data = drawing.dataRepresentation()
            encodeTimes.append((clock.now - start).milliseconds)
        }
        var decodeTimes: [Double] = []
        for _ in 0..<5 {
            let start = clock.now
            let decoded = try PKDrawing(data: data)
            XCTAssertEqual(decoded.strokes.count, 500)
            decodeTimes.append((clock.now - start).milliseconds)
        }
        let encode = InkLatencySummary(milliseconds: encodeTimes)
        let decode = InkLatencySummary(milliseconds: decodeTimes)
        print(
            "[A-03] 500 笔×60 点 序列化：\(encode.formatted)，体积 \(data.count / 1024) KB（每点约 \(data.count / 30_000) 字节）"
        )
        print("[A-03] 500 笔×60 点 反序列化（含读出 strokes）：\(decode.formatted)")
        XCTAssertLessThan(encode.p50, 200)
        XCTAssertLessThan(decode.p50, 200)
    }
}
