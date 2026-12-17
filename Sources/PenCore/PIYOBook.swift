import Foundation

/// PIYO's ordinary audio directory. PIYO and Chomp BNL share the
/// media transform, but their pointer encoding and secondary tables differ.
enum PIYOBook {
    private static let eventFields = [
        0x10, 0x14, 0x18, 0x24, 0x2c, 0x8c, 0x38, 0x174, 0x15c, 0x170,
        0x80, 0x84, 0x44, 0x88, 0x168, 0x16c, 0x94, 0x98, 0x3c, 0x154,
        0x158, 0x78, 0x28, 0xc0, 0xc4, 0xc8, 0xcc, 0xd0, 0xd4, 0xd8,
        0xdc, 0x48, 0x4c, 0x50, 0x54, 0x58, 0x5c, 0x60, 0x64, 0x68, 0x6c
    ]
    private static let mediaBase = 8200
    private static let maximumSpan = 1_000_000
    private static let invalidBody = PenError.invalid("小猴正文目录不符合已核验的单模式音频布局。")

    private struct Directory {
        let format: ReadingPackage.Format
        let version: String
        let parameter: UInt8
        let keys: [UInt8]
        let layout: Int
        let routes: [(oid: UInt32, media: [Int])]
        let tracks: [BNLMedia]

        init(_ data: Data) throws {
            let header = try PIYOContainer.inspect(data)
            format = header.format
            version = header.version
            parameter = header.parameter
            let context = BNLContext.v103
            let seed = Int(data[0x160])
            keys = (0..<16).map { BNLBook.key(context.table1[(seed + $0) & 255]) }
            func pointer(_ field: Int) throws -> Int {
                Int(decodePointer(try data.u32(field), parameter: header.parameter))
            }
            // PIYO Ver09 (小鸡球球) uses a variable-length route record that can
            // reference several media per point; the older Ver03 (小猴皮皮) layout
            // is a fixed two-word record and a different pointer-field scheme.
            // 布局判断必须以 pointer(0x30) 为准（==2 走 Ver09，==1 走 Ver03），
            // 不能只看版本串：部分「小鸡球球小百科」包版本串仍是 20210926Ver03，
            // 但目录实为 Ver09 布局。
            let parsed: (routes: [(oid: UInt32, media: [Int])], tracks: [BNLMedia])
            let detectedLayout = try pointer(0x30)
            layout = detectedLayout
            if detectedLayout == 2 {
                parsed = try Directory.v09(data, parameter: header.parameter, pointer: pointer)
            } else {
                parsed = try Directory.v03(data, parameter: header.parameter, pointer: pointer)
            }
            self.routes = parsed.routes
            self.tracks = parsed.tracks
        }

