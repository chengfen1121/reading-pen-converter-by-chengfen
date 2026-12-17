import Foundation
import XCTest
@testable import PenCore

final class BabyBusG3Tests: XCTestCase {
    private let tone = MP3TestFixture.tone
    private let target = ReadingPackage.Format.babyBusG3

    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func make(_ codes: [UInt32], id: UInt32 = 9601) throws -> Data {
        try BNFWriter.write(template: nil, points: codes.map { .init(code: $0, mediaIDs: [0]) },
                            audio: [tone], playbackModes: [:], babyBusBookID: id)
    }

    func testG3SplitRangeMatchesSampleShapeWithoutSystemSelectorsOrOldMedia() throws {
        XCTAssertEqual(BabyBusG3.header.count, 0x6200)
        XCTAssertEqual(BabyBusG3.header.sha256, "7a4a10ea9a3d4671d6f03c175da10b8342e3b60c08dd0e5d6d11f1bafb876b6a")
        let codes = Array(UInt32(71211)...71286).filter { $0 != 71233 }
        let result = try make(codes)
        let book = try BNFBook(data: result)
        XCTAssertEqual(try BabyBusG3.validate(result, book: book), 9601)
        XCTAssertThrowsError(try BNFTemplateProfile.validate(result))
        XCTAssertEqual(try result.u16(0xd4), 1)
        XCTAssertEqual(try result.u32(0xd6), 71211)
        XCTAssertEqual(try result.u32(0xda), 71286)
        XCTAssertEqual(try result.u32(0xee), 9601)
        XCTAssertEqual(book.ranges.map { [$0.start, $0.end] }, [[71211, 71232], [71234, 71286]])
        XCTAssertEqual(book.layout.commandOrigin, 0x6400)
        XCTAssertEqual(book.layout.commandCount, 75)
        XCTAssertEqual(book.layout.mediaTableOrigin, 0x6800)
        XCTAssertNil(book.layout.playlistOrigin)
        XCTAssertEqual(book.media.count, 1)
        XCTAssertEqual(book.media[0].offset, 0x6a00)
        XCTAssertEqual(result.count, 0x6a00 + (tone.count + 511) / 512 * 512)
        XCTAssertEqual(try book.audioRoutes().map(\.oid), codes)
        XCTAssertTrue(book.commands.dropLast().allSatisfy {
            $0.type == 2 && $0.randomWord == 0xe626c010 && $0.trailingWord == 1 && $0.reference == 0
        })
        let bytes = try book.decodedMediaAllocation(at: 0)
        XCTAssertEqual(bytes.prefix(tone.count), tone)
        XCTAssertTrue(bytes.dropFirst(tone.count).allSatisfy { $0 == 0 })
    }

    func testSparseBookKeepsHolesPlaybackAndMetadata() throws {
        let tagged = tone + Data("TAG".utf8) + Data(repeating: 0, count: 125)
        let codes: [UInt32] = [91881472, 91881474, 91881941]
        let result = try BNFWriter.write(template: nil, points: [
            .init(code: codes[2], mediaIDs: [1]), .init(code: codes[0], mediaIDs: [0]),
            .init(code: codes[1], mediaIDs: [1, 0, 1])
        ], audio: [tone, tagged], playbackModes: [codes[1]: 0], babyBusBookID: 1472)
        let book = try BNFBook(data: result)
        XCTAssertEqual(book.ranges.count, 2)
        XCTAssertEqual(book.layout.commandCount, 4)
        XCTAssertEqual(try book.audioRoutes().map(\.mediaIndices), [[0], [], [1, 0, 1], [1]])
        let decoded = try ReadingPackage.readBNF(result, title: "G3")
        XCTAssertEqual(decoded.sourceFormat, target)
        XCTAssertEqual(decoded.bookID, 1472)
        XCTAssertEqual(decoded.points.map(\.oid), codes)
        XCTAssertEqual(decoded.audio, [tone, tagged])
        XCTAssertEqual(decoded.points[1].playback, .cycle)
        XCTAssertEqual(decoded.points[1].tracks, [1, 0, 1])
        XCTAssertTrue(decoded.limitations.isEmpty)
    }

