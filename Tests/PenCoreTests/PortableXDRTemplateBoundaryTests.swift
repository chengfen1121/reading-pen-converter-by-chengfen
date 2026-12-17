import Foundation
import XCTest
@testable import PenCore

final class PortableXDRTemplateBoundaryTests: XCTestCase {
    func testDARRebuildPreservesInstalledHeaderOriginalBitmapAndUnmappedCover() throws {
        let tone = MP3TestFixture.tone
        let longer = try XCTUnwrap(MP3Structure.join(tone, tone))
        let template = makeTemplate(registered: [25_001, 25_003], rows: [[tone], [nil], [tone]],
                                    cover: tone, smart: false)
        let book = ReadingPackage(title: "DAR", sourceFormat: .bnl,
                                  points: [.init(oid: 27_100, tracks: [0]), .init(oid: 27_102, tracks: [0])],
                                  audio: [longer])

        let output = try PortableXDR.rebuild(book, template: template, as: .dar)
        XCTAssertEqual(output.prefix(0x17f), template.prefix(0x17f))
        XCTAssertEqual(output[0x183..<0x400], template[0x183..<0x400])
        XCTAssertEqual(output[0x408..<0x410], template[0x408..<0x410])
        XCTAssertEqual(output.suffix(0x2008), template.suffix(0x2008))
        let oldCoverOffset = Int(try template.u32(0x17f))
        let newCoverOffset = Int(try output.u32(0x17f))
        XCTAssertEqual(newCoverOffset - oldCoverOffset, 2 * (longer.count - tone.count))
        let extent = 1 + tone.count
        XCTAssertEqual(output[newCoverOffset..<(newCoverOffset + extent)],
                       template[oldCoverOffset..<(oldCoverOffset + extent)])

        let unrelatedBitmap = makeTemplate(registered: [26_001, 26_003], rows: [[tone], [nil], [tone]],
                                           cover: tone, smart: false)
        XCTAssertThrowsError(try PortableXDR.rebuild(book, template: unrelatedBitmap, as: .dar))
    }

    func testDARV2RecognizesTheNativeAppendedCoverWithoutAPointer() throws {
        let tone = MP3TestFixture.tone
        let longer = try XCTUnwrap(MP3Structure.join(tone, tone))
        var template = makeTemplate(registered: [25_001], rows: [[tone]], cover: longer, smart: false)
        template.resetBytes(in: 0x17f..<0x187)
        let book = ReadingPackage(title: "DAR", points: [.init(oid: 27_100, tracks: [0])], audio: [longer])
        let output = try PortableXDR.rebuild(book, template: template, as: .dar)
        XCTAssertEqual(output[0x17f..<0x187], template[0x17f..<0x187])
        XCTAssertEqual(output.suffix(1 + longer.count + 0x2008), template.suffix(1 + longer.count + 0x2008))
        try book.verifyAudio(in: PortableXDR.read(output, title: "", sourceFormat: .dar))
    }

    func testDASRebuildRequiresARecognizedRouteAndCorroboratingBitmap() throws {
        let tone = MP3TestFixture.tone
        let template = makeTemplate(registered: [30_001], rows: [[tone]])
        let book = ReadingPackage(title: "DAS", sourceFormat: .nod,
                                  points: [.init(oid: 30_001, tracks: [0])], audio: [tone])
        XCTAssertNoThrow(try PortableXDR.rebuild(book, template: template, as: .das))

        var uninstalled = template
        put(0, at: 0x150, in: &uninstalled)
        XCTAssertThrowsError(try PortableXDR.rebuild(book, template: uninstalled, as: .das))

        var withoutBitmap = Data(template.dropLast(0x2008))
        withoutBitmap.append(contentsOf: "EOID".utf8)
        XCTAssertThrowsError(try PortableXDR.rebuild(book, template: withoutBitmap, as: .das))

        let wrongBitmap = makeTemplate(registered: [30_002], rows: [[tone]])
        XCTAssertThrowsError(try PortableXDR.rebuild(book, template: wrongBitmap, as: .das))
        XCTAssertThrowsError(try PortableXDR.rebuild(book, template: template, as: .dar))
    }

    func testDASRebuildPreservesGuideAndAppendedUnmappedCover() throws {
        let tone = MP3TestFixture.tone
        let longer = try XCTUnwrap(MP3Structure.join(tone, tone))
        let rows: [[Data?]] = [[tone]] + Array(repeating: [nil], count: 7) + [[tone]]
        var template = makeTemplate(registered: [30_001], rows: rows, cover: tone)
        template.resetBytes(in: 0x17f..<0x187)
        let book = ReadingPackage(title: "DAS", sourceFormat: .nod,
                                  points: [.init(oid: 30_001, tracks: [0])], audio: [longer])

        let output = try PortableXDR.rebuild(book, template: template, as: .das)
        let bodyRow = 0x400 + 8 * 8
        XCTAssertEqual(output.prefix(bodyRow), template.prefix(bodyRow))
        let guideStart = Int(try template.u32(0x400))
        let guideEnd = Int(try template.u32(bodyRow))
        XCTAssertEqual(output[guideStart..<guideEnd], template[guideStart..<guideEnd])
        let preservedTailLength = 1 + tone.count + 0x2008
        XCTAssertEqual(output.suffix(preservedTailLength), template.suffix(preservedTailLength))
        XCTAssertEqual(output.count - template.count, longer.count - tone.count)
    }