        /// PIYO Ver03 (小猴皮皮) fixed-layout directory. Kept byte-for-byte
        /// compatible with the previously audited parser.
        private static func v03(_ data: Data, parameter: UInt8,
                                pointer: (Int) throws -> Int) throws -> (routes: [(oid: UInt32, media: [Int])], tracks: [BNLMedia]) {
            let context = BNLContext.v103
            let firstKey = BNLBook.key(context.table1[2])
            let secondKey = BNLBook.key(context.table2[Int(data[0x164])])
            let tag = try data.u32(0x1b8)
            guard firstKey == 68, secondKey == parameter,
                  (0..<4).map({ BNLBook.decodeByte(UInt8(truncatingIfNeeded: tag >> ($0 * 8)), firstKey, secondKey) }) ==
                    [0x02, 0x42, 0x58, 0x47] else { throw invalidBody }
            let routeTable = try pointer(0), mediaTable = try pointer(4), mediaCount = try pointer(0x20)
            let first = try pointer(0x194), last = try pointer(0x198)
            let secondary = try pointer(0x190), inactiveTable = try pointer(0x1a0)
            let reserved = Int(UInt32.max)
            guard routeTable == 512, first > 0, last >= first, last - first < maximumSpan,
                  try pointer(0x1c) == last - first, try pointer(0x30) == 1,
                  try pointer(0x34) == 0, try pointer(0x19c) == reserved,
                  try pointer(0x150) == reserved, try pointer(routeTable) == reserved,
                  try pointer(0xa0) == mediaTable, mediaCount > mediaBase, mediaCount <= 65_536,
                  secondary < inactiveTable, inactiveTable < mediaTable,
                  mediaTable <= data.count - mediaCount * 8 else { throw invalidBody }
            // The three pointer tables cover the whole OID range. Only occupied
            // entries have a record, and physical record order can differ from OID order.
            let span = last - first + 1, pointerBytes = (span + 1) * 4
            var cursor = routeTable + pointerBytes
            for field in eventFields {
                guard try pointer(field) == cursor, try data.u16(cursor) == 0 else { throw invalidBody }
                cursor += 2
            }
            let count = Int(try data.u16(cursor))
            guard count > 0, count <= span, try pointer(0x1b4) == cursor,
                  try data.u16(cursor + 2) == 0, cursor + 4 + count * 8 == secondary,
                  try pointer(secondary) == reserved, try pointer(inactiveTable) == reserved,
                  inactiveTable == secondary + pointerBytes + count * 4,
                  mediaTable == inactiveTable + pointerBytes else { throw invalidBody }
            cursor += 4
            for index in 1...count {
                guard try data.u32(cursor) == index else { throw invalidBody }
                cursor += 4
            }
            var entries: [(oid: UInt32, media: [Int])] = []
            entries.reserveCapacity(count)
            var seen = Set<Int>()
            for index in 1...span {
                let record = try pointer(routeTable + index * 4)
                let secondaryRecord = try pointer(secondary + index * 4)
                guard try pointer(inactiveTable + index * 4) == reserved else { throw invalidBody }
                if record == reserved {
                    guard secondaryRecord == reserved else { throw invalidBody }
                    continue
                }
                let offset = record - cursor
                guard offset >= 0, record < secondary, offset.isMultiple(of: 4),
                      seen.insert(record).inserted, try data.u16(record) == 1,
                      secondaryRecord == secondary + pointerBytes + offset,
                      try data.u32(secondaryRecord) == 0 else { throw invalidBody }
                let media = Int(try data.u16(record + 2))
                guard (mediaBase..<mediaCount).contains(media) else { throw invalidBody }
                entries.append((oid: UInt32(first + index - 1), media: [media]))
            }
            guard entries.count == count else { throw invalidBody }
            return (entries, try tracks(from: data, mediaTable: mediaTable, mediaCount: mediaCount, pointer: pointer))
        }

