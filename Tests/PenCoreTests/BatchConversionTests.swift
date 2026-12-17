import Foundation
import XCTest
@testable import PenCore

final class BatchConversionTests: XCTestCase {
    func testFolderConvertsNextToSourcesDespiteBrokenSiblingsAndCanBeRepeated() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bnl = root.appendingPathComponent("[需解压使用]牛津阅读树拓展阅读 点读版升级套装 Level 1+ 36册/ORT_L1_The_Journey_P.bnl")
        let bnf = root.appendingPathComponent("samples/tadpole/GoGo默认卡-儿歌_364_581.bnf")
        guard [bnl, bnf].allSatisfy({ fm.fileExists(atPath: $0.path) }) else { throw XCTSkip("Local batch fixtures unavailable") }
        let temporary = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let templates = temporary.appendingPathComponent("templates")
        let folder = temporary.appendingPathComponent("点读包")
        let nested = folder.appendingPathComponent("子文件夹")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temporary) }
        try fm.createDirectory(at: templates, withIntermediateDirectories: true)
        try fm.copyItem(at: bnl, to: templates.appendingPathComponent("target.bnl"))
        try fm.copyItem(at: bnf, to: templates.appendingPathComponent("target.bnf"))
        let rootSource = folder.appendingPathComponent("故事.BNL")
        let nestedSource = nested.appendingPathComponent("儿歌.bnf")
        try fm.copyItem(at: bnl, to: rootSource)
        try fm.copyItem(at: bnf, to: nestedSource)
        try Data([0]).write(to: folder.appendingPathComponent("00-坏包.bnf"))
        try Data([1]).write(to: nested.appendingPathComponent("00-坏包.bnl"))
        try Data([2]).write(to: folder.appendingPathComponent("说明.txt"))

        let first = FolderPackageConversion.convert([folder, nested], templates: templates)
        XCTAssertEqual(first.converted, 2)
        XCTAssertEqual(first.alreadyConverted, 0)
        XCTAssertEqual(first.skipped.map { URL(fileURLWithPath: $0.path).lastPathComponent },
                       ["00-坏包.bnf", "00-坏包.bnl"])
        let outputs = [folder.appendingPathComponent("故事-音频版.bnf"),
                       nested.appendingPathComponent("儿歌-音频版.bnl")]
        for url in outputs {
            XCTAssertTrue(fm.fileExists(atPath: url.path))
            XCTAssertTrue(fm.fileExists(atPath: url.appendingPathExtension("conversion.json").path))
        }
        XCTAssertEqual(try Data(contentsOf: rootSource), try Data(contentsOf: bnl))
        XCTAssertEqual(try Data(contentsOf: nestedSource), try Data(contentsOf: bnf))

        let second = FolderPackageConversion.convert([folder], templates: templates)
        XCTAssertEqual(second.converted, 0)
        XCTAssertEqual(second.alreadyConverted, 2)
        XCTAssertEqual(second.skipped.count, 2)
        XCTAssertFalse(fm.fileExists(atPath: folder.appendingPathComponent("故事-音频版-音频版.bnl").path))
    }

    func testMixedBatchKeepsExistingReceiptAndConvertsAfterBadInput() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bnl = root.appendingPathComponent("[需解压使用]牛津阅读树拓展阅读 点读版升级套装 Level 1+ 36册/ORT_L1_The_Journey_P.bnl")
        let bnf = root.appendingPathComponent("samples/tadpole/GoGo默认卡-儿歌_364_581.bnf")
        guard [bnl, bnf].allSatisfy({ fm.fileExists(atPath: $0.path) }) else { throw XCTSkip("Local batch fixtures unavailable") }
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let reserved = try AudioPackageConversion.batchDestination(for: bnl, in: folder).appendingPathExtension("conversion.json")
        try Data([42]).write(to: reserved)
        let missing = folder.appendingPathComponent("missing.bnf")
        var successful = [String]()
        var failed = [URL]()
        for source in [bnl, missing, bnf, bnf] {
            let output = try AudioPackageConversion.batchDestination(for: source, in: folder)
            do {
                _ = try AudioPackageConversion.convert(source, template: source == bnl ? bnf : bnl, to: output)
                XCTAssertTrue(fm.fileExists(atPath: output.appendingPathExtension("conversion.json").path))
                successful.append(output.lastPathComponent)
            } catch {
                failed.append(source)
            }
        }
        XCTAssertEqual(successful, ["ORT_L1_The_Journey_P-音频版 (2).bnf", "GoGo默认卡-儿歌_364_581-音频版.bnl"])
        XCTAssertEqual(failed, [missing, bnf])
        XCTAssertEqual(try Data(contentsOf: reserved), Data([42]))
    }
}
