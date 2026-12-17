import XCTest
@testable import PenCore

final class BNLWriterTests: XCTestCase {
    private let originalHeaderHex = "2b4d85962a858596ffffffffebec8597cbf98496cb388596cb788596eb4c8549e73f8596cbb88596cb738596cbf88496ebec8496eb4c8596cb778596cb748596eb4c8596cbf68496cb308596cb708596cbb08596cbf08496cb2f8596cb6f8596cbaf8596cbef8496cb2e8596cb6e8596ffffffffffffffffcb338596ffffffffcb768596cbb68596cb358596cb378596ffffffffcbf58496cb348596ffffffff2a858596ffffffffffffffffffffffffffffffffffffffffea4ca596eb4c8596cbb38596cbf38496cb728596cbf28496cb2d8596cb718596cbb18596cbf18496ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff00000000ffffffffffffffffffffffffffffffffffffffffec4d8697cbb48596cbf48496cbf78496600000009f000000cb758596cbb58596cb368596cbb78596ffffffffffffffffffffffffe2888596eba77596ffffffff8b358596709c657e706e657e84050000ffffffff00000000ffffffffffffffffffffffffcbae8596222a6d4affffffffc3e8efedf0f4e5e3e87f7f7f7f7f7f7f323032313037323056322e312e34202032303234303331345665723039ffffff32303234303732343531443435373041"
    private func header() -> Data {
        var bytes = [UInt8](); var index = originalHeaderHex.startIndex
        while index < originalHeaderHex.endIndex {
            let next = originalHeaderHex.index(index, offsetBy: 2)
            bytes.append(UInt8(originalHeaderHex[index..<next], radix: 16)!); index = next
        }
        return Data(bytes)
    }
    private func context() throws -> BNLContext {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("毛毛虫固件程序版本/毛毛虫二代笔（18版）v103/startup.bin")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("Original v103 firmware unavailable") }
        return try BNLContext(firmware: Data(contentsOf: url))
    }
    func testOriginalLayoutIncludesRangesEventsAndAllRouteList() throws {
        let context = try context()
        let points = [BNLWritePoint(code: 100, mediaIDs: [0,1]), .init(code: 101, mediaIDs: [1]), .init(code: 104, mediaIDs: [])]
        let out = try BNLWriter.build(header: header(), context: context, points: points, audio: [MP3TestFixture.tone, MP3TestFixture.tone])
        let book = try BNLBook(data: out, context: context)
        func pointer(_ at: Int) throws -> Int {
            let raw = try out.u32(at)
            return Int(raw == 0 || raw == .max ? raw : BNLBook.decodePointer(raw, 68, 4))
        }
        XCTAssertEqual(try pointer(4), try pointer(0xa0))
        XCTAssertEqual(try pointer(0x1c), 3 << 16)
        XCTAssertEqual(try pointer(0x190), 3 * 4)
        XCTAssertEqual(try out.u32(0x150), .max)
        XCTAssertEqual(try out.u32(0x200), .max)
        let end = Int(try out.u32(0x19c))
        XCTAssertEqual(try out.u16(end), 2)
        XCTAssertEqual(try out.u32(end+2), 100)
        XCTAssertEqual(try out.u32(end+6), 104)
        XCTAssertEqual(try out.u32(end+10), 101)
        XCTAssertEqual(try out.u32(end+14), 0) // singleton convention from original packages
        var covered = Set(end..<(end+18))
        for field in BNLWriter.eventFields {
            let at = try pointer(field)
            XCTAssertEqual(try out.u16(at), 0)
            covered.formUnion(at..<(at+2))
        }
        let all = try pointer(0x1b4)
        XCTAssertEqual(try out.u16(all), 3)
        XCTAssertEqual(try (0..<3).map { try out.u16(all+2+$0*2) }, [1,2,3])
        covered.formUnion(all..<(all+8))
        let firstPlaylist = try XCTUnwrap(book.routes.first?.playlistOffset)
        XCTAssertEqual(covered, Set(end..<firstPlaylist))
        XCTAssertNil(book.routes[2].index)
        XCTAssertNil(book.routes[3].index)
        XCTAssertEqual(book.routes[4].mediaIDs, [])
        for track in book.media {
            let audio = try book.allocatedAudio(track)
            XCTAssertEqual(audio.prefix(MP3TestFixture.tone.count), MP3TestFixture.tone)
            XCTAssertGreaterThan(try MP3Decoder.validate(Data(audio.prefix(MP3TestFixture.tone.count))).sampleFrames, 0)
        }
    }
    func testUnsafeTemplateInvalidRoutesAndUnknownMediaAreRejected() throws {
        let context = try context(); let point = BNLWritePoint(code: 100, mediaIDs: [0])
        var changed = header(); changed[0x184] ^= 1
        XCTAssertThrowsError(try BNLWriter.build(header: changed, context: context, points: [point], audio: [MP3TestFixture.tone]))
        XCTAssertThrowsError(try BNLWriter.build(header: header(), context: context, points: [point, point], audio: [MP3TestFixture.tone]))
        XCTAssertThrowsError(try BNLWriter.build(header: header(), context: context, points: [.init(code: 100, mediaIDs: [2])], audio: [MP3TestFixture.tone]))
        XCTAssertThrowsError(try BNLWriter.build(header: header(), context: context, points: [point], audio: [Data([1,2,3])]))
    }
    func testPortableBNLReimportKeepsMP3ContentWithoutSourcePadding() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let template = directory.appendingPathComponent("template-header.bin")
        let input = directory.appendingPathComponent("padded.penpkg")
        let output = directory.appendingPathComponent("padded.bnl")
        try header().write(to: template)

        let tagged = MP3TestFixture.tone + Data("TAG".utf8) + Data(repeating: 0, count: 125)
        let points: [ReadingPackage.Point] = [.init(oid: 100_001, tracks: [0])]
        let book = ReadingPackage(title: "Padding", points: points,
                                  audio: [tagged + Data(repeating: 0, count: 640)])
        try ReadingPackageConversion.encode(book).write(to: input)
        var options = ReadingPackageConversion.Options()
        options.template = template

        _ = try ReadingPackageConversion.convert(input, to: output, as: .bnl, options: options)
        let decoded = try ReadingPackageConversion.read(output, as: .bnl)
        XCTAssertEqual(decoded.points, points)
        XCTAssertEqual(decoded.audio, [tagged])
    }

    func testGoGoConversionReportsSystemControlsAndPreservesRoutes() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("samples/tadpole/GoGo默认卡-儿歌_364_581.bnf")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("Local GoGo BNF unavailable") }
        let source = try BNFBook(data: Data(contentsOf: url))
        let context = try context()
        // Public API requires a parsed template with the exact audited header.
        let templateURL = root.appendingPathComponent("[需解压使用]牛津阅读树拓展阅读 点读版升级套装 Level 1+ 36册/ORT_L1_The_Journey_P.bnl")
        guard FileManager.default.fileExists(atPath: templateURL.path) else { throw XCTSkip("Local audited template unavailable") }
        let template = try BNLBook(data: Data(contentsOf: templateURL), context: context)
        let recordingURL = root.appendingPathComponent("samples/tadpole/宝宝巴士录音贴纸_214_378.bnf")
        if FileManager.default.fileExists(atPath: recordingURL.path) {
            let recording = try BNFBook(data: Data(contentsOf: recordingURL))
            XCTAssertTrue(recording.commands.contains { $0.isHighFlagged })
            XCTAssertThrowsError(try BNFToBNLConverter.convert(recording, template: template, systemControls: .omitWithReport))
        }
        XCTAssertThrowsError(try BNFToBNLConverter.convert(source, template: template))
        let result = try BNFToBNLConverter.convert(source, template: template, systemControls: .omitWithReport)
        XCTAssertEqual(result.report.omittedSystemControls.map(\.type), [30,3])
        XCTAssertTrue(result.report.omittedSystemControls.allSatisfy { $0.randomWord == .max && $0.trailingWord == 0 })
        let expectedModes = source.commands.filter { $0.oid != nil && $0.type == 2 && $0.trailingWord != 1 }
        XCTAssertEqual(result.report.normalizedPlaybackModes.map(\.oid), expectedModes.map { $0.oid! })
        XCTAssertEqual(result.report.normalizedPlaybackModes.map(\.trailingWord), expectedModes.map(\.trailingWord))
        let reportRoundtrip = try JSONDecoder().decode(BNFToBNLReport.self, from: JSONEncoder().encode(result.report))
        XCTAssertEqual(reportRoundtrip.normalizedPlaybackModes.count, expectedModes.count)
        XCTAssertEqual(result.report.routeCount, 1)
        XCTAssertEqual(result.report.originalMediaIndices, Array(16...26))
        let readback = try BNLBook(data: result.data, context: context)
        XCTAssertEqual(readback.routes.count, 1)
        XCTAssertEqual(readback.routes[0].code, 91998625)
        XCTAssertEqual(readback.routes[0].mediaIDs, Array(0...10))
        for track in readback.media {
            let original = try source.validatedAudio(at: track.id + 16)
            XCTAssertEqual(try readback.allocatedAudio(track).prefix(original.count), original)
        }
    }

}

