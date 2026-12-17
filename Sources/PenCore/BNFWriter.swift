import Foundation

/// Rebuilds verified single-group layouts using native templates.
public enum BNFWriter {
    public static let templateProfile = BNFTemplateProfile.identifier
    public static let limitations = [
        "模板配置：" + BNFTemplateProfile.identifier,
        BNFTemplateProfile.selectorBehavior,
        "新音频记录固定使用播放模式 1，保留列表顺序；原轮换或随机播放行为不保留。",
        "实验性小时候的🐸 v11 新布局写出，仅接受通过单组单 bank 字段验证的模板；尚未实机验证。",
        "数值点读码和播放顺序保留，不保证另一品牌能识别原书纸面点阵。",
        "保留模板的未知书籍身份及设备字段，尚未证明与原模板同时装笔时不会发生识别冲突。",
        "当前 v11 模板的点读码 1 / 2 是选择组 0 的无音频控制；保留这两行，输入码段未映射点写成无音频记录。"
    ]

    public static func write(template: Data, points: [BNLWritePoint], audio: [Data]) throws -> Data {
        try write(template: template, points: points, audio: audio, playbackModes: [:])
    }

    static func write(template supplied: Data?, points: [BNLWritePoint], audio sourceAudio: [Data],
                      playbackModes: [UInt32: UInt16], legacyV10: Bool = false, babyBusBookID: UInt32? = nil) throws -> Data {
        let ordered = points.sorted { $0.code < $1.code }
        guard let first = ordered.first, let last = ordered.last,
              Set(ordered.map(\.code)).count == ordered.count,
              UInt64(last.code) - UInt64(first.code) < 1_000_000,
              !sourceAudio.isEmpty, sourceAudio.count <= 65535,
              ordered.allSatisfy({ $0.mediaIDs.count <= 30 && $0.mediaIDs.allSatisfy { sourceAudio.indices.contains($0) } })
        else { throw PenError.invalid("BNF 输入码段或播放表不受支持。") }
        let template: Data, codec: BNFCodec, book: BNFBook?
        let writeRanges: [ClosedRange<UInt32>]
        let g3 = !legacyV10 && (babyBusBookID != nil || supplied.map(BabyBusG3.hasSignature) == true)
        if g3 {
            if let supplied {
                let data = Data(supplied)
                try BabyBusG3.validate(data, book: BNFBook(data: data))
            }
            if let id = babyBusBookID, id == 0 || id == .max {
                throw PenError.invalid("宝宝巴士 G3 书号不能为 0 或 4294967295，可留空自动分配。")
            }
            // Original templates contain unreferenced music and old commands.
            // Start with the normalized prefix, never the original body.
            template = BabyBusG3.header
            codec = try BNFCodec(fileHeader: template)
            book = nil
            writeRanges = try BabyBusG3.ranges(for: ordered)
        } else {
            guard let supplied, babyBusBookID == nil else { throw PenError.invalid("BNF 目标需要对应版本的模板。") }
            template = Data(supplied)
            let original = try BNFBook(data: template)
            book = original
            codec = original.codec
            if legacyV10 {
                try BNFTemplateProfile.validateV10(template, book: original, codec: codec)
                let range = BNFTemplateProfile.legacyContentCodes
                guard range.contains(first.code), range.contains(last.code),
                      playbackModes.values.allSatisfy({ $0 == 1 }) else {
                    throw PenError.invalid("BNF v10 目标支持 1–99997 的正文码和顺序播放，请核对目标笔的实测码表。")
                }
                writeRanges = [range]
            } else {
                try BNFTemplateProfile.validate(template)
                guard first.code >= 100000 else { throw PenError.invalid("通用 BNF v11 正文码须至少为 100000。宝宝巴士 G3 请选「\(BabyBusG3.title)」。") }
                writeRanges = [first.code...last.code]
            }
        }
        let audio = try sourceAudio.map { bytes in
            guard let bounds = MP3Structure.bounds(bytes), bounds.contentEnd <= Int(UInt32.max) else {
                throw PenError.invalid("BNF 音频必须为完整 MP3。")
            }
            let content = bounds.padding == 0 ? bytes : Data(bytes.prefix(bounds.contentEnd))
            _ = try MP3Decoder.validate(content)
            return content
        }
        func aligned(_ n: Int) -> Int { (n + 511) / 512 * 512 }
        func read(_ q: Int, _ n: Int) throws -> Data {
            var bytes = Data()
            for page in stride(from: q / 512 * 512, to: aligned(q + n), by: 512) {
                bytes.append(try codec.decodePage(template.subdata(in: page..<(page + 512)), absoluteOffset: page))
            }
            return bytes.subdata(in: (q % 512)..<(q % 512 + n))
        }
        func put32(_ data: inout Data, _ at: Int, _ value: UInt32) {
            for i in 0..<4 { data[at+i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
        }
        func put16(_ data: inout Data, _ at: Int, _ value: UInt16) {
            data[at] = UInt8(truncatingIfNeeded: value); data[at+1] = UInt8(truncatingIfNeeded: value >> 8)
        }
        guard let start = codec.bodyStart else { throw PenError.invalid("BNF 缺少正文位置。") }
        let count = writeRanges.reduce(0) { $0 + $1.count }
        let byCode = Dictionary(uniqueKeysWithValues: ordered.map { ($0.code, $0.mediaIDs) })
        var bodyHeader = try read(start, 512)
        let prototypeData: Data, tail: Data
        var rangeHeader: Data, legacyEmpty: Data?
        var playlist = Data(), rows = Data()
        if let book {
            guard let prototype = book.commands.first(where: { $0.type == 2 }),
                  let terminal = book.commands.last, terminal.type == 10 else {
                throw PenError.invalid("BNF 模板缺少音频命令或结束记录。")
            }
            prototypeData = try read(prototype.offset, 12)
            let tailLength = legacyV10 ? 36 : 12
            tail = try read(terminal.offset + 12 - tailLength, tailLength)
            rangeHeader = try read(start + Int(bodyHeader.u16(0)), 512)
            if legacyV10 {
                legacyEmpty = try book.commands.first(where: \.isHighFlagged).map { try read($0.offset, 12) }
            } else {
                rows = try read(book.layout.commandOrigin, 24)
                put16(&rangeHeader, 14, 2); put32(&rangeHeader, 16, 1); put32(&rangeHeader, 20, 2)
                put32(&rangeHeader, 24, first.code); put32(&rangeHeader, 28, last.code)
            }
        } else {
            // G3 uses direct audio rows, no group/bank selectors at codes 1/2.
            prototypeData = Data([2,0, 0,0,0,0, 0x10,0xc0,0x26,0xe6, 1,0])
            tail = Data([10,0]) + Data(repeating: 0xff, count: 10)
            rangeHeader = BNFBook.rangeMarker + Data(repeating: 0, count: 512 - BNFBook.rangeMarker.count)
            put16(&rangeHeader, 14, UInt16(writeRanges.count))
            for (i, range) in writeRanges.enumerated() {
                put32(&rangeHeader, 16 + 8 * i, range.lowerBound)
                put32(&rangeHeader, 20 + 8 * i, range.upperBound)
            }
        }
        put16(&bodyHeader, 0, 512)
        rows.reserveCapacity((count + 3) * 12)
        for code in writeRanges.lazy.flatMap({ $0 }) {
            let ids = byCode[code] ?? []
            if ids.isEmpty, let legacyEmpty {
                rows.append(legacyEmpty)
                continue
            }
            let reference: UInt32
            if ids.isEmpty { reference = .max }
            else if ids.count == 1 { reference = UInt32(ids[0]) }
            else {
                reference = 0x80000000 | UInt32(playlist.count / 4)
                for id in ids { playlist.appendWord(UInt32(id)) }
                playlist.appendWord(.max)
            }
            var row = prototypeData
            put32(&row, 2, reference)
            // e09f764: mode 0 cycles one item per tap; 2 shuffles; 3 randomizes.
            // The legacy entry point still writes ordered lists.
            put16(&row, 10, playbackModes[code] ?? 1)
            rows.append(row)
        }
        rows.append(tail)
        let firstSection = start + 1024
        let afterRows = aligned(firstSection + rows.count)
        let table = legacyV10 ? firstSection : aligned(afterRows + max(g3 ? 0 : 1, playlist.count))
        let audioBase = aligned(table + (audio.count + 2) * 4)
        var offsets: [Int] = [], cursor = audioBase
        for bytes in audio {
            offsets.append(cursor); cursor += aligned(bytes.count)
            guard cursor <= Int(UInt32.max) else { throw PenError.invalid("BNF 文件超过 32 位偏移范围。") }
        }
        let playlistBase = legacyV10 ? cursor : afterRows
        let command = legacyV10 ? aligned(cursor + playlist.count) : firstSection
        let end = legacyV10 ? aligned(command + rows.count) : cursor
        guard end <= Int(UInt32.max) else { throw PenError.invalid("BNF 文件超过 32 位偏移范围。") }
        let padding: UInt8 = g3 ? 0 : 255
        var plain = Data(repeating: padding, count: end - start)
        func store(_ q: Int, _ data: Data) { plain.replaceSubrange((q-start)..<(q-start+data.count), with: data) }
        store(start, bodyHeader); store(start + 512, rangeHeader)
        store(command, rows); store(playlistBase, playlist)
        var tableData = Data(); tableData.appendWord(UInt32(audio.count) ^ 0x66666666)
        for offset in offsets { tableData.appendWord(UInt32(offset) ^ 0x66666666) }
        tableData.appendWord(UInt32(aligned(audio.last!.count)) ^ 0x66666666); store(table, tableData)
        for (i, bytes) in audio.enumerated() { store(offsets[i], bytes) }
        var result = template.subdata(in: 0..<start)
        try codec.setDirectory(in: &result, command: command, table: table, playlist: playlist.isEmpty ? nil : playlistBase,
                               count: rows.count / 12 - 1)
        if !legacyV10 { put32(&result, 0xd6, first.code); put32(&result, 0xda, last.code) }
        let g3ID = babyBusBookID ?? BabyBusG3.automaticBookID(firstCode: first.code)
        if g3 { put32(&result, 0xee, g3ID) }
        result.reserveCapacity(end)
        let firstSectors = Set(offsets)
        for q in stride(from: start, to: end, by: 512) {
            result.append(try codec.encodePage(plain.subdata(in: (q-start)..<(q-start+512)), absoluteOffset: q, isMediaFirstSector: firstSectors.contains(q)))
        }
        let verified = try BNFBook(data: result)
        if legacyV10 {
            try BNFTemplateProfile.validateV10(result, book: verified, codec: codec)
            let actual = verified.commands.compactMap { row -> BNFBook.AudioRoute? in
                guard let oid = row.oid, let ids = row.mediaIndices, !ids.isEmpty else { return nil }
                return .init(oid: oid, mediaIndices: ids)
            }
            guard actual.map(\.oid) == ordered.filter({ !$0.mediaIDs.isEmpty }).map(\.code),
                  actual.allSatisfy({ $0.mediaIndices == byCode[$0.oid] }) else {
                throw PenError.invalid("BNF v10 写出后点读码和媒体顺序回读不一致。")
            }
        } else {
            if g3 {
                guard try BabyBusG3.validate(result, book: verified) == g3ID,
                      verified.ranges.map({ $0.start...$0.end }) == writeRanges else {
                    throw PenError.invalid("宝宝巴士 G3 写出后的书号或码段回读不一致。")
                }
            }
            let actual = try verified.audioRoutes(allowSystemControls: !g3)
            guard actual.count == count, actual.allSatisfy({ $0.mediaIndices == (byCode[$0.oid] ?? []) }) else {
                throw PenError.invalid("BNF v11 写出后点读码和媒体顺序回读不一致。")
            }
        }
        guard verified.commands.allSatisfy({ row in
                  guard let oid = row.oid, row.type == 2 else { return true }
                  return row.trailingWord == (playbackModes[oid] ?? 1)
              }),
              verified.media.count == audio.count else { throw PenError.invalid("BNF 写出后的码段或播放顺序回读不一致。") }
        for i in audio.indices {
            let bytes = try verified.decodedMediaAllocation(at: i)
            guard bytes.prefix(audio[i].count) == audio[i],
                  bytes.dropFirst(audio[i].count).allSatisfy({ $0 == padding }),
                  try BNFBook.strictAudioBounds(bytes) != nil else {
                throw PenError.invalid("BNF 写出后的媒体回读不一致。")
            }
        }
        return result
    }
}
