import Foundation

/// Rebuild the body of an ordinary UnBookBuilder v2 authoring package.
enum PortableUNBTemplateWriter {
    private static let defaultBodyStart: UInt32 = 25_001
    private static let coverMarker = 0xc8
    private static let rowSize = 12
    private static let descriptorSize = 8
    private static let maxDescriptorCount = 50_000
    private static let bitmapSize = 8192
    private static let footerSize = bitmapSize + 8

    private struct Profile {
        let bodyStart: Int
        let descriptorKey: UInt32
        let offsetKey: UInt32
        let audioMarker: UInt8
        let usesDefaultBodyStart: Bool
        let coverOID: UInt32?
        let controlOIDs: Set<UInt32>
        let routes: [UInt32: [Int]]
        let clips: [Int: Clip]
        let audioStart: Int
        let footer: Int
    }

    private struct Clip: Hashable {
        let offset: Int
        let end: Int
    }

    static func write(_ book: ReadingPackage, template input: Data) throws -> Data {
        let template = input.startIndex == 0 ? input : Data(input)
        let profile = try readProfile(template)
        try book.validate()
        guard book.coverOIDs.isEmpty else {
            throw PenError.invalid("小达人 UNB 保留模板封面，请先把源封面音频映射为普通点位。")
        }
        let points = book.points.sorted { $0.oid < $1.oid }
        guard let first = points.first, let last = points.last,
              (1...UInt32(UInt16.max)).contains(first.oid), last.oid <= UInt16.max else {
            throw PenError.invalid("小达人 UNB 正文点读码必须在 1–65535 内。")
        }
        if let control = points.first(where: { profile.controlOIDs.contains($0.oid) }) {
            throw PenError.invalid("点读码 \(control.oid) 是小达人 UNB 模板的音量控制码，请重新映射。")
        }
        if let cover = profile.coverOID, points.contains(where: { $0.oid == cover }) {
            throw PenError.invalid("点读码 \(cover) 是小达人 UNB 模板的封面码，请重新映射正文点位。")
        }
        guard !profile.usesDefaultBodyStart || first.oid == defaultBodyStart else {
            throw PenError.invalid("此小达人 UNB 模板使用普通开书模式，请把最小正文码映射到 25001。")
        }
        guard points.allSatisfy({ $0.tracks.count == 1 || ($0.tracks.count == 2 && $0.playback == .cycle) }) else {
            throw PenError.invalid("小达人 UNB 正文每码支持一段音频，或两段轮换播放的音频。")
        }

        let descriptorCount = points.reduce(0) { $0 + $1.tracks.count }
        guard descriptorCount <= maxDescriptorCount else {
            throw PenError.invalid("小达人 UNB 正文最多容纳 50000 条音频描述。")
        }
        let descriptorStart = profile.bodyStart + Int(last.oid - first.oid + 1) * rowSize
        let descriptorEnd = descriptorStart + descriptorCount * descriptorSize
        guard descriptorEnd - descriptorSize <= 0xff_ffff else {
            throw PenError.invalid("小达人 UNB 封面和正文目录超过 24 位音频索引上限。")
        }
        let zeroAddress = Int(profile.descriptorKey)
        if zeroAddress >= descriptorStart, zeroAddress < descriptorEnd,
           (zeroAddress - descriptorStart).isMultiple(of: descriptorSize) {
            throw PenError.invalid("小达人 UNB 音频索引与模板空槽标记冲突，请调整正文码范围或改用另一份模板。")
        }

        var output = Data(template.prefix(profile.bodyStart))
        put(first.oid ^ profile.descriptorKey, in: &output, at: 0x8d, width: 2)
        put(last.oid ^ profile.descriptorKey, in: &output, at: 0x8f, width: 2)
        put(UInt32(descriptorCount), in: &output, at: 0x93, width: 2)
        output.append(Data(repeating: 0, count: descriptorEnd - output.count))

        var descriptor = descriptorStart
        var bitmap = Data(repeating: 0, count: bitmapSize)
        for point in points {
            let row = profile.bodyStart + Int(point.oid - first.oid) * rowSize
            for (slot, track) in point.tracks.enumerated() {
                let audio = book.audio[track]
                put(UInt32(descriptor) ^ profile.descriptorKey, in: &output, at: row + slot * 3, width: 3)
                try writeDescriptor(descriptor, length: audio.count, profile: profile, in: &output)
                appendAudio(audio, marker: profile.audioMarker, to: &output)
                descriptor += descriptorSize
            }
            mark(Int(point.oid), in: &bitmap)
        }
        output.append(contentsOf: "BOID".utf8)
        output.append(bitmap)
        output.append(contentsOf: "EOID".utf8)

        let readback = try PortableXDR.read(output, title: book.title, sourceFormat: .unb)
        try book.verifyAudio(in: readback)
        return output
    }

