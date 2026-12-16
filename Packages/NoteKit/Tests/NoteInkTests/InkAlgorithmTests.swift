import CoreGraphics
import Foundation
import Testing

@testable import NoteInk

@Suite("平滑、预测与轮廓算法")
struct InkAlgorithmTests {
    /// 可复现的伪随机抖动
    private struct SeededNoise {
        var state: UInt64
        mutating func next() -> CGFloat {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return CGFloat(Double(state >> 11) / Double(1 << 53)) * 2 - 1
        }
    }

    @Test("1€ 平滑：慢速书写时把 ±1 点的抖动压到原来的一半以下")
    func smoothingReducesJitterAtLowSpeed() {
        var noise = SeededNoise(state: 42)
        var smoother = InkStrokeSmoother()
        var rawError: CGFloat = 0
        var smoothError: CGFloat = 0
        // 30 点/秒的慢速横线，120 Hz 采样，叠加 ±1 点的抖动
        for index in 0..<240 {
            let time = Double(index) / 120
            let truth = CGPoint(x: 100 + 30 * time, y: 200)
            let raw = CGPoint(x: truth.x + noise.next(), y: truth.y + noise.next())
            let smoothed = smoother.smooth(InkSample(location: raw, timestamp: time)).location
            if index >= 60 {
                rawError += abs(raw.y - truth.y)
                smoothError += abs(smoothed.y - truth.y)
            }
        }
        print(String(format: "[A-03] 慢速抖动：原始平均偏差 %.3f 点 → 平滑后 %.3f 点", rawError / 180, smoothError / 180))
        #expect(smoothError < rawError * 0.5)
    }

    @Test("1€ 平滑：快速书写时滞后不超过 5 点；抬笔时补齐到真实终点")
    func smoothingLagIsBoundedAtHighSpeed() {
        var smoother = InkStrokeSmoother()
        var last: InkSample?
        var raw: InkSample?
        var maxLag: CGFloat = 0
        // 800 点/秒的快速横线，120 Hz 采样
        for index in 0..<60 {
            let time = Double(index) / 120
            let sample = InkSample(location: CGPoint(x: 800 * time, y: 0), timestamp: time)
            raw = sample
            let smoothed = smoother.smooth(sample)
            last = smoothed
            if index > 10 { maxLag = max(maxLag, sample.location.x - smoothed.location.x) }
        }
        print(String(format: "[A-03] 快速书写（800 点/秒）平滑滞后最大 %.2f 点", maxLag))
        #expect(maxLag < 5)  // 约 5.5 毫秒的移动量，由运动预测（16 毫秒）补回来
        let end = smoother.finish(lastRaw: raw!, lastSmoothed: last)
        #expect(end?.location == raw?.location)

        // 关掉平滑时原样输出
        var off = InkStrokeSmoother(configuration: .off)
        let sample = InkSample(location: CGPoint(x: 3, y: 4), timestamp: 0)
        #expect(off.smooth(sample) == sample)
    }

    @Test("运动预测：匀速直线误差 < 0.5 点；圆周运动误差有上界；静止时不预测")
    func predictionAccuracy() {
        var predictor = InkMotionPredictor(horizon: 0.016, maxDistance: 40)
        for index in 0..<10 {
            let time = Double(index) / 120
            predictor.add(CGPoint(x: 100 + 600 * time, y: 50 + 300 * time), at: time)
        }
        let lastTime = 9.0 / 120
        let predicted = predictor.predict()
        let truth = CGPoint(x: 100 + 600 * (lastTime + 0.016), y: 50 + 300 * (lastTime + 0.016))
        #expect(predicted.count == 2)
        let linearError = hypot(predicted[1].x - truth.x, predicted[1].y - truth.y)
        #expect(linearError < 0.5)

        // 半径 50 点、每秒 2 圈（约 630 点/秒）的圆
        var circle = InkMotionPredictor(horizon: 0.016, maxDistance: 40)
        var maxCircleError: CGFloat = 0
        for index in 0..<120 {
            let time = Double(index) / 120
            let angle = 4 * Double.pi * time
            circle.add(CGPoint(x: 50 * cos(angle), y: 50 * sin(angle)), at: time)
            if index > 5, let end = circle.predict().last {
                let future = 4 * Double.pi * (time + 0.016)
                maxCircleError = max(maxCircleError, hypot(end.x - 50 * cos(future), end.y - 50 * sin(future)))
            }
        }
        print(String(format: "[A-03] 预测误差：匀速直线 %.3f 点；圆周（630 点/秒）最大 %.2f 点", linearError, maxCircleError))
        #expect(maxCircleError < 6)

        var still = InkMotionPredictor()
        for index in 0..<10 { still.add(CGPoint(x: 10, y: 10), at: Double(index) / 120) }
        #expect(still.predict().isEmpty)
    }

