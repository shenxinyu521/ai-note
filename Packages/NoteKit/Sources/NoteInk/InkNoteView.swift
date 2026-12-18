import AppKit
import NoteCore
import NoteDesign
import PencilKit
import SwiftUI

/// SwiftUI 工具栏和底层 `InkCanvasView` 之间的命令桥。
@MainActor
public final class InkCanvasController {
    weak var canvas: InkCanvasView?

    public init() {}

    public func undo() { canvas?.undo(nil) }
    public func redo() { canvas?.redo(nil) }
    public func finishActiveStroke() { canvas?.finishActiveStroke() }
    public func resetLatency() { canvas?.latency.reset() }

    /// 给手测用的测量报告：环境、设备读数、延迟分布。
    public func measurementReport() -> String {
        guard let canvas else { return "" }
        let status = canvas.status
        let screen = canvas.window?.screen
        var lines: [String] = []
        lines.append("【A-03 手写测量】\(Date.now.formatted(date: .numeric, time: .standard))")
        lines.append("系统：\(ProcessInfo.processInfo.operatingSystemVersionString)")
        if let screen {
            lines.append(
                "屏幕：\(screen.localizedName) · 最高 \(screen.maximumFramesPerSecond) Hz · 缩放 \(screen.backingScaleFactor)×"
            )
        }
        lines.append(String(format: "画布显示比例：%.3f", canvas.displayScale))
        lines.append("笔画数：\(status.strokeCount) · 上一笔点数：\(status.lastStrokePointCount)")
        lines.append(
            String(
                format: "抬笔合并：%.2f ms · 整张重画：%.2f ms", status.lastCommitMilliseconds,
                status.lastFullRenderMilliseconds))
        lines.append("鼠标事件合并：\(status.isMouseCoalescingEnabled ? "开" : "关（手写画布在窗口里时关闭）")")
        lines.append(InkSampleDescription.describe(status.lastSample, proximity: status.proximity))
        lines.append("独立 tabletPoint 事件：\(status.standaloneTabletEventCount)")
        lines.append(status.latency.text)
        return lines.joined(separator: "\n")
    }
}

enum InkSampleDescription {
    static func describe(_ sample: InkSample?, proximity: InkTabletProximity) -> String {
        guard let sample else { return "设备：还没有输入" }
        var parts = ["设备：\(sample.pointer.displayName)"]
        if let pressure = sample.pressure {
            parts.append(String(format: "压感 %.3f", pressure))
        } else {
            parts.append("无压感")
        }
        if let tilt = sample.tilt {
            parts.append(String(format: "倾斜 (%.2f, %.2f)", tilt.x, tilt.y))
        } else {
            parts.append("无倾斜")
        }
        if let rotation = sample.rotation {
            parts.append(String(format: "旋转 %.1f°", rotation))
        }
        if proximity.isInProximity {
            parts.append(
                "数位板设备 \(proximity.deviceID) 笔序列号 \(proximity.uniqueID) 能力 0x\(String(proximity.capabilityMask, radix: 16))"
            )
        }
        return parts.joined(separator: " · ")
    }
}

/// 整页手写笔记：画布，开发用的工具条和测量面板。
///
/// 只需要一个 `InkRef` 和共用的 `InkLibrary`。切换笔记时按 `drawingID` 重新加载；
/// 正在写的一笔会先存进原来那份数据。
///
/// 撤销、重做走 ⌘Z / ⇧⌘Z。`showsDebugTools` 打开时才显示画布上方的工具条（撤销、重做、测量、
/// 复制测量数据、清空统计）和测量面板，给 App 只在 Debug 编译里出现的“调试”菜单用（docs/04 第 5.7 节）。
/// 保存失败的提示一直显示。
public struct InkNoteView: View {
    public let inkRef: InkRef
    public let library: InkLibrary
    public let isEditable: Bool
    public let showsDebugTools: Bool

    @State private var controller = InkCanvasController()
    @State private var loaded: LoadedInk?
    @State private var loadError: String?
    @State private var status: InkCanvasStatus?
    @State private var showsMeasurements = false

    public init(inkRef: InkRef, library: InkLibrary, isEditable: Bool = true, showsDebugTools: Bool = false) {
        self.inkRef = inkRef
        self.library = library
        self.isEditable = isEditable
        self.showsDebugTools = showsDebugTools
    }

    private var isReady: Bool { loaded?.drawingID == inkRef.drawingID }

