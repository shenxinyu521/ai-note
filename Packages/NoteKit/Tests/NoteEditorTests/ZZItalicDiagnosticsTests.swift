import AppKit
import CoreText
import Foundation
import NoteDesign
import Testing

/// 临时诊断（C-13 审阅第 2 条）：macOS 26 上中文斜体不倾斜，打出各种做法实际排版用的字体和矩阵。确认后删掉。
@Suite("ZZ 斜体诊断")
@MainActor
struct ZZItalicDiagnosticsTests {
    private func runFont(_ string: NSAttributedString) -> String {
        let line = CTLineCreateWithAttributedString(string as CFAttributedString)
        guard let run = (CTLineGetGlyphRuns(line) as? [CTRun])?.first,
            let value = (CTRunGetAttributes(run) as? [CFString: Any])?[kCTFontAttributeName]
        else { return "no run" }
        let font = value as! CTFont
        let m = CTFontGetMatrix(font)
        return "\(CTFontCopyPostScriptName(font) as String) c=\(m.c)"
    }

    private func keys(_ descriptor: CTFontDescriptor) -> String {
        let attrs = CTFontDescriptorCopyAttributes(descriptor) as NSDictionary
        let matrix = attrs[kCTFontMatrixAttribute as String] != nil
        return "keys=\((attrs.allKeys as? [String] ?? []).sorted()) hasMatrix=\(matrix)"
    }

    @Test func dump() {
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let base = NSFont.systemFont(ofSize: 16)
        var skew = CGAffineTransform(a: 1, b: 0, c: NoteFont.italicObliqueness, d: 1, tx: 0, ty: 0)
        let fallback = CTFontCreateForString(base as CTFont, "中" as CFString, CFRange(location: 0, length: 1))
        let fallbackName = CTFontCopyPostScriptName(fallback) as String
        print("ZZDIAG os=\(os) fallbackForString=\(fallbackName)")
        print("ZZDIAG upright 中 → \(runFont(NSAttributedString(string: "中", attributes: [.font: base])))")

        // V0：现在的做法（NoteFont.editorInline 的 cascadeList，描述来自 CTFontCopyFontDescriptor(倾斜字体)）
        let current = NoteFont.editorInline(base, bold: false, italic: true)
        let cascade = (current.fontDescriptor.fontAttributes[.cascadeList] as? [NSFontDescriptor]) ?? []
        for (i, d) in cascade.enumerated() { print("ZZDIAG V0 cascade[\(i)] \(keys(d as CTFontDescriptor))") }
        print("ZZDIAG V0 current italic 中 → \(runFont(NSAttributedString(string: "中", attributes: [.font: current])))")

        let skewed = CTFontCreateCopyWithAttributes(fallback, 16, &skew, nil)
        print("ZZDIAG skewed font itself c=\(CTFontGetMatrix(skewed).c) desc \(keys(CTFontCopyFontDescriptor(skewed)))")

        // V1：用名字加矩阵属性自己拼描述，再放进 cascadeList
        let matrixData = withUnsafeBytes(of: &skew) { Data($0) } as CFData
        let ctDesc = CTFontDescriptorCreateWithAttributes(
            [kCTFontNameAttribute: fallbackName, kCTFontMatrixAttribute: matrixData] as CFDictionary)
        print("ZZDIAG V1 desc \(keys(ctDesc))")
        let italicBase =
            NSFont(
                descriptor: base.fontDescriptor.withSymbolicTraits(.italic), size: 16) ?? base
        let v1 = NSFont(
            descriptor: italicBase.fontDescriptor.addingAttributes([.cascadeList: [ctDesc as NSFontDescriptor]]),
            size: 16)!
        print("ZZDIAG V1 cascade(name+matrix) 中 → \(runFont(NSAttributedString(string: "中", attributes: [.font: v1])))")

        // V2：中文直接用倾斜的字体（不靠回退）
        print(
            "ZZDIAG V2 explicit skewed CTFont 中 → \(runFont(NSAttributedString(string: "中", attributes: [.font: skewed as NSFont]))))"
        )
        let v2b = NSFont(descriptor: ctDesc as NSFontDescriptor, size: 16)
        print(
            "ZZDIAG V2b NSFont(desc name+matrix) c=\(v2b.map { CTFontGetMatrix($0 as CTFont).c } ?? -1) 中 → \(v2b.map { runFont(NSAttributedString(string: "中", attributes: [.font: $0])) } ?? "nil")"
        )

        // V3：在现在的描述上补矩阵属性
        let v3desc = CTFontDescriptorCreateCopyWithAttributes(
            CTFontCopyFontDescriptor(skewed), [kCTFontMatrixAttribute: matrixData] as CFDictionary)
        let v3 = NSFont(
            descriptor: italicBase.fontDescriptor.addingAttributes([.cascadeList: [v3desc as NSFontDescriptor]]),
            size: 16)!
        print("ZZDIAG V3 desc \(keys(v3desc))")
        print(
            "ZZDIAG V3 cascade(copy+matrix) 中 → \(runFont(NSAttributedString(string: "中", attributes: [.font: v3]))))")

        // V4：.obliqueness 属性（AppKit 层），CTLine 看不到，只作对照
        print(
            "ZZDIAG V4 obliqueness 中 → \(runFont(NSAttributedString(string: "中", attributes: [.font: italicBase, .obliqueness: 0.2]))))"
        )
    }
}
