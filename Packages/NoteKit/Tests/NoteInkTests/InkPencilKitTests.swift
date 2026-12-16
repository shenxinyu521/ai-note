import AppKit
import Foundation
import NoteCore
import PencilKit
import XCTest

@testable import NoteInk

// 注意：凡是创建带笔画的 PKDrawing 的测试都用 XCTest 写，不用 Swift Testing。
// PKDrawing 内部是 CRDT，追加笔画时 PencilKit 会把副本状态写进宿主进程的 CFPreferences，
// 需要宿主进程有 Bundle ID。`swift test` 跑 XCTest 用的 xctest 工具有（com.apple.dt.xctest.tool），
// 跑 Swift Testing 用的 swiftpm-testing-helper 没有，会在 `PKDrawing(strokes:)` 里崩溃（SIGTRAP）。
// App 本身有 Bundle ID，不受影响。

/// 问题 ①：macOS 上 PKDrawing / PKStroke / PKStrokePoint 的创建、序列化和渲染是否完整可用。
@MainActor
final class InkPencilKitTests: XCTestCase {
    /// PKDrawing 序列化往返无损：笔画数、每个点的全部属性、墨水、时间都不变
    func testDrawingRoundTripIsLossless() throws {
        let original = PKDrawing(strokes: [
            InkFixtures.stroke(InkFixtures.wave()),
            InkFixtures.stroke(InkFixtures.wave(origin: CGPoint(x: 40, y: 400), withPressure: false)),
        ])
        let data = InkDrawingCodec.encode(original)
        let decoded = try InkDrawingCodec.decode(data)

        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.strokes.count, 2)
        for (a, b) in zip(original.strokes, decoded.strokes) {
            XCTAssertEqual(a.ink.inkType, b.ink.inkType)
            XCTAssertEqual(a.path.count, b.path.count)
            XCTAssertEqual(a.path.creationDate, b.path.creationDate)
            XCTAssertEqual(a.transform, b.transform)
            XCTAssertEqual(a.randomSeed, b.randomSeed)
            for index in 0..<a.path.count {
                let p = a.path[index]
                let q = b.path[index]
                XCTAssertEqual(p.location, q.location)
                XCTAssertEqual(p.timeOffset, q.timeOffset)
                XCTAssertEqual(p.size, q.size)
                XCTAssertEqual(p.force, q.force)
                XCTAssertEqual(p.azimuth, q.azimuth)
                XCTAssertEqual(p.altitude, q.altitude)
                XCTAssertEqual(p.opacity, q.opacity)
            }
        }
        // 再存一次、再读一次仍然相等
        XCTAssertEqual(try InkDrawingCodec.decode(InkDrawingCodec.encode(decoded)), original)
    }

    /// PKStrokePoint 创建时就按 Float32 压缩存储，序列化不再引入误差
    func testStrokePointPrecision() {
        let point = PKStrokePoint(
            location: CGPoint(x: 123.456_789_012, y: 0.1), timeOffset: 0.123_456_789,
            size: CGSize(width: 3.3, height: 3.3), opacity: 1, force: 1.234_567, azimuth: 0.3, altitude: 1.2)
        XCTAssertEqual(Double(point.location.x), Double(Float(123.456_789_012)))
        XCTAssertEqual(point.timeOffset, 0.123_456_789, accuracy: 1e-6)
        XCTAssertEqual(point.azimuth, 0.3, accuracy: 1e-3)
        XCTAssertEqual(point.altitude, 1.2, accuracy: 1e-3)
    }

    /// 同一份 drawing 序列化是确定的；往返后语义相等但字节会变，不能用字节比较判断是否改动
    func testSerializationDeterminism() throws {
        let drawing = PKDrawing(strokes: [InkFixtures.stroke(InkFixtures.wave())])
        let first = drawing.dataRepresentation()
        XCTAssertEqual(first, drawing.dataRepresentation())
        let decoded = try PKDrawing(data: first)
        XCTAssertEqual(decoded, drawing)
        let second = decoded.dataRepresentation()
        XCTAssertEqual(second, decoded.dataRepresentation())
        XCTAssertNotEqual(second, first)
        print("[A-03] 往返前后 dataRepresentation：\(first.count) 字节 → \(second.count) 字节，内容不同但 PKDrawing 相等")
    }

    /// 空白画布和坏数据：空 drawing 能往返；坏数据明确报错而不是返回空白画布
    func testEmptyAndMalformedData() throws {
        let empty = PKDrawing()
        XCTAssertTrue(try InkDrawingCodec.decode(empty.dataRepresentation()).strokes.isEmpty)
        XCTAssertThrowsError(try InkDrawingCodec.decode(Data([1, 2, 3]))) { error in
            XCTAssertTrue(error is InkDrawingError)
        }
        XCTAssertThrowsError(try InkDrawingCodec.decode(Data()))
    }

    /// 采样点转 PKStroke：时间偏移、压感→force、倾斜→方位角/高度角、宽度→size 都按约定换算
    func testSampleToStrokeConversion() throws {
        let samples = InkFixtures.wave(count: 10)
        let brush = InkBrush(width: 4)
        let stroke = InkFixtures.stroke(samples, brush: brush)

        XCTAssertEqual(stroke.ink.inkType, .pen)
        XCTAssertEqual(stroke.path.count, samples.count)
        XCTAssertEqual(stroke.requiredContentVersion, .version1)  // pen 墨水，iPadOS 14 起都能读
        for (index, sample) in samples.enumerated() {
            let point = stroke.path[index]
            XCTAssertEqual(point.location.x, sample.location.x, accuracy: 1e-3)
            XCTAssertEqual(point.timeOffset, sample.timestamp - samples[0].timestamp, accuracy: 1e-4)
            XCTAssertEqual(point.force, CGFloat(sample.pressure ?? 0) * InkStrokeConverter.maximumForce, accuracy: 1e-3)
            let expectedSize = PencilKitInkMetrics.pointSize(
                forRenderedWidth: brush.renderedWidth(pressure: sample.pressure))
            XCTAssertEqual(point.size.width, expectedSize, accuracy: 1e-3)
            XCTAssertEqual(point.altitude, CGFloat(sample.altitude), accuracy: 1e-3)
            // PencilKit 把方位角存成 (−π, π]（头文件写的是 0...2π），按角度比较
            let difference = remainder(Double(point.azimuth) - sample.azimuth, 2 * .pi)
            XCTAssertEqual(difference, 0, accuracy: 1e-3)
        }
        // 倾斜 (0.3, -0.4)：模长 0.5 → 高度角 90° - 30° = 60°
        XCTAssertEqual(samples[0].altitude, .pi / 3, accuracy: 1e-9)

        // 鼠标（无压感）：force 记为 1，高度角为垂直，宽度等于笔刷宽度
        let mouseStroke = InkFixtures.stroke(InkFixtures.wave(count: 5, withPressure: false), brush: brush)
        XCTAssertEqual(mouseStroke.path[0].force, 1)
        XCTAssertEqual(mouseStroke.path[0].altitude, .pi / 2, accuracy: 1e-3)
        XCTAssertEqual(
            mouseStroke.path[0].size.width, PencilKitInkMetrics.pointSize(forRenderedWidth: 4), accuracy: 1e-3)

        XCTAssertNil(InkStrokeConverter.makeStroke(from: [], brush: brush, creationDate: .now))
        // 存储的笔画能还原成同样宽度的控制点
        let restored = InkStrokeConverter.controlPoints(of: stroke)
        let expected = InkStrokeConverter.controlPoints(for: samples, brush: brush)
        for (a, b) in zip(restored, expected) {
            XCTAssertEqual(a.width, b.width, accuracy: 1e-3)
        }
    }

    /// 宽度标定：pen / monoline 渲染线宽 = 2 × size − 4，force 不影响线宽
    func testPenWidthCalibration() {
        func measuredWidth(size: CGFloat, force: CGFloat = 1, ink: PKInk.InkType = .pen) -> Double {
            let points = (0..<60).map { index in
                PKStrokePoint(
                    location: CGPoint(x: 10 + CGFloat(index) * 5, y: 50), timeOffset: Double(index) * 0.004,
                    size: CGSize(width: size, height: size), opacity: 1, force: force, azimuth: 0, altitude: .pi / 2)
            }
            let stroke = PKStroke(
                ink: PKInk(ink, color: .black), path: PKStrokePath(controlPoints: points, creationDate: .now))
            let scale: CGFloat = 4
            let image = PKDrawing(strokes: [stroke]).image(
                from: CGRect(x: 0, y: 0, width: 320, height: 100), scale: scale)
            guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return -1 }
            return AlphaBitmap(image: cgImage).columnCoverage(x: cgImage.width / 2) / Double(scale)
        }
        var table: [String] = []
        for size in [3, 4, 5, 6, 8, 10, 12, 16, 20] as [CGFloat] {
            let measured = measuredWidth(size: size)
            let predicted = Double(PencilKitInkMetrics.renderedWidth(forPointSize: size))
            table.append(String(format: "%.0f→%.2f", size, measured))
            XCTAssertEqual(measured, predicted, accuracy: 0.3, "size \(size)")
        }
        XCTAssertEqual(measuredWidth(size: 8, ink: .monoline), 12, accuracy: 0.3)
        let widths = [0, 0.5, 1, 4].map { measuredWidth(size: 6, force: $0) }
        XCTAssertTrue(widths.allSatisfy { abs($0 - widths[0]) < 0.01 }, "force 影响了线宽：\(widths)")
        XCTAssertLessThan(measuredWidth(size: 2), 0.2)
        print("[A-03] 宽度标定 size→实测线宽（pt）：" + table.joined(separator: "，"))
    }

    /// 实时预览用的 B 样条与 PKStrokePath 的插值曲线一致（误差 < 0.01 点）
    func testSplineMatchesPencilKit() {
        var generator = SystemRandomNumberGenerator()
        var worst: CGFloat = 0
        for _ in 0..<20 {
            let count = Int.random(in: 2...40, using: &generator)
            let widths = (0..<count).map { _ in CGFloat.random(in: 1...10, using: &generator) }
            let points = (0..<count).map { index in
                PKStrokePoint(
                    location: CGPoint(
                        x: CGFloat.random(in: 0...800, using: &generator),
                        y: CGFloat.random(in: 0...1100, using: &generator)),
                    timeOffset: 0,
                    size: CGSize(width: PencilKitInkMetrics.pointSize(forRenderedWidth: widths[index]), height: 1),
                    opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
            }
            // 用 PencilKit 量化后的位置作参照，排除 Float32 舍入
            let path = PKStrokePath(controlPoints: points, creationDate: .now)
            let controls = (0..<path.count).map { InkControlPoint(location: path[$0].location, width: widths[$0]) }
            for step in 0...(count - 1) * 8 {
                let t = CGFloat(step) / 8
                let ours = InkSpline.point(at: t, in: controls).location
                let theirs = path.interpolatedLocation(at: t)
                worst = max(worst, hypot(ours.x - theirs.x, ours.y - theirs.y))
            }
        }
        print(String(format: "[A-03] B 样条 vs PKStrokePath.interpolatedLocation 最大误差 %.5f 点", worst))
        XCTAssertLessThan(worst, 0.01)
    }

    /// 实时预览轮廓与 PencilKit 渲染结果重合（抬笔切换时不跳），交并比 > 0.9
    func testLivePreviewMatchesPencilKitRendering() throws {
        let canvas = CGSize(width: 400, height: 240)
        let scale: CGFloat = 2
        for (label, withPressure) in [("数位板（压感 0.2→0.9）", true), ("鼠标（定宽）", false)] {
            let samples = InkFixtures.wave(count: 120, withPressure: withPressure)
            let brush = InkBrush(width: 4)
            let stroke = InkFixtures.stroke(samples, brush: brush)
            let image = PKDrawing(strokes: [stroke]).image(from: CGRect(origin: .zero, size: canvas), scale: scale)
            let pencilKit = AlphaBitmap(
                image: try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil)))
            let controls = InkStrokeConverter.controlPoints(for: samples, brush: brush)
            let ours = AlphaBitmap(filling: InkOutline.path(for: controls), size: canvas, scale: scale)
            let iou = ours.intersectionOverUnion(with: pencilKit)
            print(String(format: "[A-03] 实时预览 vs PencilKit 渲染 交并比 %.3f（%@）", iou, label))
            XCTAssertGreaterThan(iou, 0.9, label)
        }
    }

    /// PKDrawing 坐标 y 向下（和 iPad 一致）：y 小的笔画在图片上方
    func testDrawingCoordinatesAreTopLeft() throws {
        let samples = (0..<20).map {
            InkSample(location: CGPoint(x: 10 + CGFloat($0) * 5, y: 10), timestamp: Double($0) * 0.01)
        }
        let image = PKDrawing(strokes: [InkFixtures.stroke(samples)])
            .image(from: CGRect(x: 0, y: 0, width: 120, height: 100), scale: 1)
        let bitmap = AlphaBitmap(image: try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        let inkRows = (0..<bitmap.height).filter { bitmap.alpha(x: 50, y: $0) > 127 }
        XCTAssertFalse(inkRows.isEmpty)
        XCTAssertTrue(inkRows.allSatisfy { $0 < 20 }, "墨迹所在行：\(inkRows)")
    }

    /// 深色外观下 PencilKit 自动把黑色墨水渲染成白色；invertColor 给出同样的换算
    func testDarkAppearanceRendering() throws {
        let drawing = PKDrawing(strokes: [InkFixtures.stroke(InkFixtures.wave())])
        let rect = CGRect(x: 0, y: 0, width: 400, height: 240)
        func firstOpaque(_ name: NSAppearance.Name) throws -> (UInt8, UInt8, UInt8, UInt8) {
            var cgImage: CGImage?
            NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
                cgImage = drawing.image(from: rect, scale: 1).cgImage(forProposedRect: nil, context: nil, hints: nil)
            }
            return try XCTUnwrap(AlphaBitmap(image: try XCTUnwrap(cgImage)).firstOpaquePixel)
        }
        let light = try firstOpaque(.aqua)
        let dark = try firstOpaque(.darkAqua)
        XCTAssertTrue(light.0 < 10 && light.1 < 10 && light.2 < 10, "\(light)")
        XCTAssertTrue(dark.0 > 245 && dark.1 > 245 && dark.2 > 245, "\(dark)")

        let inverted = try XCTUnwrap(InkColor.black.darkAppearanceCGColor.components)
        XCTAssertTrue(inverted.prefix(3).allSatisfy { $0 > 0.99 })
    }

    /// PKDrawing 可以在后台线程序列化、反序列化和渲染
    func testBackgroundThreadUsage() async throws {
        let drawing = InkFixtures.drawing(strokeCount: 50)
        let result = await Task.detached(priority: .utility) { () -> (Int, Int, Bool) in
            let data = drawing.dataRepresentation()
            let decoded = try? PKDrawing(data: data)
            let image = drawing.image(from: CGRect(x: 0, y: 0, width: 800, height: 1100), scale: 1)
            return (data.count, decoded?.strokes.count ?? -1, image.size.width == 800)
        }.value
        XCTAssertGreaterThan(result.0, 0)
        XCTAssertEqual(result.1, 50)
        XCTAssertTrue(result.2)
    }
}
