import Foundation

/// Firmware-backed subset, not a claim that every v11 book has these controls.
public enum BNFTemplateProfile {
    public static let identifier = "p19171-v11-single-group-bank"
    public static let selectorBehavior = "当前 v11 单组模板的两个选择器保留为组 0 / bank 0，均无提示音；跨格式音频导出若省略它们，不代表设备控制行为等价。"
    static let legacyContentCodes: ClosedRange<UInt32> = 1...99997

    static func validateV10(_ data: Data, book: BNFBook, codec: BNFCodec) throws {
        let fail = PenError.invalid("BNF v10 模板须符合已验证的单组、低位码正文布局。")
        guard try data.u16(0) == 10, try data.u32(8) == .max, try data.u32(12) == 0x03ff_ffff,
              try data.u16(0xd4) == 0, book.ranges.count == 1,
              book.ranges[0].start == 1, book.ranges[0].end == 99999,
              book.layout.commandCount == 99999,
              book.layout.mediaTableOrigin == book.layout.bodyStart + 1024,
              book.commands.dropLast(3).allSatisfy({ $0.type == 2 || $0.isHighFlagged }) else { throw fail }
        let controls: [(UInt16, UInt16)] = [(3, 0), (30, 0), (10, .max)]
        for (row, (type, tail)) in zip(book.commands.suffix(3), controls) {
            guard row.type == type, row.reference == .max, row.randomWord == .max, row.trailingWord == tail else { throw fail }
        }
        let bodyStart = book.layout.bodyStart
        let body = try codec.decodePage(data.readingSlice(bodyStart, 512), absoluteOffset: bodyStart)
        guard try body.u16(0) == 512, try body.u16(2) == 0x6666,
              try body.u32(4) == .max, try body.u16(8) == .max,
              let finalMedia = book.media.last else { throw fail }
        let mediaEnd = finalMedia.offset + finalMedia.allocationLength
        let afterMedia = book.layout.playlistOrigin ?? book.layout.commandOrigin
        guard mediaEnd == afterMedia, afterMedia <= book.layout.commandOrigin else { throw fail }
        let pointer = try codec.headerBlock(data.readingSlice(16, 16), decrypt: true)
        let base = Int(try pointer.u16(0))
        let first = try codec.headerBlock(data.readingSlice(base, 512), decrypt: true)
        let header = try codec.headerBlock(data.readingSlice(base + Int(try first.u16(0)), 512), decrypt: true)
        let table = Data(header[0x36..<0x72].enumerated().map { $0.offset < 40 ? $0.element ^ 0xac : $0.element })
        let selector = Int(try table.u32(4))
        guard selector < 15 else { throw fail }
        let key = try table.u32(selector * 4)
        for (offset, value) in [(4, UInt16(1)), (0x62, 12), (0x15c, 1), (0x15e, 0)] {
            guard try header.u16(offset) &- UInt16(truncatingIfNeeded: key) == value else { throw fail }
        }
        for offset in [0xc, 0x14, 0x18, 0x20, 0x6c] {
            guard try header.u32(offset) &- key == .max else { throw fail }
        }
        guard try header.u32(0x64) &- key == 0x03ff_ffff, try header.u32(0x68) &- key == 1 else { throw fail }
    }

    public static func validate(_ data: Data) throws {
        let data = Data(data)
        try validateSingleGroup(data, book: BNFBook(data: data), selectors: 1...2)
    }

    /// Some existing v11 books put the group and bank selectors at 100
    /// and 200. This is a read-only registration check. The writer and
    /// audio importer must still require the original 1/2 template.
    static func validateSpacedSelectorsForRegistration(_ data: Data, book: BNFBook) throws {
        try validateSingleGroup(data, book: book, selectors: 100...200)
    }

    private static func validateSingleGroup(_ data: Data, book: BNFBook, selectors: ClosedRange<UInt32>) throws {
        func fail() -> PenError { .invalid("BNF 模板不符合已验证的 v11 单组单 bank 条件；不能安全重建布局。") }
        guard data.count >= 512, try data.u16(0) == 11,
              try data.u32(8) == .max, try data.u32(12) == .max else { throw fail() }
        let codec = book.codec
        let pointer = try codec.headerBlock(data.subdata(in: 16..<32), decrypt: true)
        let firstBase = Int(try pointer.u16(0))
        guard firstBase >= 512, firstBase <= data.count - 512 else { throw fail() }
        let first = try codec.headerBlock(data.subdata(in: firstBase..<firstBase+512), decrypt: true)
        let secondBase = firstBase + Int(try first.u16(0))
        guard secondBase >= firstBase + 512, secondBase <= data.count - 512 else { throw fail() }
        let header = try codec.headerBlock(data.subdata(in: secondBase..<secondBase+512), decrypt: true)
        let table = Data(header[0x36..<0x72].enumerated().map { $0.offset < 40 ? $0.element ^ 0xac : $0.element })
        let selector = Int(try table.u32(4))
        guard selector < 15 else { throw fail() }
        let key = try table.u32(selector * 4)
        func field16(_ p: Int) throws -> UInt16 { UInt16(truncatingIfNeeded: UInt32(try header.u16(p)) &- key) }
        func field32(_ p: Int) throws -> UInt32 { try header.u32(p) &- key }
        guard try field16(4) == 1, try field16(0x62) == 12,
              try field16(0x15c) == 1, try field16(0x15e) == 0,
              try field32(0x68) == selectors.lowerBound else { throw fail() }
        for p in [0xc,0x14,0x18,0x20,0x64,0x6c] {
            guard try field32(p) == .max else { throw fail() }
        }
        let start = book.layout.bodyStart
        let body = try codec.decodePage(data.subdata(in: start..<start+512), absoluteOffset: start)
        guard try body.u16(0) == 512, try body.u16(2) == 0x6666,
              try body.u32(4) == .max, try body.u16(8) == .max,
              book.ranges.count == 2, book.ranges[0].start == selectors.lowerBound,
              book.ranges[0].end == selectors.upperBound,
              book.ranges[1].start >= 100000,
              try data.u16(0xd4) == 1, try data.u32(0xd6) == book.ranges[1].start,
              try data.u32(0xda) == book.ranges[1].end,
              book.commands.count >= selectors.count + 2 else { throw fail() }
        // BNFBook also validates this preamble; keep the template contract explicit.
        let rangePage = try codec.decodePage(data.subdata(in: start+512..<start+1024), absoluteOffset: start+512)
        guard rangePage.prefix(14) == BNFBook.rangeMarker else { throw fail() }
        // The two actual selector rows, including opaque fields, must match.
        let last = selectors.count - 1
        guard book.commands[1..<last].allSatisfy(\.isHighFlagged) else { throw fail() }
        for (index, type) in [(0, UInt16(30)), (last, UInt16(3))] {
            let row = book.commands[index]
            guard row.oid == selectors.lowerBound + UInt32(index), row.type == type,
                  row.reference == .max, row.randomWord == .max, row.trailingWord == 0 else { throw fail() }
        }
        guard let end = book.commands.last, end.oid == nil, end.type == 10,
              end.reference == .max, end.randomWord == .max, end.trailingWord == .max else { throw fail() }
    }
}
