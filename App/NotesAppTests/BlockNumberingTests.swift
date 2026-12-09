import Foundation
import NoteCore
import Testing

@testable import NotesApp

@Suite("有序列表编号")
struct BlockNumberingTests {
    private func block(_ content: BlockContent) -> Block {
        Block(noteID: UUID(), sortKey: "V", content: content)
    }

    @Test func numbersRestartAfterOtherBlocks() {
        let blocks = [
            block(.numberedItem("一")), block(.numberedItem("二")), block(.paragraph("隔开")),
            block(.numberedItem("重新开始")), block(.bulletItem("无序")), block(.numberedItem("又一次")),
        ]
        #expect(BlockNumbering.listNumbers(for: blocks) == [1, 2, 1, 1, 1, 1])
    }

    @Test func emptyInputGivesEmptyOutput() {
        #expect(BlockNumbering.listNumbers(for: []).isEmpty)
    }
}
