import NoteCore
import SwiftUI

/// 占位的根视图，只用来证明依赖注入和数据订阅已经接通。
/// A-01 会用三栏界面（侧栏 / 笔记列表 / 编辑区）替换它。
struct RootView: View {
    @Environment(\.dependencies) private var dependencies
    @State private var notes: [Note] = []

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "note.text")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("工程骨架已就绪")
                .font(.title2)
            Text("已从仓库订阅到 \(notes.count) 篇笔记（内存示例数据）")
                .foregroundStyle(.secondary)
            List(notes) { note in
                Label(note.title, systemImage: note.isPinned ? "pin.fill" : icon(for: note.kind))
            }
            .frame(maxWidth: 420, maxHeight: 220)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            guard let repository = dependencies?.repository else { return }
            for await latest in repository.observeNotes(NoteQuery()) {
                notes = latest
            }
        }
    }

    private func icon(for kind: NoteKind) -> String {
        switch kind {
        case .document: "doc.text"
        case .handwriting: "pencil.tip"
        case .whiteboard: "rectangle.on.rectangle"
        }
    }
}
