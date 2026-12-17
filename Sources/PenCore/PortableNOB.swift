import Foundation

enum PortableNOB {
    private static let recordsStart = 0xc44

    static func read(_ data: Data, title: String) throws -> ReadingPackage {
        guard data.count >= recordsStart + 128, data.prefix(3) == Data("NOB".utf8),
              data[8..<10].elementsEqual("V3".utf8), try data.u32(0x6c) == data.count else {
            throw PenError.invalid("当前只支持完整的 NOB V3。")
        }
        let end = data.count - 128
        guard NODOpenBook.digest(data.subdata(in: recordsStart..<end)) == data.suffix(128) else {
            throw PenError.invalid("NOB 正文摘要错误。")
        }
        let indexStart = Int(try data.u32(0x4c)), indexLength = Int(try data.u32(0x50))
        let audioStart = Int(try data.u32(0x44))
        guard indexStart >= recordsStart, indexLength > 0, indexLength.isMultiple(of: 12),
              indexLength / 12 <= 1_000_000, indexStart + indexLength <= audioStart, audioStart <= end else {
            throw PenError.invalid("NOB 索引或音频区域越界。")
        }
        var header = data.subdata(in: 0..<0xc40)
        let expectedCRC = try data.u32(0xc40)
        let startMarker = indexStart + indexLength
        let mask = data.subdata(in: 0x300..<0x340)
        let common = mask.allSatisfy({ $0 == 0 })
            && (try? data.readingSlice(startMarker, 12, before: audioStart)) == Data("COMMON_AUDIO".utf8)
        if common { header.replaceSubrange(0x300..<0x340, with: NODOpenBook.verification) }
        guard NODOpenBook.crc(header) == expectedCRC else { throw PenError.invalid("NOB 头部校验错误。") }
        let key = Data(zip(mask, NODOpenBook.verification).map { $0 ^ $1 })
        guard common || key.prefix(32).elementsEqual(key.suffix(32)) else {
            throw PenError.invalid("NOB 音频参数不受支持。")
        }
        let rows = stride(from: indexStart, to: indexStart + indexLength, by: 12)
        let nativeCover = try data.u32(0x3c)
        let shortIndex = try !common && nativeCover != 0 && rows.contains { row in
            try data.u32(row) == nativeCover && data.u16(row + 4) == 7 && data.u16(row + 6) == 4
        }
        let headerCover = common || shortIndex ? nativeCover : try data.u32(0x38)

        var clips = ReadingAudioIndex()
        var offsets: [Int: (size: Int, track: Int)] = [:]
        var seen = Set<UInt32>(), covers: [UInt32] = []
        var points: [ReadingPackage.Point] = []
        var limitations: [ReadingPackage.Limitation] = []
        for row in rows {
            let oid = try data.u32(row), kind = try data.u16(row + 4), headerSize = try data.u16(row + 6)
            guard oid > 0, seen.insert(oid).inserted else { throw PenError.invalid("NOB 有重复或无效点读码。") }
            let record = Int(try data.u32(row + 8))
            guard record >= recordsStart, record < indexStart else { throw PenError.invalid("NOB 点位记录越界。") }
            guard kind == 1 || kind == 7, headerSize == 12 || (shortIndex && headerSize == 4) else {
                limitations.append(.init("NOB 动作类型 \(kind)。", oid: oid))
                continue
            }
            guard record <= indexStart - 20, try data.u32(record) == 12 else {
                throw PenError.invalid("NOB 音频列表头无效。")
            }
            let mode = try data.u32(record + 4)
            guard mode == 0x101 || mode == 0x102 else {
                limitations.append(.init("NOB 播放模式 \(mode)。", oid: oid))
                continue
            }
            let refs = Int(try data.u32(record + 12)), count = Int(try data.u32(record + 16))
            guard refs >= record + 20, refs <= indexStart, count > 0,
                  count <= 65_535, count <= (indexStart - refs) / 8 else {
                throw PenError.invalid("NOB 音频引用越界。")
            }
            var tracks: [Int] = []
            for pair in stride(from: refs, to: refs + count * 8, by: 8) {
                let at = audioStart + Int(try data.u32(pair)), length = Int(try data.u32(pair + 4))
                if let previous = offsets[at] {
                    guard previous.size == length else { throw PenError.invalid("NOB 音频引用长度冲突。") }
                    tracks.append(previous.track)
                    continue
                }
                let block = try data.readingSlice(at, length, before: end)
                let bytes = common ? block : Data(block.enumerated().map { $0.element ^ key[$0.offset & 31] })
                let track = clips.insert(bytes)
                offsets[at] = (length, track)
                tracks.append(track)
            }
            points.append(.init(oid: oid, tracks: tracks, playback: mode == 0x102 && count > 1 ? .cycle : .ordered))
            if kind == 7 || oid == headerCover { covers.append(oid) }
        }
        return .init(title: title, sourceFormat: .nob, coverOIDs: covers,
                     points: points, audio: clips.audio, limitations: limitations)
    }

    static func write(_ book: ReadingPackage, cover: UInt32) throws -> Data {
        let routes = book.points.map { point in
            NOBV3.Route(code: point.oid, mediaIDs: point.tracks,
                        playback: point.playback == .cycle && point.tracks.count > 1 ? .cycle : .playlist)
        }
        return try NOBV3.build(cover: cover, routes: routes, games: [], answersWithoutAudio: [],
                                date: ReadingPackageConversion.date("yyyyMMdd")) { book.audio[$0] }
    }
}