    /// Retain the installed registration, cover, occupied points and descriptor slots.
    static func rebuildInstalled(_ book: inout ReadingPackage, template input: Data,
                                 as format: ReadingPackage.Format,
                                 prepareTracks: (inout ReadingPackage, Set<UInt32>) throws -> Void) throws -> Data {
        guard format == .dar || format == .das else {
            throw PenError.invalid("UNB 结构的已安装模板只用于小达人 DAR 或 DAS。")
        }
        let template = input.startIndex == 0 ? input : Data(input)
        let profile = try readProfile(template, as: format)
        try book.validate()
        guard book.coverOIDs.isEmpty else {
            throw PenError.invalid("此小达人安装模板会保留原厂封面，请将源封面音频映射到模板中的正文点位。")
        }
        guard Set(book.points.map(\.oid)) == Set(profile.routes.keys) else {
            throw PenError.invalid("源包须与小达人安装模板的有效正文点位一一对应，请核对目标码表。")
        }
        let twoTrackOIDs = Set(profile.routes.compactMap { oid, descriptors in descriptors.count == 2 ? oid : nil })
        try prepareTracks(&book, twoTrackOIDs)

        var replacements: [Clip: Data] = [:]
        for point in book.points {
            guard let descriptors = profile.routes[point.oid], point.tracks.count == descriptors.count,
                  point.tracks.count == 1 || point.playback == .cycle else {
                throw PenError.invalid("点读码 \(point.oid) 的音轨槽数或播放方式与小达人安装模板不一致。")
            }
            for (track, descriptor) in zip(point.tracks, descriptors) {
                guard let clip = profile.clips[descriptor] else {
                    throw PenError.invalid("小达人安装模板缺少点读码 \(point.oid) 的音频描述。")
                }
                let audio = book.audio[track]
                if let previous = replacements[clip], previous != audio {
                    throw PenError.invalid("模板中共用音频的槽位必须写入同一段音频。")
                }
                replacements[clip] = audio
            }
        }

        let sharedClips = Dictionary(grouping: profile.clips, by: \.value)
        var output = Data(template.prefix(profile.audioStart))
        for (clip, descriptors) in sharedClips.sorted(by: { $0.key.offset < $1.key.offset }) {
            guard let audio = replacements[clip] else { throw PenError.invalid("小达人安装模板含未匹配音频。") }
            for (descriptor, _) in descriptors {
                try writeDescriptor(descriptor, length: audio.count, profile: profile, in: &output)
            }
            appendAudio(audio, marker: template[clip.offset], to: &output)
        }
        output.append(contentsOf: template[profile.footer...])
        let readback = try PortableXDR.read(output, title: book.title, sourceFormat: format)
        try book.verifyAudio(in: readback)
        return output
    }

