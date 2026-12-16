import AppKit
import NoteCore
import PencilKit
import QuartzCore

/// 画布当前的状态快照，给工具栏和测量面板用。
public struct InkCanvasStatus: Sendable, Equatable {
    public var latency: InkLatencyReport
    public var lastSample: InkSample?
    public var proximity: InkTabletProximity
    public var strokeCount: Int
    public var lastStrokePointCount: Int
    /// 抬笔到新笔画合并进缓存（转换 PKStroke + PencilKit 渲染这一笔 + 提交）的耗时
    public var lastCommitMilliseconds: Double
    /// 最近一次整张重画（打开、撤销、换外观）的耗时
    public var lastFullRenderMilliseconds: Double
    public var canUndo: Bool
    public var canRedo: Bool
    /// 收到的独立 `.tabletPoint` 事件数（数位板数据通常夹在鼠标事件里，这个计数用来手测时核对）
    public var standaloneTabletEventCount: Int
    public var isMouseCoalescingEnabled: Bool
}

/// 手写画布。
///
/// - 输入：鼠标事件（数位板数据以 `subtype == .tabletPoint` 夹在里面）、接近事件、Force Touch 压力事件。
/// - 书写中：采样经 1€ 平滑后作为 B 样条控制点，按 24 段一块切成若干 `CAShapeLayer`，
///   每个事件只重建最后一两块；预测的尾巴画在单独的图层里，下个事件到来就替换。
/// - 抬笔：转成 `PKStroke` 追加进 `PKDrawing`，用 PencilKit 渲染这一笔叠进位图缓存，删掉实时图层。
///
/// 画布坐标和 iPad 的 `PKCanvasView` 一致（左上角原点、y 向下、单位为点），按视图宽度等比缩放显示。
@MainActor
public final class InkCanvasView: NSView, NSMenuItemValidation {
    public struct Configuration: Sendable, Equatable {
        public var brush: InkBrush
        public var smoothing: InkSmoothing
        public var predictionEnabled: Bool
        /// 画布在窗口里时关掉 AppKit 的鼠标事件合并，否则高回报率的数位板会被合并成每帧一个点
        public var disablesMouseCoalescing: Bool

        public init(
            brush: InkBrush = InkBrush(),
            smoothing: InkSmoothing = InkSmoothing(),
            predictionEnabled: Bool = true,
            disablesMouseCoalescing: Bool = true
        ) {
            self.brush = brush
            self.smoothing = smoothing
            self.predictionEnabled = predictionEnabled
            self.disablesMouseCoalescing = disablesMouseCoalescing
        }
    }

    /// 每个实时图层负责的 B 样条段数
    static let chunkSegments = 24

    // MARK: 公开状态

    public var configuration: Configuration {
        didSet {
            applyInkColor()
            updateMouseCoalescingOverride()
        }
    }
    public private(set) var drawing = PKDrawing()
    public private(set) var documentID: UUID?
    public private(set) var canvasSize = CGSize(width: 800, height: 1100)
    public private(set) var paper: PaperStyle = .blank
    public var isEditable = true {
        didSet { if !isEditable { finishActiveStroke() } }
    }
    /// 画布内容变了（抬笔、撤销、重做）。带上文档 ID，切换文档时不会存错地方
    public var onDrawingChange: ((UUID, PKDrawing) -> Void)?
    public var onStatusChange: ((InkCanvasStatus) -> Void)?
    public let latency = InkLatencyRecorder()
    public private(set) var isTracking = false
    /// 当前笔画（书写中）的实时图层数，测试用
    public var liveChunkCount: Int { liveChunks.count }
    public var displayScale: CGFloat { contentScale }

    // MARK: 图层

    private let rootLayer = CALayer()
    private let contentLayer = CALayer()
    private let paperLayer = CAShapeLayer()
    private let dotLayer = CAShapeLayer()
    private let committedLayer = CALayer()
    private let liveLayer = CALayer()
    private let predictionLayer = CAShapeLayer()
    private var liveChunks: [CAShapeLayer] = []
    private var contentScale: CGFloat = 1

