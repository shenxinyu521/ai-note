import AppKit
import Foundation
import NoteCore
import PencilKit

@testable import NoteInk

/// 测试用的位图：画进去以后按像素读 alpha。
struct AlphaBitmap {
    let width: Int
    let height: Int
    private(set) var pixels: [UInt8]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        pixels = [UInt8](repeating: 0, count: width * height * 4)
    }

    /// 把 CGImage 画满整张位图。内存第 0 行是图片顶部。
    init(image: CGImage) {
        self.init(width: image.width, height: image.height)
        let width = self.width
        let height = self.height
        pixels.withUnsafeMutableBytes { buffer in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    /// 用 nonzero 规则填充路径（路径坐标 y 向下、单位为点，按 scale 放大）。内存第 0 行对应 y = 0。
    init(filling path: CGPath, size: CGSize, scale: CGFloat) {
        self.init(width: Int(size.width * scale), height: Int(size.height * scale))
        let width = self.width
        let height = self.height
        pixels.withUnsafeMutableBytes { buffer in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return }
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: scale, y: -scale)
            context.addPath(path)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fillPath(using: .winding)
        }
    }

    func alpha(x: Int, y: Int) -> UInt8 {
        pixels[(y * width + x) * 4 + 3]
    }

    func rgba(x: Int, y: Int) -> (UInt8, UInt8, UInt8, UInt8) {
        let i = (y * width + x) * 4
        return (pixels[i], pixels[i + 1], pixels[i + 2], pixels[i + 3])
    }

    /// 某一列 alpha 加起来折算的覆盖宽度（像素）
    func columnCoverage(x: Int) -> Double {
        (0..<height).reduce(0.0) { $0 + Double(alpha(x: x, y: $1)) / 255 }
    }

    var inkMask: [Bool] { stride(from: 3, to: pixels.count, by: 4).map { pixels[$0] > 127 } }

    /// 两张同尺寸位图墨迹区域的交并比
    func intersectionOverUnion(with other: AlphaBitmap) -> Double {
        let a = inkMask
        let b = other.inkMask
        var intersection = 0
        var union = 0
        for index in a.indices {
            if a[index] && b[index] { intersection += 1 }
            if a[index] || b[index] { union += 1 }
        }
        return union == 0 ? 1 : Double(intersection) / Double(union)
    }

    /// 第一个不透明像素
    var firstOpaquePixel: (UInt8, UInt8, UInt8, UInt8)? {
        for y in 0..<height {
            for x in 0..<width where alpha(x: x, y: y) > 250 { return rgba(x: x, y: y) }
        }
        return nil
    }
}

enum InkFixtures {
    /// 一条正弦曲线的采样，压感从 0.2 渐变到 0.9。
    static func wave(
        count: Int = 80, origin: CGPoint = CGPoint(x: 40, y: 120), length: CGFloat = 320, amplitude: CGFloat = 40,
        withPressure: Bool = true, startTime: TimeInterval = 1000
    ) -> [InkSample] {
        (0..<count).map { index in
            let t = CGFloat(index) / CGFloat(max(count - 1, 1))
            return InkSample(
                location: CGPoint(x: origin.x + t * length, y: origin.y + sin(t * .pi * 3) * amplitude),
                timestamp: startTime + Double(index) * 0.004,
                pressure: withPressure ? 0.2 + 0.7 * Double(t) : nil,
                tilt: withPressure ? CGPoint(x: 0.3, y: -0.4) : nil,
                pointer: withPressure ? .pen : .mouse
            )
        }
    }

    static func stroke(_ samples: [InkSample], brush: InkBrush = InkBrush()) -> PKStroke {
        guard
            let stroke = InkStrokeConverter.makeStroke(
                from: samples, brush: brush, creationDate: Date(timeIntervalSince1970: 1_765_000_000))
        else {
            fatalError("空采样")
        }
        return stroke
    }

    /// n 笔散布在画布上的手写，用于性能测量。
    static func drawing(strokeCount: Int, pointsPerStroke: Int = 60, canvas: CGSize = CGSize(width: 800, height: 1100))
        -> PKDrawing
    {
        var strokes: [PKStroke] = []
        strokes.reserveCapacity(strokeCount)
        for index in 0..<strokeCount {
            let row = index / 10
            let column = index % 10
            let origin = CGPoint(x: 20 + CGFloat(column) * 76, y: 40 + CGFloat(row % 40) * 26)
            strokes.append(
                stroke(wave(count: pointsPerStroke, origin: origin, length: 60, amplitude: 8, startTime: Double(index)))
            )
        }
        return PKDrawing(strokes: strokes)
    }
}

/// 手写用的内存 `InkStore`，可以注入延迟和失败。
actor FakeInkStore: InkStore {
    private(set) var drawings: [UUID: Data] = [:]
    private(set) var saveLog: [(UUID, Int)] = []
    var saveDelays: [Duration] = []
    var failNextSave = false

    func setSaveDelays(_ delays: [Duration]) { saveDelays = delays }
    func setFailNextSave(_ fail: Bool) { failNextSave = fail }
    func put(_ data: Data, for id: UUID) { drawings[id] = data }

    func load(_ drawingID: UUID) async throws -> Data {
        guard let data = drawings[drawingID] else { throw NoteCoreError.notFound(drawingID) }
        return data
    }

    func save(_ drawingID: UUID, data: Data) async throws {
        if !saveDelays.isEmpty {
            let delay = saveDelays.removeFirst()
            try await Task.sleep(for: delay)
        }
        if failNextSave {
            failNextSave = false
            throw NoteCoreError.invalid("模拟写入失败")
        }
        drawings[drawingID] = data
        saveLog.append((drawingID, data.count))
    }
}

extension Duration {
    var milliseconds: Double {
        Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
    }
}
