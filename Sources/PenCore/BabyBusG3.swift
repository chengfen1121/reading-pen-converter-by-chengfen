import Foundation

/// BNF v11 variant shared by the seven verified BabyBus G3 samples. The
/// embedded prefix ends before the range directory. It has no commands, media,
/// registration interval, book number or book-specific directory entries.
enum BabyBusG3 {
    static let header = Data(PackageResources.BabyBusG3_header)
    static let title = "宝宝巴士 G3（BNF v11）"
    static let notes = [
        "按宝宝巴士 G3 样包布局写出，已回读书号、点读码、播放模式和音频。请保留文件名末尾的 _114_书号.bnf。",
        "样包验证范围为普通音频点读。选书、纸面识别和播放仍需 G3 实机验证。"
    ]

    /// A quick discriminator only. Never authorize a template or relax the
    /// generic conflict checks without validating the complete layout below.
    static func hasSignature(_ data: Data) -> Bool {
        data.starts(with: header.prefix(32))
    }

    static func automaticBookID(firstCode: UInt32) -> UInt32 {
        // Use four digits like the RainbowSong filenames. This is a local
        // numbering policy, not a claim about the manufacturer's catalogue.
        1_000 + firstCode % 9_000
    }

    static func availableBookID(firstCode: UInt32, in directory: URL) throws -> UInt32 {
        var reserved = Set<UInt32>()
        // Read just one sector per sibling. ConversionFiles performs a full
        // validation and conflict check again before publishing any output.
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        for file in files where file.pathExtension.lowercased() == "bnf" {
            // A file we cannot read here still goes through the mandatory
            // save-time check, which can isolate the output in a session.
            guard let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let handle = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? handle.close() }
            if let prefix = try? handle.read(upToCount: 512), hasSignature(prefix), let id = try? prefix.u32(0xee) {
                reserved.insert(id)
            }
        }
        var candidate = automaticBookID(firstCode: firstCode)
        for _ in 0..<9_000 {
            if !reserved.contains(candidate) { return candidate }
            candidate = candidate == 9_999 ? 1_000 : candidate + 1
        }
        throw PenError.invalid("当前目录的 G3 自动书号已用完。请另选目录或指定其他书号。")
    }

    @discardableResult
    static func validate(_ data: Data, book: BNFBook) throws -> UInt32 {
        let fail = PenError.invalid("文件不符合宝宝巴士 G3 的 BNF v11 样包布局。使用「\(title)」可直接转换，无需模板。")
        guard hasSignature(data), data.count >= header.count,
              book.layout.bodyStart == 0x6000, book.layout.commandOrigin == 0x6400,
              book.layout.mediaTableOrigin.isMultiple(of: 512),
              book.layout.mediaTableOrigin >= book.layout.commandOrigin + book.commands.count * 12,
              let first = book.ranges.first, let last = book.ranges.last,
              first.start > 2, book.ranges.count <= 2,
              first.start == (try data.u32(0xd6)), last.end == (try data.u32(0xda)),
              first.end <= last.end,
              book.commands.dropLast().allSatisfy({
                  $0.type == 2 && $0.randomWord == 0xe626_c010 && $0.trailingWord <= 3
              }),
              let end = book.commands.last, end.oid == nil, end.type == 10,
              end.reference == .max, end.randomWord == .max, end.trailingWord == .max,
              let firstMedia = book.media.first, let lastMedia = book.media.last,
              firstMedia.offset >= book.layout.mediaTableOrigin + (book.media.count + 2) * 4,
              lastMedia.offset + lastMedia.allocationLength == data.count else { throw fail }
        if let playlist = book.layout.playlistOrigin {
            guard playlist.isMultiple(of: 512), playlist >= book.layout.commandOrigin + book.commands.count * 12,
                  playlist < book.layout.mediaTableOrigin else { throw fail }
        }
        let id = try data.u32(0xee)
        guard id > 0, id < .max else { throw fail }
        var normalized = data.subdata(in: 0..<header.count)
        normalized.resetBytes(in: 0xd6..<0xde)
        normalized.resetBytes(in: 0xee..<0xf2)
        try book.codec.setDirectory(in: &normalized, command: 0x6400, table: 0, playlist: nil, count: 0)
        guard normalized == header else { throw fail }
        return id
    }

    /// Both single and split body intervals occur in the samples. Keep that
    /// bound even for sparse books. Omit the largest gap, and leave other holes
    /// as empty references without shifting any of the printed codes.
    static func ranges(for ordered: [BNLWritePoint]) throws -> [ClosedRange<UInt32>] {
        guard let first = ordered.first, let last = ordered.last, first.code > 2 else {
            throw PenError.invalid("宝宝巴士 G3 的正文点读码不能使用系统码 1 或 2。")
        }
        var gap: (left: UInt32, right: UInt32)?
        var longest: UInt32 = 1
        for (a, b) in zip(ordered, ordered.dropFirst()) where b.code - a.code > longest {
            longest = b.code - a.code
            gap = (a.code, b.code)
        }
        if let gap { return [first.code...gap.left, gap.right...last.code] }
        return [first.code...last.code]
    }
}
