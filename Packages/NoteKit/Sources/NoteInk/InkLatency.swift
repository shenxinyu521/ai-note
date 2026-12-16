import Foundation
import QuartzCore

/// 一个输入事件在书写管线里的几个时间点，全部是 `CACurrentMediaTime()` 时基（系统启动以来的秒数，
/// 和 `NSEvent.timestamp` 相同）。
///
/// 测量的分段：
/// 1. `eventTime` → `handlerStart`：事件产生（HID 驱动打的时间戳）到 App 的事件处理函数开始执行，
///    包括 WindowServer 转发和主线程排队。
/// 2. `handlerStart` → `committed`：平滑、预测、更新 `CAShapeLayer` 路径，再 `CATransaction.flush()`
///    把图层改动提交给 Core Animation。
/// 3. `committed` → `estimatedPresentation`：提交后，下一次 display link 回调给出的 `targetTimestamp`，
///    即“理想情况下这一帧上屏的时间”。WindowServer 合成可能再多一帧，所以这是下界估计，不是实测上屏。
///
/// 测不到的部分：笔尖/鼠标到 HID 时间戳之前的硬件延迟（数位板扫描、USB/蓝牙轮询、随航的无线传输），
/// 以及显示器本身的响应时间。真正的“笔尖到亮点”要用高速摄像机测，见报告手测清单。
public struct InkLatencyRecord: Sendable, Equatable {
    /// 事件时间戳。`nil` 表示时间戳不可信（见 `InkEventTiming`），不计入以事件为起点的分段
    public var eventTime: TimeInterval?
    public var handlerStart: TimeInterval
    public var committed: TimeInterval
    public var estimatedPresentation: TimeInterval?

    public init(
        eventTime: TimeInterval?, handlerStart: TimeInterval, committed: TimeInterval,
        estimatedPresentation: TimeInterval? = nil
    ) {
        self.eventTime = eventTime
        self.handlerStart = handlerStart
        self.committed = committed
        self.estimatedPresentation = estimatedPresentation
    }
}

/// 判断事件时间戳能不能用。
///
/// 真实的鼠标、数位板事件由 HID 驱动打时间戳，和 `CACurrentMediaTime()` 同一时基。但远程控制、自动化工具
/// 注入的事件可能带着别的时钟甚至固定值（实测电脑操控注入的事件，时间戳比处理时刻早约 5.7 小时）。
/// 这种时间戳既不能拿来算延迟，也不能拿来做平滑、预测和 `PKStrokePoint.timeOffset`。
public enum InkEventTiming {
    /// 事件最多比处理函数开始早这么久（秒）。主线程卡住 10 秒以上已经不是“延迟”，基本可以断定是另一个时钟
    public static let maximumDeliveryDelay: TimeInterval = 10
    /// 时间戳允许比处理开始略晚一点（秒），容忍时钟换算误差
    public static let clockTolerance: TimeInterval = 0.005

    public static func isPlausible(eventTime: TimeInterval, handlerStart: TimeInterval) -> Bool {
        let delay = handlerStart - eventTime
        return delay >= -clockTolerance && delay <= maximumDeliveryDelay
    }

    /// 采样用的时间：时间戳可信就用事件时间戳，否则退回到处理开始的时刻（事件到达 App 的时间）。
    public static func sampleTime(eventTime: TimeInterval, handlerStart: TimeInterval) -> TimeInterval {
        isPlausible(eventTime: eventTime, handlerStart: handlerStart) ? eventTime : handlerStart
    }
}

/// 一组耗时的分布（毫秒）。
public struct InkLatencySummary: Sendable, Equatable {
    public var count: Int
    public var p50: Double
    public var p95: Double
    public var p99: Double
    public var max: Double
    public var mean: Double

    public init(milliseconds values: [Double]) {
        let sorted = values.sorted()
        count = sorted.count
        guard !sorted.isEmpty else {
            p50 = 0
            p95 = 0
            p99 = 0
            max = 0
            mean = 0
            return
        }
        func percentile(_ q: Double) -> Double {
            let index = Int((Double(sorted.count - 1) * q).rounded())
            return sorted[Swift.min(Swift.max(index, 0), sorted.count - 1)]
        }
        p50 = percentile(0.5)
        p95 = percentile(0.95)
        p99 = percentile(0.99)
        max = sorted[sorted.count - 1]
        mean = sorted.reduce(0, +) / Double(sorted.count)
    }

    public var formatted: String {
        String(format: "p50 %.2f · p95 %.2f · p99 %.2f · max %.2f ms（n=%d）", p50, p95, p99, max, count)
    }
}

