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

    @Test("字号层级从大到小：标题 > 小标题 > 正文 > 提示 > 次要标题 > 说明文字 ≥ 小号说明文字")
    func sizesFormHierarchy() {
        let sizes = [NoteFont.title, .sectionTitle, .body, .callout, .subheadline, .caption].map(\.nsFont.pointSize)
        #expect(sizes == sizes.sorted(by: >) && Set(sizes).count == sizes.count, "\(sizes)")
        #expect(NoteFont.caption.nsFont.pointSize >= NoteFont.captionSmall.nsFont.pointSize)
        #expect(NoteFont.headline.nsFont.pointSize == NoteFont.body.nsFont.pointSize)
        #expect(NoteFont.monospaced.nsFont.pointSize == NoteFont.body.nsFont.pointSize)
    }

    @Test("标题和加粗正文是粗体，等宽字体是等宽的")
    func traits() {
        #expect(NoteFont.title.nsFont.fontDescriptor.symbolicTraits.contains(.bold))
        #expect(NoteFont.headline.nsFont.fontDescriptor.symbolicTraits.contains(.bold))
        #expect(!NoteFont.body.nsFont.fontDescriptor.symbolicTraits.contains(.bold))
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
