import SwiftUI

// NoteDesign：界面的设计变量（A-04 建立，C-11 按 docs/04 第 3 节定稿）。
//
// - `NoteColor`：颜色，按用途命名，一套固定的纸面暖色，浅色/深色/增强对比度自动切换。
// - `NoteFont`：字体，基于系统字体，中文自动回退到苹方。
// - `NoteSpacing`：间距刻度。
// - `NoteRadius`：圆角。
// - `NoteMaterial`：毛玻璃材质（只有 SwiftUI 版）。
//
// 颜色和字体都同时提供 SwiftUI 版（`.color`、`.font`）和 AppKit 版（`.nsColor`、`.nsFont`）。
// 用法和加新变量的规矩见 docs/02-技术架构.md 第 2 节末尾。

/// 间距刻度：`VStack`/`HStack` 的 `spacing`、`padding` 都从这里取。
///
/// `spacing: 0` 可以直接写；栏宽、窗口最小尺寸这类布局尺寸不算间距，不用这里的值。
public enum NoteSpacing {
    /// 2：紧挨着的两行，比如标题和它下面的摘要。
    public static let xxs: CGFloat = 2
    /// 4：同一组里的小元素，比如图标和文字。
    public static let xs: CGFloat = 4
    /// 8：同一组里的独立元素，比如一排标签、工具栏按钮。
    public static let sm: CGFloat = 8
    /// 12：相关的两组内容之间。
    public static let md: CGFloat = 12
    /// 16：区块之间，横幅的左右内边距。
    public static let lg: CGFloat = 16
    /// 24：内容区的页边距。
    public static let xl: CGFloat = 24
    /// 32：大区块之间。
    public static let xxl: CGFloat = 32

    /// 全部刻度，从小到大。
    public static let scale: [CGFloat] = [xxs, xs, sm, md, lg, xl, xxl]
}

/// 圆角（docs/04 第 3.6 节）。
public enum NoteRadius {
    /// 4：行内代码、高亮的底色，标签联想里的行。
    public static let small: CGFloat = 4
    /// 8：侧栏选中底色、图片、缩略图、横幅里的按钮、手写画布、M2 的代码块。
    public static let medium: CGFloat = 8
    /// 12：列表卡片、面板、弹层。
    public static let large: CGFloat = 12
}

/// 毛玻璃材质。只有 SwiftUI 版；AppKit 里用 `NSVisualEffectView`。
public enum NoteMaterial {
    /// 和工具栏一样的材质：底部面板。横幅改用状态色淡底（`dangerBackground`、`warningBackground`），不用毛玻璃。
    public static var bar: Material { .bar }
}