    func testDASVersionThreeRebuildRejectsSinglePopulatedSlots() throws {
        let tone = MP3TestFixture.tone
        let longer = try XCTUnwrap(MP3Structure.join(tone, tone))
        let book = ReadingPackage(title: "DAS v3", sourceFormat: .bnf,
                                  points: [.init(oid: 30_001, tracks: [0, 1], playback: .cycle),
                                           .init(oid: 30_002, tracks: [1, 0], playback: .cycle)],
                                  audio: [tone, longer])
        let complete = makeTemplate(registered: [30_001, 30_002], rows: [[tone, longer], [longer, tone]])
        XCTAssertNoThrow(try PortableXDR.rebuild(book, template: complete, as: .das))

        let onlyFirst = makeTemplate(registered: [30_001, 30_002], rows: [[tone, longer], [longer, nil]])
        XCTAssertThrowsError(try PortableXDR.rebuild(book, template: onlyFirst, as: .das))

        let onlySecond = makeTemplate(registered: [30_001, 30_002], rows: [[tone, longer], [nil, tone]])
        XCTAssertThrowsError(try PortableXDR.rebuild(book, template: onlySecond, as: .das))
    }

    func testDASSharedClipRequiresCompatibleAudioAndPreservesTheAlias() throws {
        let tone = MP3TestFixture.tone
        let longer = try XCTUnwrap(MP3Structure.join(tone, tone))
        var template = makeTemplate(registered: [30_001, 30_003], rows: [[tone], [nil], [tone]])
        let first = try template.u32(0x400)
        let duplicate = Int(try template.u32(0x410))
        template.removeSubrange(duplicate..<(template.count - 0x2008))
        put(first, at: 0x410, in: &template)

        var book = ReadingPackage(title: "DAS", points: [
            .init(oid: 30_001, tracks: [0]), .init(oid: 30_003, tracks: [1]),
        ], audio: [longer, tone])
        XCTAssertThrowsError(try PortableXDR.rebuild(book, template: template, as: .das))
        book.points[1] = .init(oid: 30_003, tracks: [0])
        let output = try PortableXDR.rebuild(book, template: template, as: .das)
        XCTAssertEqual(try output.u32(0x400), try output.u32(0x410))
        XCTAssertEqual(try output.u32(0x404), UInt32(longer.count))
        XCTAssertEqual(try output.u32(0x414), UInt32(longer.count))
        try book.verifyAudio(in: PortableXDR.read(output, title: "", sourceFormat: .das))
    }

    private func makeTemplate(registered: [Int], rows: [[Data?]], cover: Data? = nil, smart: Bool = true) -> Data {
        let slotCount = rows[0].count
        let audioStart = 0x400 + rows.count * 8 * slotCount
        var data = Data(repeating: 0, count: audioStart)
        if smart {
            data.replaceSubrange(0..<4, with: "deb3".utf8)
        } else {
            data.replaceSubrange(0xc8..<0xee, with: "{12345678-2345-3456-4567-56789abcdef0}".utf8)
            data[0x14a] = 1
        }
        put(smart ? 0xfecf : 0xdac1, at: 0x150, in: &data)
        data[0x154] = slotCount == 2 ? 3 : 2
        data.replaceSubrange(0x155..<0x17b, with: UInt8(0x21)..<UInt8(0x47))
        put(smart ? 30_001 : 27_100, at: 0x17b, in: &data)
        put(0x1234_5678, at: 0x1af, in: &data)

        for (rowIndex, row) in rows.enumerated() {
            for (slotIndex, audio) in row.enumerated() {
                let position = 0x400 + (rowIndex * slotCount + slotIndex) * 8
                if let audio {
                    appendAudio(audio, at: position, marker: UInt8(truncatingIfNeeded: rowIndex + slotIndex + 64), in: &data)
                } else {
                    put(.max, at: position, in: &data)
                    put(.max, at: position + 4, in: &data)
                }
            }
        }
        if let cover { appendAudio(cover, at: 0x17f, marker: 0x78, in: &data) }

        data.append(contentsOf: "BOID".utf8)
        var bitmap = Data(repeating: 0, count: 8192)
        for oid in registered { bitmap[oid / 8] |= 0x80 >> (oid % 8) }
        data.append(bitmap)
        data.append(contentsOf: "EOID".utf8)
        return data
    }

    private func appendAudio(_ audio: Data, at position: Int, marker: UInt8, in data: inout Data) {
        put(UInt32(data.count), at: position, in: &data)
        put(UInt32(audio.count), at: position + 4, in: &data)
        data.append(marker)
        data.append(contentsOf: audio.enumerated().map { index, byte in
            byte ^ marker ^ (index.isMultiple(of: 2) ? 0 : 0x52)
        })
    }

    private func put(_ value: UInt32, at offset: Int, in data: inout Data) {
        for index in 0..<4 { data[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index)) }
    }
}
