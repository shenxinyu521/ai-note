import AppKit
import CoreText
import NoteDesign
import Testing

@Suite("NoteFont、间距与圆角")
struct NoteFontTests {
    @Test("每个字体遇到中文都回退到苹方", arguments: NoteFont.allCases)
    func chineseFallsBackToPingFang(token: NoteFont) {
        let text = "中文笔记" as CFString
        let fallback = CTFontCreateForString(token.nsFont, text, CFRange(location: 0, length: CFStringGetLength(text)))
        let name = CTFontCopyPostScriptName(fallback) as String
        #expect(name.contains("PingFang"), "\(token) 的中文回退字体是 \(name)")
    }

    @Test("字号层级从大到小：标题 > 整页标题 > 小标题 > 卡片标题 > 正文 > 摘要 > 提示 > 说明文字")
    func sizesFormHierarchy() {
        let sizes = [NoteFont.title, .pageTitle, .sectionTitle, .headline, .body, .snippet, .callout, .caption].map(
            \.nsFont.pointSize)
        #expect(sizes == sizes.sorted(by: >) && Set(sizes).count == sizes.count, "\(sizes)")
        #expect(NoteFont.monospaced.nsFont.pointSize == NoteFont.body.nsFont.pointSize)
    }

    @Test("docs/04 第 3.4 节的界面字号")
    func designSizes() {
        let expected: [NoteFont: CGFloat] = [
            .title: 30, .headline: 14, .body: 13, .snippet: 12.5, .callout: 12, .groupLabel: 11, .caption: 11,
        ]
        for (token, size) in expected {
            #expect(token.nsFont.pointSize == size, "\(token) 是 \(token.nsFont.pointSize)")
        }
        #expect(NoteFont.groupLabel.tracking == 1)
        #expect(NoteFont.caption.tracking == 0)
    }

    @Test("中文最小 11pt", arguments: NoteFont.allCases)
    func minimumSize(token: NoteFont) {
        #expect(token.nsFont.pointSize >= 11, "\(token) 只有 \(token.nsFont.pointSize)")
    }

    @Test("编辑器字号层级从大到小：标题 1 > 标题 2 > 标题 3 > 正文 > 列表序号 > 代码")
    func editorSizesFormHierarchy() {
        let sizes = [NoteFont.heading1, .heading2, .heading3, .editorBody, .listMarker, .editorCode].map(
            \.nsFont.pointSize)
        #expect(sizes == sizes.sorted(by: >) && Set(sizes).count == sizes.count, "\(sizes)")
    }

    @Test("编辑器标题是粗体，正文不是，代码是等宽的")
    func editorTraits() {
        for token in [NoteFont.heading1, .heading2, .heading3] {
            #expect(token.nsFont.fontDescriptor.symbolicTraits.contains(.bold), "\(token)")
        }
        #expect(!NoteFont.editorBody.nsFont.fontDescriptor.symbolicTraits.contains(.bold))
        #expect(NoteFont.editorCode.nsFont.isFixedPitch)
    }

    @Test("标题、卡片标题、分组标题是中粗，正文不是，等宽字体是等宽的")
    func traits() {
        func weight(_ token: NoteFont) -> CGFloat {
            let traits = token.nsFont.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any]
            return (traits?[.weight] as? CGFloat) ?? 0
        }
        for token in [NoteFont.title, .pageTitle, .headline, .groupLabel] {
            #expect(weight(token) >= NSFont.Weight.semibold.rawValue - 0.01, "\(token) 是 \(weight(token))")
        }
        #expect(weight(.body) < NSFont.Weight.medium.rawValue)
        #expect(weight(.snippet) < NSFont.Weight.medium.rawValue)
        #expect(NoteFont.monospaced.nsFont.isFixedPitch)
    }

    @Test("间距刻度和圆角从小到大，都是 2 的倍数")
    func spacingAndRadiusScales() {
        let spacing = NoteSpacing.scale
        #expect(spacing == spacing.sorted() && Set(spacing).count == spacing.count)
        #expect(spacing == [2, 4, 8, 12, 16, 24, 32])
        let radii = [NoteRadius.small, NoteRadius.medium, NoteRadius.large]
        #expect(radii == radii.sorted() && Set(radii).count == radii.count)
        #expect((spacing + radii).allSatisfy { $0.truncatingRemainder(dividingBy: 2) == 0 })
    }
}