    func testG3RegistrationCoversHolesAndDetectsBookNumberReuse() throws {
        let a = try PackageConflicts.Package(name: "A", data: make([71211, 71213]))
        let b = try PackageConflicts.Package(name: "B", data: make([71212], id: 9602))
        let c = try PackageConflicts.Package(name: "C", data: make([80704350], id: 9601))
        XCTAssertEqual(PackageConflicts.firstMatch(code: 71212, packages: [a,b]), 0)
        XCTAssertNil(PackageConflicts.firstMatch(code: 9601, packages: [a]))
        let conflicts = PackageConflicts.detect([a,b,c])
        XCTAssertEqual(conflicts.map(\.kind), [.highCodeRangeOverlap, .babyBusBookIDDuplicate])
        XCTAssertEqual(conflicts.map(\.affectedCodes.start), [71212, 9601])
    }

    func testBatchNeedsNoTemplateAndAvoidsBookIDCollisions() throws {
        XCTAssertEqual(target.targetTemplatePolicy, .none)
        XCTAssertEqual(target.fileExtension, "bnf")
        XCTAssertTrue(target.supportsBookID)
        let dir = try folder()
        let sources = try [UInt32(71211), 80211].map { oid in
            let url = dir.appendingPathComponent("\(oid).penpkg")
            let source = ReadingPackage(title: "测试", sourceFormat: .bnl, bookID: 378,
                                        points: [.init(oid: oid, tracks: [0])], audio: [tone])
            try ReadingPackageConversion.encode(source).write(to: url)
            return url
        }
        let summary = try ConversionSession.run(ConversionSession.identify(sources), target: "babybus-g3",
                                                directory: dir, options: .init()) { _ in }
        XCTAssertEqual(summary.failed, 0)
        XCTAssertEqual(summary.succeeded, 2)
        XCTAssertFalse(summary.isolated)
        var ids = Set<UInt32>()
        for path in summary.outputs {
            let url = URL(fileURLWithPath: path)
            let info = try PackageIdentification.inspect(url)
            XCTAssertEqual(info.format, target)
            XCTAssertEqual(info.device, "宝宝巴士 G3")
            let book = try ReadingPackageConversion.read(url, as: .bnf)
            let id = try XCTUnwrap(book.bookID)
            XCTAssertTrue(ids.insert(id).inserted)
            XCTAssertTrue(path.hasSuffix("_114_\(id).bnf"))
            XCTAssertTrue((1000...9999).contains(id))
            XCTAssertTrue(FileManager.default.fileExists(atPath: path + ".conversion.json"))
            XCTAssertEqual(book.audio, [tone])
        }
    }