    @Test("预测距离有上限，急速移动也不会甩出长尾巴")
    func predictionIsClamped() {
        var predictor = InkMotionPredictor(horizon: 0.05, maxDistance: 24)
        for index in 0..<6 { predictor.add(CGPoint(x: Double(index) * 50, y: 0), at: Double(index) / 120) }
        let end = predictor.predict().last!
        #expect(abs(end.x - 250 - 24) < 0.01)
    }

    @Test("变宽轮廓：重叠的胶囊用 nonzero 填充没有空洞，宽度随压感变化")
    func outlineHasNoHolesAndFollowsWidth() {
        // 来回折返的笔画，自己和自己大量重叠
        let controls = (0..<40).map { index -> InkControlPoint in
            let x: CGFloat = index % 2 == 0 ? 20 : 180
            return InkControlPoint(location: CGPoint(x: x, y: 20 + CGFloat(index) * 2), width: 6)
        }
        let size = CGSize(width: 200, height: 120)
        let bitmap = AlphaBitmap(filling: InkOutline.path(for: controls), size: size, scale: 1)
        // 中间一列从上到下（笔画覆盖的范围内）不能有透明的洞
        let column = 100
        let rows = (0..<bitmap.height).filter { bitmap.alpha(x: column, y: $0) > 127 }
        let first = rows.first!
        let last = rows.last!
        #expect(rows.count == last - first + 1, "折返笔画中间出现空洞")

        // 一条横线，宽度从 2 渐变到 12
        let ramp = (0...10).map {
            InkControlPoint(location: CGPoint(x: 20 + CGFloat($0) * 16, y: 60), width: 2 + CGFloat($0))
        }
        let rampBitmap = AlphaBitmap(filling: InkOutline.path(for: ramp), size: size, scale: 4)
        let thin = rampBitmap.columnCoverage(x: 40 * 4) / 4
        let thick = rampBitmap.columnCoverage(x: 160 * 4) / 4
        #expect(thin < thick)
        #expect(abs(thick - Double(InkSpline.point(at: 8.75, in: ramp).width)) < 0.6)

        // 单点：一个圆点
        let dot = AlphaBitmap(
            filling: InkOutline.path(for: [InkControlPoint(location: CGPoint(x: 50, y: 50), width: 10)]), size: size,
            scale: 1)
        #expect(dot.alpha(x: 50, y: 50) > 250)
        #expect(dot.alpha(x: 50, y: 60) == 0)
    }

    @Test("延迟统计：分位数和回报率计算正确")
    @MainActor
    func latencySummary() {
        let summary = InkLatencySummary(milliseconds: (1...100).map(Double.init))
        #expect(summary.p50 == 51 || summary.p50 == 50)
        #expect(summary.p95 >= 95 && summary.p95 <= 96)
        #expect(summary.max == 100)

        let recorder = InkLatencyRecorder(capacity: 3)
        for index in 0..<5 {
            let t = Double(index) / 240
            recorder.record(eventTime: t, handlerStart: t + 0.002, committed: t + 0.003)
        }
        #expect(recorder.records.count == 3)
        recorder.notePresentation(targetTimestamp: 1, now: 0.5)
        let report = recorder.report()
        #expect(abs(report.delivery.p50 - 2) < 0.01)
        #expect(abs(report.processing.p50 - 1) < 0.01)
        #expect(abs(report.eventRate - 240) < 1)
        #expect(report.eventToEstimatedPresentation.count == 3)
        #expect(!recorder.hasRecordsAwaitingPresentation)
        #expect(report.untrustedEventTimeCount == 0)
    }

    @Test("延迟统计：时间戳不可信的事件只计入“处理→提交”")
    @MainActor
    func latencyIgnoresUntrustedEventTimes() {
        #expect(InkEventTiming.isPlausible(eventTime: 100, handlerStart: 100.004))
        #expect(InkEventTiming.isPlausible(eventTime: 100.001, handlerStart: 100))  // 时钟误差
        #expect(!InkEventTiming.isPlausible(eventTime: 100.5, handlerStart: 100))  // 比处理时刻还晚
        #expect(!InkEventTiming.isPlausible(eventTime: 100, handlerStart: 20_100))  // 另一个时钟
        #expect(InkEventTiming.sampleTime(eventTime: 100, handlerStart: 20_100) == 20_100)
        #expect(InkEventTiming.sampleTime(eventTime: 100, handlerStart: 100.004) == 100)

        let recorder = InkLatencyRecorder()
        for index in 0..<4 {
            let t = 1000 + Double(index) / 120
            recorder.record(eventTime: t, handlerStart: t + 0.001, committed: t + 0.002)
            recorder.record(eventTime: 1, handlerStart: t + 0.0011, committed: t + 0.0031)
        }
        let report = recorder.report()
        #expect(report.untrustedEventTimeCount == 4)
        #expect(report.delivery.count == 4)
        #expect(abs(report.delivery.max - 1) < 0.01)
        #expect(report.processing.count == 8)
        #expect(abs(report.processing.max - 2) < 0.01)
        // 回报率只用相邻的可信事件；这里可信事件之间都隔着不可信的，算不出来
        #expect(report.eventRate == 0)
    }
}
