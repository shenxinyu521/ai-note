import Foundation
import GRDB
import SQLite3

/// 中文与中英混排分词共用的文本解码、字符分类与规范化工具。
enum TextNormalizer {
    /// 判断标量是否属于中日韩表意文字或假名/谚文区间。
    static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x4E00...0x9FFF,  // CJK Unified Ideographs
            0x3400...0x4DBF,  // CJK Extension A
            0xF900...0xFAFF,  // CJK Compatibility Ideographs
            0x20000...0x323AF,  // CJK Extensions B–I
            0x3040...0x309F,  // Hiragana
            0x30A0...0x30FF,  // Katakana
            0xAC00...0xD7AF:  // Hangul Syllables
            true
        default:
            false
        }
    }

    /// 判断标量是否属于非 CJK 的词字符（拉丁字母、数字、全角字母数字等）。
    static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        if isCJK(scalar) { return false }
        let normalized = foldFullwidthASCII(scalar)
        if normalized.value < 128 {
            let v = normalized.value
            return (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
        }
        return normalized.properties.isAlphabetic || normalized.properties.numericType != nil
    }

    /// 将全角 ASCII（U+FF01...U+FF5E）映射回半角 ASCII。
    static func foldFullwidthASCII(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        if scalar.value >= 0xFF01 && scalar.value <= 0xFF5E,
            let half = Unicode.Scalar(scalar.value - 0xFEE0)
        {
            return half
        }
        return scalar
    }

    /// 规范化英文/数字/拉丁词：全角转半角、大小写折叠、移除拉丁变音符号。
    static func normalizeWord(_ substring: Substring) -> String {
        if substring.utf8.allSatisfy({ $0 < 128 }) {
            var bytes = ContiguousArray<UInt8>()
            bytes.reserveCapacity(substring.utf8.count)
            for byte in substring.utf8 {
                if byte >= 0x41 && byte <= 0x5A {
                    bytes.append(byte &+ 32)
                } else {
                    bytes.append(byte)
                }
            }
            return String(decoding: bytes, as: UTF8.self)
        }

        var folded = String()
        folded.unicodeScalars.reserveCapacity(substring.unicodeScalars.count)
        for scalar in substring.unicodeScalars {
            folded.unicodeScalars.append(foldFullwidthASCII(scalar))
        }
        return folded.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// 规范化任意词元（保留 CJK 原字，对非 CJK 部分做全角/大小写/变音折叠）。
    static func normalizeMixedToken(_ substring: Substring) -> String {
        var result = String()
        result.reserveCapacity(substring.utf8.count)
        var nonCJKStart: String.Index?

        func flushNonCJK(upTo end: String.Index) {
            guard let start = nonCJKStart else { return }
            result.append(normalizeWord(substring[start..<end]))
            nonCJKStart = nil
        }

        var idx = substring.startIndex
        while idx < substring.endIndex {
            let scalar = substring.unicodeScalars[idx]
            if isCJK(scalar) {
                flushNonCJK(upTo: idx)
                result.unicodeScalars.append(scalar)
            } else if isWordScalar(scalar)
                || (nonCJKStart != nil && scalar.properties.generalCategory == .nonspacingMark)
            {
                if nonCJKStart == nil { nonCJKStart = idx }
            } else {
                flushNonCJK(upTo: idx)
            }
            idx = substring.unicodeScalars.index(after: idx)
        }
        flushNonCJK(upTo: substring.endIndex)
        return result
    }

    /// 从 FTS5 传入的 `(pText, nText)` 安全解码 UTF-8 字符串（不依赖末尾 NUL）。
    static func decodeUTF8(pText: UnsafePointer<CChar>?, nText: CInt) -> String {
        guard let pText, nText > 0 else { return "" }
        let raw = UnsafeRawPointer(pText).assumingMemoryBound(to: UInt8.self)
        let buffer = UnsafeBufferPointer(start: raw, count: Int(nText))
        return String(decoding: buffer, as: UTF8.self)
    }

    /// 调用 SQLite FTS5 的 `xToken` 回调上报一个词元及其原始文本字节偏移。
    static func emit(
        token: String,
        flags: CInt,
        byteStart: Int,
        byteEnd: Int,
        maxBytes: Int,
        context: UnsafeMutableRawPointer?,
        callback: FTS5TokenCallback
    ) -> CInt {
        guard !token.isEmpty else { return SQLITE_OK }
        let clampedStart = min(max(byteStart, 0), maxBytes)
        let clampedEnd = min(max(byteEnd, clampedStart), maxBytes)
        return token.withCString { cStr in
            let len = token.utf8.count
            return callback(
                context,
                flags,
                cStr,
                CInt(len),
                CInt(clampedStart),
                CInt(clampedEnd)
            )
        }
    }
}
