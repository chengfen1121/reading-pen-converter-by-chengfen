import Foundation
import XCTest
@testable import PenCore

final class ConversionSessionTests: XCTestCase {
    private let manager = FileManager.default
    private let cover: UInt32 = 40_000_001

    private func workspace() throws -> URL {
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func book() -> ReadingPackage {
        ReadingPackage(title: "测试", bookID: 37, coverOIDs: [cover], points: [
            .init(oid: cover, tracks: [0]), .init(oid: cover + 1, tracks: [0])
        ], audio: [MP3TestFixture.tone])
    }

    func testMixedDiscoveryIsReadOnlyAndDeduplicatesFiles() throws {
        let folder = try workspace()
        let nested = folder.appendingPathComponent("子文件夹")
        try manager.createDirectory(at: nested, withIntermediateDirectories: false)
        let valid = nested.appendingPathComponent("中间包.PENPKG")
        let other = folder.appendingPathComponent("故事.nob")
        try ReadingPackageConversion.encode(book()).write(to: valid)
        try PortableNOB.write(book(), cover: cover).write(to: other)
        try Data([1]).write(to: folder.appendingPathComponent("损坏.bnl"))
        try Data().write(to: folder.appendingPathComponent("说明.txt"))
        try manager.createSymbolicLink(at: folder.appendingPathComponent("链接.nob"), withDestinationURL: other)
        let before = try manager.subpathsOfDirectory(atPath: folder.path).sorted()

        let inputs = ConversionSession.identify([folder, nested, valid, other])
        XCTAssertEqual(inputs.count, 3)
        XCTAssertEqual(Set(inputs.compactMap { $0.identification?.format }), [.penpkg, .nob])
        XCTAssertEqual(inputs.filter { $0.error != nil }.count, 1)
        XCTAssertEqual(try manager.subpathsOfDirectory(atPath: folder.path).sorted(), before)
    }

    func testMissingChoicesCreateNoFilesOrEvents() throws {
        let folder = try workspace()
        let source = folder.appendingPathComponent("input.penpkg")
        try ReadingPackageConversion.encode(book()).write(to: source)
        let inputs = ConversionSession.identify([source])
        let invalid = folder.appendingPathComponent("missing")
        for (items, target, output) in [(inputs, "", folder), (inputs, "invalid", folder),
                                        (inputs, "penpkg", invalid), (inputs, "penpkg", source),
                                        ([], "penpkg", folder)] {
            XCTAssertThrowsError(try ConversionSession.run(items, target: target, directory: output, options: .init()) { _ in
                XCTFail("An incomplete request must not start the session")
            })
        }
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: folder.path), ["input.penpkg"])
    }

    func testRecheckingPreviewedPathsDoesNotExpandNewDirectories() throws {
        let folder = try workspace()
        let path = folder.appendingPathComponent("选中的书.penpkg")
        try ReadingPackageConversion.encode(book()).write(to: path)
        let preview = ConversionSession.identify([path])
        XCTAssertEqual(preview.first?.identification?.format, .penpkg)
        try manager.removeItem(at: path)
        try manager.createDirectory(at: path, withIntermediateDirectories: false)
        try ReadingPackageConversion.encode(book()).write(to: path.appendingPathComponent("另一份.penpkg"))
        let fixed = ConversionSession.identify([path], expandFolders: false)
        XCTAssertEqual(fixed.map(\.path), preview.map(\.path))
        XCTAssertNotNil(fixed.first?.error)
    }

    func testExplicitBatchContinuesAfterFailureAndWritesLiveLogWithoutOverwriting() throws {
        let folder = try workspace()
        let output = folder.appendingPathComponent("输出")
        try manager.createDirectory(at: output, withIntermediateDirectories: false)
        let valid = folder.appendingPathComponent("1.bnl")
        let raw = try ReadingPackageConversion.encode(book())
        try raw.write(to: valid) // The actual format is PENPKG, despite the filename.
        try Data([1]).write(to: folder.appendingPathComponent("0.bnf"))
        let inputs = ConversionSession.identify([folder])
        XCTAssertEqual(inputs.last?.identification?.format, .penpkg)
        let reserved = output.appendingPathComponent("1-转换.penpkg.conversion.json")
        try Data([10]).write(to: reserved)

        let result = try ConversionSession.run(inputs, target: "penpkg", directory: output, options: .init()) { event in
            XCTAssertTrue((1...2).contains(event.index))
            XCTAssertEqual(event.total, 2)
            if let path = event.logPath {
                let text = try? String(contentsOfFile: path, encoding: .utf8)
                XCTAssertTrue(text?.hasSuffix(event.message + "\n") == true)
            } else {
                XCTFail("Each event should be linked to the session log")
            }
        }
        XCTAssertEqual(result.kind, "summary")
        XCTAssertEqual(result.succeeded, 1)
        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(result.outputs, [output.appendingPathComponent("1-转换 (2).penpkg").path])
        let text = try String(contentsOfFile: XCTUnwrap(result.logPath), encoding: .utf8)
        XCTAssertTrue(text.contains("[1/2]"))
        XCTAssertTrue(text.contains("0.bnf"))
        XCTAssertTrue(text.contains("中间模型"))
        XCTAssertTrue(text.contains("回读"))
        XCTAssertTrue(text.contains("2 个点位、1 段音频"))
        XCTAssertTrue(text.contains(result.message))
        XCTAssertTrue(manager.fileExists(atPath: result.outputs[0] + ".conversion.json"))
        XCTAssertEqual(try Data(contentsOf: valid), raw)
        XCTAssertEqual(try Data(contentsOf: reserved), Data([10]))
        XCTAssertEqual(try ReadingPackageConversion.read(URL(fileURLWithPath: result.outputs[0])), book())
    }

    func testNOBUsesMappedCoverAndDoesNotOverwriteOrInventAnotherNumber() throws {
        let folder = try workspace()
        let input = folder.appendingPathComponent("原书.penpkg")
        try ReadingPackageConversion.encode(book()).write(to: input)
        let inputs = ConversionSession.identify([input])
        let mapped = cover + 42
        var options = ReadingPackageConversion.Options()
        options.oidMap = [cover: mapped]
        let first = try ConversionSession.run(inputs, target: "nob", directory: folder, options: options) { _ in }
        let target = folder.appendingPathComponent("\(mapped).nob")
        XCTAssertEqual(first.outputs, [target.path])
        let raw = try Data(contentsOf: target)
        XCTAssertEqual(try ReadingPackageConversion.read(target).coverOIDs, [mapped])
        let repeated = try ConversionSession.run(inputs, target: "nob", directory: folder, options: options) { _ in }
        XCTAssertEqual(repeated.failed, 1)
        XCTAssertTrue(repeated.outputs.isEmpty)
        XCTAssertNotEqual(repeated.logPath, first.logPath)
        XCTAssertEqual(try Data(contentsOf: target), raw)
        let blocked = try ConversionSession.run(ConversionSession.identify([target]), target: "a8s-game",
                                                directory: folder, options: .init()) { _ in }
        XCTAssertEqual(blocked.failed, 1)
        XCTAssertTrue(blocked.outputs.isEmpty)
    }

    func testExplicitGameExportReadsIntermediateAndReportsPointCount() throws {
        let folder = try workspace()
        let input = folder.appendingPathComponent("毛毛虫.penpkg")
        var source = book()
        source.sourceFormat = .bnl
        try ReadingPackageConversion.encode(source).write(to: input)
        let result = try ConversionSession.run(ConversionSession.identify([input]), target: "a8s-game",
                                               directory: folder, options: .init()) { _ in }
        XCTAssertEqual(result.outputs, [folder.appendingPathComponent("\(cover).nob").path])
        let log = try String(contentsOfFile: XCTUnwrap(result.logPath), encoding: .utf8)
        XCTAssertTrue(log.contains("开书码 \(cover)"))
        XCTAssertTrue(log.contains("2 个映射点位"))
        XCTAssertTrue(log.contains("引用 1 段原音频"))
    }

    func testOrdinaryChompAutoCoverSkipsCycleAndRespectsExplicitChoice() throws {
        let folder = try workspace()
        let url = folder.appendingPathComponent("原书.penpkg")
        var source = ReadingPackage(title: "无封面", sourceFormat: .bnl, points: [
            .init(oid: cover, tracks: [0, 0], playback: .cycle),
            .init(oid: cover + 2, tracks: [0]),
            .init(oid: cover + 1, tracks: [0])
        ], audio: [MP3TestFixture.tone])
        try ReadingPackageConversion.encode(source).write(to: url)
        let inputs = ConversionSession.identify([url])
        let auto = try ConversionSession.run(inputs, target: "nob", directory: folder, options: .init()) { _ in }
        let output = folder.appendingPathComponent("\(cover + 1).nob")
        XCTAssertEqual(auto.outputs, [output.path])
        XCTAssertEqual(try ReadingPackageConversion.read(output).coverOIDs, [cover + 1])
        let receipt = try JSONDecoder().decode(ReadingPackageConversion.Report.self,
            from: Data(contentsOf: output.appendingPathExtension("conversion.json")))
        XCTAssertTrue(receipt.changes.contains { $0.contains("自动选择") && $0.contains("实测") })
        XCTAssertTrue(try String(contentsOfFile: XCTUnwrap(auto.logPath), encoding: .utf8).contains("自动选择"))

        var options = ReadingPackageConversion.Options()
        options.coverOID = cover + 2
        let manual = try ConversionSession.run(inputs, target: "nob", directory: folder, options: options) { _ in }
        XCTAssertEqual(manual.outputs, [folder.appendingPathComponent("\(cover + 2).nob").path])

        source.sourceFormat = .bnf
        try ReadingPackageConversion.encode(source).write(to: url)
        let other = try ConversionSession.run(ConversionSession.identify([url]), target: "nob",
                                              directory: folder, options: .init()) { _ in }
        XCTAssertEqual(other.failed, 1)
        XCTAssertTrue(try String(contentsOfFile: XCTUnwrap(other.logPath), encoding: .utf8).contains("没有已知开书码"))
    }
}
