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
    public var eventTime: TimeInterval
    public var handlerStart: TimeInterval
    public var committed: TimeInterval
    public var estimatedPresentation: TimeInterval?

    public init(
        eventTime: TimeInterval, handlerStart: TimeInterval, committed: TimeInterval,
        estimatedPresentation: TimeInterval? = nil
    ) {
        self.eventTime = eventTime
        self.handlerStart = handlerStart
        self.committed = committed
        self.estimatedPresentation = estimatedPresentation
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
    /// 相邻事件间隔的中位数换算出的回报率（Hz）
    public var eventRate: Double

    public var text: String {
        """
        事件→处理：\(delivery.formatted)
        处理→提交：\(processing.formatted)
        事件→提交：\(eventToCommit.formatted)
        事件→估计上屏（下界）：\(eventToEstimatedPresentation.formatted)
        事件回报率：\(String(format: "%.0f", eventRate)) Hz
        """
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

    public func record(eventTime: TimeInterval, handlerStart: TimeInterval, committed: TimeInterval) {
        records.append(InkLatencyRecord(eventTime: eventTime, handlerStart: handlerStart, committed: committed))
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
        let delivery = records.map { ($0.handlerStart - $0.eventTime) * 1000 }
        let processing = records.map { ($0.committed - $0.handlerStart) * 1000 }
        let toCommit = records.map { ($0.committed - $0.eventTime) * 1000 }
        let toPresentation = records.compactMap { record in
            record.estimatedPresentation.map { ($0 - record.eventTime) * 1000 }
        }
        var intervals: [Double] = []
        for index in records.indices.dropFirst() {
            let interval = records[index].eventTime - records[index - 1].eventTime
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
            eventRate: medianInterval > 0 ? 1 / medianInterval : 0
        )
    }
}
