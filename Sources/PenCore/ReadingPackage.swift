import Foundation

/// OIDs are the numbers reported by a pen. A paper code can read differently
/// across sensors. A caller may supply an explicit, measured remapping.
public struct ReadingPackage: Codable, Equatable, Sendable {
    public enum Playback: String, Codable, Sendable {
        case ordered, cycle, shuffle, random
    }

    public struct Point: Codable, Equatable, Sendable {
        public let oid: UInt32
        public let tracks: [Int]
        public let playback: Playback
        public init(oid: UInt32, tracks: [Int], playback: Playback = .ordered) {
            self.oid = oid
            self.tracks = tracks
            self.playback = playback
        }
    }

    public struct Limitation: Codable, Equatable, Sendable {
        public let oid: UInt32?
        public let detail: String
        public init(_ detail: String, oid: UInt32? = nil) {
            self.oid = oid
            self.detail = detail
        }
    }

    public enum Format: String, CaseIterable, Codable, Sendable {
        case penpkg, bnl
        case babyBusG3 = "babybus-g3"
        case gmv, bnf
        case bnf10 = "bnf-v10"
        case nob, nod, t6nod, bxl, dab, dar, das, unb
        case dab3 = "dab-v3"
        case piyoBNL = "piyo-bnl"

        public static let outputFormats = allCases

        public enum TemplatePolicy: Equatable, Sendable {
            case none, required, sourceOrTemplate
        }

        /// Native data retained in a compatible source can substitute for a target template.
        public var targetTemplatePolicy: TemplatePolicy {
            switch self {
            case .bnl, .bnf, .bnf10, .t6nod, .gmv: return .required
            case .bxl, .piyoBNL, .dar, .das, .unb: return .sourceOrTemplate
            case .penpkg, .babyBusG3, .nob, .nod, .dab, .dab3: return .none
            }
        }

        public var supportsBookID: Bool { [.penpkg, .babyBusG3, .nod, .t6nod, .gmv].contains(self) }
        public var supportsRevision: Bool { self == .penpkg || self == .gmv }

        /// An installed DAS may impose additional restrictions from its template.
        public var storesCoverOIDs: Bool { [.penpkg, .nob, .nod, .dab, .dab3, .das].contains(self) }

        var restoresXDRSource: Bool { self == .dar || self == .das || self == .unb }

        public var fileExtension: String {
            switch self {
            case .piyoBNL: return "bnl"
            case .t6nod: return "nod"
            case .bnf10, .babyBusG3: return "bnf"
            case .dab3: return "dab"
            default: return rawValue
            }
        }
    }

    public let schemaVersion: Int
    public var title: String
    public var sourceFormat: Format?
    public var bookID: UInt32?
    public var revision: UInt32?
    public var coverOIDs: [UInt32]
    public var points: [Point]
    /// Complete MP3 byte streams. Point track references are zero-based.
    public var audio: [Data]
    /// Source behavior outside the portable audio model. Retained in .penpkg.
    public var limitations: [Limitation]
    public var importNotes: [String]?
    /// The original PIYO container preserves bytes for same-brand re-export.
    /// A package can also contain decoded audio and points for portable output.
    public var piyoContainer: Data?
    /// An imported XDR package can be restored in its original format.
    var xdrContainer: Data?
    /// Optional source actions, alternate languages and dictation tracks that
    /// cannot be represented by the ordinary point list alone.
    var bnlGameContainer: Data?
    /// Detect accidental changes to native-only game data during a round trip.
    var bnlGameSHA256: String?

    public init(title: String, sourceFormat: Format? = nil, bookID: UInt32? = nil,
                revision: UInt32? = nil, coverOIDs: [UInt32] = [], points: [Point],
                audio: [Data], limitations: [Limitation] = [], importNotes: [String]? = nil, piyoContainer: Data? = nil) {
        schemaVersion = 1
        self.title = title
        self.sourceFormat = sourceFormat
        self.bookID = bookID
        self.revision = revision
        self.coverOIDs = coverOIDs
        self.points = points
        self.audio = audio
        self.limitations = limitations
        self.importNotes = importNotes
        self.piyoContainer = piyoContainer
    }