    private static func readProfile(_ data: Data, as format: ReadingPackage.Format = .unb) throws -> Profile {
        let footer = data.count - footerSize
        guard footer > coverMarker, data.count <= Int32.max, data.starts(with: "UNB".utf8), data[0x61] == 2,
              data[footer..<(footer + 4)].elementsEqual("BOID".utf8), data.suffix(4).elementsEqual("EOID".utf8) else {
            throw PenError.invalid("需要带完整正文码表的小达人原厂 UNB v2 模板。")
        }
        let descriptorKey = UInt32(try data.u16(0xa1))
        let offsetKey = UInt32(try data.u16(0xa3))
        let gameKey = UInt16(descriptorKey)
        let gameFirst = try data.u16(0x86)
        let gameLast = try data.u16(0x88)
        guard word24(data, at: 0x8a) == 0, try data.u16(0x91) == 0,
              gameFirst == 0 || gameFirst == gameKey, gameLast == 0 || gameLast == gameKey,
              try data.u16(0x9a) == 0, data[0xa0] == 0, try data.u32(0xb9) == 0 else {
            throw PenError.invalid("小达人 UNB 模板使用了游戏、特殊音轨入口或偏移设置，此版本只能重建普通正文。")
        }
        let bookCode = UInt32(try data.u16(0x5f))
        let coverOID = (1..<UInt32(UInt16.max)).contains(bookCode) ? bookCode : nil
        let storedFirst = Int(UInt32(try data.u16(0x8d)) ^ descriptorKey)
        let last = Int(UInt32(try data.u16(0x8f)) ^ descriptorKey)
        let bitmapStart = footer + 4
        let bitmapEnd = bitmapStart + bitmapSize
        let first: Int
        if format == .dar {
            // The native ordinary installer changes the effective base only.
            // The original BOID still describes the directory span and holes.
            guard bookCode == 0, let firstByte = data[bitmapStart..<bitmapEnd].firstIndex(where: { $0 != 0 }) else {
                throw PenError.invalid("需要带原始正文码表的普通 UNB 结构 DAR 安装模板。")
            }
            first = (firstByte - bitmapStart) * 8 + data[firstByte].leadingZeroBitCount
            guard first != storedFirst else {
                throw PenError.invalid("无法从普通 UNB 结构模板确认 DAR 的安装后正文起始码。")
            }
        } else {
            guard format != .das || coverOID != nil else {
                throw PenError.invalid("需要带有效封面书码的智能 UNB 结构 DAS 安装模板。")
            }
            first = storedFirst
        }
        let coverLength = Int(try data.u32(0xc4) ^ descriptorKey)
        let bodyStart = coverMarker + 1 + coverLength
        let descriptorCount = Int(try data.u16(0x93))
        guard first > 0, storedFirst > 0, last >= first, storedFirst + last - first <= UInt16.max,
              coverLength > 0, bodyStart < footer,
              (1...maxDescriptorCount).contains(descriptorCount) else {
            throw PenError.invalid("小达人 UNB 模板的正文范围、封面或音频描述数量无效。")
        }
        let descriptorStart = bodyStart + (last - first + 1) * rowSize
        let descriptorEnd = descriptorStart + descriptorCount * descriptorSize
        guard descriptorEnd < footer, descriptorEnd - descriptorSize <= 0xff_ffff else {
            throw PenError.invalid("小达人 UNB 模板的音频描述表超出正文范围。")
        }

        var bitmap = Data(repeating: 0, count: bitmapSize)
        var descriptors = Set<Int>()
        var routes: [UInt32: [Int]] = [:]
        for oid in first...last {
            let row = bodyStart + (oid - first) * rowSize
            var rowDescriptors: [Int] = []
            for slot in 0..<4 {
                let raw = word24(data, at: row + slot * 3)
                if raw == 0 { continue }
                let descriptor = Int(raw ^ descriptorKey)
                guard descriptor >= descriptorStart, descriptor <= descriptorEnd - descriptorSize,
                      (descriptor - descriptorStart).isMultiple(of: descriptorSize),
                      slot == 0 || (slot == 1 && rowDescriptors.first.map({ $0 + descriptorSize }) == descriptor) else {
                    throw PenError.invalid("小达人 UNB 模板点读码 \(oid) 含未支持的音频槽或无效描述。")
                }
                rowDescriptors.append(descriptor)
                descriptors.insert(descriptor)
            }
            if !rowDescriptors.isEmpty {
                mark(oid, in: &bitmap)
                routes[UInt32(storedFirst + oid - first)] = rowDescriptors
            }
        }
        guard bitmap[first / 8] & bit(first) != 0, bitmap[last / 8] & bit(last) != 0,
              data[bitmapStart..<bitmapEnd].elementsEqual(bitmap),
              descriptors.count == descriptorCount else {
            throw PenError.invalid("小达人 UNB 模板的正文索引、音频描述或 BOID 码表不一致。")
        }

        var clips: [Int: Clip] = [:]
        for descriptor in descriptors {
            let offset = Int(try data.u32(descriptor) ^ offsetKey)
            let length = Int(try data.u32(descriptor + 4) ^ descriptorKey)
            guard offset >= descriptorEnd, offset < footer, length > 0, length < footer - offset else {
                throw PenError.invalid("小达人 UNB 模板的音频地址或长度无效。")
            }
            clips[descriptor] = .init(offset: offset, end: offset + 1 + length)
        }
        var nextOffset = descriptorEnd
        for clip in Set(clips.values).sorted(by: { $0.offset < $1.offset }) {
            guard clip.offset == nextOffset else {
                throw PenError.invalid("小达人 UNB 模板有重叠的音频或未识别的正文数据。")
            }
            nextOffset = clip.end
        }
        guard nextOffset == footer else {
            throw PenError.invalid("小达人 UNB 模板的音频和 BOID 之间有未识别的数据。")
        }
        _ = try PortableXDR.read(data, title: "", sourceFormat: format)
        let controlOIDs = try [0x9c, 0x9e].reduce(into: Set<UInt32>()) { oids, offset in
            let stored = UInt32(try data.u16(offset))
            if stored != 0 { oids.insert(stored ^ descriptorKey) }
        }
        if format != .unb, routes.keys.contains(where: { controlOIDs.contains($0) || $0 == coverOID }) {
            throw PenError.invalid("小达人安装模板的正文与封面码或音量控制码冲突。")
        }
        return .init(bodyStart: bodyStart, descriptorKey: descriptorKey, offsetKey: offsetKey,
                     audioMarker: data[descriptorEnd], usesDefaultBodyStart: bookCode == 0, coverOID: coverOID,
                     controlOIDs: controlOIDs, routes: routes, clips: clips, audioStart: descriptorEnd, footer: footer)
    }