    func testExplicitG3TemplateOnV11PathAndWrongTargetHint() throws {
        let dir = try folder(), template = dir.appendingPathComponent("template.bnf")
        try make([71211, 71213]).write(to: template)
        let url = dir.appendingPathComponent("input.penpkg")
        let source = ReadingPackage(title: "书", points: [.init(oid: 71353, tracks: [0])], audio: [tone])
        try ReadingPackageConversion.encode(source).write(to: url)
        var settings = ReadingPackageConversion.Options()
        settings.template = template
        settings.bookID = 724
        let output = dir.appendingPathComponent("book_114_724.bnf")
        let report = try ReadingPackageConversion.convert(url, to: output, as: .bnf, options: settings)
        XCTAssertEqual(report.targetFormat, target)
        let data = try Data(contentsOf: output)
        XCTAssertEqual(data, try make([71353], id: 724))
        XCTAssertEqual(try ReadingPackageConversion.read(output, as: target).bookID, 724)
        for format: ReadingPackage.Format in [.gmv, .bnf10] {
            let wrong = dir.appendingPathComponent("wrong.\(format.fileExtension)")
            XCTAssertThrowsError(try ReadingPackageConversion.convert(url, to: wrong, as: format, options: settings)) {
                XCTAssertTrue($0.localizedDescription.contains(BabyBusG3.title))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: wrong.path))
        }
    }

    func testInvalidTemplateOrBookIDCannotPassThroughG3Profile() throws {
        let original = try make([71211, 71213])
        let points = [BNLWritePoint(code: 71214, mediaIDs: [0])]
        for offset in [0xd6, 0xda, 0xe6, 0x1100, 0x6000 + 42] {
            var changed = original
            changed[offset] ^= 1
            XCTAssertThrowsError(try BNFWriter.write(template: changed, points: points, audio: [tone]), "offset \(offset)")
            XCTAssertThrowsError(try PackageConflicts.Package(name: "bad", data: changed))
        }
        XCTAssertThrowsError(try make([1]))
        XCTAssertThrowsError(try make([71211], id: 0))
        XCTAssertThrowsError(try make([71211], id: .max))
        XCTAssertThrowsError(try make([71211, 71211]))
    }

    func testSpacedV11SelectorsDoNotPreventSavingUnrelatedG3Book() throws {
        // Synthesize a v11 sibling with selectors at 100 and 200, 99
        // flagged rows, and one registered audio point. No external book.
        var data = try make(Array(UInt32(100000)...100101))
        let book = try BNFBook(data: data)
        let codec = book.codec
        func put(_ word: UInt32, in bytes: inout Data, at offset: Int) {
            for i in 0..<4 { bytes[offset+i] = UInt8(truncatingIfNeeded: word >> (8*i)) }
        }
        data[2] ^= 1
        put(100101, in: &data, at: 0xd6)
        let pointer = try codec.headerBlock(data.readingSlice(16, 16), decrypt: true)
        let base = Int(try pointer.u16(0))
        let first = try codec.headerBlock(data.readingSlice(base, 512), decrypt: true)
        let second = base + Int(try first.u16(0))
        var header = try codec.headerBlock(data.readingSlice(second, 512), decrypt: true)
        put(try header.u32(0x68) &+ 99, in: &header, at: 0x68)
        data.replaceSubrange(second..<second+512, with: try codec.headerBlock(header, decrypt: false))
        let directory = book.layout.bodyStart + 512, commands = book.layout.commandOrigin
        let end = book.layout.mediaTableOrigin
        func encode(_ bytes: Data) throws -> Data {
            var output = data
            for offset in stride(from: directory, to: end, by: 512) {
                let page = try bytes.readingSlice(offset-directory, 512)
                output.replaceSubrange(offset..<offset+512, with: try codec.encodePage(page, absoluteOffset: offset))
            }
            return output
        }
        var plain = Data()
        for offset in stride(from: directory, to: end, by: 512) {
            plain.append(try codec.decodePage(data.readingSlice(offset, 512), absoluteOffset: offset))
        }
        plain[14] = 2
        put(100, in: &plain, at: 16)
        put(200, in: &plain, at: 20)
        put(100101, in: &plain, at: 24)
        put(100101, in: &plain, at: 28)
        let start = commands - directory
        for i in 1..<100 { plain[start + 12*i + 1] |= 0x80 }
        for (index, type) in [(0, UInt8(30)), (100, UInt8(3))] {
            let row = start + index*12
            plain.replaceSubrange(row..<row+12, with: Data([type, 0]) + Data(repeating: 0xff, count: 8) + Data([0, 0]))
        }
        let sibling = try encode(plain)
        let registration = try PackageConflicts.Package(name: "test", data: sibling)
        XCTAssertEqual(registration.registrationRanges, [.init(start: 100101, end: 100101)])
        XCTAssertThrowsError(try BNFTemplateProfile.validate(sibling))
        let dir = try folder()
        try sibling.write(to: dir.appendingPathComponent("其他书.bnf"))
        let output = dir.appendingPathComponent("G3.bnf")
        try ConversionFiles.save(make([71211, 71213]), report: ["test": true], to: output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        let overlap = dir.appendingPathComponent("重叠.bnf")
        XCTAssertThrowsError(try ConversionFiles.save(make([100101], id: 9602), report: ["test": true], to: overlap)) {
            guard case PenError.registrationConflict = $0 else { return XCTFail($0.localizedDescription) }
        }
        for index in [start + 2, start + 12*100 + 10, start + 12*50 + 1] {
            var altered = plain
            altered[index] ^= 0x80
            XCTAssertThrowsError(try PackageConflicts.Package(name: "changed", data: encode(altered)))
        }
    }

    func testUnverifiableNeighborIsIsolatedOnlyForSessionOutputs() throws {
        let dir = try folder()
        let neighbor = dir.appendingPathComponent("已有书.BNF")
        var damaged = try make([91000])
        damaged[0xda] ^= 1
        try damaged.write(to: neighbor)
        let source = dir.appendingPathComponent("新书.penpkg")
        let book = ReadingPackage(title: "新书", points: [.init(oid: 71211, tracks: [0])], audio: [tone])
        try ReadingPackageConversion.encode(book).write(to: source)
        let explicit = dir.appendingPathComponent("指定名称.bnf")
        XCTAssertThrowsError(try ReadingPackageConversion.convert(source, to: explicit, as: target, options: .init())) {
            guard case PenError.unverifiableBNFSibling(let name, _) = $0 else { return XCTFail($0.localizedDescription) }
            XCTAssertEqual(name, neighbor.lastPathComponent)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: explicit.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: explicit.path + ".conversion.json"))
        var paths = Set<String>()
        for _ in 0..<2 {
            let result = try ConversionSession.run(ConversionSession.identify([source]), target: target.rawValue,
                                                   directory: dir, options: .init()) { _ in }
            XCTAssertTrue(result.isolated)
            XCTAssertEqual(result.succeeded, 1)
            XCTAssertEqual(result.failed, 0)
            let path = try XCTUnwrap(result.outputs.first)
            XCTAssertTrue(paths.insert(path).inserted)
            let output = URL(fileURLWithPath: path)
            XCTAssertEqual(output.deletingLastPathComponent().deletingLastPathComponent().path, dir.path)
            XCTAssertEqual(try ReadingPackageConversion.read(output).points, book.points)
            let receipt = try String(contentsOfFile: path + ".conversion.json", encoding: .utf8)
            let log = try String(contentsOfFile: XCTUnwrap(result.logPath), encoding: .utf8)
            for text in [receipt, log] {
                XCTAssertTrue(text.contains(neighbor.lastPathComponent))
                XCTAssertTrue(text.contains("核实前请分开安装"))
                XCTAssertFalse(text.contains("检测到冲突"))
                XCTAssertFalse(text.contains("。。"))
            }
        }
        XCTAssertEqual(try Data(contentsOf: neighbor), damaged)
    }

    func testConflictingG3RegistrationIsStillIsolatedAndSourceErrorsStillFail() throws {
        let dir = try folder()
        let neighbor = dir.appendingPathComponent("已登记.bnf")
        let existing = try make([71211, 71213])
        try existing.write(to: neighbor)
        let sources = try [UInt32(71212), 2].map { code in
            let url = dir.appendingPathComponent("\(code).penpkg")
            let book = ReadingPackage(title: "测试", points: [.init(oid: code, tracks: [0])], audio: [tone])
            try ReadingPackageConversion.encode(book).write(to: url)
            return url
        }
        let result = try ConversionSession.run(ConversionSession.identify(sources), target: target.rawValue,
                                               directory: dir, options: .init()) { _ in }
        XCTAssertEqual(result.succeeded, 1)
        XCTAssertEqual(result.failed, 1)
        XCTAssertTrue(result.isolated)
        let output = try XCTUnwrap(result.outputs.first)
        XCTAssertEqual(try ReadingPackageConversion.read(URL(fileURLWithPath: output)).points.map(\.oid), [71212])
        let report = try String(contentsOfFile: output + ".conversion.json", encoding: .utf8)
        XCTAssertTrue(report.contains("点读码冲突"))
        XCTAssertFalse(report.contains("无法核对"))
        XCTAssertEqual(try Data(contentsOf: neighbor), existing)
    }
}
