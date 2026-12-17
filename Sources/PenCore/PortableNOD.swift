import Foundation

enum PortableNOD {
    private static let headerSize = 0x164
    private static let indexSize = 0x34
    private static let recordSize = 0x6c

    private static func header(_ data: Data) throws -> Data {
        guard data.count >= 0x1a4 + 128, data.count <= NODOpenBook.fileLimit,
              data.prefix(3) == Data("NOD".utf8), data[8..<10].elementsEqual("V1".utf8),
              NODOpenBook.crc(data.subdata(in: 0..<0x160)) == (try data.u32(0x160)),
              NODOpenBook.digest(data.subdata(in: headerSize..<(data.count - 128))) == data.suffix(128) else {
            throw PenError.invalid("NOD V1 标记、长度或摘要无效。")
        }
        let head = NODOpenBook.decodeHeader(data.subdata(in: 0..<headerSize))
        let key = head.subdata(in: 0x100..<0x140)
        guard try head.u32(0x88) == data.count,
              NODOpenBook.xor(data.subdata(in: headerSize..<0x1a4), key) == NODOpenBook.verification else {
            throw PenError.invalid("NOD 文件长度或验证块错误。")
        }
        return head
    }

    static func read(_ data: Data, title: String) throws -> ReadingPackage {
        let head = try header(data)
        let coverLength = try head.u32(0xb4)
        if coverLength > 0, try head.u32(0xf8) == 0 {
            let source = try NODOpenBook(data: data)
            var clips = ReadingAudioIndex()
            var points = source.routes.map { ReadingPackage.Point(oid: $0.code, tracks: [clips.insert($0.audio)]) }
            let cover = clips.insert(source.coverAudio)
            points += source.coverCodes.map { .init(oid: $0, tracks: [cover]) }
            return .init(title: title, sourceFormat: .nod, bookID: source.bookID,
                         coverOIDs: source.coverCodes, points: points, audio: clips.audio)
        }
        return try readT6(data, head: head, title: title)
    }

    private static func readT6(_ data: Data, head: Data, title: String) throws -> ReadingPackage {
        let layout = try head.u32(0x54)
        let start = Int(try head.u32(0x8c)), index = Int(try head.u32(0x68)), count = Int(try head.u32(0x6c))
        let last = data.count - 128
        guard layout == 0x101 || layout == 0x102, count > 0, count <= NODOpenBook.maximumRoutes,
              index >= 0x1a4, index <= start, start <= last, start - index == count * indexSize else {
            throw PenError.invalid("NOD 的 T6 公开索引布局不受支持。")
        }
        let declaredLow = try head.u32(0xb8), declaredHigh = try head.u32(0xbc)
        let key = head.subdata(in: 0x100..<0x140)
        let extOffset = Int(try head.u32(0xf8)), extLength = Int(try head.u32(0xfc))
        var name = title
        if extLength > 0 {
            guard extOffset >= 0x1a4 else { throw PenError.invalid("T6 NOD 书目扩展区与包头重叠。") }
            let bytes = NODOpenBook.xor(try data.readingSlice(extOffset, extLength, before: index),
                                       key, phase: extOffset)
            if let metadata = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
               let displayName = metadata["name"] as? String, !displayName.isEmpty { name = displayName }
        }
        var clips = ReadingAudioIndex(), points: [ReadingPackage.Point] = []
        var tracksBySpan: [NODOpenBook.AudioSpan: Int] = [:]
        func audioTrack(offset: Int, length: Int) throws -> Int {
            let span = NODOpenBook.AudioSpan(offset: offset, length: length)
            if let track = tracksBySpan[span] { return track }
            let cipher = try data.readingSlice(start + offset, length, before: last)
            let track = clips.insert(NODOpenBook.xor(cipher, key, phase: offset))
            tracksBySpan[span] = track
            return track
        }
        var limitations: [ReadingPackage.Limitation] = []
        var previous: UInt32 = 0
        for row in stride(from: index, to: start, by: indexSize) {
            let item = NODOpenBook.decodeIndex(try data.readingSlice(row, indexSize), position: row, key: key)
            let oid = try item.u32(4), record = Int(try item.u32(8))
            guard oid > previous, layout != 0x102 || (oid >= declaredLow && oid <= declaredHigh) else {
                throw PenError.invalid("T6 NOD 的点读码无序或超出声明码段。")
            }
            previous = oid
            guard try item.u32(0x28) == 0x00010001, try item.u32(12) == recordSize else {
                limitations.append(.init("T6 NOD 非普通音频记录。", oid: oid))
                continue
            }
            guard record >= 0x1a4 else { throw PenError.invalid("T6 NOD 播放列表与包头重叠。") }
            let meta = try data.readingSlice(record, recordSize, before: index)
            let mode = try meta.u32(0x60)
            guard mode == 2 else {
                limitations.append(.init("T6 NOD 播放模式 \(mode)。", oid: oid))
                continue
            }
            if meta[0x20..<0x60].contains(where: { $0 != 0 }) {
                limitations.append(.init("T6 NOD 的文字或翻译。", oid: oid))
            }
            var tracks: [Int] = []
            for pair in stride(from: 0, to: 0x20, by: 8) {
                let offset = Int(try meta.u32(pair)), bytes = Int(try meta.u32(pair + 4))
                guard bytes > 0 else { continue }
                tracks.append(try audioTrack(offset: offset, length: bytes))
            }
            guard !tracks.isEmpty else { throw PenError.invalid("T6 NOD 普通点位没有音频。") }
            points.append(.init(oid: oid, tracks: tracks))
        }
        var covers: [UInt32] = []
        let coverLength = Int(try head.u32(0xb4))
        if coverLength > 0 {
            let offset = Int(try head.u32(0xb0))
            let track = try audioTrack(offset: offset, length: coverLength)
            _ = try MP3Decoder.validate(clips.audio[track])
            covers = try stride(from: 0x90, to: 0xb0, by: 4).map { try head.u32($0) }.filter { $0 > 0 }
            let ordinary = Set(points.map(\.oid))
            if covers.isEmpty || Set(covers).count != covers.count || !ordinary.isDisjoint(with: covers) {
                limitations.append(.init("T6 NOD 有封面音频，封面与点读码的对应关系未识别。"))
                covers = []
            } else {
                points += covers.map { .init(oid: $0, tracks: [track]) }
            }
        }
        return .init(title: name, sourceFormat: .t6nod, bookID: try head.u32(0x30), coverOIDs: covers,
                     points: points, audio: clips.audio, limitations: limitations)
    }

