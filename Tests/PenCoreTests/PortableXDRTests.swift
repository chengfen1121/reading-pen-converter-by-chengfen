import Foundation
import XCTest
@testable import PenCore

final class PortableXDRTests: XCTestCase {
    func testDABVersion3RetainsTwoAlternateClips() throws {
        let first = MP3TestFixture.tone
        let second = try XCTUnwrap(MP3Structure.join(first, first))
        var data = Data(repeating: 0, count: 0x410)
        data.replaceSubrange(0..<4, with: "deb3".utf8)
        data[0x154] = 3
        put(31_000, in: &data, at: 0x17b)
        for (index, audio) in [first, second].enumerated() {
            put(UInt32(data.count), in: &data, at: 0x400 + index * 8)
            put(UInt32(audio.count), in: &data, at: 0x404 + index * 8)
            appendAudio(audio, to: &data, marker: UInt8(index + 10), mask: 0x52)
        }
        appendFooter(&data, oids: [31_000])

        let book = try ReadingPackageConversion.read(data, suffix: "dab", title: "DAB", sourceTemplate: nil)
        XCTAssertEqual(book.points, [.init(oid: 31_000, tracks: [0, 1], playback: .cycle)])
        XCTAssertEqual(book.audio, [first, second])
    }

    func testDARKeepsCoverAudioWithoutInventingACode() throws {
        let audio = MP3TestFixture.tone
        let cover = try XCTUnwrap(MP3Structure.join(audio, audio))
        var data = Data(repeating: 0, count: 0x408)
        data.replaceSubrange(0xc8..<0xee, with: "{00000000-0000-0000-0000-000000000000}".utf8)
        put(1, in: &data, at: 0x14a, bytes: 2)
        data[0x154] = 2
        put(27_100, in: &data, at: 0x17b)
        put(UInt32(data.count), in: &data, at: 0x400)
        put(UInt32(audio.count), in: &data, at: 0x404)
        appendAudio(audio, to: &data, marker: 47, mask: 0x52)
        put(UInt32(data.count), in: &data, at: 0x17f)
        put(UInt32(cover.count), in: &data, at: 0x183)
        appendAudio(cover, to: &data, marker: 73, mask: 0x52)
        appendFooter(&data, oids: [25_001])

        let book = try ReadingPackageConversion.read(data, suffix: "dar", title: "DAR", sourceTemplate: nil)
        XCTAssertEqual(book.points, [.init(oid: 27_100, tracks: [0])])
        XCTAssertEqual(book.coverOIDs, [])
        XCTAssertEqual(book.audio, [audio, cover])
        XCTAssertEqual(book.limitations.count, 1)
        XCTAssertTrue(book.limitations[0].detail.contains("音轨索引 1"))
        try verifyNativeRestore(data, format: .dar)
    }

    func testDABGuideRowsUseBodyCodeBaseAndPreserveCover() throws {
        let audio = MP3TestFixture.tone
        let cover = try XCTUnwrap(MP3Structure.join(audio, audio))
        // Eight guide rows followed by three body rows, with the middle row absent.
        let audioStart = 0x400 + 11 * 8
        var data = Data(repeating: 0, count: audioStart)
        data.replaceSubrange(0..<4, with: "deb3".utf8)
        data[0x154] = 2
        put(30_105, in: &data, at: 0x14c)
        put(30_001, in: &data, at: 0x17b)
        data.replaceSubrange(0x400..<audioStart, with: repeatElement(UInt8.max, count: audioStart - 0x400))
        for row in [0, 8, 10] {
            put(UInt32(data.count), in: &data, at: 0x400 + row * 8)
            put(UInt32(audio.count), in: &data, at: 0x404 + row * 8)
            appendAudio(audio, to: &data, marker: UInt8(0x90 + row), mask: 0x52)
        }
        put(UInt32(data.count), in: &data, at: 0x17f)
        put(UInt32(cover.count), in: &data, at: 0x183)
        appendAudio(cover, to: &data, marker: 0xe3, mask: 0x52)
        appendFooter(&data, oids: [30_001, 30_003])

        let book = try ReadingPackageConversion.read(data, suffix: "das", title: "DAS", sourceTemplate: nil)
        XCTAssertEqual(book.points.map(\.oid), [30_001, 30_003, 30_105])
        XCTAssertEqual(book.coverOIDs, [30_105])
        XCTAssertEqual(book.audio, [audio, cover])
        XCTAssertEqual(book.limitations.count, 1)
        try verifyNativeRestore(data, format: .das)

        // An absent offset with a populated extent invalidates the row.
        var malformed = data
        put(.max, in: &malformed, at: 0x400 + 8 * 8)
        XCTAssertThrowsError(try PortableXDR.read(malformed, title: "", sourceFormat: .das))

        // Similar spacing alone cannot justify a different set of point codes.
        data.removeLast(0x2008)
        appendFooter(&data, oids: [30_101, 30_109, 30_111])
        XCTAssertThrowsError(try PortableXDR.read(data, title: "", sourceFormat: .das))
    }

