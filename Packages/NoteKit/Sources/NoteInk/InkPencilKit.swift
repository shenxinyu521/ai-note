import AppKit
import PencilKit

/// 墨水颜色。存进 `PKDrawing` 的是浅色模式下的颜色（和 iPad 的约定一样），深色模式显示时再换算。
public struct InkColor: Sendable, Hashable {
    public var red: CGFloat
    public var green: CGFloat
    public var blue: CGFloat
    public var alpha: CGFloat

    public init(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    public static let black = InkColor(red: 0, green: 0, blue: 0)

    public var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)  // design-tokens: allow（墨水颜色是用户数据）
    }

    /// 浅色模式下的颜色
    public var cgColor: CGColor { nsColor.cgColor }

    /// 深色模式下的显示颜色：用 PencilKit 自己的换算（`PKInkingTool.invertColor`，macOS 26 起），
    /// 和 `PKDrawing.image(from:scale:)` 在深色外观下渲染的颜色一致。
    public var darkAppearanceCGColor: CGColor {
        PKInkingToolReference.invertColor(cgColor).takeUnretainedValue()
    }
}

/// 笔刷：墨水类型、颜色和压感到宽度的映射。
public struct InkBrush: Sendable, Equatable {
    /// `PKInk.InkType` 的原始值。SDK 没给 `PKInk.InkType` 标 `Sendable`，这里存字符串，用时再换回去
    public var inkTypeIdentifier: String
    public var color: InkColor
    /// 没有压感（鼠标）或压感为 0.5 时的渲染宽度（点）
    public var width: CGFloat
    /// 压感为 0 和 1 时相对 `width` 的倍数
    public var minPressureScale: CGFloat
    public var maxPressureScale: CGFloat

    public init(
        inkType: PKInk.InkType = .pen,
        color: InkColor = .black,  // design-tokens: allow（新笔画的墨水颜色，存进数据）
        width: CGFloat = 3,
        minPressureScale: CGFloat = 0.35,
        maxPressureScale: CGFloat = 1.65
    ) {
        self.inkTypeIdentifier = inkType.rawValue
        self.color = color
        self.width = width
        self.minPressureScale = minPressureScale
        self.maxPressureScale = maxPressureScale
    }

    public var inkType: PKInk.InkType {
        PKInk.InkType(rawValue: inkTypeIdentifier) ?? .pen
    }

    /// 某个压感下的渲染宽度。
    public func renderedWidth(pressure: Double?) -> CGFloat {
        guard let pressure else { return width }
        let p = CGFloat(min(max(pressure, 0), 1))
        let scale = minPressureScale + (maxPressureScale - minPressureScale) * p
        return max(width * scale, PencilKitInkMetrics.minimumRenderedWidth)
    }
}

/// PencilKit 墨水尺寸和实际渲染宽度的换算。
///
/// 实测（macOS 27.2，`NoteInkTests.penWidthCalibration` 会在每次跑测试时重新测）：
/// `.pen` 和 `.monoline` 墨水渲染出的线宽 = 2 × `PKStrokePoint.size.width` − 4（size ≥ 3 时严格成立，
/// size ≤ 2 时什么都画不出来）；`force` 对渲染宽度没有影响，压感必须由我们自己换算进 size。
public enum PencilKitInkMetrics {
    public static let minimumRenderedWidth: CGFloat = 1

    public static func pointSize(forRenderedWidth width: CGFloat) -> CGFloat {
        (max(width, minimumRenderedWidth) + 4) / 2
    }

    public static func renderedWidth(forPointSize size: CGFloat) -> CGFloat {
        max(2 * size - 4, 0)
    }
}

/// 采样点 ↔ `PKStroke`。
public enum InkStrokeConverter {
    /// Apple Pencil 的 `UITouch.maximumPossibleForce`。压感 0...1 按它换算成 `PKStrokePoint.force`，
    /// 和 iPad 上 Apple Pencil 写出来的数据量级一致；鼠标写的点 force 记为 1（相当于手指）。
    public static let maximumForce: CGFloat = 4.166_666_7

    /// 采样点对应的控制点（位置 + 渲染宽度）。实时预览和存储用同一份，保证两者一致。
    public static func controlPoints(for samples: [InkSample], brush: InkBrush) -> [InkControlPoint] {
        samples.map { InkControlPoint(location: $0.location, width: brush.renderedWidth(pressure: $0.pressure)) }
    }

    /// 把一笔的采样点转成 `PKStroke`。没有采样点时返回 nil。
    public static func makeStroke(from samples: [InkSample], brush: InkBrush, creationDate: Date) -> PKStroke? {
        guard let first = samples.first else { return nil }
        let points = samples.map { sample -> PKStrokePoint in
            let width = brush.renderedWidth(pressure: sample.pressure)
            let size = PencilKitInkMetrics.pointSize(forRenderedWidth: width)
            let force = sample.pressure.map { CGFloat($0) * maximumForce } ?? 1
            return PKStrokePoint(
                location: sample.location,
                timeOffset: max(sample.timestamp - first.timestamp, 0),
                size: CGSize(width: size, height: size),
                opacity: 1,
                force: force,
                azimuth: CGFloat(sample.azimuth),
                altitude: CGFloat(sample.altitude)
            )
        }
        let path = PKStrokePath(controlPoints: points, creationDate: creationDate)
        return PKStroke(ink: PKInk(brush.inkType, color: brush.color.nsColor), path: path)
    }

    /// 已存储的笔画还原成控制点（宽度按 size 换算），给实时渲染器或测试用。
    public static func controlPoints(of stroke: PKStroke) -> [InkControlPoint] {
        stroke.path.map {
            InkControlPoint(
                location: $0.location.applying(stroke.transform),
                width: PencilKitInkMetrics.renderedWidth(forPointSize: $0.size.width)
            )
        }
    }

    /// 由事件时间戳（系统启动以来的秒数）推算墙上时间，作为 `PKStrokePath.creationDate`。
    public static func creationDate(
        forTimestamp timestamp: TimeInterval,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        now: Date = .now
    ) -> Date {
        now.addingTimeInterval(timestamp - uptime)
    }
}

public enum InkDrawingError: Error, LocalizedError, Equatable {
    /// 数据不是合法的 `PKDrawing`（PencilKit 报 “Apple Drawing Format data is malformed”）
    case malformed(String)

    public var errorDescription: String? {
        switch self {
        case .malformed(let detail): "手写数据损坏，无法打开：\(detail)"
        }
    }
}

/// `PKDrawing` 和 `InkStore` 里的 `Data` 互转。
public enum InkDrawingCodec {
    public static func encode(_ drawing: PKDrawing) -> Data {
        drawing.dataRepresentation()
    }

    /// 解码。坏数据抛 `InkDrawingError.malformed`：调用方不能把它当成空白画布继续写，否则会覆盖原数据。
    public static func decode(_ data: Data) throws -> PKDrawing {
        do {
            return try PKDrawing(data: data)
        } catch {
            throw InkDrawingError.malformed(error.localizedDescription)
        }
    }
}