        /// PIYO Ver09 (小鸡球球) directory. Route records are variable length and
        /// may list several media slots per point; the event fields are 4-byte
        /// words and the secondary records are 6-byte zero blocks.
        private static func v09(_ data: Data, parameter: UInt8,
                                pointer: (Int) throws -> Int) throws -> (routes: [(oid: UInt32, media: [Int])], tracks: [BNLMedia]) {
            let tag = try data.u32(0x1b8)
            guard (0..<4).map({ BNLBook.decodeByte(UInt8(truncatingIfNeeded: tag >> ($0 * 8)), 68, parameter) }) ==
                    [0x02, 0x42, 0x58, 0x47] else { throw invalidBody }
            let routeTable = try pointer(0), mediaTable = try pointer(4), mediaCount = try pointer(0x20)
            let first = try pointer(0x194), last = try pointer(0x198)
            let secondary = try pointer(0x190), inactiveTable = try pointer(0x1a0)
            let reserved = Int(UInt32.max)
            guard routeTable == 512, first > 0, last >= first, last - first < maximumSpan,
                  try pointer(0x1c) == last - first, try pointer(0x30) == 2,
                  try pointer(0x34) == 0, try pointer(0x19c) == reserved,
                  try pointer(0x150) == reserved, try pointer(routeTable) == reserved,
                  try pointer(0xa0) == mediaTable, mediaCount > mediaBase, mediaCount <= 65_536,
                  secondary < inactiveTable, inactiveTable < mediaTable,
                  mediaTable <= data.count - mediaCount * 8 else { throw invalidBody }
            let span = last - first + 1, pointerBytes = (span + 1) * 4
            // Ver09 event fields are 4-byte words rather than 2-byte words.
            var cursor = routeTable + pointerBytes
            for field in eventFields {
                guard try pointer(field) == cursor, try data.u32(cursor) == 0 else { throw invalidBody }
                cursor += 4
            }
            let count = Int(try data.u32(cursor))
            guard count > 0, count <= span, try pointer(0x1b4) == cursor,
                  try pointer(secondary) == reserved, try pointer(inactiveTable) == reserved else { throw invalidBody }
            cursor += 4
            for index in 1...count {
                guard try data.u32(cursor) == index else { throw invalidBody }
                cursor += 4
            }
            var entries: [(oid: UInt32, media: [Int])] = []
            entries.reserveCapacity(count)
            var seen = Set<Int>()
            // 先收集所有有效 record 指针并按键值排序，用「相邻 record 指针差」
            // 界定每段记录的实际长度。部分包（如小鸡球球小百科）的多段记录
            // 没有结尾 0，记录边界由下一 record 指针或 secondary 表起点界定。
            var physical: [(index: Int, record: Int)] = []
            physical.reserveCapacity(count)
            for index in 1...span {
                let record = try pointer(routeTable + index * 4)
                let secondaryRecord = try pointer(secondary + index * 4)
                guard try pointer(inactiveTable + index * 4) == reserved else { throw invalidBody }
                if record == reserved {
                    guard secondaryRecord == reserved else { throw invalidBody }
                    continue
                }
                physical.append((index: index, record: record))
            }
            guard physical.count == count else { throw invalidBody }
            physical.sort { $0.record < $1.record }
            var bounds: [Int: (record: Int, end: Int)] = [:]
            for position in 0..<physical.count {
                let end = position + 1 < physical.count ? physical[position + 1].record : secondary
                bounds[physical[position].index] = (record: physical[position].record, end: end)
            }
            for index in 1...span {
                guard let bound = bounds[index] else { continue }
                let record = bound.record, end = bound.end
                guard record >= cursor, record < secondary, seen.insert(record).inserted else { throw invalidBody }
                // 变长记录：u16(1) + [u16(media)]*N，可能无结尾 0（由边界界定）。
                var media: [Int] = []
                var position = record
                while position + 4 <= end {
                    guard try data.u16(position) == 1 else { throw invalidBody }
                    let slot = Int(try data.u16(position + 2))
                    guard (mediaBase..<mediaCount).contains(slot) else { throw invalidBody }
                    media.append(slot)
                    position += 4
                }
                // 剩余不足 4 字节的尾字节必须全 0（单段记录的结尾 0）。
                while position < end {
                    guard data[position] == 0 else { throw invalidBody }
                    position += 1
                }
                guard !media.isEmpty else { throw invalidBody }
                entries.append((oid: UInt32(first + index - 1), media: media))
            }
            guard entries.count == count else { throw invalidBody }
            return (entries, try tracks(from: data, mediaTable: mediaTable, mediaCount: mediaCount, pointer: pointer))
        }

        private static func tracks(from data: Data, mediaTable: Int, mediaCount: Int,
                                   pointer: (Int) throws -> Int) throws -> [BNLMedia] {
            let body = try pointer(mediaTable), directoryEnd = mediaTable + mediaCount * 8
            guard body >= directoryEnd + 4, body - directoryEnd - 4 < 512, body.isMultiple(of: 512),
                  body <= data.count, try data.u32(directoryEnd) == data.count,
                  data[(directoryEnd + 4)..<body].allSatisfy({ $0 == 0 }) else { throw invalidBody }
            for slot in 0..<mediaBase {
                let field = mediaTable + slot * 8
                guard try pointer(field) == body, try pointer(field + 4) == 0 else { throw invalidBody }
            }
            var audio: [BNLMedia] = []
            var offset = body
            for slot in mediaBase..<mediaCount {
                let field = mediaTable + slot * 8
                let metadata = try pointer(field + 4), length = (metadata & 0xffffff) * 512
                guard try pointer(field) == offset, metadata >> 24 == 1, length > 0,
                      length <= data.count - offset else { throw invalidBody }
                audio.append(.init(id: slot, offset: offset, allocatedLength: length, codec: 1))
                offset += length
            }
            guard offset == data.count else { throw invalidBody }
            return audio
        }
    }

