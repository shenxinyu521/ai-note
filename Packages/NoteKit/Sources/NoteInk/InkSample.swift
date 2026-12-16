import AppKit

/// 产生输入的设备。
public enum InkPointerKind: String, Sendable, CaseIterable {
    /// 鼠标或普通触控板：没有压感、没有倾斜
    case mouse
    /// Force Touch 触控板：通过 `pressureChange(with:)` 拿到按压力度，没有倾斜
    case forceTouchTrackpad
    /// 数位板或随航 Apple Pencil 的笔尖
    case pen
    /// 笔的橡皮擦端
    case eraser
    /// 数位板配套鼠标（puck）
    case tabletCursor
    /// 数位板事件，但没收到接近事件，不知道是哪一端
    case unknownTablet

    public var displayName: String {
        switch self {
        case .mouse: "鼠标"
        case .forceTouchTrackpad: "触控板（压感）"
        case .pen: "笔尖"
        case .eraser: "橡皮擦端"
        case .tabletCursor: "数位板鼠标"
        case .unknownTablet: "数位板"
        }
    }
}

/// 一个输入采样点。
///
/// 坐标是画布坐标：左上角为原点、y 向下、单位为点，和 iPad 上 `PKCanvasView` 的坐标系一致，
/// 这样存进 `PKDrawing` 的数据在两边显示的位置相同。
public struct InkSample: Sendable, Equatable {
    public var location: CGPoint
    /// 事件时间戳：系统启动以来的秒数，和 `NSEvent.timestamp`、`CACurrentMediaTime()` 同一时基
    public var timestamp: TimeInterval
    /// 压感 0...1；设备没有压感时为 nil
    public var pressure: Double?
    /// 倾斜 -1...1，原样取自 `NSEvent.tilt`；设备没有倾斜时为 nil。
    /// y 分量的正方向是朝屏幕上方还是下方，各家文档说法不一，要真机校准（见报告手测清单）
    public var tilt: CGPoint?
    /// 笔身旋转角度（度）；设备不支持时为 nil
    public var rotation: Double?
    public var pointer: InkPointerKind

    public init(
        location: CGPoint,
        timestamp: TimeInterval,
        pressure: Double? = nil,
        tilt: CGPoint? = nil,
        rotation: Double? = nil,
        pointer: InkPointerKind = .mouse
    ) {
        self.location = location
        self.timestamp = timestamp
        self.pressure = pressure
        self.tilt = tilt
        self.rotation = rotation
        self.pointer = pointer
    }

    /// 笔和屏幕的夹角（弧度，π/2 表示垂直），PencilKit `PKStrokePoint.altitude` 的含义。
    /// 没有倾斜数据时视为垂直。
    public var altitude: Double {
        guard let tilt else { return .pi / 2 }
        let magnitude = min(1, hypot(tilt.x, tilt.y))
        return .pi / 2 - Double(magnitude) * InkTiltCalibration.maxTiltAngle
    }

    /// 笔身在屏幕平面上的朝向（弧度，0...2π），PencilKit `PKStrokePoint.azimuth` 的含义。
    /// 没有倾斜数据时为 0。
    public var azimuth: Double {
        guard let tilt, tilt.x != 0 || tilt.y != 0 else { return 0 }
        let angle = atan2(Double(tilt.y), Double(tilt.x))
        return angle >= 0 ? angle : angle + 2 * .pi
    }
}

/// 倾斜换算参数。`NSEvent.tilt` 的 ±1 对应多大的物理角度，不同数位板不一样，
/// 这里先按常见数位板的 ±60° 处理，需要真机校准（见报告手测清单）。
public enum InkTiltCalibration {
    public static let maxTiltAngle = Double.pi / 3
}