    func testUNBDescriptorCountIsIndependentOfSparseOIDRows() throws {
        let first = MP3TestFixture.tone
        let second = try XCTUnwrap(MP3Structure.join(first, first))
        let cover = try XCTUnwrap(MP3Structure.join(second, first))
        let key1: UInt32 = 0x7112
        let key2: UInt32 = 0x1780
        let start = 0xc9 + cover.count
        let descriptorStart = start + 3 * 12
        let audioStart = descriptorStart + 4 * 8
        var data = Data(repeating: 0, count: 0xc8)
        data.replaceSubrange(0..<3, with: "UNB".utf8)
        data.replaceSubrange(0x3f..<0x5f, with: repeatElement(UInt8(ascii: "a"), count: 32))
        data[0x5f] = 1
        data[0x61] = 2
        put(31_007 ^ key1, in: &data, at: 0x8d, bytes: 2)
        put(31_009 ^ key1, in: &data, at: 0x8f, bytes: 2)
        put(4, in: &data, at: 0x93, bytes: 2)
        put(key1, in: &data, at: 0xa1, bytes: 2)
        put(key2, in: &data, at: 0xa3, bytes: 2)
        put(UInt32(start - 0xc9) ^ key1, in: &data, at: 0xc4)
        appendAudio(cover, to: &data, marker: 0xb2, mask: 0x4e)
        data.append(contentsOf: repeatElement(0, count: audioStart - data.count))
        for (slot, audio) in [first, second, second, first].enumerated() {
            let row = slot < 3 ? 0 : 2
            let descriptor = descriptorStart + slot * 8
            let cell = start + row * 12 + (row == 0 ? slot * 3 : 0)
            put(UInt32(descriptor) ^ key1, in: &data, at: cell, bytes: 3)
            put(UInt32(data.count) ^ key2, in: &data, at: descriptor)
            put(UInt32(audio.count) ^ key1, in: &data, at: descriptor + 4)
            appendAudio(audio, to: &data, marker: UInt8(slot + 10), mask: 0x4e)
        }
        appendFooter(&data, oids: [31_007, 31_009])

        let book = try ReadingPackageConversion.read(data, suffix: "unb", title: "UNB", sourceTemplate: nil)
        XCTAssertEqual(book.points.map(\.oid), [31_007, 31_009])
        XCTAssertEqual(book.points[0].playback, .cycle)
        XCTAssertEqual(book.points[0].tracks.map { book.audio[$0] }, [first, second])
        XCTAssertEqual(book.audio, [cover, first, second])
        XCTAssertEqual(book.limitations.map(\.oid), [nil, 31_007])
        XCTAssertTrue(book.limitations[0].detail.contains("音轨索引 0"))
        try verifyNativeRestore(data, format: .unb)

        var installed = data
        put(0, in: &installed, at: 0x5f, bytes: 2)
        put(45_500 ^ key1, in: &installed, at: 0x8d, bytes: 2)
        let rebased = try ReadingPackageConversion.read(installed, suffix: "dar", title: "DAR", sourceTemplate: nil)
        XCTAssertEqual(rebased.points.map(\.oid), [45_500, 45_502])
        XCTAssertEqual(rebased.audio, book.audio)

        put(3, in: &data, at: 0x93, bytes: 2)
        XCTAssertThrowsError(try PortableXDR.read(data, title: "", sourceFormat: .unb))
    }

