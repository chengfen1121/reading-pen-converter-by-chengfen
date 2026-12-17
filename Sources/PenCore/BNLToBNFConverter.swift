import Foundation

public enum BNLNonAudioPolicy: String, Sendable, Codable {
    case reject
    /// Only numerical audio routes are translated; opaque event fields are listed.
    case omitWithReport
}
public struct BNLToBNFReport: Sendable, Codable {
    public struct OmittedEvent: Sendable, Codable {
        public let fieldOffset: Int
        public let words: [UInt16]
    }
    public struct AudioRepair: Sendable, Codable {
        public let mediaID: Int
        public let donorMediaID: Int
        public let pointCodes: [UInt32]
        /// Offsets into the donor's decoded BNL media allocation; ends are exclusive.
        public let matchedByteStart: Int
        public let matchedByteEnd: Int
        public let firstFrame: Int
        public let endFrame: Int
        public let method: String
    }
    /// Absent in reports written before same-book repair was supported.
    public let audioRepairs: [AudioRepair]?
    /// Input-side game dispatch evidence. Audio-only BNF output does not execute these games.
    public let sourceGameEntries: BNLGameEntries?
    public let sourceSHA256: String
    public let outputSHA256: String
    public let templateSHA256: String
    public let mediaCount: Int
    public let mappedRouteCount: Int
    public let emptySlotCount: Int
    public let omittedEventFieldOffsets: [Int]
    public let omittedEvents: [OmittedEvent]
    public let limitations: [String]
}
public struct BNLToBNFResult: Sendable {
    public let data: Data
    public let report: BNLToBNFReport
}
public enum BNLToBNFConverter {
    public static func convert(_ source: BNLBook, template: Data,
                               nonAudio: BNLNonAudioPolicy = .reject) throws -> BNLToBNFResult {
        let opaqueEvents = try BNLWriter.eventFields.compactMap { offset -> BNLToBNFReport.OmittedEvent? in
            let raw = try source.data.u32(offset)
            guard raw != 0 && raw != UInt32.max else { return nil }
            let pointer = Int(BNLBook.decodePointer(raw, source.pointerKeys.0, source.pointerKeys.1))
            guard pointer >= 512, pointer <= source.mediaTable - 2 else {
                throw PenError.invalid("BNL 事件表越界，无法确定转换范围。")
            }
            let count = Int(try source.data.u16(pointer))
            guard count <= (source.mediaTable - pointer - 2) / 2 else {
                throw PenError.invalid("BNL 事件表长度越界。")
            }
            guard count > 0 else { return nil }
            return .init(fieldOffset: offset, words: try (0..<count).map { try source.data.u16(pointer + 2 + $0 * 2) })
        }
        guard opaqueEvents.isEmpty || nonAudio == .omitWithReport else {
            throw PenError.invalid("BNL 含有尚未转换的事件字段；需明确选择仅转换音频点读并在报告中列出省略项。")
        }
        let decoded = try decodeAudio(source)
        let package = try IndexedAudioPackage(format: .bnl, routes: source.routes.lazy.map { ($0.code, $0.mediaIDs) },
                                               mediaIDs: Set(source.media.map(\.id))) { id in
            guard let bytes = decoded.audio[id] else { throw PenError.invalid("BNL 媒体 \(id) 缺少已校验的音频。") }
            return bytes
        }
        let result = try BNFWriter.write(template: template, points: package.layoutPoints, audio: package.book.audio)
        let games = BNLGameEntries.inspect(source.data)
        let notes = BabyBusG3.hasSignature(result) ? BabyBusG3.notes : BNFWriter.limitations
        return .init(data: result, report: .init(audioRepairs: decoded.repairs,
            sourceGameEntries: games.status == "no_game_directory" ? nil : games,
            sourceSHA256: source.sourceSHA256, outputSHA256: result.sha256,
            templateSHA256: template.sha256, mediaCount: package.book.audio.count,
            mappedRouteCount: source.routes.filter { $0.index != nil }.count,
            emptySlotCount: source.routes.filter { $0.index == nil }.count,
            omittedEventFieldOffsets: opaqueEvents.map(\.fieldOffset), omittedEvents: opaqueEvents,
            limitations: notes + (decoded.strippedHeaders.isEmpty ? [] : ["已从媒体 \(decoded.strippedHeaders) 移除异常标记的元数据头；保留并校验完整的 MP3 帧。"]) + (opaqueEvents.isEmpty ? [] : ["仅转换音频点读映射；原 BNL 的事件及其他非音频行为未移植，省略字段偏移见报告。"])))
    }

    static func decodeAudio(_ source: BNLBook, required: Set<Int>? = nil) throws -> (
        audio: [Int: Data], repairs: [BNLToBNFReport.AudioRepair], strippedHeaders: [Int]
    ) {
        var audio: [Int: Data] = [:]
        var donors: [SameBookMP3Repair.Donor] = []
        var damaged: [(id: Int, allocation: Data)] = []
        var strippedHeaders: [Int] = []
        for track in source.media.sorted(by: { $0.id < $1.id }) {
            var allocation = try source.allocatedAudio(track)
            if allocation.starts(with: [0x6d, 0x8f, 0x38, 0xfe, 0, 0]),
               allocation.count >= 14, allocation[10..<14].elementsEqual("TSSE".utf8),
               allocation[6..<10].allSatisfy({ $0 < 128 }) {
                let start = 10 + allocation[6..<10].reduce(0) { ($0 << 7) | Int($1) }
                if start <= allocation.count {
                    let payload = Data(allocation.dropFirst(start))
                    if MP3Structure.bounds(payload) != nil {
                        allocation = payload
                        strippedHeaders.append(track.id)
                    }
                }
            }
            if let bounds = MP3Structure.bounds(allocation) {
                let bytes = Data(allocation.prefix(bounds.contentEnd))
                if (try? MP3Decoder.validate(bytes)) != nil {
                    if required?.contains(track.id) != false { audio[track.id] = bytes }
                    donors.append(.init(id: track.id, data: bytes, bounds: bounds))
                    continue
                }
            }
            if required?.contains(track.id) != false { damaged.append((track.id, allocation)) }
        }
        var repairs: [BNLToBNFReport.AudioRepair] = []
        for (id, allocation) in damaged {
            let codes = source.routes.filter { $0.mediaIDs.contains(id) }.map(\.code).sorted()
            let result = try SameBookMP3Repair.recover(allocation, mediaID: id, codes: codes, donors: donors)
            audio[id] = result.audio
            repairs.append(result.report)
        }
        return (audio, repairs, strippedHeaders)
    }
}
