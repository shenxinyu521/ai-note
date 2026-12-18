import Foundation
import NoteCore

/// 首次启动（docs/04 第 5.10 节）：不弹欢迎窗口，第一次打开时建好“收件箱”和一篇“欢迎使用笔记”并选中它。
///
/// 记一个“已经初始化过”的标记：用户删掉欢迎笔记后不会再出现。没有标记、但笔记库里已经有东西的
/// （比如之前的开发版建过笔记）只补上标记，不插欢迎笔记。
@MainActor
enum FirstLaunch {
    static let defaultsKey = "library.didPrepareFirstLaunch"
    static let welcomeTitle = "欢迎使用笔记"

    /// - Returns: 这次新建的欢迎笔记；不是第一次启动、或者笔记库里已经有东西时为 nil。
    static func prepareIfNeeded(
        repository: any NoteRepository, defaults: UserDefaults
    ) async throws -> Note? {
        guard !defaults.bool(forKey: defaultsKey) else { return nil }
        // 先记下标记再干活：同时开两个窗口时只建一篇
        defaults.set(true, forKey: defaultsKey)
        do {
            let notebooks = try await repository.notebooks()
            let notes = try await repository.notes(in: NoteQuery(scope: .all))
            let trashed = try await repository.notes(in: NoteQuery(scope: .trash))
            guard notebooks.isEmpty, notes.isEmpty, trashed.isEmpty else { return nil }
            let inbox = try await DefaultNotebook.resolve(in: repository)
            let note = Note(notebookID: inbox.id, kind: .document, title: welcomeTitle)
            try await repository.create(note, blocks: welcomeBlocks(for: note.id))
            return note
        } catch {
            // 没建成就去掉标记，下次启动再试
            defaults.set(false, forKey: defaultsKey)
            throw error
        }
    }

    /// 欢迎笔记的正文，照设计稿写（C-08 定稿）：快速记录怎么用、Markdown 快捷输入、图片、数据存在本机、
    /// 删除后能在废纸篓找回，最后两个待办。里面提到的快速记录（C-19）、高亮（C-13）、拖边角调图片大小（C-15）、
    /// 废纸篓 30 天（C-18）都是 M1 的任务，M1 发布时都有。
    static func welcomeBlocks(for noteID: NoteID) -> [Block] {
        let contents: [BlockContent] = [
            .paragraph(text("这是你的第一篇笔记。看完可以直接删掉，它会先进废纸篓，30 天内都能找回来。")),
            .heading(level: 2, text: "随时记"),
            .paragraph(text("在任何 App 里按 ", .code("⌃⌥N"), " 打开快速记录，写完按 ", .code("⌘↩"), " 存进“收件箱”。菜单栏的图标也能打开它。")),
            .heading(level: 2, text: "边写边排版"),
            .bulletItem(text("行首输入 ", .code("## "), " 变成标题，", .code("- "), " 变成列表，", .code("[] "), " 变成待办")),
            .bulletItem(text("选中文字按 ", .code("⌘B"), " 加粗，", .code("⇧⌘H"), " 高亮")),
            .bulletItem(text("图片直接粘贴或者拖进来，拖边角调大小")),
            .heading(level: 2, text: "数据在你自己的 Mac 上"),
            .paragraph(text("笔记存在这台 Mac 里，不联网也能用。删掉的笔记在废纸篓里放 30 天。")),
            .todo(checked: false, text: "新建一个自己的笔记本（⇧⌘N）"),
            .todo(checked: false, text: "试一下快速记录（⌃⌥N）"),
        ]
        var previousKey: String?
        return contents.map { content in
            let key = SortKey.between(previousKey, nil)
            previousKey = key
            return Block(noteID: noteID, sortKey: key, content: content)
        }
    }

    /// 正文里的一段字：普通的，或者行内代码
    enum Piece: ExpressibleByStringLiteral {
        case plain(String)
        case code(String)

        init(stringLiteral value: String) { self = .plain(value) }
    }

    private static func text(_ pieces: Piece...) -> RichText {
        RichText(
            runs: pieces.map { piece in
                switch piece {
                case .plain(let plain): TextRun(plain)
                case .code(let code): TextRun(code, marks: [.code])
                }
            })
    }
}