    static func directoryCounts(_ data: Data) throws -> (points: Int, media: Int) {
        let directory = try Directory(data)
        return (directory.routes.count, directory.tracks.count)
    }

    static func read(_ data: Data, title: String) throws -> ReadingPackage {
        let data = Data(data)
        let directory = try Directory(data)
        var audio = ReadingAudioIndex()
        var bySlot: [Int: Int] = [:]
        for track in directory.tracks {
            let allocated = BNLBook.decodeAudio(data, offset: track.offset, length: track.allocatedLength, keys: directory.keys)
            guard let bounds = MP3Structure.bounds(allocated), bounds.padding < 512 else {
                throw PenError.invalid("小猴媒体槽 \(track.id) 的 MP3 或扇区填充不完整。")
            }
            let bytes = allocated.subdata(in: 0..<bounds.contentEnd)
            _ = try MP3Decoder.validate(bytes)
            bySlot[track.id] = audio.insert(bytes)
        }
        let points = try directory.routes.map { route in
            let ids = try route.media.map { media in
                guard let id = bySlot[media] else { throw invalidBody }
                return id
            }
            return ReadingPackage.Point(oid: route.oid, tracks: ids)
        }
        let brand = directory.layout == 2 ? "小鸡球球" : "小猴"
        return ReadingPackage(title: title, sourceFormat: directory.format, points: points, audio: audio.audio,
            importNotes: ["\(brand) \(directory.version) 正文含 \(points.count) 个点读码和 \(directory.tracks.count) 个 MP3 槽。", "原包的封面或选书动作未单独识别。"])
    }

