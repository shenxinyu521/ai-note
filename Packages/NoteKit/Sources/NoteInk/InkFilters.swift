import CoreGraphics
import Foundation

// MARK: - 平滑

/// 1€ 滤波器（Casiez 等，CHI 2012）：慢速时截止频率低、去抖；快速时截止频率随速度升高、减少拖尾。
/// 二维版本用速度的模长统一决定截止频率，x、y 两个分量同步平滑，不会把斜线拉歪。
public struct OneEuroPointFilter: Sendable {
    public var minCutoff: Double
    public var beta: Double
    public var derivativeCutoff: Double

    private var previous: CGPoint?
    private var previousTime: TimeInterval?
    private var previousSpeed: Double = 0

    public init(minCutoff: Double, beta: Double, derivativeCutoff: Double = 1) {
        self.minCutoff = minCutoff
        self.beta = beta
        self.derivativeCutoff = derivativeCutoff
    }

    public mutating func reset() {
        previous = nil
        previousTime = nil
        previousSpeed = 0
    }

    public mutating func filter(_ point: CGPoint, at time: TimeInterval) -> CGPoint {
        guard let previous, let previousTime else {
            self.previous = point
            self.previousTime = time
            return point
        }
        // 同一时间戳的事件（合成事件、数位板高频回报）按 1 毫秒算，避免除零和过度平滑
        let dt = max(time - previousTime, 0.001)
        let speed = hypot(point.x - previous.x, point.y - previous.y) / dt
        let speedAlpha = Self.alpha(cutoff: derivativeCutoff, dt: dt)
        let smoothedSpeed = speedAlpha * speed + (1 - speedAlpha) * previousSpeed
        let cutoff = minCutoff + beta * smoothedSpeed
        let a = Self.alpha(cutoff: cutoff, dt: dt)
        let result = CGPoint(
            x: a * point.x + (1 - a) * previous.x,
            y: a * point.y + (1 - a) * previous.y
        )
        self.previous = result
        self.previousTime = time
        self.previousSpeed = smoothedSpeed
        return result
    }

    static func alpha(cutoff: Double, dt: Double) -> Double {
        let tau = 1 / (2 * Double.pi * cutoff)
        return 1 / (1 + tau / dt)
    }
}

/// 一维 1€ 滤波器，用来平滑压感。
public struct OneEuroScalarFilter: Sendable {
    public var minCutoff: Double
    public var beta: Double
    public var derivativeCutoff: Double

    private var previous: Double?
    private var previousTime: TimeInterval?
    private var previousDerivative: Double = 0

    public init(minCutoff: Double, beta: Double, derivativeCutoff: Double = 1) {
        self.minCutoff = minCutoff
        self.beta = beta
        self.derivativeCutoff = derivativeCutoff
    }

    public mutating func reset() {
        previous = nil
        previousTime = nil
        previousDerivative = 0
    }

    public mutating func filter(_ value: Double, at time: TimeInterval) -> Double {
        guard let previous, let previousTime else {
            self.previous = value
            self.previousTime = time
            return value
        }
        let dt = max(time - previousTime, 0.001)
        let derivative = (value - previous) / dt
        let derivativeAlpha = OneEuroPointFilter.alpha(cutoff: derivativeCutoff, dt: dt)
        let smoothedDerivative = derivativeAlpha * derivative + (1 - derivativeAlpha) * previousDerivative
        let cutoff = minCutoff + beta * abs(smoothedDerivative)
        let a = OneEuroPointFilter.alpha(cutoff: cutoff, dt: dt)
        let result = a * value + (1 - a) * previous
        self.previous = result
        self.previousTime = time
        self.previousDerivative = smoothedDerivative
        return result
    }
}

/// 平滑参数。默认值按“点/秒”的速度单位调过：手写常见速度 50～1000 点/秒时，
/// 截止频率约 6～45 Hz，滞后 1～3 点；静止或极慢时把 1 点以内的抖动压掉。
public struct InkSmoothing: Sendable, Equatable {
    public var isEnabled: Bool
    public var minCutoff: Double
    public var beta: Double
    public var pressureMinCutoff: Double
    public var pressureBeta: Double

    public init(
        isEnabled: Bool = true,
        minCutoff: Double = 4,
        beta: Double = 0.04,
        pressureMinCutoff: Double = 3,
        pressureBeta: Double = 0.5
    ) {
        self.isEnabled = isEnabled
        self.minCutoff = minCutoff
        self.beta = beta
        self.pressureMinCutoff = pressureMinCutoff
        self.pressureBeta = pressureBeta
    }

