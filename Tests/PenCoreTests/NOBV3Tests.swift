import Foundation
import XCTest
@testable import PenCore

final class NOBV3Tests: XCTestCase {
    func testNativeEncryptedNOBWithShortIndexMetadata() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = root.appendingPathComponent("导出固件/小蝌蚪导出固件/system/book/17598.nob")
        guard FileManager.default.fileExists(atPath: source.path) else { throw XCTSkip("本地 NOB 样本未下载。") }
        let book = try ReadingPackageConversion.read(source, as: .nob)

        XCTAssertEqual(book.coverOIDs, [64_867])
        XCTAssertEqual(book.points.count, 948)
        XCTAssertEqual(book.points.first?.oid, 10_001)
        XCTAssertTrue(book.points.allSatisfy { $0.tracks.count == 1 && $0.playback == .ordered })
        XCTAssertTrue(book.limitations.isEmpty)
    }

    func testQuizOnlyAnswerRemainsIndexedWithSilentAudio() throws {
        let cover: UInt32 = 96_000_000
        let answer = cover + 1
        let entry: UInt32 = 52_100
        let question = NOBV3.Question(selector: nil, prompt: 2, success: 3, failure: 4, error: 5,
                                     attempts: 3, correct: [answer], hints: [])
        let game = NOBV3.Game(entry: entry, manual: false, perRound: 1, opening: 6,
                              ending: 7, selectAgain: 5, questions: [question])
        let package = try NOBV3.build(cover: cover, routes: [.init(code: cover, mediaIDs: [1])],
                                      games: [game], answersWithoutAudio: [answer], date: "20261129") { id in
            Data([UInt8(id)])
        }
        let index = Int(try package.u32(0x4c))
        XCTAssertEqual(try package.u32(0x50), 36)
        XCTAssertEqual(try package.u32(index), entry)
        XCTAssertEqual(try package.u16(index + 4), 4)
        XCTAssertEqual(try package.u32(index + 12), cover)
        XCTAssertEqual(try package.u16(index + 16), 7)
        XCTAssertEqual(try package.u32(index + 24), answer)
        XCTAssertEqual(try package.u16(index + 28), 1)

        let answerRoute = Int(try package.u32(index + 32))
        let media = Int(try package.u32(0x44))
        let offset = media + Int(try package.u32(answerRoute + 20))
        let end = offset + Int(try package.u32(answerRoute + 24))
        XCTAssertEqual(package.subdata(in: offset..<end).sha256,
                       "afeced10aa46bd59dcb2f325193a8d56ffad2e89fe9bde5d15db568a6421eba4")
        let gameRoute = Int(try package.u32(index + 8))
        let firstQuestion = Int(try package.u32(gameRoute + 20))
        let correctList = Int(try package.u32(firstQuestion + 0x80))
        XCTAssertEqual(try package.u32(correctList), answer)
    }
}