    static func write(_ book: ReadingPackage, template: Data?, as target: ReadingPackage.Format) throws -> Data {
        guard let template else { throw PenError.invalid("重建小猴正文需要原厂 BNL/BXL 模板。") }
        let templateData = Data(template), directory = try Directory(templateData)
        guard directory.layout == 1 else {
            throw PenError.invalid("小猴正文写出只支持已核验的 Ver03 原厂模板。")
        }
        try book.validate()
        let points = book.points.sorted { $0.oid < $1.oid }
        guard let first = points.first, let last = points.last else {
            throw PenError.invalid("没有可写入小猴模板的正文点读码。")
        }
        guard points.count <= 65_535 else {
            throw PenError.invalid("当前有 \(points.count) 个点读码，超过小猴模板的 65535 个点位上限，请分册转换。")
        }
        if let point = points.first(where: { $0.tracks.count != 1 }) {
            throw PenError.invalid("点读码 \(point.oid) 有 \(point.tracks.count) 段音频，小猴模板每个点位只支持一段 MP3。")
        }
        guard book.coverOIDs.isEmpty else {
            throw PenError.invalid("小猴模板没有独立封面字段。若要将封面保留为普通点位，请启用允许降级。")
        }
        let span = Int(last.oid) - Int(first.oid) + 1
        guard span <= maximumSpan else {
            throw PenError.invalid("点读码 \(first.oid) 到 \(last.oid) 的跨度超过 100 万，请按小猴笔实测码值映射或分册转换。")
        }
        let trackIDs = Set(points.flatMap(\.tracks)).sorted()
        let mediaCount = mediaBase + trackIDs.count
        guard mediaCount <= 65_536 else { throw PenError.invalid("小猴模板媒体槽数量超限。") }
        let byID = Dictionary(uniqueKeysWithValues: trackIDs.enumerated().map { ($0.element, $0.offset + mediaBase) })
        let parameter = directory.parameter
        let parameterSentinel = encodePointer(UInt32.max, parameter: parameter)
        var output = Data(templateData.prefix(512))
        func setPointer(_ field: Int, _ value: Int) throws {
            guard let word = UInt32(exactly: value) else { throw PenError.invalid("小猴包超过 32 位偏移范围。") }
            let raw = encodePointer(word, parameter: parameter)
            guard decodePointer(raw, parameter: parameter) == word else {
                throw PenError.invalid("小猴文件偏移不能无损逆编码。")
            }
            NODOpenBook.put(&output, field, raw)
        }
        func append16(_ word: Int) {
            output.append(UInt8(truncatingIfNeeded: word))
            output.append(UInt8(truncatingIfNeeded: word >> 8))
        }
        var blankTable = Data(capacity: (span + 1) * 4)
        for _ in 0...span { blankTable.appendWord(parameterSentinel) }
        output.append(blankTable)
        try setPointer(0x1c, span - 1)
        try setPointer(0x194, Int(first.oid))
        try setPointer(0x198, Int(last.oid))
        for field in eventFields {
            try setPointer(field, output.count)
            append16(0)
        }
        try setPointer(0x1b4, output.count)
        append16(points.count)
        append16(0)
        for index in 1...points.count { output.appendWord(UInt32(index)) }
        for point in points {
            guard let slot = byID[point.tracks[0]] else { throw invalidBody }
            try setPointer(512 + (Int(point.oid - first.oid) + 1) * 4, output.count)
            append16(1)
            append16(slot)
        }
        let secondary = output.count
        try setPointer(0x190, secondary)
        output.append(blankTable)
        for point in points {
            try setPointer(secondary + (Int(point.oid - first.oid) + 1) * 4, output.count)
            output.appendWord(0)
        }
        try setPointer(0x1a0, output.count)
        output.append(blankTable)
        let mediaTable = output.count
        try setPointer(4, mediaTable)
        try setPointer(0xa0, mediaTable)
        try setPointer(0x20, mediaCount)
        let sizeField = mediaTable + mediaCount * 8
        output.append(Data(repeating: 0, count: mediaCount * 8 + 4))
        output.append(Data(repeating: 0, count: (512 - output.count % 512) % 512))
        let body = output.count
        for index in 0..<mediaBase {
            try setPointer(mediaTable + index * 8, body)
            try setPointer(mediaTable + index * 8 + 4, 0)
        }
        for (index, id) in trackIDs.enumerated() {
            let bytes = book.audio[id], offset = output.count
            guard let bounds = MP3Structure.bounds(bytes) else { throw invalidBody }
            let sectors = (bounds.contentEnd + 511) / 512
            guard sectors <= 0xffffff, offset <= Int(UInt32.max) - sectors * 512 else {
                throw PenError.invalid("小猴媒体长度超出原生格式范围。")
            }
            let entry = mediaTable + (mediaBase + index) * 8
            try setPointer(entry, offset)
            try setPointer(entry + 4, 0x01000000 | sectors)
            var padded = bytes.subdata(in: 0..<bounds.contentEnd)
            padded.append(Data(repeating: 0, count: sectors * 512 - padded.count))
            output.append(BNLBook.encodeAudio(padded, offset: offset, keys: directory.keys))
        }
        NODOpenBook.put(&output, sizeField, UInt32(output.count))
        return try PIYOContainer.write(output, as: target)
    }

    private static func decodePointer(_ raw: UInt32, parameter: UInt8) -> UInt32 {
        if raw == 0 || raw == UInt32.max { return raw }
        let word = raw &- 0x3523eb8a
        let rotated = (0..<4).reduce(UInt32(0)) { result, index in
            let byte = UInt8(truncatingIfNeeded: word >> (index * 8))
            return result | UInt32(BNLBook.decodeByte(byte, 68, parameter)) << (index * 8)
        }
        return ~BNLBook.swapBytes(rotated)
    }

    private static func encodePointer(_ value: UInt32, parameter: UInt8) -> UInt32 {
        let word = BNLBook.swapBytes(~value)
        return (0..<4).reduce(UInt32(0)) { result, index in
            let byte = UInt8(truncatingIfNeeded: word >> (index * 8))
            return result | UInt32(BNLBook.encodeByte(byte, 68, parameter)) << (index * 8)
        } &+ 0x3523eb8a
    }
}
