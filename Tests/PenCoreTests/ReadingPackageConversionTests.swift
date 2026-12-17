import Foundation
import XCTest
@testable import PenCore

final class ReadingPackageConversionTests: XCTestCase {
    private let converter = ReadingPackageConversion.self
    private let cover: UInt32 = 40_000_001
    private let oid: UInt32 = 40_000_002

    private func workspace() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func book(playback: ReadingPackage.Playback = .ordered, hasCover: Bool = false) throws -> ReadingPackage {
        let first = MP3TestFixture.tone
        let second = try XCTUnwrap(MP3Structure.join(first, first))
        var points: [ReadingPackage.Point] = [.init(oid: oid, tracks: [1, 0, 1], playback: playback)]
        if hasCover { points.append(.init(oid: cover, tracks: [0])) }
        return .init(title: "跨品牌测试", bookID: 120, coverOIDs: hasCover ? [cover] : [],
                     points: points, audio: [first, second])
    }

    func testNOBRoundTripRemapsAndPreservesCycleWithRepeatedTrack() throws {
        let folder = try workspace()
        let original = try book(playback: .cycle, hasCover: true)
        let input = folder.appendingPathComponent("input.penpkg")
        let target = folder.appendingPathComponent("\(cover).nob")
        let output = folder.appendingPathComponent("output.penpkg")
        try converter.encode(original).write(to: input)
        var options = ReadingPackageConversion.Options()
        options.oidMap = [oid: oid + 1]
        let report = try converter.convert(input, to: target, as: .nob, options: options)
        XCTAssertEqual(report.pointCount, 2)
        XCTAssertEqual(report.trackCount, 2)
        XCTAssertEqual(report.coverOIDs, [cover])
        XCTAssertEqual(report.sourceSHA256, try Data(contentsOf: input).sha256)
        XCTAssertEqual(report.outputSHA256, try Data(contentsOf: target).sha256)
        XCTAssertThrowsError(try converter.convert(input, to: target, as: .nob, options: options))
        XCTAssertThrowsError(try original.remapping([oid: cover]))
        XCTAssertThrowsError(try original.remapping([oid + 2: oid + 1]))
        _ = try converter.convert(target, to: output, as: .penpkg)
        let actual = try converter.read(output)
        try original.remapping(options.oidMap).verifyAudio(in: actual)
        XCTAssertEqual(actual.coverOIDs, [cover])
        XCTAssertEqual(actual.sourceFormat, .nob)
        var corrupted = try Data(contentsOf: target)
        corrupted[corrupted.count - 129] ^= 1
        XCTAssertThrowsError(try PortableNOB.read(corrupted, title: ""))
    }

