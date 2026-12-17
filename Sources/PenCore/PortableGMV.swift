import Foundation

struct PortableGMV {
    private static let header = Data("01.00.00".utf8)
    private static let maximumAudio = 64 * 1024 * 1024
    private static let maximumPoints = 250_000
    let data: Data
    let mode: UInt32
    let bookID: UInt32
    let revision: UInt32
    let audioBase: Int
    let actions: [(oid: UInt32, offsets: [Int])]
    let limitations: [ReadingPackage.Limitation]

    init(_ data: Data) throws {
        guard data.count >= 2048, data.prefix(8) == Self.header, try data.u32(0x30) == 0xaaaaaaaa else {
            throw PenError.invalid("GMV 书包标记错误。")
        }
        self.data = data
        mode = try data.u32(0x10)
        let base = Int(try data.u32(0x18))
        audioBase = base
        bookID = try data.u32(0x234)
        revision = try data.u32(0x230)
        let size = Int(try data.u32(0x330)), start = Int(try data.u32(0x334))
        let count = Int(try data.u32(0x12c))
        guard (1...32).contains(count), (0...1).contains(mode), start >= 2048,
              size > 0, size.isMultiple(of: 16), size / 16 <= Self.maximumPoints, start <= data.count - size,
              mode == 0 ? audioBase == 0 : audioBase >= start + size && audioBase <= data.count else {
            throw PenError.invalid("GMV 寻址模式、点位表或码段数量无效。")
        }
        for i in 0..<count {
            guard try data.u32(0x130 + i * 8) <= data.u32(0x134 + i * 8) else {
                throw PenError.invalid("GMV 声明码段倒置。")
            }
        }
        var actions: [(UInt32, [Int])] = []
        var limitations: [ReadingPackage.Limitation] = []
        for (field, group, entries, description) in [
            (0x1c, "gpvgl", "gpvl", "GMV 开场提示。"),
            (0x24, "gevgl", "gevl", "GMV 结束提示。"),
        ] {
            let length = Int(try data.u32(field + 4))
            guard length > 0 else { continue }
            let bytes = try data.readingSlice(Int(try data.u32(field)), length, before: start)
            let json = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: [[String: [Any]]]]
            if json?.count != 1 || json?[group]?.allSatisfy({ $0.count == 1 && $0[entries]?.isEmpty == true }) != true {
                limitations.append(.init(description))
            }
        }
        var seen = Set<UInt32>()
        for row in stride(from: start, to: start + size, by: 16) {
            let oid = try data.u32(row), flags = try data.u32(row + 12)
            guard flags == 0x100 else {
                limitations.append(.init("GMV 动作标志 0x\(String(flags, radix: 16))。", oid: oid))
                continue
            }
            let at = Int(try data.u32(row + 4)), length = Int(try data.u32(row + 8))
            guard oid > 0, seen.insert(oid).inserted, at >= start + size, length >= 8,
                  length.isMultiple(of: 4), length / 4 <= 65_536 else {
                throw PenError.invalid("GMV 普通点位重复或动作记录无效。")
            }
            let action = try data.readingSlice(at, length, before: mode == 1 ? audioBase : nil)
            guard try action.u32(0) == length / 4 - 1 else { throw PenError.invalid("GMV 播放表长度不一致。") }
            let offsets = try stride(from: 4, to: length, by: 4).map { position in
                let absolute = base + Int(try action.u32(position))
                guard absolute >= at + length else { throw PenError.invalid("GMV 音频与动作表重叠。") }
                return absolute
            }
            actions.append((oid, offsets))
        }
        self.actions = actions
        self.limitations = limitations
    }

    private func audio(at offset: Int) throws -> (Int, Data) {
        let header = try data.readingSlice(offset, 16)
        let actual = Int(try header.u32(2)), padded = Int(try header.u32(6))
        guard header.starts(with: [0, 1]), actual > 0, actual <= padded, padded <= Self.maximumAudio,
              padded.isMultiple(of: 512), padded - actual < 512 else {
            throw PenError.invalid("GMV 音频块头或扇区填充无效。")
        }
        return (actual, try data.readingSlice(offset + 16, padded))
    }

    private static func xor(_ bytes: Data, mask: Data) -> Data {
        Data(bytes.enumerated().map { $0.element ^ mask[$0.offset & 511] })
    }

    func mask() throws -> Data {
        var seen = Set<Int>()
        for offset in actions.lazy.flatMap(\.offsets) where seen.insert(offset).inserted {
            if seen.count > 64 { break }
            let (length, block) = try audio(at: offset)
            guard block.count - length >= 16 else { continue }
            var counts: [Data: Int] = [:]
            for at in stride(from: 0, to: min(block.count, 512 * 1024), by: 512) {
                counts[block.subdata(in: at..<(at + 512)), default: 0] += 1
            }
            for (candidate, frequency) in counts where frequency >= 2 {
                guard (length..<block.count).allSatisfy({ block[$0] == candidate[$0 & 511] }) else { continue }
                if (try? MP3Decoder.validate(Self.xor(Data(block.prefix(length)), mask: candidate))) != nil {
                    return candidate
                }
            }
        }
        throw PenError.invalid("GMV 找不到可验证的音频模板参数。请提供同机型的原始 GMV 作为模板。")
    }

    func read(title: String, mask: Data) throws -> ReadingPackage {
        guard mask.count == 512 else { throw PenError.invalid("GMV 音频模板长度无效。") }
        var clips = ReadingAudioIndex()
        var offsets: [Int: Int] = [:]
        let points = try actions.map { action in
            let tracks = try action.offsets.map { at in
                if let existing = offsets[at] { return existing }
                let (length, block) = try audio(at: at)
                let track = clips.insert(Self.xor(Data(block.prefix(length)), mask: mask))
                offsets[at] = track
                return track
            }
            return ReadingPackage.Point(oid: action.oid, tracks: tracks)
        }
        return .init(title: title, sourceFormat: .gmv, bookID: bookID, revision: revision, points: points,
                     audio: clips.audio, limitations: limitations)
    }

    static func write(_ book: ReadingPackage, bookID: UInt32, revision: UInt32, mode: UInt32, mask: Data) throws -> Data {
        let points = book.points.sorted { $0.oid < $1.oid }
        guard let first = points.first, let last = points.last, points.count <= maximumPoints,
              points.allSatisfy({ $0.tracks.count <= 65_535 }), (0...1).contains(mode), mask.count == 512 else {
            throw PenError.invalid("GMV 点位、播放表或寻址模式超出限制。")
        }
        let absolute = mode == 0
        let intro = Data((absolute ? #"{"gpvgl":[{"gpvl":[]},{"gpvl":[]}]}"# : #"{"gpvgl":[]}"#).utf8)
        let ending = Data((absolute ? #"{"gevgl":[{"gevl":[]},{"gevl":[]}]}"# : #"{"gevgl":[]}"#).utf8)
        let tableStart = 2048 + intro.count + ending.count
        let actionStart = tableStart + 16 * points.count
        let actionsEnd = actionStart + points.reduce(0) { $0 + 4 + 4 * $1.tracks.count }
        let audioStart = (actionsEnd + 15) & ~15
        guard audioStart < NODOpenBook.fileLimit else { throw PenError.invalid("GMV 播放表超出格式容量。") }
        var offsets: [Int: UInt32] = [:], audio = Data()
        for id in Set(points.flatMap(\.tracks)).sorted() {
            let bytes = book.audio[id], padded = (bytes.count + 511) & ~511
            guard padded <= maximumAudio, padded + 16 <= NODOpenBook.fileLimit - audioStart - audio.count else {
                throw PenError.invalid("GMV 音频超过格式容量。")
            }
            offsets[id] = UInt32(audio.count + (absolute ? audioStart : 0))
            var block = Data(repeating: 0, count: 16)
            block[1] = 1
            NODOpenBook.put(&block, 2, UInt32(bytes.count))
            NODOpenBook.put(&block, 6, UInt32(padded))
            if !absolute { NODOpenBook.put(&block, 11, UInt32(padded)) }
            audio.append(block)
            var extended = bytes
            extended.append(Data(repeating: 0, count: padded - bytes.count))
            audio.append(xor(extended, mask: mask))
        }
        var output = Data(repeating: 0, count: 2048), list = Data()
        let put = NODOpenBook.put
        output.replaceSubrange(0..<8, with: header)
        for (offset, value) in [(8, 1), (12, points.count), (16, Int(mode)), (24, absolute ? 0 : audioStart),
                                (28, 2048), (32, intro.count), (36, 2048 + intro.count), (40, ending.count),
                                (48, 0xaaaaaaaa), (0x12c, 1), (0x230, Int(revision)), (0x234, Int(bookID)),
                                (0x330, 16 * points.count), (0x334, tableStart)] {
            put(&output, offset, UInt32(value))
        }
        for slot in 0..<(absolute ? 32 : 1) {
            put(&output, 0x130 + 8 * slot, first.oid)
            put(&output, 0x134 + 8 * slot, last.oid)
        }
        output.append(intro)
        output.append(ending)
        for point in points {
            output.appendWord(point.oid)
            output.appendWord(UInt32(actionStart + list.count))
            output.appendWord(UInt32(4 + 4 * point.tracks.count))
            output.appendWord(0x100)
            list.appendWord(UInt32(point.tracks.count))
            for track in point.tracks { list.appendWord(offsets[track]!) }
        }
        output.append(list)
        output.append(Data(repeating: 0, count: audioStart - output.count))
        output.append(audio)
        return output
    }
}
