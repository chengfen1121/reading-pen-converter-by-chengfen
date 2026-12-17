import Foundation
import XCTest
@testable import PenCore

final class BNLGameFeedbackTests: XCTestCase {
    func testDefaultGameDirectoryPreservesProgressAndRetryRoutes() throws {
        let fixture = try makeBook()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("fixture.bnl")
        try fixture.data.write(to: input)
        let inspected = BNLGameEntries.inspect(fixture.data)
        XCTAssertEqual(inspected.status, "static_candidates")
        XCTAssertEqual(inspected.slots.map(\.index), [1])
        let (file, report) = try A8SGameConversion.convert(input, in: directory)
        XCTAssertEqual(report.cover, 1000)
        XCTAssertEqual(report.stagedEntries, ["52101": 1])
        XCTAssertTrue(report.warnings.contains { $0.hasPrefix("1 道多步题") })
        XCTAssertTrue(report.warnings.contains { $0.hasPrefix("顺序题") })
        let package = try Data(contentsOf: file)
        XCTAssertEqual(report.outputSHA256, package.sha256)
        let index = Int(try package.u32(0x4c))
        let audioBase = Int(try package.u32(0x44))
        func offset(_ at: Int) throws -> Int { Int(try package.u32(at)) }
        func audio(_ at: Int) throws -> Data {
            let start = audioBase + (try offset(at))
            return package.subdata(in: start..<(start + (try offset(at+4))))
        }
        func tableAudio(_ at: Int) throws -> Data { try audio(offset(at)) }

        XCTAssertEqual(try (0..<4).map { try package.u32(index+12*$0) }, [1000, 1001, 2001, 52101])
        XCTAssertEqual(try tableAudio(offset(index+8)+12), fixture.clips[1])
        XCTAssertEqual(try tableAudio(offset(index+20)+12), fixture.clips[2])
        let game = try offset(index+44)
        XCTAssertEqual(package[game+8], 1)
        XCTAssertEqual(package[game+9], 5)
        XCTAssertEqual(try tableAudio(game+0x18), fixture.clips[1])
        XCTAssertEqual(try tableAudio(game+0x20), fixture.clips[2])
        let questions = try offset(game+0x14)
        XCTAssertEqual((0..<5).map { package[questions+200*$0+0x0d] }, [3, 1, 2, 1, 3])
        XCTAssertEqual((0..<5).map { package[questions+200*$0+9] }, [2, 2, 2, 1, 2])
        for (question, expectedPartial) in [fixture.clips[4]+fixture.clips[6], fixture.clips[4], fixture.clips[4]+fixture.clips[6]].enumerated() {
            let start = questions + 200*question
            let answers = try offset(start+0x80)
            XCTAssertEqual(try package.u32(answers), 1001)
            XCTAssertEqual(try audio(answers+8), expectedPartial)
            XCTAssertEqual(try package.u32(answers+16), 2001)
            XCTAssertEqual(try audio(answers+24), fixture.clips[5])
            XCTAssertEqual(try tableAudio(start+0x78), fixture.clips[7])
            XCTAssertEqual(try tableAudio(start+0x28), fixture.clips[11])
            XCTAssertEqual(try tableAudio(start+0x30), fixture.clips[10]+fixture.clips[12].dropLast(128))
            let retries = try offset(start+0x90)
            XCTAssertEqual(try package.u32(retries), 3)
            XCTAssertEqual(try audio(retries+4), fixture.clips[8])
            XCTAssertEqual(try audio(retries+12), fixture.clips[9])
            XCTAssertEqual(try audio(retries+20), fixture.clips[10])
        }
        let single = questions + 600
        XCTAssertEqual(try tableAudio(single+0x28), fixture.clips[11])
        XCTAssertEqual(try tableAudio(single+0x30), fixture.clips[10])
        let equal = questions + 800
        XCTAssertEqual(try audio(offset(equal+0x80)+8), fixture.clips[4]+fixture.clips[6])
        XCTAssertEqual(try audio(offset(equal+0x80)+24), fixture.clips[4])
    }

    func testDefaultGameDirectoryRejectsUnverifiedStructures() throws {
        let fixture = try makeBook()
        for position in [0x238, fixture.firstQuestion+16, fixture.firstQuestion+20] {
            var broken = fixture.data
            NODOpenBook.put(&broken, position, 4)
            XCTAssertThrowsError(try BNLGameEntries.readForConversion(broken))
        }
    }