    public var body: some View {
        VStack(alignment: .leading, spacing: NoteSpacing.md) {
            if showsDebugTools {
                toolbar
            } else if let error = library.lastSaveError {
                saveErrorLabel(error)
            }
            ZStack(alignment: .topTrailing) {
                InkCanvasRepresentable(
                    loaded: loaded,
                    isEditable: isEditable && isReady && loadError == nil,
                    controller: controller,
                    onChange: { drawingID, drawing in
                        library.save(drawing, for: drawingID)
                    },
                    onStatus: { newStatus in
                        status = newStatus
                    }
                )
                .aspectRatio(CGFloat(inkRef.width / max(inkRef.height, 1)), contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: NoteRadius.medium))
                .overlay(RoundedRectangle(cornerRadius: NoteRadius.medium).strokeBorder(NoteColor.separator))
                .overlay {
                    if let loadError {
                        ContentUnavailableView(
                            "无法打开手写内容", systemImage: "exclamationmark.triangle",
                            description: Text(loadError)
                        )
                        .background(NoteColor.contentBackground)
                    } else if !isReady {
                        ProgressView().controlSize(.small)
                    }
                }

                if showsDebugTools, showsMeasurements, let status {
                    measurementPanel(status)
                        .padding(NoteSpacing.sm)
                }
            }
        }
        .task(id: inkRef.drawingID) {
            await load()
        }
        .onDisappear {
            controller.finishActiveStroke()
        }
    }

    private func load() async {
        let drawingID = inkRef.drawingID
        loadError = nil
        do {
            let drawing = try await library.load(drawingID)
            // 等待期间切到了别的笔记：丢掉这次结果
            guard !Task.isCancelled, drawingID == inkRef.drawingID else { return }
            loaded = LoadedInk(
                drawingID: drawingID,
                drawing: drawing,
                canvasSize: CGSize(width: inkRef.width, height: inkRef.height),
                paper: inkRef.paper
            )
        } catch {
            guard !Task.isCancelled, drawingID == inkRef.drawingID else { return }
            loadError = error.localizedDescription
        }
    }

    private var toolbar: some View {
        HStack(spacing: NoteSpacing.sm) {
            Group {
                Button {
                    controller.undo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .help("撤销（⌘Z）")
                .disabled(!(status?.canUndo ?? false) || !isEditable)
                Button {
                    controller.redo()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                }
                .help("重做（⇧⌘Z）")
                .disabled(!(status?.canRedo ?? false) || !isEditable)
                Divider().frame(height: 16)
                Toggle(isOn: $showsMeasurements) {
                    Label("测量", systemImage: "gauge.with.dots.needle.33percent")
                }
                .toggleStyle(.button)
                .noteFillTint()
                .help("显示书写延迟和输入设备读数")
                Button {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(controller.measurementReport(), forType: .string)
                } label: {
                    Label("复制测量数据", systemImage: "doc.on.doc")
                }
                .help("把延迟分布和设备读数复制到剪贴板，手测时贴进报告")
                Button {
                    controller.resetLatency()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .help("清空延迟统计")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Spacer()

            if let error = library.lastSaveError {
                saveErrorLabel(error)
            } else if let status {
                Text("\(status.strokeCount) 笔")
                    .font(NoteFont.caption.font.monospacedDigit())
                    .foregroundStyle(NoteColor.secondaryText)
            }
        }
    }

    private func saveErrorLabel(_ error: String) -> some View {
        Label(error, systemImage: "exclamationmark.triangle")
            .font(NoteFont.caption.font)
            .foregroundStyle(NoteColor.danger)
    }

    private func measurementPanel(_ status: InkCanvasStatus) -> some View {
        VStack(alignment: .leading, spacing: NoteSpacing.xxs) {
            Text(InkSampleDescription.describe(status.lastSample, proximity: status.proximity))
            Text("事件→处理　\(status.latency.delivery.formatted)")
            Text("处理→提交　\(status.latency.processing.formatted)")
            Text("事件→提交　\(status.latency.eventToCommit.formatted)")
            Text("事件→估计上屏　\(status.latency.eventToEstimatedPresentation.formatted)")
            Text(
                String(
                    format: "回报率 %.0f Hz · 抬笔合并 %.2f ms · 整张重画 %.2f ms",
                    status.latency.eventRate, status.lastCommitMilliseconds, status.lastFullRenderMilliseconds))
            if status.latency.untrustedEventTimeCount > 0 {
                Text("时间戳不可信的事件 \(status.latency.untrustedEventTimeCount) 个，未计入“事件→”各项")
                    .foregroundStyle(NoteColor.warning)
            }
        }
        .font(NoteFont.caption.font.monospacedDigit())
        .padding(NoteSpacing.sm)
        .background(NoteMaterial.bar, in: RoundedRectangle(cornerRadius: NoteRadius.medium))
        .allowsHitTesting(false)
    }
}

/// 一次加载的结果。每次加载生成新的 token，画布据此判断要不要重新载入（用户写过之后不会被旧快照覆盖）。
struct LoadedInk: Equatable {
    let token = UUID()
    let drawingID: UUID
    let drawing: PKDrawing
    let canvasSize: CGSize
    let paper: PaperStyle
}

struct InkCanvasRepresentable: NSViewRepresentable {
    let loaded: LoadedInk?
    let isEditable: Bool
    let controller: InkCanvasController
    let onChange: (UUID, PKDrawing) -> Void
    let onStatus: (InkCanvasStatus) -> Void

    final class Coordinator {
        var appliedToken: UUID?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> InkCanvasView {
        let canvas = InkCanvasView()
        controller.canvas = canvas
        return canvas
    }

    func updateNSView(_ canvas: InkCanvasView, context: Context) {
        controller.canvas = canvas
        canvas.onDrawingChange = onChange
        canvas.onStatusChange = onStatus
        if let loaded, context.coordinator.appliedToken != loaded.token {
            context.coordinator.appliedToken = loaded.token
            canvas.load(
                loaded.drawing, documentID: loaded.drawingID, canvasSize: loaded.canvasSize, paper: loaded.paper)
        }
        if canvas.isEditable != isEditable {
            canvas.isEditable = isEditable
            canvas.window?.invalidateCursorRects(for: canvas)
        }
    }

    static func dismantleNSView(_ canvas: InkCanvasView, coordinator: Coordinator) {
        canvas.finishActiveStroke()
    }
}
