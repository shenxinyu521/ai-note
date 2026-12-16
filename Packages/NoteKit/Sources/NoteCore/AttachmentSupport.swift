import CryptoKit
import Foundation
import UniformTypeIdentifiers

// 各个 AttachmentStore 实现共用的小工具。`package` 级别：只给本包的实现用，不是契约的一部分。

extension AttachmentRef {
    /// SHA-256 摘要转成 ref 里用的 64 位十六进制小写字符串。
    package static func hexString(_ digest: SHA256.Digest) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(SHA256.byteCount * 2)
        for byte in digest {
            bytes.append(digits[Int(byte >> 4)])
            bytes.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// 是不是合法的 sha256：64 位十六进制小写。
    /// ref 可能来自同步或损坏的数据，用它拼文件路径前必须先检查，防止 "../" 之类的路径穿越。
    package static func isValidSHA256(_ value: String) -> Bool {
        let utf8 = value.utf8
        return utf8.count == SHA256.byteCount * 2
            && utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// 按扩展名推断 MIME 类型；推断不出时为 `application/octet-stream`。
    package static func mimeType(forFileExtension fileExtension: String) -> String {
        UTType(filenameExtension: fileExtension)?.preferredMIMEType ?? "application/octet-stream"
    }
}