extension BNLWriterTests {
    // Six independently decodable copies make a long donor with a Layer III bit reservoir.
    // The fragment is longer than five copies, so it can occur just once in the donor.
    private func truncatedBook(damageOneByte: Bool) throws -> (book: BNLBook, donor: Data) {
        let donor = (0..<6).reduce(into: Data()) { data, _ in data.append(MP3TestFixture.tone) }
        var fragment = donor.subdata(in: 1454..<(donor.count - 260))
        XCTAssertNil(MP3Structure.bounds(fragment))
        if damageOneByte { fragment[123] ^= 1 }
        let points = [BNLWritePoint(code: 721001, mediaIDs: [0, 1]),
                      .init(code: 721002, mediaIDs: [1]),
                      .init(code: 721003, mediaIDs: [0])]
        var bytes = try BNLWriter.build(header: header(), context: .v103, points: points, audio: [donor, donor])
        let parsed = try BNLBook(data: bytes, context: .v103)
        let broken = try XCTUnwrap(parsed.media.first)
        fragment.append(Data(repeating: 0, count: broken.allocatedLength - fragment.count))
        let encoded = BNLBook.encodeAudio(fragment, offset: broken.offset, keys: parsed.audioKeys)
        bytes.replaceSubrange(broken.offset..<(broken.offset + broken.allocatedLength), with: encoded)
        return (try BNLBook(data: bytes, context: .v103), donor)
    }

