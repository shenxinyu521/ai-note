import NoteCore
import SwiftUI

struct NoteListView: View {
    @Bindable var model: AppShellModel

    var body: some View {
        Group {
            if model.notes.isEmpty {
                emptyState
            } else {
                List(selection: $model.selectedNoteID) {
                    ForEach(model.notes) { note in
                        NoteRowView(
                            note: note,
                            displayTitle: model.displayTitle(for: note),
                            notebookName: model.notebookName(for: note.notebookID),
                            snippet: model.searchSnippets[note.id]
                        )
                        .tag(note.id)
                        .contextMenu { noteContextMenu(note) }
                    }
                }
                .listStyle(.inset)
            }
        }
        .navigationTitle(model.navigationTitle)
        .navigationSubtitle("\(model.notes.count) 篇笔记")
        .navigationSplitViewColumnWidth(min: 220, ideal: 280, max: 400)
    }

    @ViewBuilder
    private var emptyState: some View {
        if !model.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ContentUnavailableView.search(text: model.searchText)
        } else if model.activeDestination == .trash {
            ContentUnavailableView(
                "废纸篓为空",
                systemImage: "trash",
                description: Text("删除的笔记会在这里保留 30 天。")
            )
        } else {
            ContentUnavailableView {
                Label("暂无笔记", systemImage: "note.text")
            } description: {
                Text("按下 ⌘N 新建一篇文字笔记。")
            } actions: {
                Button("新建笔记") {
                    Task { await model.createNote(kind: .document) }
                }
            }
        }
    }

    @ViewBuilder
    private func noteContextMenu(_ note: Note) -> some View {
        if note.isTrashed {
            Button("恢复笔记") {
                Task { await model.restore(note.id) }
            }
            Divider()
            Button("永久删除…", role: .destructive) {
                model.pendingPermanentDelete = note
            }
        } else {
            Button(note.isPinned ? "取消置顶" : "置顶") {
                Task { await model.togglePin(note.id) }
            }
            Divider()
            Button("移至废纸篓", role: .destructive) {
                Task { await model.moveToTrash(note.id) }
            }
        }
    }
}

private struct NoteRowView: View {
    let note: Note
    let displayTitle: String
    let notebookName: String?
    let snippet: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if note.isPinned, !note.isTrashed {
                    Image(systemName: "pin.fill")
                        .font(.caption)
                        .foregroundStyle(.tint)
                } else {
                    Image(systemName: note.kind.systemImage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(displayTitle.isEmpty ? "未命名笔记" : displayTitle)
                    .font(.headline)
                    .lineLimit(1)
            }

            if let snippet, !snippet.isEmpty {
                Text(snippet)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            HStack(spacing: 6) {
                Text(note.updatedAt, format: .dateTime.month().day().hour().minute())
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                if let notebookName {
                    Text(notebookName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if !note.tags.isEmpty {
                    Text(note.tags.sorted().prefix(2).map { "#\($0)" }.joined(separator: " "))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 3)
    }
}