    /// A self-contained GX B BNL with independent game and media records.
    private func makeBook() throws -> (data: Data, firstQuestion: Int, clips: [Data]) {
        let context = BNLContext.v103
        let first = BNLBook.key(context.table1[2]), second = BNLBook.key(context.table2[0])
        let tag: UInt32 = (0..<4).reduce(0) { result, index in
            let byte = UInt8(truncatingIfNeeded: UInt32(0x47584202) >> (8*index))
            return result | UInt32(BNLBook.encodeByte(byte, first, second)) << (8*index)
        }
        func words(_ values: [UInt32]) -> Data {
            values.reduce(into: Data()) { output, value in
                var encoded = value.littleEndian
                withUnsafeBytes(of: &encoded) { output.append(contentsOf: $0) }
            }
        }
        func question(mode: UInt32, playback: UInt32, equalHits: Bool = false) -> Data {
            let single = mode == 0
            var result = words([0, 3, playback, 0, mode, 3, 0, 0, 65535, 65535, 15, 0])
            let lists: [[UInt32]] = [
                [3, 3, 3], [1001, 2001], [], single ? [4] : [4, equalHits ? 4 : 5, 6], single ? [] : [7],
                [], [8, 9, 10], [11], single ? [] : [12], [], []
            ]
            for list in lists { result.append(words([UInt32(list.count)] + list)) }
            result.append(words([0]))
            return result
        }
        let records = [question(mode: 1, playback: 2), question(mode: 1, playback: 1),
                       question(mode: 2, playback: 1), question(mode: 0, playback: 0),
                       question(mode: 1, playback: 1, equalHits: true)]
        let game = 0x24c, vector = game+72
        let firstQuestion = vector+records.count*4
        let media = firstQuestion + records.reduce(0) { $0+$1.count }
        var clips = (0...12).map { repeats in
            (0..<repeats).reduce(into: Data()) { clip, _ in clip.append(MP3TestFixture.tone) }
        }
        clips[12].append(Data("TAG".utf8) + Data(repeating: 0, count: 125))
        func rounded(_ count: Int) -> Int { (count+511) & ~511 }
        let start = rounded(media + clips.count*8)
        var data = Data(repeating: 0, count: start)
        func raw(_ at: Int, _ value: UInt32) { NODOpenBook.put(&data, at, value) }
        func pointer(_ at: Int, _ value: Int) throws { raw(at, try BNLBook.encodePointer(UInt32(value), first, second)) }
        data.replaceSubrange(0x1c0..<0x1c9, with: "Chomptech".utf8.map { $0 ^ 0x80 })
        raw(0x1b8, tag)
        raw(0x19c, 0x214)
        raw(0x1a4, .max)
        for (at, value) in [(0, 0x200), (4, media), (0x20, clips.count), (0x30, 1), (0x34, 2), (0xa0, 0x230),
                            (0x190, 8), (0x194, 1000), (0x198, 1001), (0x204, 0x220), (0x208, 0x224)] {
            try pointer(at, value)
        }
        raw(0x210, 1)
        raw(0x220, 0x00010001)
        raw(0x224, 0x00020001)
        raw(0x230, 0x238)
        raw(0x234, UInt32(game))
        raw(0x248, 65535)
        data.replaceSubrange(game..<vector, with: words([30, 5, 5, 2, 1, 2] + Array(repeating: 0, count: 12)))
        var cursor = firstQuestion
        for (index, record) in records.enumerated() {
            raw(vector+4*index, UInt32(cursor))
            data.replaceSubrange(cursor..<(cursor+record.count), with: record)
            cursor += record.count
        }
        try pointer(media, start)
        raw(media+4, .max)
        let keys = (0..<16).map { BNLBook.key(context.table1[$0]) }
        for id in 1..<clips.count {
            let offset = data.count
            let allocation = rounded(clips[id].count)
            let padded = clips[id] + Data(repeating: 0, count: allocation-clips[id].count)
            try pointer(media+8*id, offset)
            try pointer(media+8*id+4, 0x01000000 | allocation/512)
            data.append(BNLBook.encodeAudio(padded, offset: offset, keys: keys))
        }
        return (data, firstQuestion, clips)
    }
}
