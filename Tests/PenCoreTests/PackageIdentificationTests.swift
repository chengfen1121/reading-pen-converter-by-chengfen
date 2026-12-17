import Foundation
import XCTest
@testable import PenCore

final class PackageIdentificationTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let book = ReadingPackage(title: "Test", coverOIDs: [50001],
        points: [.init(oid: 50001, tracks: [0]), .init(oid: 25001, tracks: [0])], audio: [MP3TestFixture.tone])

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    @discardableResult
    private func check(_ data: Data, as format: ReadingPackage.Format, suffix: String = "bin",
                       file: StaticString = #filePath, line: UInt = #line) throws -> PackageIdentification {
        let url = folder.appendingPathComponent("input.\(suffix)")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let identified = try PackageIdentification.inspect(url)
        XCTAssertEqual(identified.format, format, file: file, line: line)
        XCTAssertFalse(identified.version.isEmpty || identified.device.isEmpty || identified.detail.isEmpty, file: file, line: line)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [url.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: url), data)
        return identified
    }

    func testDetectsGeneratedBooksWithoutTrustingFileExtensions() throws {
        let intermediate = try check(ReadingPackageConversion.encode(book), as: .penpkg, suffix: "bnl")
        XCTAssertEqual(intermediate.version, "PENPKG v1")
        XCTAssertFalse(intermediate.requiresGameExport)
        XCTAssertNil(intermediate.reusableTemplate)
        let nob = try check(PortableNOB.write(book, cover: 50001), as: .nob, suffix: "nod")
        XCTAssertTrue(nob.device.contains("A8S"))
        let nod = try NODOpenBook.build(routes: [.init(code: 25001, audio: book.audio[0])],
            coverAudio: book.audio[0], coverCodes: book.coverOIDs,
            parameters: .init(bookID: 1, userID: "local", bookTime: "20261214153000", secret64: Data(repeating: 1, count: 64)))
        XCTAssertTrue(try check(nod, as: .nod).version.contains("开放"))
        let gmv = try PortableGMV.write(book, bookID: 10, revision: 4, mode: 0, mask: Data(repeating: 0, count: 512))
        XCTAssertTrue(try check(gmv, as: .gmv).detail.contains("修订 4"))
    }

    func testXDRVersionsAndInstalledRoles() throws {
        let dab = try PortableXDRWriter.write(book)
        XCTAssertEqual(try check(dab, as: .dab).version, "DAB v2")
        XCTAssertEqual(try check(dab, as: .das, suffix: "DAS").version, "DAS · DAB v2")
        var installed = try ReadingPackageConversion.read(dab, suffix: "das", title: "test", sourceTemplate: nil)
        XCTAssertEqual(try check(ReadingPackageConversion.encode(installed), as: .penpkg).reusableTemplate, .das)
        installed.xdrContainer = nil
        XCTAssertNil(try check(ReadingPackageConversion.encode(installed), as: .penpkg).reusableTemplate)
        var two = book
        two.points[1] = .init(oid: 25001, tracks: [0, 0], playback: .cycle)
        XCTAssertEqual(try check(PortableXDRWriter.write(two, doubleTrack: true), as: .dab3).version, "DAB v3")
    }

    func testPIYOHeaderOnlyCanStillSwitchModes() throws {
        var data = Data(repeating: 0x33, count: 1024)
        data.replaceSubrange(448..<480, with: PIYOContainer.signature)
        data.replaceSubrange(480..<493, with: "20210926Ver03".utf8)
        data.replaceSubrange(493..<496, with: [UInt8](repeating: 255, count: 3))
        NODOpenBook.put(&data, 0, PIYOContainer.encode(0x1f1f1fdf, parameter: 8))
        NODOpenBook.put(&data, 184, PIYOContainer.encode(0xfffeff3f, parameter: 8))
        let piyo = try check(data, as: .piyoBNL, suffix: "bnl")
        XCTAssertEqual(piyo.device, "小猴皮皮")
        XCTAssertEqual(piyo.version, "BNL 20210926Ver03")
        XCTAssertTrue(piyo.detail.contains("仅识别包头"))
        XCTAssertNil(piyo.reusableTemplate)
        try check(PIYOContainer.write(data, as: .bxl), as: .bxl, suffix: "bnl")
        let archived = ReadingPackage(title: "test", points: [], audio: [], piyoContainer: data)
        XCTAssertEqual(try check(ReadingPackageConversion.encode(archived), as: .penpkg).reusableTemplate, .piyoBNL)
    }

    func testRejectsUnknownTruncatedOrFalselyNamedInputs() throws {
        for (name, data) in [("empty.bnl", Data()), ("wrong.bnf", Data(repeating: 0, count: 4096)),
                             ("broken.nob", Data("NOB".utf8)), ("broken.nod", Data("NOD".utf8)),
                             ("broken.dab", Data("EOID".utf8)), ("wrong.penpkg", Data("{}".utf8))] {
            let url = folder.appendingPathComponent(name)
            try data.write(to: url)
            XCTAssertThrowsError(try PackageIdentification.inspect(url), name)
        }
    }

    private func sample(_ path: String) throws -> Data {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("缺少本地样本 \(path)") }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    func testBNFVersionComesFromHeader() throws {
        let v11 = try check(sample("samples/tadpole/宝宝巴士录音贴纸_214_378.bnf"), as: .bnf)
        XCTAssertEqual(v11.version, "BNF v11")
        let v10 = try check(sample("research/bnf-program-search-artifacts/mis-61759.bnf"), as: .bnf10)
        XCTAssertEqual(v10.version, "BNF v10")
    }

    func testCaterpillarBNLChecksRoutesBeforeOfferingGameExport() throws {
        let template = try sample("[需解压使用]牛津阅读树拓展阅读 点读版升级套装 Level 1+ 36册/ORT_L1_The_Journey_P.bnl")
        for oid: UInt32 in [123, 100_123] {
            let data = try BNLWriter.build(header: Data(template.prefix(512)), context: .v103,
                points: [.init(code: oid, mediaIDs: [0])], audio: book.audio)
            let result = try check(data, as: .bnl, suffix: "bnl")
            XCTAssertEqual(result.device, "毛毛虫")
            XCTAssertEqual(result.requiresGameExport, oid < 100_000)
            XCTAssertEqual(result.requiresGameExport, try A8SGameConversion.prefersNOB(data))
            var reserved = data
            NODOpenBook.put(&reserved, 0x34, .max)
            XCTAssertEqual(try check(reserved, as: .bnl).requiresGameExport, oid < 100_000)
            XCTAssertEqual(try A8SGameConversion.prefersNOB(reserved), oid < 100_000)
            XCTAssertNil(try ReadingPackage.readBNL(reserved, title: "test").bnlGameContainer)
        }
    }
}
