import Foundation
import XCTest
@testable import PenCore

final class BNLGameConversionTests: XCTestCase {
    func testThreePoolsRetainOrdinaryRoutesSpecificAnswersAndCounting() throws {
        let normal = record(correct: [4100], feedback: [65535], success: [4])
        let specific = record(correct: [4101, 4102], mode: 1, feedbackMode: 3,
                              feedback: [6, 7, 65535], success: [])
        let counting = record(correct: [4103, 4104], mode: 2, feedbackMode: 1,
                              feedback: [8, 9, 10], repeatMedia: [11], success: [12])
        let header: [UInt32] = [30, 3, 0, 1, 2, 3, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0]
        let data = try fixture([(header, [normal, specific, counting])])
        let (_, variants) = try BNLGameEntries.readForConversion(data)
        let variant = try XCTUnwrap(variants.first)
        let (games, entries) = (variant.games, variant.entries)
        XCTAssertEqual(variant.routes.map(\.code), [1100, 1102])
        XCTAssertEqual(variant.routes.map(\.mediaIDs), [[0, 1], [13]])
        XCTAssertEqual(entries, ["1101": 0, "52100": 0])
        let game = try XCTUnwrap(games.first)
        XCTAssertEqual(game.groups.map(\.perRound), [1, 1, 1])
        XCTAssertEqual(game.groups.map(\.playOpening), [true, false, false])
        let package = try NOBV3.build(cover: 1100,
                                      routes: variant.routes.map { .init(code: $0.code, mediaIDs: $0.mediaIDs) },
                                      games: games, answersWithoutAudio: Set(4100...4104), date: "20261129") { _ in
            MP3TestFixture.tone
        }
        let index = Int(try package.u32(0x4c))
        XCTAssertEqual(try package.u16(index + 16), 20)
        let group = Int(try package.u32(index + 20))
        XCTAssertEqual(try package.u32(group + 8), 3)
        let children = try (0..<3).map { Int(try package.u32(group + 44 + 4 * $0)) }
        XCTAssertEqual(children.map { package[$0 + 9] }, [1, 1, 1])
        XCTAssertEqual(try children.map { try package.u32($0 + 0x1c) }, [1, 0, 0])
        let specificQuestion = Int(try package.u32(children[1] + 0x14))
        let specificAnswers = Int(try package.u32(specificQuestion + 0x80))
        XCTAssertEqual(try package.u32(specificAnswers), 4101)
        XCTAssertEqual(try package.u32(specificAnswers + 16), 4102)
        let countingQuestion = Int(try package.u32(children[2] + 0x14))
        XCTAssertEqual(package[countingQuestion + 9], 2)
        XCTAssertEqual(package[countingQuestion + 13], 3)
        let countingAnswers = Int(try package.u32(countingQuestion + 0x80))
        XCTAssertEqual(try package.u32(countingAnswers + 12), UInt32(MP3TestFixture.tone.count * 2))
        XCTAssertEqual(try package.u32(countingAnswers + 28), UInt32(MP3TestFixture.tone.count))
        let ignored = Int(try package.u32(countingQuestion + 0x98))
        XCTAssertEqual(try package.u32(countingQuestion + 0x9c), 2)
        XCTAssertEqual(try package.u32(ignored), 4103)
        XCTAssertEqual(try package.u32(ignored + 4), 4104)
        XCTAssertEqual(try package.u32(countingQuestion + 0x7c), 1)
    }

    func testAssessmentKeepsSelectorWrongPageHintAndSequentialSearch() throws {
        let assessment: [UInt32] = [35, 1, 1, 0, 2, 3, 1, 1, 0, 0, 0, 0, 0, 0, 255, 3, 6, 7, 8, 15, 0]
        let search: [UInt32] = [30, 1, 1, 2, 2, 3, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 15, 0]
        let manual = record(selector: 4201, correct: [4202], nearby: [4203], hint: [14], success: [4])
        let automatic = record(correct: [4204], success: [4])
        let (_, variants) = try BNLGameEntries.readForConversion(fixture([
            (assessment, [manual]), (search, [automatic])
        ]))
        let variant = try XCTUnwrap(variants.first)
        XCTAssertEqual(variant.routes.map(\.mediaIDs), [[0, 1], [13]])
        let (games, entries) = (variant.games, variant.entries)
        XCTAssertEqual(entries, ["1101": 0, "52100": 0, "52101": 1])
        let assessmentGame = try XCTUnwrap(games.first)
        let question = try XCTUnwrap(assessmentGame.questions.first)
        XCTAssertTrue(assessmentGame.manual)
        XCTAssertEqual(assessmentGame.selectAgain, 7)
        XCTAssertEqual(question.selector, 4201)
        XCTAssertEqual(question.correct, [4202])
        XCTAssertTrue(question.timedFeedback)
        XCTAssertEqual(question.hints.map(\.code), [4203])
        XCTAssertEqual(question.hints.map(\.media), [14])
        XCTAssertEqual(games.last?.automaticPromptMode, 1)
        XCTAssertEqual(games.last?.questions.first?.retries, [2, 3])
    }

