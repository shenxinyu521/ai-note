import AppKit
import Observation

/// 当前窗口的正文有没有焦点。菜单栏的“格式”菜单只在正文有焦点时可用：
/// 焦点在侧栏、列表、标题里时按 ⌘B 之类不该悄悄改掉正文。
@MainActor
@Observable
public final class EditorFocus {
    public static let shared = EditorFocus()

    /// 主窗口（key window）的第一响应者是可编辑的正文
    public private(set) var isBodyFocused = false

    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated { EditorFocus.shared.refresh() }
                })
        }
    }

    /// 焦点换了以后再读：`becomeFirstResponder`、`resignFirstResponder` 里窗口的第一响应者还没换过来
    func refreshSoon() {
        DispatchQueue.main.async { MainActor.assumeIsolated { self.refresh() } }
    }

    func refresh() {
        let focused = (NSApp.keyWindow?.firstResponder as? BlockTextView)?.isEditable == true
        if isBodyFocused != focused { isBodyFocused = focused }
    }
}