    func testNOBThroughIntermediateWritesNewUNBCodeRange() throws {
        let folder = try workspace()
        let original = try crossBrandBook()
        let nob = folder.appendingPathComponent("40000001.nob")
        let intermediate = folder.appendingPathComponent("bridge.penpkg")
        try PortableNOB.write(original, cover: 40_000_001).write(to: nob)
        _ = try ReadingPackageConversion.convert(nob, to: intermediate, as: .penpkg)
        XCTAssertEqual(try ReadingPackageConversion.read(intermediate).sourceFormat, .nob)

        let native = try unbAuthoringTemplate(bookCode: 0x100)
        let template = folder.appendingPathComponent("template.unb")
        try native.write(to: template)
        let target = folder.appendingPathComponent("output.unb")
        var options = ReadingPackageConversion.Options()
        options.sourceFormat = .penpkg
        options.template = template
        options.oidMap = [40_000_001: 35_012, 40_000_004: 35_002, 40_000_008: 35_004]
        XCTAssertThrowsError(try ReadingPackageConversion.convert(intermediate, to: target, as: .unb, options: options))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathExtension("conversion.json").path))
        options.allowLossy = true
        let report = try ReadingPackageConversion.convert(intermediate, to: target, as: .unb, options: options)
        XCTAssertEqual(report.sourceFormat, .nob)
        XCTAssertEqual(report.pointCount, 3)
        XCTAssertEqual(report.trackCount, 2)
        XCTAssertTrue(report.changes.contains { $0.contains("封面码") })

        XCTAssertEqual(try PackageIdentification.inspect(target).format, .unb)
        let result = try ReadingPackageConversion.read(target, as: .unb)
        var expected = try original.remapping(options.oidMap)
        expected.coverOIDs = []
        try expected.verifyAudio(in: result)
        XCTAssertEqual(result.points.map(\.oid), [35_002, 35_004, 35_012])
        let emitted = try Data(contentsOf: target)
        XCTAssertEqual(emitted[0x5f..<0x61], native[0x5f..<0x61])
        let coverEnd = try Int(native.u32(0xc4) ^ UInt32(native.u16(0xa1))) + 0xc9
        XCTAssertEqual(emitted[0xc4..<coverEnd], native[0xc4..<coverEnd])
        XCTAssertEqual(emitted.suffix(4), Data("EOID".utf8))
    }

    func testNOBThroughIntermediateWritesDASInExistingSlot() throws {
        let folder = try workspace()
        let original = try crossBrandBook()
        let nob = folder.appendingPathComponent("40000001.nob")
        let intermediate = folder.appendingPathComponent("bridge.penpkg")
        try PortableNOB.write(original, cover: 40_000_001).write(to: nob)
        _ = try ReadingPackageConversion.convert(nob, to: intermediate, as: .penpkg)
        var options = ReadingPackageConversion.Options()
        options.oidMap = [40_000_001: 51_001, 40_000_004: 31_001, 40_000_008: 31_005]
        var expected = try original.remapping(options.oidMap)
        let singleton = try XCTUnwrap(expected.points.firstIndex { $0.oid == 31_005 })
        expected.points[singleton] = .init(oid: 31_005, tracks: [0, 0], playback: .cycle)
        let tone = MP3TestFixture.tone
        let profile = ReadingPackage(title: "模板", coverOIDs: [51_001], points: [
            .init(oid: 31_001, tracks: [0, 0], playback: .cycle),
            .init(oid: 31_005, tracks: [0, 0], playback: .cycle),
            .init(oid: 51_001, tracks: [0]),
        ], audio: [tone])
        var native = try PortableXDRWriter.write(profile, doubleTrack: true)
        put(0xfecf, in: &native, at: 0x150) // Fixture slot field; no device is involved.
        let template = folder.appendingPathComponent("template.das")
        try native.write(to: template)
        options.template = template
        let output = folder.appendingPathComponent("output.das")
        var mismatched = options
        mismatched.oidMap[40_000_008] = 31_004
        XCTAssertThrowsError(try ReadingPackageConversion.convert(intermediate, to: output, as: .das, options: mismatched))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))

        let report = try ReadingPackageConversion.convert(intermediate, to: output, as: .das, options: options)
        XCTAssertEqual(report.sourceFormat, .nob)
        XCTAssertTrue(report.changes.contains { $0.contains("两槽写入同一段") })
        let result = try ReadingPackageConversion.read(output, as: .das)
        try expected.verifyAudio(in: result)
        XCTAssertEqual(result.coverOIDs, expected.coverOIDs)
        let rebuilt = try Data(contentsOf: output)
        XCTAssertEqual(rebuilt.prefix(0x17f), native.prefix(0x17f))
        XCTAssertEqual(rebuilt.suffix(0x2008), native.suffix(0x2008))
        XCTAssertNotEqual(rebuilt.count, native.count)
    }

    func testDASSingleSlotJoinsOnlyWithConsent() throws {
        let folder = try workspace()
        let original = try crossBrandBook()
        let template = folder.appendingPathComponent("template.das")
        let source = folder.appendingPathComponent("source.penpkg")
        let output = folder.appendingPathComponent("output.das")
        try ReadingPackageConversion.encode(original).write(to: source)
        var options = ReadingPackageConversion.Options()
        options.oidMap = [40_000_001: 51_001, 40_000_004: 31_001, 40_000_008: 31_005]
        options.template = template
        let tone = MP3TestFixture.tone
        let profile = ReadingPackage(title: "模板", coverOIDs: [51_001], points: [
            .init(oid: 31_001, tracks: [0]),
            .init(oid: 31_005, tracks: [0]),
            .init(oid: 51_001, tracks: [0]),
        ], audio: [tone])
        var native = try PortableXDRWriter.write(profile)
        put(0xfecf, in: &native, at: 0x150)
        try native.write(to: template)

        XCTAssertThrowsError(try ReadingPackageConversion.convert(source, to: output, as: .das, options: options))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.appendingPathExtension("conversion.json").path))
        options.allowLossy = true
        let report = try ReadingPackageConversion.convert(source, to: output, as: .das, options: options)
        XCTAssertTrue(report.changes.contains { $0.contains("无重编码拼接") })
        let result = try ReadingPackageConversion.read(output, as: .das)
        let point = try XCTUnwrap(result.points.first { $0.oid == 31_001 })
        let combined = try XCTUnwrap(MP3Structure.join(original.audio[1], original.audio[0]))
        XCTAssertEqual(point.tracks.map { result.audio[$0] }, [combined])
    }

    func testUNBBasedInstalledDASAndRebasedDARThroughIntermediate() throws {
        let folder = try workspace()
        let original = try crossBrandBook()
        let input = folder.appendingPathComponent("40000001.nob")
        let intermediate = folder.appendingPathComponent("bridge.penpkg")
        try PortableNOB.write(original, cover: 40_000_001).write(to: input)
        _ = try ReadingPackageConversion.convert(input, to: intermediate, as: .penpkg)
        let authoringMap: [UInt32: UInt32] = [40_000_001: 25_001, 40_000_004: 25_007, 40_000_008: 25_020]
        let tone = MP3TestFixture.tone
        let profile = ReadingPackage(title: "模板", points: [
            .init(oid: 25_001, tracks: [0]),
            .init(oid: 25_007, tracks: [0]),
            .init(oid: 25_020, tracks: [0, 0], playback: .cycle),
        ], audio: [tone])

        for target: ReadingPackage.Format in [.das, .dar] {
            let isManual = target == .dar
            var native = try PortableUNBTemplateWriter.write(profile, template: unbAuthoringTemplate(bookCode: isManual ? 0 : 0x100))
            native.replaceSubrange(0x95..<0x9a, with: [0x12, 0x34, 0x56, 0xa9, 0x87])
            if isManual { put(39_101 ^ 0x7112, in: &native, at: 0x8d, bytes: 2) }
            let template = folder.appendingPathComponent("template.\(target.fileExtension)")
            try native.write(to: template)
            let output = folder.appendingPathComponent("output.\(target.fileExtension)")
            var options = ReadingPackageConversion.Options()
            options.oidMap = authoringMap.mapValues { $0 + (isManual ? 14_100 : 0) }
            options.template = template
            XCTAssertThrowsError(try ReadingPackageConversion.convert(intermediate, to: output, as: target, options: options))
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            options.allowLossy = true
            let report = try ReadingPackageConversion.convert(intermediate, to: output, as: target, options: options)
            XCTAssertEqual(report.trackCount, 2)
            XCTAssertTrue(report.changes.contains { $0.contains("无重编码拼接 1") })
            XCTAssertTrue(report.changes.contains { $0.contains("两槽写入同一段") })

            XCTAssertEqual(try PackageIdentification.inspect(output).format, target)
            let rebuilt = try Data(contentsOf: output)
            XCTAssertEqual(rebuilt.prefix(0xc8), native.prefix(0xc8))
            XCTAssertEqual(rebuilt.suffix(8200), native.suffix(8200))
            var expected = try original.remapping(options.oidMap)
            expected.coverOIDs = []
            let merged = try XCTUnwrap(MP3Structure.join(original.audio[1], original.audio[0]))
            expected.audio.append(merged)
            let singleOID = try XCTUnwrap(options.oidMap[40_000_004])
            let doubleOID = try XCTUnwrap(options.oidMap[40_000_008])
            let singleIndex = try XCTUnwrap(expected.points.firstIndex { $0.oid == singleOID })
            let doubleIndex = try XCTUnwrap(expected.points.firstIndex { $0.oid == doubleOID })
            expected.points[singleIndex] = .init(oid: singleOID, tracks: [expected.audio.count - 1])
            expected.points[doubleIndex] = .init(oid: doubleOID, tracks: [0, 0], playback: .cycle)
            try expected.verifyAudio(in: ReadingPackageConversion.read(output, as: target))
        }
    }

    func testUNBRejectsSpecialTemplateAndRequiresCanonicalDefaultCode() throws {
        let original = try crossBrandBook()
        var body = try original.remapping([40_000_001: 25_001, 40_000_004: 25_012, 40_000_008: 25_019])
        body.coverOIDs = []
        let template = try unbAuthoringTemplate(bookCode: 0)
        let rebuilt = try PortableUNBTemplateWriter.write(body, template: template)
        try body.verifyAudio(in: PortableXDR.read(rebuilt, title: "", sourceFormat: .unb))
        let offByOne = try body.remapping([25_001: 25_002])
        XCTAssertThrowsError(try PortableUNBTemplateWriter.write(offByOne, template: template))
        var game = template
        game[0x8a] = 1
        XCTAssertThrowsError(try PortableUNBTemplateWriter.write(body, template: game))
        var corrupt = template
        corrupt[corrupt.count - 8] ^= 1
        XCTAssertThrowsError(try PortableUNBTemplateWriter.write(body, template: corrupt))
    }

    func testUNBRejectsReservedCodesAndAnEncodedEmptyDescriptor() throws {
        let audio = MP3TestFixture.tone
        let body = ReadingPackage(title: "UNB", points: [
            .init(oid: 31_007, tracks: [0]), .init(oid: 31_009, tracks: [0]),
        ], audio: [audio])
        XCTAssertThrowsError(try PortableUNBTemplateWriter.write(body, template: unbAuthoringTemplate(bookCode: 31_007)))
        var volume = try unbAuthoringTemplate(bookCode: 256)
        put(31_009 ^ 0x7112, in: &volume, at: 0x9c, bytes: 2)
        XCTAssertThrowsError(try PortableUNBTemplateWriter.write(body, template: volume))

        let cover = try XCTUnwrap(MP3Structure.join(audio, audio))
        let descriptorAddress = UInt32(0xc9 + cover.count + 36)
        let collidingKey = try unbAuthoringTemplate(bookCode: 256, descriptorKey: descriptorAddress)
        XCTAssertThrowsError(try PortableUNBTemplateWriter.write(body, template: collidingKey)) { error in
            XCTAssertTrue(error.localizedDescription.contains("空槽标记"))
        }
    }

    func testUnchangedUNBArchiveFromEarlierImporterStillRestoresOriginalBytes() throws {
        let folder = try workspace()
        let body = ReadingPackage(title: "UNB", points: [
            .init(oid: 31_007, tracks: [0]), .init(oid: 31_009, tracks: [0]),
        ], audio: [MP3TestFixture.tone])
        let native = try PortableUNBTemplateWriter.write(body, template: unbAuthoringTemplate(bookCode: 256))
        let source = folder.appendingPathComponent("source.unb")
        try native.write(to: source)
        var archived = try ReadingPackageConversion.read(source)
        XCTAssertEqual(archived.points.map(\.oid), [31_007, 31_009])
        archived = try archived.remapping([31_007: 25_001, 31_009: 25_003])
        archived.importNotes = ["小达人 UNB 正文起始码 25001，索引中有 3 个正文槽位。"]
        let penpkg = folder.appendingPathComponent("legacy.penpkg")
        try ReadingPackageConversion.encode(archived).write(to: penpkg)
        let restored = folder.appendingPathComponent("restored.unb")
        _ = try ReadingPackageConversion.convert(penpkg, to: restored, as: .unb)
        XCTAssertEqual(try Data(contentsOf: restored), native)

        archived.revision = 2
        try ReadingPackageConversion.encode(archived).write(to: penpkg)
        let changed = folder.appendingPathComponent("changed.unb")
        XCTAssertThrowsError(try ReadingPackageConversion.convert(penpkg, to: changed, as: .unb))
        XCTAssertFalse(FileManager.default.fileExists(atPath: changed.path))
    }

    private func workspace() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func crossBrandBook() throws -> ReadingPackage {
        let tone = MP3TestFixture.tone
        let long = try XCTUnwrap(MP3Structure.join(tone, tone))
        return .init(title: "跨品牌新教材", coverOIDs: [40_000_001], points: [
            .init(oid: 40_000_001, tracks: [0]),
            .init(oid: 40_000_004, tracks: [1, 0], playback: .cycle),
            .init(oid: 40_000_008, tracks: [0]),
        ], audio: [tone, long])
    }

    private func unbAuthoringTemplate(bookCode: UInt32, descriptorKey key1: UInt32 = 0x7112) throws -> Data {
        let audio = MP3TestFixture.tone
        let cover = try XCTUnwrap(MP3Structure.join(audio, audio))
        let key2: UInt32 = 0x1780
        let rowStart = 0xc9 + cover.count
        let descriptor = rowStart + 12
        let audioStart = descriptor + 8
        var data = Data(repeating: 0, count: 0xc8)
        data.replaceSubrange(0..<3, with: "UNB".utf8)
        data.replaceSubrange(0x3f..<0x5f, with: repeatElement(UInt8(ascii: "a"), count: 32))
        put(bookCode, in: &data, at: 0x5f, bytes: 2)
        data[0x61] = 2
        put(25_001 ^ key1, in: &data, at: 0x8d, bytes: 2)
        put(25_001 ^ key1, in: &data, at: 0x8f, bytes: 2)
        put(1, in: &data, at: 0x93, bytes: 2)
        put(key1, in: &data, at: 0xa1, bytes: 2)
        put(key2, in: &data, at: 0xa3, bytes: 2)
        put(UInt32(cover.count) ^ key1, in: &data, at: 0xc4)
        appendAudio(cover, to: &data, marker: 0xb2, mask: 0x4e)
        data.append(Data(repeating: 0, count: audioStart - data.count))
        put(UInt32(descriptor) ^ key1, in: &data, at: rowStart, bytes: 3)
        put(UInt32(audioStart) ^ key2, in: &data, at: descriptor)
        put(UInt32(audio.count) ^ key1, in: &data, at: descriptor + 4)
        appendAudio(audio, to: &data, marker: 0x98, mask: 0x4e)
        appendFooter(&data, oids: [25_001])
        return data
    }

    private func put(_ value: UInt32, in data: inout Data, at offset: Int, bytes: Int = 4) {
        for i in 0..<bytes { data[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }

    private func verifyNativeRestore(_ data: Data, format: ReadingPackage.Format) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appendingPathComponent("source.\(format.fileExtension)")
        let middle = folder.appendingPathComponent("source.penpkg")
        let target = folder.appendingPathComponent("restored.\(format.fileExtension)")
        try data.write(to: input)
        _ = try ReadingPackageConversion.convert(input, to: middle, as: .penpkg)
        _ = try ReadingPackageConversion.convert(middle, to: target, as: format)
        XCTAssertEqual(try Data(contentsOf: target), data)
        var changed = try ReadingPackageConversion.read(middle)
        changed.revision = 2
        let edited = folder.appendingPathComponent("edited.penpkg")
        try ReadingPackageConversion.encode(changed).write(to: edited)
        let destination = folder.appendingPathComponent("edited.\(format.fileExtension)")
        XCTAssertThrowsError(try ReadingPackageConversion.convert(edited, to: destination, as: format))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    private func appendAudio(_ audio: Data, to data: inout Data, marker: UInt8, mask: UInt8) {
        data.append(marker)
        for (position, byte) in audio.enumerated() {
            data.append(byte ^ marker ^ (position.isMultiple(of: 2) ? 0 : mask))
        }
    }

    private func appendFooter(_ data: inout Data, oids: [Int]) {
        data.append(contentsOf: "BOID".utf8)
        var bitmap = Data(repeating: 0, count: 8192)
        for oid in oids { bitmap[oid / 8] |= 0x80 >> (oid % 8) }
        data.append(bitmap)
        data.append(contentsOf: "EOID".utf8)
    }
}