    // MARK: 当前笔画

    private var reader = InkEventReader()
    private var smoother = InkStrokeSmoother()
    private var predictor = InkMotionPredictor()
    private var activeSamples: [InkSample] = []
    private var activeControls: [InkControlPoint] = []
    private var lastRawSample: InkSample?
    /// 最近一次读到的采样，抬笔后保留，给测量面板显示设备读数
    private var lastObservedSample: InkSample?
    private var holdsMouseCoalescingOverride = false

    // MARK: 其它

    private let renderCache = InkRenderCache()
    private let inkUndoManager = UndoManager()
    private var inkDisplayLink: CADisplayLink?
    private var idleDisplayFrames = 0
    private var lastStrokePointCount = 0
    private var lastCommitMilliseconds = 0.0
    private var lastFullRenderMilliseconds = 0.0
    private var standaloneTabletEventCount = 0
    private var lastStatusPublish: TimeInterval = 0

    public init(frame: NSRect = .zero, configuration: Configuration = Configuration()) {
        self.configuration = configuration
        super.init(frame: frame)
        setUpLayers()
        inkUndoManager.groupsByEvent = false
        // Force Touch 触控板：连续上报压力，不触发“用力点按”的系统行为
        pressureConfiguration = NSPressureConfiguration(pressureBehavior: .primaryGeneric)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("手写画布")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override var isFlipped: Bool { true }
    public override var acceptsFirstResponder: Bool { true }
    public override var undoManager: UndoManager? { inkUndoManager }

    private func setUpLayers() {
        // 宿主图层（layer-hosting）：图层几何完全由我们控制，翻转成 y 向下
        rootLayer.isGeometryFlipped = true
        rootLayer.masksToBounds = true
        layer = rootLayer
        wantsLayer = true

        contentLayer.anchorPoint = .zero
        contentLayer.masksToBounds = true
        rootLayer.addSublayer(contentLayer)

        for sublayer in [paperLayer, dotLayer, committedLayer, liveLayer, predictionLayer] as [CALayer] {
            sublayer.anchorPoint = .zero
            contentLayer.addSublayer(sublayer)
        }
        paperLayer.fillColor = nil
        paperLayer.lineWidth = 0.75
        committedLayer.contentsGravity = .resize
        predictionLayer.fillRule = .nonZero
        withoutAnimation {
            applyAppearanceColors()
        }
    }

    // MARK: 加载

    /// 换成另一份手写数据。正在写的一笔先提交给原来的文档。
    public func load(_ drawing: PKDrawing, documentID: UUID, canvasSize: CGSize, paper: PaperStyle) {
        finishActiveStroke()
        self.drawing = drawing
        self.documentID = documentID
        self.canvasSize = CGSize(width: max(canvasSize.width, 1), height: max(canvasSize.height, 1))
        self.paper = paper
        inkUndoManager.removeAllActions()
        lastStrokePointCount = 0
        withoutAnimation {
            rebuildPaper()
            layoutContent(forceRender: true)
        }
        // load 通常在 SwiftUI 的 updateNSView 里调用，那时不能同步改 SwiftUI 状态，推迟到下一轮
        Task { @MainActor [weak self] in
            self?.publishStatus(force: true)
        }
    }

    // MARK: 布局与外观

    public override func layout() {
        super.layout()
        withoutAnimation {
            layoutContent(forceRender: false)
        }
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        withoutAnimation {
            applyAppearanceColors()
            layoutContent(forceRender: false)
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            finishActiveStroke()
            inkDisplayLink?.invalidate()
            inkDisplayLink = nil
        } else {
            needsLayout = true
        }
        updateMouseCoalescingOverride()
    }

    isolated deinit {
        if holdsMouseCoalescingOverride { InkMouseCoalescing.release() }
    }

    private func updateMouseCoalescingOverride() {
        let shouldHold = window != nil && configuration.disablesMouseCoalescing
        guard shouldHold != holdsMouseCoalescingOverride else { return }
        holdsMouseCoalescingOverride = shouldHold
        if shouldHold {
            InkMouseCoalescing.acquire()
        } else {
            InkMouseCoalescing.release()
        }
    }

    public override func resetCursorRects() {
        addCursorRect(bounds, cursor: isEditable ? .crosshair : .arrow)
    }

    private var isDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    private var backingScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    private func layoutContent(forceRender: Bool) {
        let size = bounds.size
        let scale =
            size.width > 0 && size.height > 0
            ? min(size.width / canvasSize.width, size.height / canvasSize.height) : 1
        contentScale = max(scale, 0.01)
        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        contentLayer.bounds = canvasRect
        contentLayer.position = .zero
        contentLayer.setAffineTransform(CGAffineTransform(scaleX: contentScale, y: contentScale))
        for sublayer in [paperLayer, dotLayer, committedLayer, liveLayer, predictionLayer] as [CALayer] {
            sublayer.frame = canvasRect
        }
        let rasterScale = contentScale * backingScale
        for shape in [paperLayer, dotLayer, predictionLayer] + liveChunks {
            shape.contentsScale = rasterScale
        }
        let changed = renderCache.configure(canvasSize: canvasSize, pixelScale: rasterScale, isDark: isDarkAppearance)
        if changed || forceRender {
            renderCommittedStrokes()
        }
    }

    private func renderCommittedStrokes() {
        let start = CACurrentMediaTime()
        renderCache.renderAll(drawing)
        committedLayer.contents = renderCache.image
        lastFullRenderMilliseconds = (CACurrentMediaTime() - start) * 1000
    }

    private func applyAppearanceColors() {
        var background: CGColor = NSColor.white.cgColor
        var line: CGColor = NSColor.gray.cgColor
        var dot: CGColor = NSColor.gray.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            background = NSColor.textBackgroundColor.cgColor
            line = NSColor.separatorColor.cgColor
            dot = NSColor.tertiaryLabelColor.cgColor
        }
        paperLayer.backgroundColor = background
        paperLayer.strokeColor = line
        dotLayer.fillColor = dot
        applyInkColor()
    }

