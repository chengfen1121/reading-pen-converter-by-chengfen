import Foundation

/// Read-only identification of the XDR routed container. Book/install metadata
/// and the private audio payload are independent capabilities.
public struct XDRPackageInfo: Codable, Sendable {
    public let container: String
    public let coverOID: UInt32?
    public let contentNumber: UInt32?
    public let bookCode: UInt32?
    public let preferredExtension: String?
    public let candidateSlots: [Int]

    public static func read(_ data: Data) throws -> Self {
        guard data.count >= 0x183, data.suffix(4).elementsEqual("EOID".utf8) else {
            throw PenError.invalid("小达人包过短或缺少 EOID 尾标记。")
        }
        if data.prefix(3).elementsEqual("UNB".utf8) {
            let id = String(decoding: data[0x3f..<0x5f], as: UTF8.self)
            guard id.range(of: #"^[0-9a-fA-F]{32}$"#, options: .regularExpression) != nil else {
                throw PenError.invalid("UNB 标识字段不完整。")
            }
            let book = try data.u16(0x5f), content = try data.u16(0x8d) ^ data.u16(0xa1)
            return .init(container: "UNB", coverOID: nil, contentNumber: UInt32(content),
                         bookCode: UInt32(book), preferredExtension: book == 0 ? "dar" : "das", candidateSlots: [])
        }
        let smart = data.prefix(3).elementsEqual("deb".utf8)
        if !smart {
            let id = String(decoding: data[0xc8..<0xee], as: UTF8.self)
            guard [2, 3].contains(data[0x154]), try data.u16(0x14a) == 1,
                  id.range(of: #"^\{[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\}$"#,
                           options: .regularExpression) != nil else {
                throw PenError.invalid("未识别的小达人 DAB 头部。")
            }
        }
        let book = try data.u32(0x150), cover = try data.u32(0x14c)
        let slots = (1...999).filter { slot in
            let base = smart ? (slot <= 302 ? 0xfece : 0xfae6) : 0xdac0
            return UInt32(base + slot) == book
        }
        return .init(container: smart ? "DAB deb" : "DAB 普通 v\(data[0x154])",
                     coverOID: smart && (1...65535).contains(cover) ? cover : nil,
                     contentNumber: smart ? nil : try data.u32(0x17b),
                     bookCode: book == .max ? nil : book,
                     preferredExtension: smart ? "das" : "dar", candidateSlots: slots)
    }
}
