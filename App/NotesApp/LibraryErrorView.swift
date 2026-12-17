import AppKit
import NoteDesign
import NoteStore
import SwiftUI

/// 笔记库打不开时，整个窗口显示这一页并停在这里（docs/04 第 5.11 节）。
/// App 不会新建空库，用户只能复制错误信息、去访达里看看，或者退出。
struct LibraryErrorView: View {
    let error: NoteLibraryOpenError

    var body: some View {
        VStack(spacing: NoteSpacing.md) {
            Image(systemName: "exclamationmark.triangle")
                .resizable()
                .scaledToFit()
                .fontWeight(.light)
                .frame(width: 34, height: 30)
                .foregroundStyle(NoteColor.danger)
                .accessibilityHidden(true)

            Text(title)
                .font(NoteFont.pageTitle.font)
                .foregroundStyle(NoteColor.primaryText)
                .padding(.top, NoteSpacing.xs)

            Text(message)
                .font(NoteFont.body.font)
                .foregroundStyle(NoteColor.secondaryText)
                .multilineTextAlignment(.center)
                .lineSpacing(NoteSpacing.xxs)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 440)

            // 文件路径和错误信息：等宽字，可以选中复制
            Text(details)
                .font(NoteFont.caption.font.monospaced())
                .foregroundStyle(NoteColor.secondaryText)
                .multilineTextAlignment(.center)
                .lineSpacing(NoteSpacing.xxs)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(NoteSpacing.md)
                .frame(maxWidth: 460)
                .background(NoteColor.codeBackground, in: RoundedRectangle(cornerRadius: NoteRadius.medium))
                .padding(.vertical, NoteSpacing.xs)

            HStack(spacing: NoteSpacing.md) {
                Button("复制错误信息") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("\(title)\n\(details)", forType: .string)
                }
                Button("在访达中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([existingAncestor(of: error.url)])
                }
                Button("退出") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.borderedProminent)
                .noteFillTint()
                .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .padding(NoteSpacing.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(NoteColor.contentBackground)
    }

    private var title: String {
        switch error {
        case .cannotCreate: "没能新建笔记库"
        case .cannotOpen, .newerVersion: "笔记库打不开"
        }
    }

    private var message: String {
        switch error {
        case .cannotCreate:
            "第一次打开时要在这台 Mac 上新建笔记库，但没有建成。这里原来没有笔记，不会丢任何内容。请检查磁盘空间后重新打开 App。"
        case .cannotOpen:
            "数据库文件可能损坏了，或者 App 没有权限读取它。为了不覆盖原来的数据，App 没有新建空的笔记库。"
        case .newerVersion:
            "这个笔记库是用更新版本的 App 写过的，当前版本不认识。为了不覆盖原来的数据，App 没有新建空的笔记库。请用新版本的 App 打开。"
        }
    }

    private var details: String {
        "\(error.url.path)\n\(error.reason)"
    }

    /// 文件不存在时（比如新建库失败），在访达里显示最近一个存在的上级目录。
    private func existingAncestor(of url: URL) -> URL {
        var current = url
        while !FileManager.default.fileExists(atPath: current.path), current.pathComponents.count > 1 {
            current = current.deletingLastPathComponent()
        }
        return current
    }
}

#Preview("打不开") {
    LibraryErrorView(
        error: .cannotOpen(
            database: NoteLibrary.databaseURL(in: NoteLibrary.defaultDirectory),
            reason: "SQLite 错误 26：file is not a database")
    )
    .frame(width: 900, height: 600)
}

#Preview("版本更新") {
    LibraryErrorView(
        error: .newerVersion(
            database: NoteLibrary.databaseURL(in: NoteLibrary.defaultDirectory), unknownMigrations: ["v2-fts"])
    )
    .frame(width: 900, height: 600)
}