    func testInvalidPoolQuotaAndUnverifiedExtraPlaylistAreRejected() throws {
        let normal = record(correct: [4100], feedback: [65535], success: [4])
        let header: [UInt32] = [30, 3, 0, 1, 2, 3, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0]
        var quota = header
        quota[11] = 2
        XCTAssertThrowsError(try BNLGameEntries.readForConversion(fixture([(quota, [normal, normal, normal])])))
        XCTAssertThrowsError(try BNLGameEntries.readForConversion(
            fixture([(header, [normal, normal, normal])], verifyExtraPlaylist: false)
        ))
    }

    private func record(selector: UInt32 = 0, correct: [UInt32], nearby: [UInt32] = [],
                        mode: UInt32 = 1, feedbackMode: UInt32 = 0, feedback: [UInt32] = [],
                        repeatMedia: [UInt32] = [], hint: [UInt32] = [], success: [UInt32]) -> [UInt32] {
        var words: [UInt32] = [selector, 1, mode, mode, feedbackMode, 3, 0, 0, 65535, 65535, 15, selector == 0 ? 0 : 1]
        if selector > 0 { words.append(selector) }
        let prompts = Array(repeating: UInt32(1), count: 3 * (mode == 2 ? correct.count : 1))
        let lists: [[UInt32]] = [prompts, correct, nearby, feedback, repeatMedia, hint, [2, 3, 4],
                                 success, [5], [], feedbackMode == 3 ? [0] : []]
        for list in lists {
            words.append(UInt32(list.count))
            words.append(contentsOf: list)
        }
        return words
    }

    private func fixture(_ games: [([UInt32], [[UInt32]])], verifyExtraPlaylist: Bool = true) throws -> Data {
        let context = BNLContext.v103
        let first = BNLBook.key(context.table1[2])
        let second = BNLBook.key(context.table2[0])
        let pointerTable = 0x200
        let mapping = pointerTable + 20
        let sequence = mapping + 12
        var bytes = Data(repeating: 0, count: sequence)
        func setPointer(_ field: Int, _ value: Int) throws {
            NODOpenBook.put(&bytes, field, try BNLBook.encodePointer(UInt32(value), first, second))
        }
        func append<T: FixedWidthInteger>(_ value: T) {
            var encoded = value.littleEndian
            withUnsafeBytes(of: &encoded) { bytes.append(contentsOf: $0) }
        }
        for (index, value) in Array("Chomptech".utf8).enumerated() { bytes[0x1c0 + index] = value ^ 0x80 }
        for (index, value) in [UInt8(2), 0x42, 0x58, 0x47].enumerated() {
            bytes[0x1b8 + index] = BNLBook.encodeByte(value, first, second)
        }
        try setPointer(0, pointerTable)
        NODOpenBook.put(&bytes, pointerTable, UInt32.max)
        try setPointer(0x30, 1)
        try setPointer(0x34, games.count)
        try setPointer(0x194, 1100)
        try setPointer(0x198, 1102)
        NODOpenBook.put(&bytes, 0x19c, UInt32(sequence))
        if verifyExtraPlaylist { try setPointer(0x1b4, sequence) }
        for (index, value) in [UInt32(0), 3, 1].enumerated() {
            NODOpenBook.put(&bytes, mapping + 4 * index, value)
        }
        for number: UInt16 in [4, 1, 2, 3, 4] { append(number) }
        let playlists: [(Int, [UInt16])] = [(1, [0xf501, 13]), (0, [0xfc22, 0, 1]), (2, [1, 14]), (3, [0xd001, 1])]
        for (index, playlist) in playlists {
            try setPointer(pointerTable + 4 * (index + 1), bytes.count)
            for value in playlist { append(value) }
        }
        let directory = bytes.count
        try setPointer(0xa0, directory)
        bytes.append(Data(repeating: 0, count: 4 * games.count))
        for (gameIndex, game) in games.enumerated() {
            NODOpenBook.put(&bytes, directory + 4 * gameIndex, UInt32(bytes.count))
            for field in game.0 { append(field) }
            let vector = bytes.count
            bytes.append(Data(repeating: 0, count: 4 * game.1.count))
            for (index, question) in game.1.enumerated() {
                NODOpenBook.put(&bytes, vector + 4 * index, UInt32(bytes.count))
                for field in question { append(field) }
            }
        }
        let media = bytes.count
        let tracks = 15
        let offset = media + 8 * tracks
        let tone = MP3TestFixture.tone
        let sectors = (tone.count + 511) / 512
        bytes.append(Data(repeating: 0, count: 8 * tracks))
        try setPointer(4, media)
        try setPointer(0x20, tracks)
        for id in 0..<tracks {
            try setPointer(media + id * 8, offset)
            try setPointer(media + id * 8 + 4, (1 << 24) | sectors)
        }
        let keys = Array(context.table1.prefix(16)).map(BNLBook.key)
        let allocation = tone + Data(repeating: 0, count: sectors * 512 - tone.count)
        bytes.append(BNLBook.encodeAudio(allocation, offset: offset, keys: keys))
        return bytes
    }
}