/// 当前这支笔的接近状态。`pointingDeviceType` 只在接近事件里有效，所以要记下来给后续事件用。
public struct InkTabletProximity: Sendable, Equatable {
    public var pointer: InkPointerKind
    public var isInProximity: Bool
    /// `NSEvent.deviceID`：这次接近对应的设备编号，同一支笔的后续数位板事件带同样的编号
    public var deviceID: Int
    /// `NSEvent.uniqueID`：笔本身的序列号（支持的数位板才有，否则为 0）
    public var uniqueID: UInt64
    /// `NSEvent.capabilityMask`，各家数位板定义不同，原样记录，供手测时对照
    public var capabilityMask: Int

    public init(
        pointer: InkPointerKind = .unknownTablet, isInProximity: Bool = false, deviceID: Int = 0, uniqueID: UInt64 = 0,
        capabilityMask: Int = 0
    ) {
        self.pointer = pointer
        self.isInProximity = isInProximity
        self.deviceID = deviceID
        self.uniqueID = uniqueID
        self.capabilityMask = capabilityMask
    }
}

/// 把 `NSEvent` 翻译成 `InkSample`。
///
/// AppKit 里数位板数据有两种来法：独立的 `.tabletPoint` 事件，或者鼠标事件带 `subtype == .tabletPoint`。
/// `tilt`、`rotation` 只对后者有效，读其它事件会抛 Objective-C 异常，所以一律先判断 subtype。
@MainActor
public struct InkEventReader {
    public private(set) var proximity = InkTabletProximity()
    /// 当前笔画里最近一次 `pressureChange` 的力度（Force Touch 触控板）
    public private(set) var trackpadPressure: Double?

    public init() {}

    /// 处理接近事件（`.tabletProximity`，或鼠标事件带 `subtype == .tabletProximity`）。
    public mutating func noteProximity(_ event: NSEvent) {
        let pointer: InkPointerKind
        switch event.pointingDeviceType {
        case .pen: pointer = .pen
        case .eraser: pointer = .eraser
        case .cursor: pointer = .tabletCursor
        default: pointer = .unknownTablet
        }
        proximity = InkTabletProximity(
            pointer: pointer,
            isInProximity: event.isEnteringProximity,
            deviceID: event.deviceID,
            uniqueID: UInt64(event.uniqueID),
            capabilityMask: event.capabilityMask
        )
    }

    /// 处理 Force Touch 触控板的压力事件。stage 0 表示松开。
    public mutating func notePressure(_ event: NSEvent) {
        trackpadPressure = event.stage >= 1 ? Double(event.pressure) : nil
    }

    /// 一笔结束后清掉触控板压力，下一笔重新等压力事件。
    public mutating func endStroke() {
        trackpadPressure = nil
    }

    public static func isTabletEvent(_ event: NSEvent) -> Bool {
        switch event.type {
        case .tabletPoint:
            return true
        case .leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .rightMouseDragged, .rightMouseUp,
            .otherMouseDown, .otherMouseDragged, .otherMouseUp, .mouseMoved:
            return event.subtype == .tabletPoint
        default:
            return false
        }
    }

    public static func isProximityEvent(_ event: NSEvent) -> Bool {
        switch event.type {
        case .tabletProximity:
            return true
        case .leftMouseDown, .leftMouseDragged, .leftMouseUp, .mouseMoved:
            return event.subtype == .tabletProximity
        default:
            return false
        }
    }

    /// 读一个采样点。`location` 由调用方换算成画布坐标后传入；`time` 是采样时间，
    /// 通常是 `InkEventTiming.sampleTime(eventTime: event.timestamp, handlerStart:)`。
    public func sample(from event: NSEvent, at location: CGPoint, time: TimeInterval) -> InkSample {
        if Self.isTabletEvent(event) {
            let pointer = proximity.isInProximity ? proximity.pointer : .unknownTablet
            return InkSample(
                location: location,
                timestamp: time,
                pressure: Double(event.pressure),
                tilt: CGPoint(x: event.tilt.x, y: event.tilt.y),
                rotation: Double(event.rotation),
                pointer: pointer
            )
        }
        if let trackpadPressure {
            return InkSample(
                location: location, timestamp: time, pressure: trackpadPressure,
                pointer: .forceTouchTrackpad)
        }
        return InkSample(location: location, timestamp: time, pointer: .mouse)
    }
}
