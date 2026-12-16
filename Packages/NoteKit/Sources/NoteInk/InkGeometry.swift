import CoreGraphics
import Foundation

/// 笔画的一个控制点：位置 + 渲染宽度（点）。
public struct InkControlPoint: Sendable, Equatable {
    public var location: CGPoint
    public var width: CGFloat

    public init(location: CGPoint, width: CGFloat) {
        self.location = location
        self.width = width
    }
}

/// PencilKit 的笔画曲线。
///
/// 实测（macOS 27.2，见 `NoteInkTests`）：`PKStrokePath` 是均匀三次 B 样条，控制点就是 `PKStrokePoint`，
/// 两端各补一个镜像虚拟点（P₋₁ = 2P₀ − P₁，Pₙ = 2Pₙ₋₁ − Pₙ₋₂），所以曲线从第一个点出发、停在最后一个点，
/// 中间不经过控制点。书写时的实时预览用同一条曲线，抬笔后换成 PencilKit 自己渲染的结果时形状不跳。
public enum InkSpline {
    /// 曲线上参数 t（0...count-1）处的位置和宽度。
    public static func point(at t: CGFloat, in controls: [InkControlPoint]) -> InkControlPoint {
        precondition(!controls.isEmpty, "至少要有一个控制点")
        let n = controls.count
        if n == 1 { return controls[0] }
        let clamped = min(max(t, 0), CGFloat(n - 1))
        let segment = min(Int(clamped.rounded(.down)), n - 2)
        return evaluate(segment: segment, u: clamped - CGFloat(segment), in: controls)
    }

    /// 第 segment 段（参数区间 [segment, segment+1]）上 u（0...1）处的点。
    static func evaluate(segment: Int, u: CGFloat, in controls: [InkControlPoint]) -> InkControlPoint {
        let p0 = control(segment - 1, in: controls)
        let p1 = control(segment, in: controls)
        let p2 = control(segment + 1, in: controls)
        let p3 = control(segment + 2, in: controls)
        let u2 = u * u
        let u3 = u2 * u
        let b0 = (1 - u) * (1 - u) * (1 - u) / 6
        let b1 = (3 * u3 - 6 * u2 + 4) / 6
        let b2 = (-3 * u3 + 3 * u2 + 3 * u + 1) / 6
        let b3 = u3 / 6
        let x = b0 * p0.location.x + b1 * p1.location.x + b2 * p2.location.x + b3 * p3.location.x
        let y = b0 * p0.location.y + b1 * p1.location.y + b2 * p2.location.y + b3 * p3.location.y
        let width = b0 * p0.width + b1 * p1.width + b2 * p2.width + b3 * p3.width
        return InkControlPoint(location: CGPoint(x: x, y: y), width: max(width, 0))
    }

    /// 带镜像虚拟点的控制点访问
    static func control(_ index: Int, in controls: [InkControlPoint]) -> InkControlPoint {
        let n = controls.count
        if index >= 0 && index < n { return controls[index] }
        if index < 0 {
            let a = controls[0]
            let b = controls[min(1, n - 1)]
            return InkControlPoint(
                location: CGPoint(x: 2 * a.location.x - b.location.x, y: 2 * a.location.y - b.location.y),
                width: 2 * a.width - b.width
            )
        }
        let a = controls[n - 1]
        let b = controls[max(n - 2, 0)]
        return InkControlPoint(
            location: CGPoint(x: 2 * a.location.x - b.location.x, y: 2 * a.location.y - b.location.y),
            width: 2 * a.width - b.width
        )
    }
}

/// 变宽笔画的轮廓。
///
/// 沿曲线采样，每个采样点放一个圆，相邻两个圆之间用外公切线连成梯形（“锥形胶囊”）。
/// 所有子路径都是同一方向（逆时针），用 nonzero 规则填充就是它们的并集，重叠处不会出现空洞。
public enum InkOutline {
    /// 曲线采样的最大步长（点）。小于 2 点时折线和真实曲线的偏差肉眼不可见
    public static let maxStep: CGFloat = 1.5

