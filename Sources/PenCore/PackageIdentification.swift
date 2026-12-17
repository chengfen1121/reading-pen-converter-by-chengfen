import Foundation

/// Read-only input identification. No target is selected and no output path
/// is touched here. Versions describe package layouts, not the pen's firmware.
public struct PackageIdentification: Codable, Sendable {
    public let format: ReadingPackage.Format
    public let device: String
    public let version: String
    public let detail: String
    public let requiresGameExport: Bool
    /// Native source retained inside a .penpkg, when usable for same-brand output.
    public let reusableTemplate: ReadingPackage.Format?

    private init(_ format: ReadingPackage.Format, _ device: String, _ version: String,
                 _ detail: String, requiresGameExport: Bool = false, reusableTemplate: ReadingPackage.Format? = nil) {
        self.format = format
        self.device = device
        self.version = version
        self.detail = detail
        self.requiresGameExport = requiresGameExport
        self.reusableTemplate = reusableTemplate
    }

    public static func inspect(_ url: URL) throws -> Self {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard !data.isEmpty else { throw PenError.invalid("文件为空，无法识别点读包。") }
        let suffix = url.pathExtension.lowercased()
        let title = url.deletingPathExtension().lastPathComponent
        if PIYOContainer.recognizes(data) {
            let header = try PIYOContainer.inspect(data)
            let counts = try? PIYOBook.directoryCounts(data)
            // A verified container can still switch BNL/BXL modes even if its
            // audio directory has no supported portable representation.
            let detail = counts.map { "\($0.points) 个点位 · \($0.media) 个音频槽" }
                ?? "仅识别包头，可保留原包切换 BNL / BXL"
            return Self(header.format, "小猴皮皮", "\(header.format.fileExtension.uppercased()) \(header.version)", detail)
        }
        if data.count >= 0x200, data[0x1c0..<0x1c9].elementsEqual("Chomptech".utf8.map { $0 ^ 0x80 }) {
            let hasDirectory = try BNLBook.containsGameDirectory(data)
            let book = try hasDirectory ? BNLGameEntries.ordinaryAudioBook(data) : BNLBook(data: data, context: .v103)
            let routes = book.routes.lazy.filter { !$0.mediaIDs.isEmpty }
            let preserve = hasDirectory || routes.contains { $0.code < 100_000 || $0.cyclesAudio == true }
            let tag = String(decoding: data[0x1e0..<0x1ed], as: UTF8.self)
            let version = tag.range(of: #"^[0-9]{8}Ver[0-9]{2}$"#, options: .regularExpression) == nil ? "版本未确定" : tag
            let detail = hasDirectory ? "模式 2 · 含游戏目录" : "模式 2"
            return Self(.bnl, "毛毛虫", "BNL \(version)", "\(routes.count) 个点位 · \(detail)", requiresGameExport: preserve)
        }
        if data.count >= 0xc8, data.utf16String(at: 0xb0, maximumBytes: 24) == "SS_Book_Code" {
            let version = try data.u16(0)
            let book = try BNFBook(data: data)
            let points = book.commands.lazy.filter { $0.oid != nil && $0.mediaIndices?.isEmpty == false }.count
            if let id = try? BabyBusG3.validate(data, book: book) {
                return Self(.babyBusG3, "宝宝巴士 G3", "BNF v11", "\(points) 个点位 · \(book.media.count) 个音频槽 · 书号 \(id)")
            }
            // This layout is shared by several brands. Names and book titles do not identify hardware.
            return Self(version == 10 ? .bnf10 : .bnf, "机型未确定", "BNF v\(version)",
                        "\(points) 个点位 · \(book.media.count) 个音频槽")
        }
        if data.starts(with: "NOB".utf8) {
            let book = try PortableNOB.read(data, title: title)
            return Self(.nob, "小蝌蚪 A8S", "NOB V3", "\(book.points.count) 个音频点")
        }
        if data.starts(with: "NOD".utf8) {
            let book = try PortableNOD.read(data, title: title)
            let t6 = book.sourceFormat == .t6nod
            return Self(t6 ? .t6nod : .nod, t6 ? "小蝌蚪 T6" : "机型未确定",
                        t6 ? "NOD V1" : "开放 NOD V1", "\(book.points.count) 个音频点")
        }
        if data.starts(with: "01.00.00".utf8) {
            let gmv = try PortableGMV(data)
            return Self(.gmv, "宝宝巴士", "GMV 01.00.00", "\(gmv.actions.count) 个点位 · 模式 \(gmv.mode) · 修订 \(gmv.revision)")
        }
        if data.suffix(4).elementsEqual("EOID".utf8) {
            return try identifyXDR(data, suffix: suffix, title: title)
        }
        if suffix == "penpkg" || data.prefix(512).first(where: { ![9, 10, 13, 32].contains($0) }) == 0x7b {
            let book: ReadingPackage
            do {
                book = try ReadingPackageConversion.read(data, suffix: "penpkg", title: title, sourceTemplate: nil)
            } catch is DecodingError {
                throw PenError.invalid("文件不是完整的 .penpkg 点读中间包。")
            }
            let template: ReadingPackage.Format?
            if let native = book.piyoContainer {
                template = try PIYOContainer.inspect(native).format
            } else if book.xdrContainer != nil, book.sourceFormat?.restoresXDRSource == true {
                template = book.sourceFormat
            } else {
                template = nil
            }
            let games = book.bnlGameContainer != nil
            let detail = "\(book.points.count) 个点位 · \(book.audio.count) 段音频" + (games ? " · 含游戏目录" : "")
            return Self(.penpkg, "点读中间包", "PENPKG v\(book.schemaVersion)", detail,
                        requiresGameExport: games, reusableTemplate: template)
        }
        throw PenError.invalid("未识别到支持的点读包，请检查文件是否完整，压缩包请先解压。")
    }

    private static func identifyXDR(_ data: Data, suffix: String, title: String) throws -> Self {
        let header = try XDRPackageInfo.read(data)
        let unb = header.container == "UNB"
        // Installed DAR and DAS share their content layouts with authoring
        // packages. The suffix disambiguates the installation role only.
        let role: ReadingPackage.Format
        switch suffix {
        case "dar": role = .dar
        case "das": role = .das
        default: role = unb ? .unb : .dab
        }
        let book = try PortableXDR.read(data, title: title, sourceFormat: role)
        let layout = unb ? "UNB" : "DAB"
        let version = unb ? data[0x61] : data[0x154]
        let installed = role == .dar || role == .das ? "\(role.fileExtension.uppercased()) · " : ""
        let label = version == 0 ? "版本未确定" : "v\(version)"
        return Self(book.sourceFormat ?? role, "小达人", "\(installed)\(layout) \(label)", "\(book.points.count) 个音频点")
    }
}