    private static func writeDescriptor(_ offset: Int, length: Int, profile: Profile, in output: inout Data) throws {
        guard length < Int(Int32.max) - footerSize - output.count else {
            throw PenError.invalid("小达人 UNB 超过文件长度上限。")
        }
        NODOpenBook.put(&output, offset, UInt32(output.count) ^ profile.offsetKey)
        NODOpenBook.put(&output, offset + 4, UInt32(length) ^ profile.descriptorKey)
    }

    private static func appendAudio(_ source: Data, marker: UInt8, to output: inout Data) {
        var audio = source
        PortableXDR.xorAudio(&audio, key: marker, mask: 0x4e)
        output.append(marker)
        output.append(audio)
    }

    private static func bit(_ oid: Int) -> UInt8 { 0x80 >> (oid % 8) }

    private static func mark(_ oid: Int, in bitmap: inout Data) { bitmap[oid / 8] |= bit(oid) }

    private static func word24(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset]) | UInt32(data[offset + 1]) << 8 | UInt32(data[offset + 2]) << 16
    }

    private static func put(_ value: UInt32, in data: inout Data, at offset: Int, width: Int) {
        for byte in 0..<width {
            data[offset + byte] = UInt8(truncatingIfNeeded: value >> (byte * 8))
        }
    }
}