    static func writeT6(_ book: ReadingPackage, template: Data, bookID: UInt32) throws -> Data {
        var head = try header(template)
        guard try head.u32(0xb4) == 0 else { throw PenError.invalid("T6 NOD 写入需要官方工具生成的普通点读 NOD 模板。") }
        let templateBook = try readT6(template, head: head, title: "")
        try templateBook.validate()
        let extOffset = Int(try head.u32(0xf8)), extLength = Int(try head.u32(0xfc))
        let oldIndex = Int(try head.u32(0x68))
        guard extOffset >= 0x1a4, extOffset <= min(oldIndex, 65536), extLength > 0, extLength <= 65536 else {
            throw PenError.invalid("T6 NOD 模板的书目扩展区不受支持。")
        }
        let templateKey = head.subdata(in: 0x100..<0x140)
        let oldExtension = NODOpenBook.xor(try template.readingSlice(extOffset, extLength, before: oldIndex),
                                           templateKey, phase: extOffset)
        guard var metadata = try JSONSerialization.jsonObject(with: oldExtension) as? [String: Any] else {
            throw PenError.invalid("T6 NOD 模板的扩展书目信息无效。")
        }
        metadata["name"] = book.title
        metadata["author"] = ""
        metadata["press"] = ""
        let metadataBytes = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
        guard metadataBytes.count <= 65536, book.points.count <= NODOpenBook.maximumRoutes,
              book.points.allSatisfy({ $0.tracks.count <= 4 }) else {
            throw PenError.invalid("T6 NOD 点位、每码音频槽或书目信息超出格式限制。")
        }
        let key = NODOpenBook.random(64)
        let points = book.points.sorted { $0.oid < $1.oid }
        let rec = extOffset + metadataBytes.count, idx = rec + recordSize * points.count
        let base = idx + indexSize * points.count
        let contiguous = UInt64(points.last!.oid) - UInt64(points[0].oid) + 1 == UInt64(points.count)
        let time = ReadingPackageConversion.date("yyyyMMddHHmm")
        let put = NODOpenBook.put
        put(&head, 0x30, bookID)
        put(&head, 0x54, contiguous ? 0x102 : 0x101)
        head.replaceSubrange(0x58..<0x68, with: Array(time.utf8) + [0, 0, 0, 0])
        put(&head, 0x68, UInt32(idx))
        put(&head, 0x6c, UInt32(points.count))
        put(&head, 0x8c, UInt32(base))
        head.replaceSubrange(0x90..<0xc0, with: Data(repeating: 0, count: 0x30))
        if contiguous { put(&head, 0xb8, points[0].oid); put(&head, 0xbc, points.last!.oid) }
        put(&head, 0xfc, UInt32(metadataBytes.count))
        head.replaceSubrange(0x100..<0x140, with: key)
        var body = NODOpenBook.xor(NODOpenBook.verification, key)
        body.append(try template.readingSlice(0x1a4, extOffset - 0x1a4))
        body.append(NODOpenBook.xor(metadataBytes, key, phase: extOffset))
        var audio = Data(), rows = Data()
        for (position, point) in points.enumerated() {
            var record = Data(repeating: 0, count: recordSize)
            for (slot, id) in point.tracks.enumerated() {
                let bytes = book.audio[id]
                guard bytes.count <= NODOpenBook.fileLimit - base - audio.count - 128 else {
                    throw PenError.invalid("T6 NOD 音频区超出格式容量。")
                }
                put(&record, 8 * slot, UInt32(audio.count))
                put(&record, 8 * slot + 4, UInt32(bytes.count))
                audio.append(NODOpenBook.xor(bytes, key, phase: audio.count))
            }
            put(&record, 0x60, 2)
            body.append(record)
            var row = Data(repeating: 0, count: indexSize)
            put(&row, 4, point.oid)
            put(&row, 8, UInt32(rec + recordSize * position))
            put(&row, 12, UInt32(recordSize))
            put(&row, 0x28, 0x00010001)
            rows.append(NODOpenBook.encodeIndex(row, position: idx + rows.count, key: key, nonce: NODOpenBook.random(4)))
        }
        body.append(rows)
        body.append(audio)
        put(&head, 0x88, UInt32(headerSize + body.count + 128))
        var output = NODOpenBook.encodeHeader(head, nonce: NODOpenBook.random(16))
        output.append(body)
        output.append(NODOpenBook.digest(body))
        return output
    }
}
