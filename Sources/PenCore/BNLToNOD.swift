import Foundation

public struct BNLToNODRoute: Codable, Sendable {
    public let code: UInt32
    public let mediaID: Int
    public let audioSHA256: String
    public let isCover: Bool
}

public struct BNLToNODMedia: Codable, Sendable {
    public let id: Int
    public let bytes: Int
    public let sha256: String
    public let mp3Frames: Int
    public let zeroPaddingRemoved: Int
}

public struct BNLToNODResult: Codable, Sendable {
    public let sourceSHA256: String
    public let outputSHA256: String
    public let outputBytes: Int
    public let routes: [BNLToNODRoute]
    public let media: [BNLToNODMedia]
    public let coverCode: UInt32
    public let bookID: UInt32
    public let skippedEmptyRoutes: Int
    public let experimental: Bool
    public let deviceVerified: Bool
    public let limitations: [String]
}

extension BNLBook {
    /// Converts single-track, nonempty registrations without renumbering OIDs.
    /// The selected existing registration becomes the NOD cover registration.
    public func convertToOpenNOD(coverCode: UInt32, bookID: UInt32, to destination: URL) throws -> BNLToNODResult {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: destination.path) else {
            throw PenError.invalid("输出文件已存在，请选择新名称。")
        }
        let nonempty = routes.filter { !$0.mediaIDs.isEmpty }
        guard let cover = nonempty.first(where: { $0.code == coverCode }), cover.mediaIDs.count == 1 else {
            throw PenError.invalid("封面点读码必须是原 BNL 中已有的非空单音轨点读码。")
        }
        guard nonempty.allSatisfy({ $0.mediaIDs.count == 1 }) else {
            throw PenError.invalid("BNL 含多音轨点读码，当前转换无法完整保留其播放行为。")
        }
        let byID = Dictionary(uniqueKeysWithValues: media.map { ($0.id, $0) })
        var exported: [BNLToNODMedia] = []
        let package = try IndexedAudioPackage(format: .bnl, routes: nonempty.lazy.map { ($0.code, $0.mediaIDs) },
            mediaIDs: Set(nonempty.flatMap(\.mediaIDs)), bookID: bookID, coverOIDs: [coverCode]) { id in
            guard let track = byID[id] else {
                throw PenError.invalid("点读码引用了不存在的媒体 \(id)。")
            }
            let allocated = try allocatedAudio(track)
            guard let bounds = MP3Structure.bounds(allocated) else {
                throw PenError.invalid("引用的 BNL 媒体 \(id) 不是完整 MP3，无法转换。")
            }
            let clip = Data(allocated.prefix(bounds.contentEnd))
            exported.append(BNLToNODMedia(id: id, bytes: clip.count, sha256: clip.sha256,
                mp3Frames: bounds.frames, zeroPaddingRemoved: bounds.padding))
            return clip
        }
        let model = package.book
        guard let id = model.bookID, let coverOID = model.coverOIDs.first,
              let coverTrack = model.points.first(where: { $0.oid == coverOID })?.tracks.first else {
            throw PenError.invalid("中间包缺少开放 NOD 所需的书号或封面音频。")
        }
        let coverAudio = model.audio[coverTrack]
        let regular = model.points.filter { $0.oid != coverOID }.map {
            NODRoute(code: $0.oid, audio: model.audio[$0.tracks[0]])
        }
        let time = ReadingPackageConversion.date("yyyyMMddHHmmss")
        let parameters = NODOpenParameters(bookID: id, userID: "local", bookTime: time, secret64: NODOpenBook.random(64))
        let output = try NODOpenBook.build(routes: regular, coverAudio: coverAudio, coverCodes: model.coverOIDs, parameters: parameters)
        let verified = try NODOpenBook(data: output)
        guard verified.bookID == bookID, verified.userID == "local", verified.bookTime == time, verified.extInfo == parameters.extInfo,
              verified.coverCodes == [coverCode], verified.coverAudio.sha256 == coverAudio.sha256,
              verified.routes.count == regular.count else {
            throw PenError.invalid("NOD 回读后的封面、身份或路由数量不一致。")
        }
        var observed: [UInt32: String] = [:]
        for route in verified.routes {
            guard observed.updateValue(route.audio.sha256, forKey: route.code) == nil else {
                throw PenError.invalid("NOD 回读出现重复点读码。")
            }
        }
        guard observed.updateValue(verified.coverAudio.sha256, forKey: coverCode) == nil else {
            throw PenError.invalid("NOD 封面点读码与普通路由冲突。")
        }
        let hashes = Dictionary(uniqueKeysWithValues: exported.map { ($0.id, $0.sha256) })
        var expected: [UInt32: String] = [:]
        var receipts: [BNLToNODRoute] = []
        for route in nonempty {
            let id = route.mediaIDs[0]
            guard let hash = hashes[id] else { throw PenError.invalid("原 BNL 媒体 \(id) 缺少校验记录。") }
            guard expected.updateValue(hash, forKey: route.code) == nil else {
                throw PenError.invalid("原 BNL 出现重复点读码。")
            }
            receipts.append(BNLToNODRoute(code: route.code, mediaID: id, audioSHA256: hash, isCover: route.code == coverCode))
        }
        guard observed == expected else { throw PenError.invalid("NOD 回读的逐点读码音频哈希与原 BNL 不一致。") }
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".penconvert-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: staging) }
        try output.write(to: staging, options: .withoutOverwriting)
#if os(Windows)
        // A same-directory Windows move fails if the destination exists, including
        // on volumes that do not support hard links.
        try manager.moveItem(at: staging, to: destination)
#else
        // Publishing a hard link is atomic and fails if the destination was created
        // concurrently; unlike a rename, it never replaces an existing file.
        try manager.linkItem(at: staging, to: destination)
#endif
        return BNLToNODResult(sourceSHA256: sourceSHA256, outputSHA256: output.sha256, outputBytes: output.count,
            routes: receipts, media: exported, coverCode: coverCode, bookID: bookID,
            skippedEmptyRoutes: routes.count - nonempty.count, experimental: true, deviceVerified: false,
            limitations: ["实验性 OPEN NOD 转换，尚未在小时候的🐸 A8S 实机验证。", "保留非空单音轨数值点读码及音频；空槽不生成。", "所选原点读码作为封面；本地身份为 local，不包含原书授权或额外交互行为。"])
    }
}