    private var displayInkColor: CGColor {
        isDarkAppearance ? configuration.brush.color.darkAppearanceCGColor : configuration.brush.color.cgColor
    }

    private func applyInkColor() {
        let color = displayInkColor
        predictionLayer.fillColor = color
        for chunk in liveChunks { chunk.fillColor = color }
    }

    private func rebuildPaper() {
        let pattern = InkPaper.pattern(for: paper, canvasSize: canvasSize)
        paperLayer.path = pattern.lines
        dotLayer.path = pattern.dots
    }

    // MARK: 事件

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if InkEventReader.isProximityEvent(event) {
            reader.noteProximity(event)
            return
        }
        guard isEditable, documentID != nil else { return }
        beginStroke(with: event)
    }

    public override func mouseDragged(with event: NSEvent) {
        guard isTracking else { return }
        continueStroke(with: event)
    }

    public override func mouseUp(with event: NSEvent) {
        guard isTracking else { return }
        let handlerStart = CACurrentMediaTime()
        var sample = sample(from: event, handlerStart: handlerStart)
        // 数位板抬笔事件的压感是 0，沿用上一个点的压感，否则末端会突然变细
        sample.pressure = lastRawSample?.pressure ?? sample.pressure
        if let last = lastRawSample,
            hypot(sample.location.x - last.location.x, sample.location.y - last.location.y) > 0.2
        {
            appendSample(sample)
        }
        endStroke(handlerStart: handlerStart)
    }

    public override func tabletProximity(with event: NSEvent) {
        reader.noteProximity(event)
        publishStatus(force: true)
    }

    public override func tabletPoint(with event: NSEvent) {
        // 数位板的点通常夹在鼠标拖动事件里；独立的 tabletPoint 事件只计数，不重复画
        standaloneTabletEventCount += 1
    }

    public override func pressureChange(with event: NSEvent) {
        reader.notePressure(event)
    }

    public override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, isTracking {  // Esc：取消当前笔画
            cancelActiveStroke()
            return
        }
        super.keyDown(with: event)
    }

    /// 视图坐标 → 画布坐标
    public func canvasPoint(forViewPoint point: CGPoint) -> CGPoint {
        CGPoint(x: point.x / contentScale, y: point.y / contentScale)
    }

    private func canvasPoint(for event: NSEvent) -> CGPoint {
        canvasPoint(forViewPoint: convert(event.locationInWindow, from: nil))
    }

    /// 读采样点。事件时间戳不可信时（自动化注入的事件等）改用事件到达的时刻，见 `InkEventTiming`。
    private func sample(from event: NSEvent, handlerStart: TimeInterval) -> InkSample {
        reader.sample(
            from: event, at: canvasPoint(for: event),
            time: InkEventTiming.sampleTime(eventTime: event.timestamp, handlerStart: handlerStart))
    }

    // MARK: 书写

    private func beginStroke(with event: NSEvent) {
        let handlerStart = CACurrentMediaTime()
        isTracking = true
        smoother = InkStrokeSmoother(configuration: configuration.smoothing)
        predictor.reset()
        activeSamples.removeAll(keepingCapacity: true)
        activeControls.removeAll(keepingCapacity: true)
        lastRawSample = nil
        let sample = sample(from: event, handlerStart: handlerStart)
        withoutAnimation {
            appendSample(sample)
            updatePrediction()
        }
        commitFrame(eventTime: event.timestamp, handlerStart: handlerStart)
        startDisplayLink()
    }

    private func continueStroke(with event: NSEvent) {
        let handlerStart = CACurrentMediaTime()
        let sample = sample(from: event, handlerStart: handlerStart)
        withoutAnimation {
            appendSample(sample)
            updatePrediction()
        }
        commitFrame(eventTime: event.timestamp, handlerStart: handlerStart)
    }

    private func appendSample(_ raw: InkSample) {
        lastRawSample = raw
        lastObservedSample = raw
        let smoothed = smoother.smooth(raw)
        let width = configuration.brush.renderedWidth(pressure: smoothed.pressure)
        if let last = activeControls.last {
            let distance = hypot(smoothed.location.x - last.location.x, smoothed.location.y - last.location.y)
            // 几乎没动、粗细也没变的点不存，减小数据量
            if distance < 0.2 && abs(width - last.width) < 0.1 { return }
        }
        activeSamples.append(smoothed)
        activeControls.append(InkControlPoint(location: smoothed.location, width: width))
        predictor.add(smoothed.location, at: smoothed.timestamp)
        updateLiveChunks()
    }

    /// 只重建受新控制点影响的实时图层。B 样条第 k 段由控制点 k-1…k+2 决定，
    /// 新增一个控制点只会改变最后三段。
    private func updateLiveChunks() {
        let count = activeControls.count
        guard count > 0 else { return }
        let segmentCount = max(count - 1, 0)
        let chunkSize = Self.chunkSegments
        let lastChunk = segmentCount == 0 ? 0 : (segmentCount - 1) / chunkSize
        while liveChunks.count <= lastChunk {
            let chunk = CAShapeLayer()
            chunk.anchorPoint = .zero
            chunk.frame = CGRect(origin: .zero, size: canvasSize)
            chunk.fillColor = displayInkColor
            chunk.fillRule = .nonZero
            chunk.contentsScale = contentScale * backingScale
            liveLayer.addSublayer(chunk)
            liveChunks.append(chunk)
        }
        if segmentCount == 0 {
            let path = CGMutablePath()
            InkOutline.addDot(activeControls[0], to: path)
            liveChunks[0].path = path
            return
        }
        let firstDirtyChunk = max(segmentCount - 3, 0) / chunkSize
        for chunkIndex in firstDirtyChunk...lastChunk {
            let start = chunkIndex * chunkSize
            let end = min(start + chunkSize, segmentCount)
            let path = CGMutablePath()
            InkOutline.addSegments(start..<end, of: activeControls, to: path)
            liveChunks[chunkIndex].path = path
        }
    }

    private func updatePrediction() {
        guard configuration.predictionEnabled, let last = activeControls.last else {
            predictionLayer.path = nil
            return
        }
        let predicted = predictor.predict()
        guard !predicted.isEmpty else {
            predictionLayer.path = nil
            return
        }
        let path = CGMutablePath()
        var previous = last
        for point in predicted {
            let next = InkControlPoint(location: point, width: last.width)
            InkOutline.addCapsule(from: previous, to: next, to: path)
            previous = next
        }
        predictionLayer.path = path
    }

    /// 把这一帧的图层改动提交给 Core Animation，并记录延迟。
    private func commitFrame(eventTime: TimeInterval, handlerStart: TimeInterval) {
        CATransaction.flush()
        let committed = CACurrentMediaTime()
        latency.record(eventTime: eventTime, handlerStart: handlerStart, committed: committed)
        publishStatus(force: false)
    }

    private func endStroke(handlerStart: TimeInterval) {
        if let lastRaw = lastRawSample, let end = smoother.finish(lastRaw: lastRaw, lastSmoothed: activeSamples.last) {
            activeSamples.append(end)
            activeControls.append(
                InkControlPoint(
                    location: end.location, width: configuration.brush.renderedWidth(pressure: end.pressure)))
        }
        let samples = activeSamples
        resetTrackingState()
        guard let first = samples.first,
            let stroke = InkStrokeConverter.makeStroke(
                from: samples,
                brush: configuration.brush,
                creationDate: InkStrokeConverter.creationDate(forTimestamp: first.timestamp)
            )
        else {
            withoutAnimation { clearLiveLayers() }
            return
        }
        let before = drawing
        var after = drawing
        after.strokes.append(stroke)
        drawing = after
        withoutAnimation {
            renderCache.append(stroke)
            committedLayer.contents = renderCache.image
            clearLiveLayers()
        }
        CATransaction.flush()
        lastStrokePointCount = samples.count
        lastCommitMilliseconds = (CACurrentMediaTime() - handlerStart) * 1000
        registerUndo(restoring: before, actionName: "书写")
        notifyChange()
        publishStatus(force: true)
    }

    /// 正在写的一笔立刻按抬笔处理（切换文档、视图移出窗口、变成只读时调用）。
    public func finishActiveStroke() {
        guard isTracking else { return }
        endStroke(handlerStart: CACurrentMediaTime())
    }

    /// 丢掉正在写的一笔。
    public func cancelActiveStroke() {
        guard isTracking else { return }
        resetTrackingState()
        withoutAnimation { clearLiveLayers() }
        publishStatus(force: true)
    }

    private func resetTrackingState() {
        isTracking = false
        reader.endStroke()
        predictor.reset()
        activeSamples.removeAll(keepingCapacity: true)
        activeControls.removeAll(keepingCapacity: true)
        lastRawSample = nil
    }

    private func clearLiveLayers() {
        for chunk in liveChunks { chunk.removeFromSuperlayer() }
        liveChunks.removeAll()
        predictionLayer.path = nil
    }

    // MARK: 撤销

    public var canUndo: Bool { inkUndoManager.canUndo }
    public var canRedo: Bool { inkUndoManager.canRedo }

    @objc public func undo(_ sender: Any?) {
        finishActiveStroke()
        inkUndoManager.undo()
    }

    @objc public func redo(_ sender: Any?) {
        inkUndoManager.redo()
    }

    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undo(_:)): return canUndo
        case #selector(redo(_:)): return canRedo
        default: return true
        }
    }

    /// 每一笔单独成组。不用 `groupsByEvent`：它按 run loop 轮次分组，同一轮里的几次提交
    /// （比如切换文档时补交的那一笔）会被并成一次撤销。
    private func registerUndo(restoring previous: PKDrawing, actionName: String) {
        let explicitGroup = !inkUndoManager.isUndoing && !inkUndoManager.isRedoing
        if explicitGroup { inkUndoManager.beginUndoGrouping() }
        inkUndoManager.registerUndo(withTarget: self) { target in
            target.replaceDrawing(with: previous, actionName: actionName)
        }
        inkUndoManager.setActionName(actionName)
        if explicitGroup { inkUndoManager.endUndoGrouping() }
    }

    private func replaceDrawing(with newDrawing: PKDrawing, actionName: String) {
        let current = drawing
        drawing = newDrawing
        withoutAnimation { renderCommittedStrokes() }
        registerUndo(restoring: current, actionName: actionName)
        notifyChange()
        publishStatus(force: true)
    }

    private func notifyChange() {
        guard let documentID else { return }
        onDrawingChange?(documentID, drawing)
    }

    // MARK: 测试用

    var committedImage: CGImage? { renderCache.image }
    var predictionPath: CGPath? { predictionLayer.path }
    var liveInkColor: CGColor? { liveChunks.first?.fillColor ?? predictionLayer.fillColor }

    // MARK: 延迟测量

    private func startDisplayLink() {
        idleDisplayFrames = 0
        if let inkDisplayLink {
            inkDisplayLink.isPaused = false
            return
        }
        guard window != nil else { return }
        let link = displayLink(target: self, selector: #selector(displayLinkFired(_:)))
        link.add(to: .main, forMode: .common)
        inkDisplayLink = link
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) {
        latency.notePresentation(targetTimestamp: link.targetTimestamp, now: CACurrentMediaTime())
        if isTracking || latency.hasRecordsAwaitingPresentation {
            idleDisplayFrames = 0
        } else {
            idleDisplayFrames += 1
            if idleDisplayFrames > 30 { link.isPaused = true }
        }
    }

    /// 当前状态。
    public var status: InkCanvasStatus {
        InkCanvasStatus(
            latency: latency.report(),
            lastSample: lastObservedSample,
            proximity: reader.proximity,
            strokeCount: drawing.strokes.count,
            lastStrokePointCount: lastStrokePointCount,
            lastCommitMilliseconds: lastCommitMilliseconds,
            lastFullRenderMilliseconds: lastFullRenderMilliseconds,
            canUndo: canUndo,
            canRedo: canRedo,
            standaloneTabletEventCount: standaloneTabletEventCount,
            isMouseCoalescingEnabled: NSEvent.isMouseCoalescingEnabled
        )
    }

    /// 书写中最多每 0.25 秒通知一次，避免统计本身拖慢书写。
    private func publishStatus(force: Bool) {
        guard let onStatusChange else { return }
        let now = CACurrentMediaTime()
        guard force || now - lastStatusPublish > 0.25 else { return }
        lastStatusPublish = now
        onStatusChange(status)
    }

    private func withoutAnimation(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }
}

/// 鼠标事件合并的进程级开关。
///
/// 书写时要关掉合并，否则系统会把快速移动的鼠标、数位板事件合并成每帧一个，回报率下降。
/// `NSEvent.isMouseCoalescingEnabled` 是整个进程共用的，实测每切换一次要在主线程上花 4～5 ms，
/// 所以不在每一笔落笔、抬笔时切换，而是画布在窗口里时关掉、离开窗口时恢复；多个画布按计数配对。
@MainActor
enum InkMouseCoalescing {
    private static var holders = 0
    private static var wasEnabled = true

    static func acquire() {
        if holders == 0 {
            wasEnabled = NSEvent.isMouseCoalescingEnabled
            if wasEnabled { NSEvent.isMouseCoalescingEnabled = false }
        }
        holders += 1
    }

    static func release() {
        guard holders > 0 else { return }
        holders -= 1
        if holders == 0, wasEnabled { NSEvent.isMouseCoalescingEnabled = true }
    }
}
