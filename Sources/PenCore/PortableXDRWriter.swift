import Foundation
#if os(Windows)
import WinSDK
#else
import CoreFoundation
#endif

/// Standalone smart DAB authoring packages with one or two slots per body point.
/// Device-specific installation fields are initialized as in an authoring package.
enum PortableXDRWriter {
    private static func encodedTitle(_ title: String) -> Data? {
        #if os(Windows)
        let units = Array(title.utf16)
        guard (1...95).contains(units.count) else { return nil }
        return units.withUnsafeBufferPointer { text in
            guard let input = text.baseAddress else { return nil }
            let codePage: UINT = 54936 // GB18030
            let flags = DWORD(WC_ERR_INVALID_CHARS)
            let length = Int32(text.count)
            let count = WideCharToMultiByte(codePage, flags, input, length, nil, 0, nil, nil)
            guard (1...95).contains(count) else { return nil }
            var bytes = [CChar](repeating: 0, count: Int(count))
            let written = bytes.withUnsafeMutableBufferPointer { buffer in
                WideCharToMultiByte(codePage, flags, input, length, buffer.baseAddress, count, nil, nil)
            }
            guard written == count else { return nil }
            return bytes.withUnsafeBytes { Data($0) }
        }
        #else
        let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(0x0632)) // GB18030
        return title.data(using: encoding)
        #endif
    }

    static func write(_ book: ReadingPackage, doubleTrack: Bool = false) throws -> Data {
        let points = book.points.sorted { $0.oid < $1.oid }
        let slots = doubleTrack ? 2 : 1
        let version: UInt8 = doubleTrack ? 3 : 2
        guard book.coverOIDs.count == 1, let cover = book.coverOIDs.first,
              let coverPoint = points.first(where: { $0.oid == cover }),
              coverPoint.tracks.count == 1, points.allSatisfy({ (1...65535).contains($0.oid) }) else {
            throw PenError.invalid("小达人智能 DAB 需要一个已知的单音轨封面码，码值须为 1–65535。")
        }
        let body = points.filter { $0.oid != cover }
        guard let first = body.first, let last = body.last, body.allSatisfy({
            $0.tracks.count == slots && (!doubleTrack || $0.playback == .cycle)
        }) else {
            throw PenError.invalid("小达人智能 DAB v\(version) 需要正文点读码，每码 \(slots) 段音频。v3 的两段音频轮换播放。")
        }
        guard last.oid <= 56000 else {
            throw PenError.invalid("小达人智能 DAB 的已核验正文码上限为 56000，请按目标笔的实测码值映射。")
        }

        guard let title = encodedTitle(book.title), !title.isEmpty, title.count < 96,
              !title.contains(0) else {
            throw PenError.invalid("小达人 DAB 书名须为 1–95 字节的 GB18030 文本。")
        }

        let tableStart = 0x400
        let stride = 8 * slots
        let count = Int(last.oid - first.oid + 1)
        var data = Data(repeating: 0xff, count: tableStart + count * stride)
        data.replaceSubrange(0..<4, with: "deb3".utf8)
        data.replaceSubrange(4..<(4 + title.count), with: title)
        data[4 + title.count] = 0
        data.replaceSubrange(0xc8..<0xee, with: "{\(UUID().uuidString)}".utf8)
        data.replaceSubrange(0x12c..<0x12d, with: [0])
        data.replaceSubrange(0x14a..<0x14c, with: [1, 0])
        NODOpenBook.put(&data, 0x14c, cover)
        NODOpenBook.put(&data, 0x150, 0xfffe)
        data[0x154] = version
        data.replaceSubrange(0x155..<0x179, with: (0..<36).map { _ in UInt8.random(in: 1...254) })
        data.replaceSubrange(0x179..<0x17b, with: [0, 0])
        NODOpenBook.put(&data, 0x17b, first.oid)
        data.replaceSubrange(0x187..<0x199, with: "Create by Builder ".utf8)
        data[0x199] = 0
        NODOpenBook.put(&data, 0x1af, UInt32(body.count))

        func appendClip(_ track: Data, entry: Int) throws {
            // The maker stores the clip length without its one-byte XOR marker.
            guard track.count < Int(Int32.max) - data.count - 1 else {
                throw PenError.invalid("小达人 DAB 超过此版本的文件长度上限。")
            }
            NODOpenBook.put(&data, entry, UInt32(data.count))
            NODOpenBook.put(&data, entry + 4, UInt32(track.count))
            let marker = UInt8.random(in: 1...254)
            var encoded = track
            PortableXDR.xorAudio(&encoded, key: marker, mask: 0x52)
            data.append(marker)
            data.append(encoded)
        }

        var bitmap = Data(repeating: 0, count: 8192)
        for point in body {
            let row = tableStart + stride * Int(point.oid - first.oid)
            for (slot, track) in point.tracks.enumerated() {
                try appendClip(book.audio[track], entry: row + slot * 8)
            }
            let oid = Int(point.oid)
            bitmap[oid / 8] |= 0x80 >> (oid % 8)
        }
        try appendClip(book.audio[coverPoint.tracks[0]], entry: 0x17f)
        guard data.count <= Int(Int32.max) - bitmap.count - 8 else {
            throw PenError.invalid("小达人 DAB 超过此版本的文件长度上限。")
        }
        data.append(contentsOf: "BOID".utf8)
        data.append(bitmap)
        data.append(contentsOf: "EOID".utf8)
        return data
    }
}
