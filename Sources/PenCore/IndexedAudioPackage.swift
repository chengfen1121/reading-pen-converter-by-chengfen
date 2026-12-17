import Foundation

/// The legacy converters report original media numbers and preserve blank
/// registrations. Keep that layout beside the validated .penpkg model. Unlike
/// content-based imports, two equal clips in separate slots stay distinct.
struct IndexedAudioPackage {
    let book: ReadingPackage
    let originalMediaIDs: [Int]
    private let emptyOIDs: [UInt32]

    init(format: ReadingPackage.Format, routes: some Sequence<(UInt32, [Int])>,
         mediaIDs: Set<Int>, bookID: UInt32? = nil, coverOIDs: [UInt32] = [],
         audio: (Int) throws -> Data) throws {
        let ids = mediaIDs.sorted()
        let indices = Dictionary(uniqueKeysWithValues: zip(ids, ids.indices))
        var points: [ReadingPackage.Point] = []
        var blanks: [UInt32] = []
        for (oid, playlist) in routes {
            if playlist.isEmpty {
                blanks.append(oid)
                continue
            }
            let tracks = try playlist.map { id in
                guard let track = indices[id] else { throw PenError.invalid("点读码 \(oid) 引用了不存在的媒体 \(id)。") }
                return track
            }
            points.append(.init(oid: oid, tracks: tracks))
        }
        book = ReadingPackage(title: format.fileExtension.uppercased(), sourceFormat: format,
            bookID: bookID, coverOIDs: coverOIDs, points: points, audio: try ids.map(audio))
        try book.validate()
        originalMediaIDs = ids
        emptyOIDs = blanks
    }

    /// Both native writers sort by OID. Keep empty leading and trailing slots
    /// as well as gaps, without introducing unplayable points into the model.
    var layoutPoints: [BNLWritePoint] {
        book.points.map { .init(code: $0.oid, mediaIDs: $0.tracks) }
            + emptyOIDs.map { .init(code: $0, mediaIDs: []) }
    }
}