    func testOpenNODRequiresConsentAndRecordsNormalizedPlayback() throws {
        let folder = try workspace()
        let original = try book(playback: .cycle, hasCover: true)
        let input = folder.appendingPathComponent("input.penpkg")
        let output = folder.appendingPathComponent("output.nod")
        try converter.encode(original).write(to: input)
        XCTAssertThrowsError(try converter.convert(input, to: output, as: .nod))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.appendingPathExtension("conversion.json").path))
        var options = ReadingPackageConversion.Options()
        options.allowLossy = true
        let report = try converter.convert(input, to: output, as: .nod, options: options)
        XCTAssertEqual(report.changes.count, 2)
        let rebuilt = try converter.read(output)
        XCTAssertEqual(rebuilt.coverOIDs, [cover])
        let route = try XCTUnwrap(rebuilt.points.first(where: { $0.oid == oid }))
        let joined = try XCTUnwrap(MP3Structure.join(original.audio[1], original.audio[0]))
        XCTAssertEqual(rebuilt.audio[route.tracks[0]], MP3Structure.join(joined, original.audio[1]))
    }

    func testNOBKeepsCycleWhenAnAdditionalCoverBecomesABodyPoint() throws {
        let folder = try workspace()
        var original = try book(playback: .cycle, hasCover: true)
        original.coverOIDs.append(oid)
        let input = folder.appendingPathComponent("input.penpkg")
        let output = folder.appendingPathComponent("\(cover).nob")
        try converter.encode(original).write(to: input)

        XCTAssertThrowsError(try converter.convert(input, to: output, as: .nob))
        var options = ReadingPackageConversion.Options()
        options.allowLossy = true
        let report = try converter.convert(input, to: output, as: .nob, options: options)
        let rebuilt = try converter.read(output)
        XCTAssertEqual(report.changes.count, 1)
        XCTAssertEqual(rebuilt.coverOIDs, [cover])
        XCTAssertEqual(rebuilt.points.first(where: { $0.oid == oid })?.playback, .cycle)
        try original.verifyAudio(in: rebuilt)
    }

    func testExplicitBookMetadataRequiresATargetThatWritesIt() throws {
        let folder = try workspace()
        let input = folder.appendingPathComponent("input.penpkg")
        try converter.encode(book(hasCover: true)).write(to: input)

        let nob = folder.appendingPathComponent("\(cover).nob")
        var options = ReadingPackageConversion.Options()
        options.bookID = 221
        XCTAssertThrowsError(try converter.convert(input, to: nob, as: .nob, options: options)) {
            XCTAssertTrue($0.localizedDescription.contains("书号"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: nob.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: nob.appendingPathExtension("conversion.json").path))

        let nod = folder.appendingPathComponent("output.nod")
        options.revision = 5
        XCTAssertThrowsError(try converter.convert(input, to: nod, as: .nod, options: options)) {
            XCTAssertTrue($0.localizedDescription.contains("修订号"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: nod.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: nod.appendingPathExtension("conversion.json").path))

        let penpkg = folder.appendingPathComponent("output.penpkg")
        _ = try converter.convert(input, to: penpkg, as: .penpkg, options: options)
        let rebuilt = try converter.read(penpkg)
        XCTAssertEqual(rebuilt.bookID, 221)
        XCTAssertEqual(rebuilt.revision, 5)
    }

    func testRequiredTemplateIsCheckedBeforeLoadingSource() throws {
        let folder = try workspace()
        let input = folder.appendingPathComponent("missing.penpkg")
        let formats: [ReadingPackage.Format] = [.bnl, .bnf, .bnf10, .t6nod, .gmv]
        for format in formats {
            let output = folder.appendingPathComponent("out.\(format.fileExtension)")
            XCTAssertThrowsError(try converter.convert(input, to: output, as: format)) { error in
                XCTAssertTrue(error.localizedDescription.contains("模板"), format.rawValue)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }

    func testOIDMapRejectsConflictingRepeatedKeysIncludingEscapedKeys() throws {
        let folder = try workspace()
        let map = folder.appendingPathComponent("oid-map.json")
        let repeated = #"{"1234": 5678, "1234": 9012}"#
        let escapedRepeat = #"{"1234": 5678, "\u0031234": 9012}"#
        for input in [repeated, escapedRepeat] {
            try Data(input.utf8).write(to: map)
            XCTAssertThrowsError(try converter.readOIDMap(map)) {
                XCTAssertTrue($0.localizedDescription.contains("重复的源点读码"))
            }
        }

        let valid = #"{"\u0031234": 5678, "1235": 9012}"#
        for encoding in [String.Encoding.utf8, .utf16, .utf32LittleEndian] {
            try XCTUnwrap(valid.data(using: encoding)).write(to: map)
            XCTAssertEqual(try converter.readOIDMap(map), [1234: 5678, 1235: 9012])
        }
    }

    func testCompetingPackageSavesPublishAMatchingReceipt() throws {
        let folder = try workspace()
        let output = folder.appendingPathComponent("并发.penpkg")
        let receipt = output.appendingPathExtension("conversion.json")

        DispatchQueue.concurrentPerform(iterations: 16) { writer in
            try? ConversionFiles.save(Data([UInt8(writer)]), report: ["writer": UInt8(writer)], to: output)
        }

        let package = try Data(contentsOf: output)
        let report = try JSONDecoder().decode([String: UInt8].self, from: Data(contentsOf: receipt))
        XCTAssertEqual(package, Data([try XCTUnwrap(report["writer"])]))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)),
                       [output.lastPathComponent, receipt.lastPathComponent])
    }

    func testLateFileCollisionPreservesTheCompetingFile() throws {
        let folder = try workspace()
        let fm = FileManager.default
        let original = Data("competitor".utf8)
        let packageCollision = folder.appendingPathComponent("package.penpkg")
        let orphanReceipt = packageCollision.appendingPathExtension("conversion.json")
        XCTAssertThrowsError(try ConversionFiles.save(Data([0]), report: RacingReport(file: packageCollision, bytes: original),
                                                      to: packageCollision))
        XCTAssertEqual(try Data(contentsOf: packageCollision), original)
        XCTAssertFalse(fm.fileExists(atPath: orphanReceipt.path))

        let blockedPackage = folder.appendingPathComponent("receipt.penpkg")
        let receiptCollision = blockedPackage.appendingPathExtension("conversion.json")
        XCTAssertThrowsError(try ConversionFiles.save(Data([1]), report: RacingReport(file: receiptCollision, bytes: original),
                                                      to: blockedPackage))
        XCTAssertFalse(fm.fileExists(atPath: blockedPackage.path))
        XCTAssertEqual(try Data(contentsOf: receiptCollision), original)
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: folder.path)),
                       [packageCollision.lastPathComponent, receiptCollision.lastPathComponent])
    }

    private struct RacingReport: Encodable {
        let file: URL
        let bytes: Data

        func encode(to encoder: Encoder) throws {
            try bytes.write(to: file, options: .withoutOverwriting)
            var container = encoder.singleValueContainer()
            try container.encode("report")
        }
    }

    func testT6ToNOBAndBackPreservesOrderedAudio() throws {
        let folder = try workspace()
        let original = try book()
        let input = folder.appendingPathComponent("template.nod")
        let native = try t6Template()
        try native.write(to: input)
        let source = folder.appendingPathComponent("source.penpkg")
        try converter.encode(original).write(to: source)
        var options = ReadingPackageConversion.Options()
        options.template = input
        let output = folder.appendingPathComponent("book.nod")
        _ = try converter.convert(source, to: output, as: .t6nod, options: options)
        XCTAssertEqual(try PackageIdentification.inspect(output).format, .t6nod)
        let read = try converter.read(output)
        XCTAssertEqual(read.sourceFormat, .t6nod)
        XCTAssertEqual(read.bookID, 120)
        try original.verifyAudio(in: read)

        let nob = folder.appendingPathComponent("\(oid).nob")
        options.coverOID = oid
        _ = try converter.convert(output, to: nob, as: .nob, options: options)
        try original.verifyAudio(in: converter.read(nob))
        options.coverOID = nil
        options.bookID = 121
        options.allowLossy = true
        let back = folder.appendingPathComponent("again.nod")
        let report = try converter.convert(nob, to: back, as: .t6nod, options: options)
        XCTAssertEqual(report.changes.count, 1)
        let last = try converter.read(back)
        try original.verifyAudio(in: last)
        XCTAssertEqual(last.bookID, 121)
    }

    func testT6SharedAudioSpanPreservesTracksAtSameOffsetWithDifferentLengths() throws {
        let full = MP3TestFixture.tone + MP3TestFixture.tone
        let prefixLength = MP3TestFixture.tone.count
        let data = try t6Template(clip: full, sharedPrefix: prefixLength)
        let result = try PortableNOD.read(data, title: "T6")

        XCTAssertEqual(result.points, [.init(oid: oid, tracks: [0, 1, 0])])
        XCTAssertEqual(result.audio, [full, MP3TestFixture.tone])
    }

    func testGMVTemplateAndCrossFormatRoundTripForBothAddressModes() throws {
        let folder = try workspace()
        let original = try book()
        let mask = Data((0..<512).map { UInt8(truncatingIfNeeded: 0x28 + 3 * $0 + $0 / 17) })
        // A longer silent tail exposes repeated sectors in the native template.
        let padded = MP3TestFixture.tone + Data(repeating: 0, count: 2048)
        let sample = ReadingPackage(title: "Template", points: [.init(oid: oid, tracks: [0])], audio: [padded])
        let source = folder.appendingPathComponent("source.penpkg")
        try converter.encode(original).write(to: source)
        for mode: UInt32 in [0, 1] {
            let reference = try PortableGMV.write(sample, bookID: 88, revision: 4, mode: mode, mask: mask)
            XCTAssertEqual(try PortableGMV(reference).mask(), mask)
            let template = folder.appendingPathComponent("template-\(mode).gmv")
            try reference.write(to: template)
            var options = ReadingPackageConversion.Options()
            options.template = template
            options.revision = 5
            let output = folder.appendingPathComponent("book-\(mode).gmv")
            _ = try converter.convert(source, to: output, as: .gmv, options: options)
            let read = try converter.read(output, sourceTemplate: template)
            XCTAssertEqual(read.bookID, 120)
            XCTAssertEqual(read.revision, 5)
            try original.verifyAudio(in: read)
        }
    }

    func testPIYOModeChangePreservesNativeBodyViaIntermediate() throws {
        let folder = try workspace()
        let original = folder.appendingPathComponent("pi.bnl")
        let middle = folder.appendingPathComponent("pi.penpkg")
        let converted = folder.appendingPathComponent("pi.bxl")
        let again = folder.appendingPathComponent("restored.bnl")
        let parameter: UInt8 = 8
        var data = Data(repeating: 0x33, count: 1024)
        data.replaceSubrange(448..<480, with: PIYOContainer.signature)
        data.replaceSubrange(480..<493, with: "20210926Ver03".utf8)
        data.replaceSubrange(493..<496, with: [UInt8](repeating: 255, count: 3))
        NODOpenBook.put(&data, 0, PIYOContainer.encode(0x1f1f1fdf, parameter: parameter))
        NODOpenBook.put(&data, 184, PIYOContainer.encode(0xfffeff3f, parameter: parameter))
        try data.write(to: original)
        _ = try converter.convert(original, to: middle, as: .penpkg)
        _ = try converter.convert(middle, to: converted, as: .bxl)
        _ = try converter.convert(converted, to: again, as: .piyoBNL)
        XCTAssertEqual(try Data(contentsOf: again), data)
        var output = try Data(contentsOf: converted)
        XCTAssertEqual(try PIYOContainer.inspect(output).format, .bxl)
        output.replaceSubrange(184..<188, with: data[184..<188])
        XCTAssertEqual(output, data)
        XCTAssertThrowsError(try converter.convert(middle, to: folder.appendingPathComponent("40000001.nob"), as: .nob))
    }

    func testXDRDiagnosticsDoNotIdentifyArbitraryDABFiles() throws {
        var data = Data(repeating: 0, count: 0x200)
        data.replaceSubrange(0..<3, with: "deb".utf8)
        data.replaceSubrange(0x1fc..<0x200, with: "EOID".utf8)
        NODOpenBook.put(&data, 0x14c, 12345)
        NODOpenBook.put(&data, 0x150, 0xfece + 5)
        let result = try XDRPackageInfo.read(data)
        XCTAssertEqual(result.coverOID, 12345)
        XCTAssertEqual(result.preferredExtension, "das")
        XCTAssertEqual(result.candidateSlots, [5])
        data[0x1ff] = 0
        XCTAssertThrowsError(try XDRPackageInfo.read(data))
    }

    func testSmartDABWritesMakerLayoutAndConvertsThroughIntermediate() throws {
        let folder = try workspace()
        let cover: UInt32 = 50001
        let first: UInt32 = 25001
        let second: UInt32 = 25011
        let clip = MP3TestFixture.tone
        let longer = try XCTUnwrap(MP3Structure.join(clip, clip))
        let book = ReadingPackage(title: "小达人测试", coverOIDs: [cover],
                                  points: [.init(oid: cover, tracks: [0]), .init(oid: first, tracks: [1]),
                                           .init(oid: second, tracks: [0])], audio: [clip, longer])
        let authored = folder.appendingPathComponent("authored.penpkg")
        let dab = folder.appendingPathComponent("book.dab")
        let pkg = folder.appendingPathComponent("book.penpkg")
        let nob = folder.appendingPathComponent("\(cover).nob")
        let rewritten = folder.appendingPathComponent("rewritten.dab")
        try converter.encode(book).write(to: authored)
        _ = try converter.convert(authored, to: dab, as: .dab)

        // Compare with the maker's wire layout independently of the XDR reader.
        let raw = try Data(contentsOf: dab)
        XCTAssertEqual(raw.prefix(4), Data("deb3".utf8))
        XCTAssertEqual(try raw.u32(0x17b), first)
        XCTAssertEqual(try raw.u16(0x1af), 2)
        let mediaStart = Int(try raw.u32(0x400))
        XCTAssertEqual(mediaStart, 0x400 + 11 * 8)
        XCTAssertEqual(try raw.u32(0x404), UInt32(longer.count))
        XCTAssertEqual(raw[0x408..<0x450], Data(repeating: 0xff, count: 9 * 8))
        let bitTable = raw.count - 8196
        XCTAssertEqual(raw[(bitTable - 4)..<bitTable], Data("BOID".utf8))
        XCTAssertEqual(raw[bitTable + Int(first) / 8] & (0x80 >> (first % 8)), 0x80 >> (first % 8))
        XCTAssertEqual(raw[bitTable + Int(cover) / 8] & (0x80 >> (cover % 8)), 0)
        let marker = raw[mediaStart]
        let audio = (0..<longer.count).map {
            raw[mediaStart + 1 + $0] ^ marker ^ ($0 % 2 == 0 ? 0 : 0x52)
        }
        XCTAssertEqual(Data(audio), longer)

        _ = try converter.convert(dab, to: pkg, as: .penpkg)
        _ = try converter.convert(pkg, to: nob, as: .nob)
        _ = try converter.convert(nob, to: rewritten, as: .dab)
        let result = try converter.read(rewritten)
        try book.verifyAudio(in: result)
        XCTAssertEqual(result.coverOIDs, [cover])
        XCTAssertEqual(result.sourceFormat, .dab)
    }

    func testExplicitFormatAndDAB3PreserveCycleViaIntermediate() throws {
        let folder = try workspace()
        let first = MP3TestFixture.tone
        let second = try XCTUnwrap(MP3Structure.join(first, first))
        let book = ReadingPackage(title: "双音轨", coverOIDs: [50_001],
                                  points: [.init(oid: 25_001, tracks: [0, 1], playback: .cycle),
                                           .init(oid: 25_003, tracks: [1]), .init(oid: 50_001, tracks: [0])],
                                  audio: [first, second])
        let input = folder.appendingPathComponent("source.penpkg")
        let dab = folder.appendingPathComponent("target.dab")
        try converter.encode(book).write(to: input)
        var options = ReadingPackageConversion.Options()
        options.sourceFormat = .penpkg
        let receipt = try converter.convert(input, to: dab, as: .dab3, options: options)
        XCTAssertEqual(receipt.changes.count, 1)
        let bytes = try Data(contentsOf: dab)
        XCTAssertEqual(bytes[0x154], 3)
        XCTAssertEqual(try bytes.u32(0x400), 0x430)
        XCTAssertEqual(bytes[0x410..<0x420], Data(repeating: 255, count: 16))
        XCTAssertThrowsError(try converter.read(dab, as: .dab))
        let decoded = try converter.read(dab, as: .dab3)
        XCTAssertEqual(decoded.coverOIDs, [50_001])
        XCTAssertEqual(decoded.points.first?.playback, .cycle)
        XCTAssertEqual(decoded.points[0].tracks.map { decoded.audio[$0] }, [first, second])
        XCTAssertEqual(decoded.points[1].tracks.map { decoded.audio[$0] }, [second, second])

        let intermediate = folder.appendingPathComponent("roundtrip.penpkg")
        options.sourceFormat = .dab3
        _ = try converter.convert(dab, to: intermediate, as: .penpkg, options: options)
        try decoded.verifyAudio(in: converter.read(intermediate, as: .penpkg))
        let destination = folder.appendingPathComponent("25001.nob")
        options.sourceFormat = .dab
        XCTAssertThrowsError(try converter.convert(dab, to: destination, as: .nob, options: options))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    private func t6Template(clip: Data = MP3TestFixture.tone, sharedPrefix: Int? = nil) throws -> Data {
        let key = Data(repeating: 41, count: 64)
        let ext = Data(#"{"name":"template"}"#.utf8)
        let recordAt = 0x1a4 + ext.count
        let indexAt = recordAt + 0x6c
        let audioAt = indexAt + 0x34
        let end = audioAt + clip.count + 128
        let put = NODOpenBook.put
        var header = Data(repeating: 0, count: 0x164)
        header.replaceSubrange(0..<3, with: "NOD".utf8)
        header.replaceSubrange(8..<10, with: "V1".utf8)
        header.replaceSubrange(0x100..<0x140, with: key)
        for (field, value) in [(0x30, 77), (0x54, 0x101), (0x68, indexAt), (0x6c, 1), (0x88, end),
                               (0x8c, audioAt), (0xf8, 0x1a4), (0xfc, ext.count)] {
            put(&header, field, UInt32(value))
        }
        var body = NODOpenBook.xor(NODOpenBook.verification, key)
        body.append(NODOpenBook.xor(ext, key, phase: 0x1a4))
        var record = Data(repeating: 0, count: 0x6c)
        put(&record, 4, UInt32(clip.count))
        if let sharedPrefix {
            put(&record, 12, UInt32(sharedPrefix))
            put(&record, 20, UInt32(clip.count))
        }
        put(&record, 0x60, 2)
        body.append(record)
        var row = Data(repeating: 0, count: 0x34)
        put(&row, 4, oid)
        put(&row, 8, UInt32(recordAt))
        put(&row, 12, 0x6c)
        put(&row, 0x28, 0x00010001)
        body.append(NODOpenBook.encodeIndex(row, position: indexAt, key: key, nonce: Data(repeating: 5, count: 4)))
        body.append(NODOpenBook.xor(clip, key))
        return NODOpenBook.encodeHeader(header, nonce: Data(repeating: 3, count: 16)) + body + NODOpenBook.digest(body)
    }
}
