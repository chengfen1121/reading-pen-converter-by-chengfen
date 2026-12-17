import Foundation

extension BNLBook {
    /// Some books keep orphaned playlist entries, share a playlist between paper OIDs,
    /// or leave sentinel entries in the pointer table. Recover the paper route mapping
    /// only when all pointers and all modes close across the complete playback region.
    static func extendedAudioRoutes(data: Data, mediaTable: Int, tracks: [BNLMedia],
                                    pointer: (Int) throws -> Int) throws -> [BNLRoute] {
        let invalid = PenError.invalid("BNL 扩展点读码与播放表未通过结构校验。")
        let routeTable = try pointer(0)
        let primary = (try pointer(0x194), try pointer(0x198))
        let mapEnd = Int(try data.u32(0x19c))
        let gameDirectory = try pointer(0xa0)
        let listEnd = try gameDirectory - pointer(0x190)
        let modes = try pointer(0x30)
        guard primary.0 <= primary.1, primary.1 <= UInt32.max,
              routeTable >= 0x200, routeTable + 4 <= mapEnd, mapEnd <= listEnd,
              listEnd <= gameDirectory, gameDirectory <= mediaTable, modes > 0, modes < 32 else {
            throw invalid
        }
        let ranges: [ClosedRange<Int>]
        if routeTable == 0x200 {
            ranges = [primary.0...primary.1]
        } else {
            let count = Int(try data.u16(0x200))
            guard count > 0, count <= (routeTable - 0x202) / 8 else { throw invalid }
            ranges = try (0..<count).map { index in
                let start = Int(try data.u32(0x202 + 8 * index))
                let end = Int(try data.u32(0x206 + 8 * index))
                guard start <= end else { throw invalid }
                return start...end
            }
            guard ranges.first == primary.0...primary.1 else { throw invalid }
        }
        let sortedRanges = ranges.sorted { $0.lowerBound < $1.lowerBound }
        guard zip(sortedRanges, sortedRanges.dropFirst()).allSatisfy({ $0.upperBound < $1.lowerBound }) else {
            throw invalid
        }
        let mappingSlots = ranges.reduce(0) { $0 + $1.count }
        let mapStart = mapEnd - 4 * mappingSlots
        guard mappingSlots <= 1_000_000, mapStart >= routeTable + 8,
              (mapStart - routeTable).isMultiple(of: 4) else { throw invalid }
        let offsets = try stride(from: routeTable + 4, to: mapStart, by: 4).map(pointer)
        let sortedOffsets = offsets.filter { $0 != Int(UInt32.max) }.sorted()
        guard sortedOffsets.first ?? 0 >= mapEnd, sortedOffsets.last ?? listEnd < listEnd,
              Set(sortedOffsets).count == sortedOffsets.count else { throw invalid }
        let trackIDs = Set(tracks.map(\.id))
        var firstModes: [Int: (tracks: [Int], cycles: Bool)] = [:]
        for (start, end) in zip(sortedOffsets, sortedOffsets.dropFirst() + [listEnd]) {
            var cursor = start
            var first: [Int] = []
            var cycles = false
            for mode in 0..<modes {
                guard cursor + 2 <= end else { throw invalid }
                let marker = Int(try data.u16(cursor))
                let cyclic = marker & 0xffe0 == 0xf820
                let count = cyclic ? (marker & 0x1f == 0 ? 32 : marker & 0x1f) : marker
                cursor += 2
                guard count <= (end - cursor) / 2 else { throw invalid }
                let ids = try (0..<count).map { Int(try data.u16(cursor + $0 * 2)) }
                guard ids.allSatisfy({ trackIDs.contains($0) }) else { throw invalid }
                if mode == 0 {
                    first = ids
                    cycles = cyclic
                }
                cursor += 2 * count
            }
            guard cursor == end else { throw invalid }
            firstModes[start] = (first, cycles)
        }
        var at = mapStart
        return try ranges.flatMap { range in
            try range.map { code in
                let index = try data.u32(at)
                at += 4
                if index == .max { return .init(code: UInt32(code), index: nil, playlistOffset: nil, mediaIDs: []) }
                guard offsets.indices.contains(Int(index)), let mode = firstModes[offsets[Int(index)]] else { throw invalid }
                return .init(code: UInt32(code), index: index, playlistOffset: offsets[Int(index)],
                             mediaIDs: mode.tracks, cyclesAudio: mode.cycles ? true : nil)
            }
        }
    }
}