    /// 整笔的轮廓。
    public static func path(for controls: [InkControlPoint]) -> CGPath {
        let path = CGMutablePath()
        addSegments(0..<max(controls.count - 1, 0), of: controls, to: path)
        if controls.count == 1 { addDot(controls[0], to: path) }
        return path
    }

    /// 把第 range 段的轮廓加进 path。每段从它的起点画到终点，相邻段共用端点的圆，拼起来没有缝。
    public static func addSegments(_ range: Range<Int>, of controls: [InkControlPoint], to path: CGMutablePath) {
        guard controls.count >= 2 else {
            if let only = controls.first { addDot(only, to: path) }
            return
        }
        for segment in range where segment >= 0 && segment < controls.count - 1 {
            let a = controls[segment].location
            let b = controls[segment + 1].location
            let chord = hypot(b.x - a.x, b.y - a.y)
            let steps = min(max(Int((chord / maxStep).rounded(.up)), 1), 48)
            var previous = InkSpline.evaluate(segment: segment, u: 0, in: controls)
            addDot(previous, to: path)
            for step in 1...steps {
                let current = InkSpline.evaluate(segment: segment, u: CGFloat(step) / CGFloat(steps), in: controls)
                addCapsule(from: previous, to: current, to: path)
                previous = current
            }
        }
    }

    /// 两点之间的锥形胶囊（只加梯形和终点的圆，起点的圆由调用方负责）。
    public static func addCapsule(from start: InkControlPoint, to end: InkControlPoint, to path: CGMutablePath) {
        let r0 = start.width / 2
        let r1 = end.width / 2
        let dx = end.location.x - start.location.x
        let dy = end.location.y - start.location.y
        let distance = hypot(dx, dy)
        addDot(end, to: path)
        // 一个圆完全包住另一个圆时，没有外公切线，圆本身就是并集
        guard distance > abs(r0 - r1), distance > 1e-6 else {
            if r0 > r1 { addDot(start, to: path) }
            return
        }
        let ux = dx / distance
        let uy = dy / distance
        let sinA = (r0 - r1) / distance
        let cosA = (1 - sinA * sinA).squareRoot()
        // 两侧切点方向：v± = ±cosA·perp(u) + sinA·u
        let leftX = -uy * cosA + ux * sinA
        let leftY = ux * cosA + uy * sinA
        let rightX = uy * cosA + ux * sinA
        let rightY = -ux * cosA + uy * sinA
        var quad = [
            CGPoint(x: start.location.x + r0 * leftX, y: start.location.y + r0 * leftY),
            CGPoint(x: end.location.x + r1 * leftX, y: end.location.y + r1 * leftY),
            CGPoint(x: end.location.x + r1 * rightX, y: end.location.y + r1 * rightY),
            CGPoint(x: start.location.x + r0 * rightX, y: start.location.y + r0 * rightY),
        ]
        if signedArea(quad) < 0 { quad.reverse() }
        path.addLines(between: quad)
        path.closeSubpath()
    }

    /// 一个实心圆（逆时针）。
    public static func addDot(_ point: InkControlPoint, to path: CGMutablePath) {
        let radius = max(point.width / 2, 0.01)
        path.move(to: CGPoint(x: point.location.x + radius, y: point.location.y))
        path.addArc(center: point.location, radius: radius, startAngle: 0, endAngle: 2 * .pi, clockwise: false)
        path.closeSubpath()
    }

    static func signedArea(_ polygon: [CGPoint]) -> CGFloat {
        var area: CGFloat = 0
        for index in polygon.indices {
            let a = polygon[index]
            let b = polygon[(index + 1) % polygon.count]
            area += a.x * b.y - b.x * a.y
        }
        return area / 2
    }
}