    public func validate() throws {
        guard schemaVersion == 1 else { throw PenError.invalid("不支持此中间包版本：\(schemaVersion)。") }
        if let bnlGameContainer {
            guard sourceFormat == .bnl, piyoContainer == nil, xdrContainer == nil,
                  try BNLBook.containsGameDirectory(bnlGameContainer) else {
                throw PenError.invalid("中间包的毛毛虫游戏目录与来源不匹配。")
            }
            guard bnlGameSHA256 == bnlGameContainer.sha256 else {
                throw PenError.invalid("中间包的毛毛虫游戏数据摘要不匹配，请重新导入原书。")
            }
        } else if bnlGameSHA256 != nil {
            throw PenError.invalid("中间包缺少毛毛虫游戏数据，请重新导入原书。")
        }
        if let piyoContainer {
            _ = try PIYOContainer.inspect(piyoContainer)
            if points.isEmpty, audio.isEmpty, coverOIDs.isEmpty { return }
        }
        let oids = Set(points.map(\.oid))
        guard !points.isEmpty, !audio.isEmpty, oids.count == points.count, !oids.contains(0),
              Set(coverOIDs).count == coverOIDs.count, coverOIDs.allSatisfy(oids.contains),
              points.allSatisfy({ !$0.tracks.isEmpty && $0.tracks.allSatisfy(audio.indices.contains) }) else {
            throw PenError.invalid("中间包需要有效的点读码、封面码和音频引用，点读码不能为零或重复。")
        }
        var checked = Set<Data>()
        for id in Set(points.flatMap(\.tracks)).sorted() {
            let track = audio[id]
            if checked.insert(track).inserted { _ = try MP3Decoder.validate(track) }
        }
    }

    public func remapping(_ map: [UInt32: UInt32]) throws -> Self {
        guard !map.isEmpty else { return self }
        let existing = Set(points.map(\.oid))
        guard map.keys.allSatisfy(existing.contains) else { throw PenError.invalid("码表含不在源包中的点读码。") }
        var result = self
        result.points = points.map { .init(oid: map[$0.oid] ?? $0.oid, tracks: $0.tracks, playback: $0.playback) }
        result.coverOIDs = coverOIDs.map { map[$0] ?? $0 }
        try result.validate()
        return result
    }

    func verifyAudio(in result: Self, verifyPlayback: Bool = true) throws {
        let expected = Dictionary(uniqueKeysWithValues: points.map { ($0.oid, $0.tracks.map { audio[$0] }) })
        let actual = Dictionary(uniqueKeysWithValues: result.points.map { ($0.oid, $0.tracks.map { result.audio[$0] }) })
        guard expected == actual else { throw PenError.invalid("回读得到的点读码、音频字节或播放顺序与转换输入不一致。") }
        if verifyPlayback {
            func behaviors(_ package: Self) -> [UInt32: Playback] {
                Dictionary(uniqueKeysWithValues: package.points.map { ($0.oid, $0.tracks.count == 1 ? .ordered : $0.playback) })
            }
            guard behaviors(self) == behaviors(result) else { throw PenError.invalid("回读播放模式与转换输入不一致。") }
        }
    }
}

/// Constructs portable routes without relying on source-format media indices.
struct ReadingAudioIndex {
    private(set) var audio: [Data] = []
    private var indices: [Data: Int] = [:]

    mutating func insert(_ bytes: Data) -> Int {
        insert(bytes, validating: { _ in })
    }

    mutating func insert(_ bytes: Data, validating validate: (Data) throws -> Void) rethrows -> Int {
        if let known = indices[bytes] { return known }
        try validate(bytes)
        let id = audio.count
        audio.append(bytes)
        indices[bytes] = id
        return id
    }
}

extension Data {
    func readingSlice(_ offset: Int, _ length: Int, before limit: Int? = nil) throws -> Data {
        let end = Swift.min(count, limit ?? count)
        guard offset >= 0, length >= 0, offset <= end, length <= end - offset else {
            throw PenError.invalid("点读包中的偏移或长度超出文件范围（\(offset), \(length)）。")
        }
        return subdata(in: offset..<(offset + length))
    }

    mutating func appendWord(_ word: UInt32) {
        for shift in stride(from: 0, to: 32, by: 8) { append(UInt8(truncatingIfNeeded: word >> shift)) }
    }
}