    private func repairTargetTemplate() throws -> Data {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let template = root.appendingPathComponent("samples/tadpole/宝宝巴士录音贴纸_214_378.bnf")
        guard FileManager.default.fileExists(atPath: template.path) else { throw XCTSkip("Local BNF template unavailable") }
        return try Data(contentsOf: template)
    }

    func testLegacyWritersKeepBlankEdgesAndDistinctEqualMediaSlots() throws {
        let template = try repairTargetTemplate()
        let sourcePoints: [BNLWritePoint] = [
            .init(code: 100_000, mediaIDs: []), .init(code: 100_001, mediaIDs: [2, 0, 2]),
            .init(code: 100_003, mediaIDs: [0]), .init(code: 100_004, mediaIDs: [])
        ]
        let audio = Array(repeating: MP3TestFixture.tone, count: 3)
        let data = try BNLWriter.build(header: header(), context: .v103, points: sourcePoints, audio: audio)
        let bnl = try BNLBook(data: data, context: .v103)
        let forward = try BNLToBNFConverter.convert(bnl, template: template)
        XCTAssertEqual(forward.report.mediaCount, 3)
        XCTAssertEqual(forward.report.mappedRouteCount, 4)
        XCTAssertEqual(forward.report.emptySlotCount, 1)
        XCTAssertEqual(forward.data, try BNFWriter.write(template: template, points: sourcePoints, audio: audio))

        let bnf = try BNFBook(data: forward.data)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("[需解压使用]牛津阅读树拓展阅读 点读版升级套装 Level 1+ 36册/ORT_L1_The_Journey_P.bnl")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("Local audited template unavailable") }
        let target = try BNLBook(data: Data(contentsOf: url), context: .v103)
        let back = try BNFToBNLConverter.convert(bnf, template: target, systemControls: .omitWithReport)
        XCTAssertEqual(back.report.routeCount, 5)
        XCTAssertEqual(back.report.originalMediaIndices, [0, 2])
        XCTAssertEqual(back.report.unreferencedMediaIndices, [1])
        let restored = try BNLBook(data: back.data, context: .v103)
        XCTAssertEqual(restored.routes.map(\.code), Array(100_000...100_004))
        XCTAssertEqual(restored.routes.map(\.mediaIDs), [[], [1, 0, 1], [], [0], []])
        XCTAssertTrue(restored.routes.allSatisfy { $0.index != nil })
        XCTAssertEqual(restored.media.count, 2)
    }

    func testLegacyPackageCanBeSerializedWithoutEmptyPoints() throws {
        let routes: [(UInt32, [Int])] = [(1, []), (2, [7, 3, 7]), (3, [3])]
        let package = try IndexedAudioPackage(format: .bnl, routes: routes, mediaIDs: [7, 3],
            bookID: 42, coverOIDs: [3]) { _ in MP3TestFixture.tone }
        let model = try ReadingPackageConversion.read(ReadingPackageConversion.encode(package.book),
            suffix: "penpkg", title: "test", sourceTemplate: nil)
        XCTAssertEqual(model.bookID, 42)
        XCTAssertEqual(model.coverOIDs, [3])
        XCTAssertEqual(model.points, [.init(oid: 2, tracks: [1, 0, 1]), .init(oid: 3, tracks: [0])])
        XCTAssertEqual(model.audio, [MP3TestFixture.tone, MP3TestFixture.tone])
        XCTAssertEqual(package.originalMediaIDs, [3, 7])
        XCTAssertThrowsError(try IndexedAudioPackage(format: .bnl, routes: routes, mediaIDs: [3]) { _ in MP3TestFixture.tone })
        XCTAssertThrowsError(try IndexedAudioPackage(format: .bnl, routes: routes, mediaIDs: [7, 3]) { _ in Data([0]) })
    }

    func testOpenNODKeepsSourceIDsWhenCompactingSparseMedia() throws {
        let tone = MP3TestFixture.tone
        let cover = try XCTUnwrap(MP3Structure.join(tone, tone))
        let raw = try BNLWriter.build(header: header(), context: .v103,
            points: [.init(code: 101, mediaIDs: [1]), .init(code: 103, mediaIDs: [3])],
            audio: [tone, tone, tone, cover])
        let input = try BNLBook(data: raw, context: .v103)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".nod")
        defer { try? FileManager.default.removeItem(at: output) }
        let report = try input.convertToOpenNOD(coverCode: 103, bookID: 77, to: output)
        XCTAssertEqual(report.media.map(\.id), [1, 3])
        XCTAssertEqual(report.routes.map(\.mediaID), [1, 3])
        XCTAssertEqual(report.skippedEmptyRoutes, 1)
        let nod = try NODOpenBook(data: Data(contentsOf: output))
        XCTAssertEqual(nod.coverCodes, [103])
        XCTAssertEqual(nod.coverAudio, cover)
        XCTAssertEqual(nod.routes, [.init(code: 101, audio: tone)])
    }

    func testSameBookRepairsUniqueFragmentAndPreservesDonorAndRoutes() throws {
        let (source, donor) = try truncatedBook(damageOneByte: false)
        let result = try BNLToBNFConverter.convert(source, template: repairTargetTemplate())
        let repairs = try XCTUnwrap(result.report.audioRepairs)
        XCTAssertEqual(repairs.count, 1)
        let repair = try XCTUnwrap(repairs.first)
        XCTAssertEqual(repair.mediaID, 0)
        XCTAssertEqual(repair.donorMediaID, 1)
        XCTAssertEqual(repair.pointCodes, [721001, 721003])
        XCTAssertEqual(repair.matchedByteStart, 1454)
        XCTAssertEqual(repair.matchedByteEnd, donor.count - 260)
        let output = try BNFBook(data: result.data)
        let routes = try output.audioRoutes(allowSystemControls: true)
        XCTAssertEqual(routes.map(\.oid), [721001, 721002, 721003])
        XCTAssertEqual(routes.map(\.mediaIndices), [[0, 1], [1], [0]])
        XCTAssertEqual(try output.validatedAudio(at: 1), donor)
        let recovered = try MP3Decoder.validate(output.validatedAudio(at: 0))
        let complete = try MP3Decoder.validate(donor)
        XCTAssertEqual(recovered.sampleRate, complete.sampleRate)
        // The generated donor has 417/418-byte MPEG-1 frames. The chosen byte
        // window starts within frame 3 and ends within frame 29.
        XCTAssertEqual(repair.firstFrame, 4)
        XCTAssertEqual(repair.endFrame, 30)
        XCTAssertEqual(recovered.sampleFrames, 26 * 1152)
    }

    func testUnmatchedRecordingNamesItsPointCodes() throws {
        let (source, _) = try truncatedBook(damageOneByte: true)
        let template = try repairTargetTemplate()
        XCTAssertThrowsError(try BNLToBNFConverter.convert(source, template: template)) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("721001"), message)
            XCTAssertTrue(message.contains("721003"), message)
            XCTAssertFalse(message.contains("721002"), message)
        }
    }
}