    public static let off = InkSmoothing(isEnabled: false)
}

/// 把一笔的原始采样逐个平滑。抬笔时调用 `finish`，把末端补到笔真正停下的位置。
public struct InkStrokeSmoother: Sendable {
    public let configuration: InkSmoothing
    private var pointFilter: OneEuroPointFilter
    private var pressureFilter: OneEuroScalarFilter

    public init(configuration: InkSmoothing = InkSmoothing()) {
        self.configuration = configuration
        pointFilter = OneEuroPointFilter(minCutoff: configuration.minCutoff, beta: configuration.beta)
        pressureFilter = OneEuroScalarFilter(
            minCutoff: configuration.pressureMinCutoff, beta: configuration.pressureBeta)
    }

    public mutating func smooth(_ sample: InkSample) -> InkSample {
        guard configuration.isEnabled else { return sample }
        var result = sample
        result.location = pointFilter.filter(sample.location, at: sample.timestamp)
        if let pressure = sample.pressure {
            result.pressure = pressureFilter.filter(pressure, at: sample.timestamp)
        }
        return result
    }

    /// 平滑会让末端落后笔尖 1～3 点；抬笔时如果差距超过半个点，补一个原始末点，笔画终点和笔尖对齐。
    public func finish(lastRaw: InkSample, lastSmoothed: InkSample?) -> InkSample? {
        guard configuration.isEnabled, let lastSmoothed else { return nil }
        let gap = hypot(lastRaw.location.x - lastSmoothed.location.x, lastRaw.location.y - lastSmoothed.location.y)
        guard gap > 0.5 else { return nil }
        var end = lastRaw
        end.pressure = lastSmoothed.pressure ?? lastRaw.pressure
        return end
    }
}

// MARK: - 预测

/// 运动预测：用最近 50 毫秒内的采样做最小二乘线性拟合，外推 `horizon` 秒，
/// 画在单独的预测图层里，下一个真实事件到来时整体替换掉。只影响显示，不进入存储的数据。
public struct InkMotionPredictor: Sendable {
    /// 外推多远。60 Hz 屏幕上一帧约 16.7 毫秒
    public var horizon: TimeInterval
    /// 外推距离上限（点），防止急停或折返时甩出长尾巴
    public var maxDistance: CGFloat
    /// 低于这个速度（点/秒）不预测
    public var minSpeed: CGFloat

    private var history: [(point: CGPoint, time: TimeInterval)] = []
    private let window: TimeInterval = 0.05

    public init(horizon: TimeInterval = 0.016, maxDistance: CGFloat = 24, minSpeed: CGFloat = 40) {
        self.horizon = horizon
        self.maxDistance = maxDistance
        self.minSpeed = minSpeed
    }

    public mutating func reset() {
        history.removeAll(keepingCapacity: true)
    }

    public mutating func add(_ point: CGPoint, at time: TimeInterval) {
        history.append((point, time))
        while let first = history.first, time - first.time > window, history.count > 3 {
            history.removeFirst()
        }
        if history.count > 8 { history.removeFirst(history.count - 8) }
    }

    /// 估计的速度（点/秒）；采样不够时为 nil
    public var velocity: CGVector? {
        guard history.count >= 3, let last = history.last else { return nil }
        let times = history.map { $0.time - last.time }
        let meanT = times.reduce(0, +) / Double(times.count)
        let meanX = history.map { Double($0.point.x) }.reduce(0, +) / Double(history.count)
        let meanY = history.map { Double($0.point.y) }.reduce(0, +) / Double(history.count)
        var stt = 0.0
        var stx = 0.0
        var sty = 0.0
        for (index, entry) in history.enumerated() {
            let dt = times[index] - meanT
            stt += dt * dt
            stx += dt * (Double(entry.point.x) - meanX)
            sty += dt * (Double(entry.point.y) - meanY)
        }
        guard stt > 1e-9 else { return nil }
        return CGVector(dx: stx / stt, dy: sty / stt)
    }

    /// 预测的后续位置（从近到远）；不该预测时返回空数组。
    public func predict() -> [CGPoint] {
        guard let last = history.last, let velocity else { return [] }
        let speed = hypot(velocity.dx, velocity.dy)
        guard speed >= minSpeed else { return [] }
        var distance = speed * horizon
        distance = min(distance, maxDistance)
        let scale = distance / speed
        let end = CGPoint(x: last.point.x + velocity.dx * scale, y: last.point.y + velocity.dy * scale)
        let middle = CGPoint(x: (last.point.x + end.x) / 2, y: (last.point.y + end.y) / 2)
        return [middle, end]
    }
}