public struct InkLatencyReport: Sendable, Equatable {
    /// 事件时间戳 → 处理函数开始
    public var delivery: InkLatencySummary
    /// 处理函数开始 → 提交给 Core Animation
    public var processing: InkLatencySummary
    /// 事件时间戳 → 提交给 Core Animation
    public var eventToCommit: InkLatencySummary
    /// 事件时间戳 → 估计上屏（display link 的 targetTimestamp，下界）
    public var eventToEstimatedPresentation: InkLatencySummary
    /// 相邻事件间隔的中位数换算出的回报率（Hz），只用时间戳可信的事件
    public var eventRate: Double
    /// 时间戳不可信、没有计入“事件→”各项的事件数
    public var untrustedEventTimeCount: Int

    public var text: String {
        var lines = [
            "事件→处理：\(delivery.formatted)",
            "处理→提交：\(processing.formatted)",
            "事件→提交：\(eventToCommit.formatted)",
            "事件→估计上屏（下界）：\(eventToEstimatedPresentation.formatted)",
            "事件回报率：\(String(format: "%.0f", eventRate)) Hz",
        ]
        if untrustedEventTimeCount > 0 {
            lines.append("时间戳不可信的事件：\(untrustedEventTimeCount) 个（未计入“事件→”各项，常见于远程控制或自动化注入的事件）")
        }
        return lines.joined(separator: "\n")
    }
}

/// 收集书写延迟。只保留最近 `capacity` 个事件。
@MainActor
public final class InkLatencyRecorder {
    public let capacity: Int
    public private(set) var records: [InkLatencyRecord] = []
    private var firstAwaitingPresentation = 0

    public init(capacity: Int = 4000) {
        self.capacity = capacity
    }

    public var hasRecordsAwaitingPresentation: Bool {
        firstAwaitingPresentation < records.count
    }

    public func reset() {
        records.removeAll(keepingCapacity: true)
        firstAwaitingPresentation = 0
    }

    /// 记录一个事件。`eventTime` 不可信（见 `InkEventTiming`）时只计入“处理→提交”。
    public func record(eventTime: TimeInterval, handlerStart: TimeInterval, committed: TimeInterval) {
        let trusted = InkEventTiming.isPlausible(eventTime: eventTime, handlerStart: handlerStart)
        records.append(
            InkLatencyRecord(eventTime: trusted ? eventTime : nil, handlerStart: handlerStart, committed: committed))
        if records.count > capacity {
            let overflow = records.count - capacity
            records.removeFirst(overflow)
            firstAwaitingPresentation = max(firstAwaitingPresentation - overflow, 0)
        }
    }

    /// display link 回调：`now` 之前提交的事件，估计在 `targetTimestamp` 上屏。
    public func notePresentation(targetTimestamp: TimeInterval, now: TimeInterval) {
        while firstAwaitingPresentation < records.count, records[firstAwaitingPresentation].committed <= now {
            records[firstAwaitingPresentation].estimatedPresentation = targetTimestamp
            firstAwaitingPresentation += 1
        }
    }

    public func report() -> InkLatencyReport {
        let processing = records.map { ($0.committed - $0.handlerStart) * 1000 }
        var delivery: [Double] = []
        var toCommit: [Double] = []
        var toPresentation: [Double] = []
        for record in records {
            guard let eventTime = record.eventTime else { continue }
            delivery.append((record.handlerStart - eventTime) * 1000)
            toCommit.append((record.committed - eventTime) * 1000)
            if let presentation = record.estimatedPresentation {
                toPresentation.append((presentation - eventTime) * 1000)
            }
        }
        var intervals: [Double] = []
        for index in records.indices.dropFirst() {
            guard let current = records[index].eventTime, let previous = records[index - 1].eventTime else { continue }
            let interval = current - previous
            // 抬笔到下一笔之间的空档不算
            if interval > 0, interval < 0.1 { intervals.append(interval) }
        }
        intervals.sort()
        let medianInterval = intervals.isEmpty ? 0 : intervals[intervals.count / 2]
        return InkLatencyReport(
            delivery: InkLatencySummary(milliseconds: delivery),
            processing: InkLatencySummary(milliseconds: processing),
            eventToCommit: InkLatencySummary(milliseconds: toCommit),
            eventToEstimatedPresentation: InkLatencySummary(milliseconds: toPresentation),
            eventRate: medianInterval > 0 ? 1 / medianInterval : 0,
            untrustedEventTimeCount: records.count - delivery.count
        )
    }
}