extension BNLWriterTests {
    func testPermutedRegistrationUsesExplicitPlaylistIndices() throws {
        let points = [BNLWritePoint(code: 721001, mediaIDs: [0, 1]),
                      .init(code: 721003, mediaIDs: [1]),
                      .init(code: 721004, mediaIDs: [0])]
        var data = try BNLWriter.build(header: header(), context: .v103, points: points,
                                       audio: [MP3TestFixture.tone, MP3TestFixture.tone])
        let mapStart = Int(try data.u32(0x19c)) - 4 * 4
        data[mapStart] = 2
        data[mapStart + 12] = 0
        let book = try BNLBook(data: data, context: .v103)
        XCTAssertEqual(book.routes.map(\.code), [721001, 721002, 721003, 721004])
        XCTAssertEqual(book.routes.map(\.index), [2, nil, 1, 0])
        XCTAssertEqual(book.routes.map(\.mediaIDs), [[0], [], [1], [0, 1]])

        data[mapStart + 12] = 2
        XCTAssertThrowsError(try BNLBook(data: data, context: .v103))
        data[mapStart + 12] = 3
        XCTAssertThrowsError(try BNLBook(data: data, context: .v103))
    }

    func testInspectorAcceptsValidBNLWithIndexBeyond128KiB() throws {
        let codes: [UInt32] = [721000, 721001, 721002, 721003, 753768]
        let points = codes.map { BNLWritePoint(code: $0, mediaIDs: [0]) }
        let data = try BNLWriter.build(header: header(), context: .v103, points: points, audio: [MP3TestFixture.tone])
        XCTAssertGreaterThan(try data.u32(0x19c), 0x20000)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("bnl")
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file)
        let report = try Inspector.inspect(file)
        XCTAssertEqual(report.format, "🐛 BNL（模式 2）")
        XCTAssertEqual(report.details["明文索引序号数量"], "5")
        XCTAssertEqual(report.details["索引空槽"], "32764")
    }
}
