import Foundation

public enum ReadingPackageConversion {
    public typealias Format = ReadingPackage.Format

    public struct Options: Sendable {
        public var sourceFormat: Format?
        public var template: URL?
        public var sourceTemplate: URL?
        public var coverOID: UInt32?
        public var bookID: UInt32?
        public var revision: UInt32?
        public var oidMap: [UInt32: UInt32] = [:]
        public var allowLossy = false
        public var normalizeChannels = false
        /// Synchronous stage updates on the conversion thread, before publishing the package.
        public var progress: (@Sendable (String) -> Void)?
        public init() {}
    }

    public struct Report: Codable, Sendable {
        public let sourceFormat: Format?
        public let targetFormat: Format
        public let sourceSHA256: String
        public let outputSHA256: String
        public let pointCount: Int
        public let trackCount: Int
        public let coverOIDs: [UInt32]
        public let sourceLimitations: [ReadingPackage.Limitation]
        public let changes: [String]
        public let notes: [String]
    }

    public static func read(_ source: URL, sourceTemplate: URL? = nil, as format: Format? = nil) throws -> ReadingPackage {
        try read(Data(contentsOf: source, options: .mappedIfSafe), suffix: source.pathExtension.lowercased(),
                 title: source.deletingPathExtension().lastPathComponent, sourceTemplate: sourceTemplate, as: format)
    }

    public static func readOIDMap(_ source: URL) throws -> [UInt32: UInt32] {
        let data = try Data(contentsOf: source)
        let raw = try JSONDecoder().decode([String: UInt32].self, from: data)
        var result: [UInt32: UInt32] = [:]
        for (key, target) in raw {
            guard let oid = UInt32(key), String(oid) == key, oid > 0, target > 0 else {
                throw PenError.invalid("码表需要十进制正整数，例如 {\"1234\": 5678}。")
            }
            result[oid] = target
        }
        // JSONDecoder collapses repeated keys. A flat object with decimal keys
        // and numeric values has exactly two quote bytes for each key, even
        // when its digits are escaped or the file uses UTF-16 or UTF-32.
        let quotes = data.reduce(into: 0) { count, byte in
            if byte == 0x22 { count += 1 }
        }
        guard quotes == result.count * 2 else {
            throw PenError.invalid("码表包含重复的源点读码。每个源点读码只能出现一次。")
        }
        return result
    }

    static func read(_ data: Data, suffix: String, title: String, sourceTemplate: URL?,
                     as format: Format? = nil) throws -> ReadingPackage {
        let suffix = format?.fileExtension ?? suffix
        let result: ReadingPackage
        switch (suffix, PIYOContainer.recognizes(data)) {
        case ("penpkg", _):
            var saved = try JSONDecoder().decode(ReadingPackage.self, from: data)
            try saved.validate()
            // Older versions retained only the native PIYO bytes for sparse or
            // reordered directories. Never replace existing audio or user edits.
            if let native = saved.piyoContainer, saved.points.isEmpty, saved.audio.isEmpty,
               saved.bookID == nil, saved.revision == nil, saved.xdrContainer == nil,
               let decoded = try? PIYOBook.read(native, title: saved.title),
               decoded.sourceFormat == saved.sourceFormat {
                saved.points = decoded.points
                saved.audio = decoded.audio
                let notes = (saved.importNotes ?? []).filter { !$0.hasPrefix("小猴正文音频导入未通过") }
                saved.importNotes = notes + (decoded.importNotes ?? [])
            }
            return saved
        case ("bxl", _), ("bnl", true):
            let pi = try PIYOContainer.inspect(data)
            do {
                var decoded = try PIYOBook.read(data, title: title)
                decoded.piyoContainer = data
                result = decoded
            } catch {
                result = .init(title: title, sourceFormat: pi.format, points: [], audio: [],
                               importNotes: ["小猴正文音频导入未通过：\(error.localizedDescription)"],
                               piyoContainer: data)
            }
        case ("bnl", false):
            result = try .readBNL(data, title: title)
        case ("bnf", _):
            result = try .readBNF(data, title: title)
        case ("nob", _):
            result = try PortableNOB.read(data, title: title)
        case ("nod", _):
            result = try PortableNOD.read(data, title: title)
        case ("gmv", _):
            let gmv = try PortableGMV(data)
            let reference = try sourceTemplate.map { try PortableGMV(Data(contentsOf: $0, options: .mappedIfSafe)) }
            let mask = try reference?.mask() ?? gmv.mask()
            result = try gmv.read(title: title, mask: mask)
        case ("dab", _), ("dar", _), ("das", _), ("unb", _):
            let xdr = Format(rawValue: suffix) ?? .dab
            var decoded = try PortableXDR.read(data, title: title, sourceFormat: xdr)
            if decoded.sourceFormat?.restoresXDRSource == true { decoded.xdrContainer = data }
            result = decoded
        default:
            throw PenError.invalid("没有可将 .\(suffix) 导入中间包的音频适配器。")
        }
        if let format, format != .penpkg, result.sourceFormat != format,
           !(format == .bnf && result.sourceFormat == .babyBusG3) {
            throw PenError.invalid("源文件与指定的 \(format.rawValue) 格式不匹配（识别为 \(result.sourceFormat?.rawValue ?? "未知格式")）。")
        }
        // PIYOBook validates decoded MP3 streams during import.
        if result.piyoContainer == nil { try result.validate() }
        return result
    }

    @discardableResult
    public static func convert(_ source: URL, to destination: URL, as target: Format,
                               options: Options = Options()) throws -> Report {
        guard destination.pathExtension.lowercased() == target.fileExtension else {
            throw PenError.invalid("目标文件扩展名应为 .\(target.fileExtension)。")
        }
        return try convert(source, as: target, options: options, directory: destination.deletingLastPathComponent()) {
            _, _, _ in destination
        }.report
    }

    /// Resolve A8S cover and G3 book-number filenames from the same validated
    /// model that supplies the audio. This avoids reading a large source twice.
    static func convert(_ source: URL, as requested: Format, options: Options, directory: URL,
                        onConflict: ((URL) throws -> URL)? = nil,
                        destinationForBook: (Format, UInt32?, UInt32?) throws -> URL) throws -> (url: URL, report: Report) {
        let nativeTemplate: Data?
        if [.bnf, .bnf10, .babyBusG3, .gmv].contains(requested), let url = options.template {
            nativeTemplate = try Data(contentsOf: url, options: .mappedIfSafe)
        } else { nativeTemplate = nil }
        let isG3Template = nativeTemplate.map(BabyBusG3.hasSignature) == true
        let target: Format = requested == .bnf && isG3Template ? .babyBusG3 : requested
        if (target == .gmv || target == .bnf10) && isG3Template {
            throw PenError.invalid("所选模板是宝宝巴士 G3 的 BNF v11。请改选「\(BabyBusG3.title)」，无需模板。")
        }
        if target == .babyBusG3, nativeTemplate != nil, !isG3Template {
            throw PenError.invalid("模板与宝宝巴士 G3 样包不匹配。移除模板即可使用内置的 G3 格式。")
        }
        if options.bookID != nil, !target.supportsBookID {
            throw PenError.invalid("目标 \(target.rawValue) 不支持指定书号。")
        }
        if options.revision != nil, !target.supportsRevision {
            throw PenError.invalid("目标 \(target.rawValue) 不支持指定修订号。")
        }
        if options.normalizeChannels, !options.allowLossy || (target != .piyoBNL && target != .bxl) {
            throw PenError.invalid("统一声道仅用于小猴 BNL/BXL，需同时启用允许降级。")
        }
        if target.targetTemplatePolicy == .required, options.template == nil {
            if target == .gmv { throw PenError.invalid("GMV 需要对应的 .gmv 模板和书号。G3 请选「\(BabyBusG3.title)」，无需模板。") }
            throw PenError.invalid("目标 \(target.rawValue) 需要已验证的本机模板文件。")
        }
        options.progress?("正在将源包读入中间模型并校验点读码和音频…")
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        let original = try read(data, suffix: source.pathExtension.lowercased(), title: source.deletingPathExtension().lastPathComponent,
                                sourceTemplate: options.sourceTemplate, as: options.sourceFormat)
        options.progress?("已读取 \(original.points.count) 个点位、\(original.audio.count) 段音频。")
        for note in original.importNotes ?? [] { options.progress?(note) }
        var book = try original.remapping(options.oidMap)
        if let cover = options.coverOID {
            guard book.points.contains(where: { $0.oid == cover }) else {
                throw PenError.invalid("指定封面码必须存在于转换后的点读码中。")
            }
            book.coverOIDs = [cover]
        }
        if let id = options.bookID { book.bookID = id }
        if let revision = options.revision { book.revision = revision }
        var changes: [String] = []
        if !options.oidMap.isEmpty { changes.append("已按实测码表重映射 \(options.oidMap.count) 个点读码。") }
        if options.coverOID != nil { changes.append("已按选项指定封面点读码。") }
        // Match the ordinary A8S exporter only for a plain Chomp book with
        // no known cover. Never promote a cycling point to a cover.
        if target == .nob, book.coverOIDs.isEmpty, book.sourceFormat == .bnl,
           book.bnlGameContainer == nil, book.limitations.isEmpty,
           let code = book.points.lazy.filter({ $0.playback == .ordered }).map(\.oid).min() {
            book.coverOIDs = [code]
            changes.append("毛毛虫原书未标明封面，已自动选择最小的顺序播放点 \(code) 作为开书码，需在 A8S 上实测。")
        }
        if target == .babyBusG3, let code = book.points.map(\.oid).min() {
            let originalID = book.sourceFormat == .babyBusG3 ? book.bookID : nil
            let id = try options.bookID ?? originalID ?? BabyBusG3.availableBookID(firstCode: code, in: directory)
            book.bookID = id
            changes.append("宝宝巴士 G3 使用书号 \(id)，输出 BNF v11。")
        }
        let destination = try destinationForBook(target, book.coverOIDs.first, book.bookID)
        var notes = ["包内数值点读码和回读验证不能代替目标笔对纸面点阵、选书和播放的实测。"]
        notes += original.importNotes ?? []
        let output: Data
        options.progress?("正在生成 \(target.rawValue) 并回读校验…")
        if target == .penpkg {
            output = try encode(book)
            guard try JSONDecoder().decode(ReadingPackage.self, from: output) == book else {
                throw PenError.invalid("中间包回读不一致。")
            }
        } else if target == .piyoBNL || target == .bxl, let native = book.piyoContainer,
                  options.template == nil, canReusePIYO(native, book: book) {
            output = try PIYOContainer.write(native, as: target)
            notes.append("沿用原始小猴正文并转换头部模式字。")
        } else if target.restoresXDRSource, options.template == nil {
            guard book.sourceFormat == target, let native = book.xdrContainer else {
                throw PenError.invalid("写出新 .\(target.fileExtension) 需要选用同格式原厂模板。恢复原包可留空模板。")
            }
            guard try PortableXDR.matchesRestorablePackage(native, book: book, as: target) else {
                throw PenError.invalid("中间包的正文或属性已更改，无法无损恢复原版 .\(target.fileExtension)。")
            }
            output = native
            notes.append("恢复原始小达人包的全部字节，沿用原安装身份和槽位。")
        } else {
            guard !book.points.isEmpty else {
                throw PenError.invalid("源包没有通过校验的正文音频点。\(original.importNotes?.first ?? "")")
            }
            if !book.limitations.isEmpty {
                guard options.allowLossy else {
                    throw PenError.invalid("源包含 \(book.limitations.count) 项未移植的行为：\(book.limitations[0].detail) 可先导出中间包检查，或明确允许只转换已解析的音频。")
                }
                changes.append("输出省略 \(book.limitations.count) 项未移植的源行为。")
            }
            output = try writeAudio(&book, as: target, options: options, nativeTemplate: nativeTemplate,
                                    changes: &changes, notes: &notes)
        }
        let sourceHash = data.sha256, outputHash = output.sha256
        let tracks = target == .penpkg || (target.restoresXDRSource && options.template == nil)
            ? book.audio.count : Set(book.points.flatMap(\.tracks)).count
        func save(_ url: URL) throws -> (URL, Report) {
            let report = Report(sourceFormat: original.sourceFormat, targetFormat: target, sourceSHA256: sourceHash,
                                outputSHA256: outputHash, pointCount: book.points.count, trackCount: tracks,
                                coverOIDs: book.coverOIDs, sourceLimitations: original.limitations,
                                changes: changes, notes: notes)
            try ConversionFiles.save(output, report: report, to: url, bnlContext: target == .bnl ? .v103 : nil,
                                     checkRegistrations: target != .piyoBNL)
            return (url, report)
        }
        for change in changes { options.progress?(change) }
        options.progress?("回读通过，正在保存点读包和转换报告…")
        do {
            return try save(destination)
        } catch let issue as PenError {
            // Only a session may isolate already-verified output. Never
            // suppress candidate validation or change an explicit file path.
            guard let onConflict else { throw issue }
            let warning: String
            switch issue {
            case .registrationConflict(let reason):
                warning = "检测到冲突，已改用独立子目录。请分开安装冲突的书。\(reason)"
            case .unverifiableBNFSibling:
                warning = "\(issue.localizedDescription) 已改用独立子目录，核实前请分开安装。"
            case .invalid:
                throw issue
            }
            let separate = try onConflict(destination)
            notes.append(warning)
            options.progress?(warning)
            return try save(separate)
        }
    }

    private static func canReusePIYO(_ data: Data, book: ReadingPackage) -> Bool {
        if book.points.isEmpty { return book.bookID == nil && book.revision == nil }
        guard let native = try? PIYOBook.read(data, title: book.title),
              native.coverOIDs == book.coverOIDs, native.bookID == book.bookID,
              native.revision == book.revision else { return false }
        return (try? book.verifyAudio(in: native)) != nil
    }

    private static func writeAudio(_ book: inout ReadingPackage, as target: Format, options: Options, nativeTemplate: Data?,
                                   changes: inout [String], notes: inout [String]) throws -> Data {
        func template() throws -> Data {
            if let nativeTemplate { return nativeTemplate }
            guard let url = options.template else { throw PenError.invalid("目标 \(target.rawValue) 需要已验证的本机模板文件。") }
            return try Data(contentsOf: url, options: .mappedIfSafe)
        }
        func acceptLoss(_ detail: String) throws {
            guard options.allowLossy else { throw PenError.invalid(detail + " 若确认接受，请启用允许降级。") }
            changes.append(detail)
        }
        let installedTemplate = (target == .dar || target == .das) ? try template() : nil
        let usesUNBInstallation = installedTemplate?.starts(with: "UNB".utf8) == true
        if usesUNBInstallation, options.coverOID != nil {
            throw PenError.invalid("此 UNB 结构的安装模板沿用原封面，无法指定新封面点读码。")
        }
        if usesUNBInstallation, !book.coverOIDs.isEmpty {
            try acceptLoss("此 UNB 结构的安装模板沿用封面，源封面音频将作为普通音频点保留。")
            book.coverOIDs = []
        }
        if !target.storesCoverOIDs, !book.coverOIDs.isEmpty {
            try acceptLoss("目标适配器将封面码作为普通音频点保留。")
            book.coverOIDs = []
        }
        if target == .nob && book.coverOIDs.count > 1 {
            try acceptLoss("A8S NOB 仅支持指定一个封面，其他封面作为普通点位保留。")
            book.coverOIDs = Array(book.coverOIDs.prefix(1))
        }
        let covers = Set(book.coverOIDs)
        let unsupported = book.points.filter { point in
            guard point.tracks.count > 1, point.playback != .ordered else { return false }
            let preservesCycle = (target == .nob || target == .dab3 || target.restoresXDRSource)
                && point.playback == .cycle && !covers.contains(point.oid)
            return target != .bnf && target != .babyBusG3 && !preservesCycle
        }.map(\.oid)
        if !unsupported.isEmpty {
            try acceptLoss("目标格式将 \(unsupported.count) 个轮换、随机或打乱点位转换成顺序播放（示例：\(unsupported.prefix(10).map(String.init).joined(separator: "、"))）。")
            let normalized = Set(unsupported)
            book.points = book.points.map { normalized.contains($0.oid) ? .init(oid: $0.oid, tracks: $0.tracks) : $0 }
        }
        // Use only tracks referenced by the model when writing target files.
        let used = Set(book.points.flatMap(\.tracks)).sorted()
        let idMap = Dictionary(uniqueKeysWithValues: used.enumerated().map { ($0.element, $0.offset) })
        book.audio = used.map { book.audio[$0] }
        book.points = book.points.map { .init(oid: $0.oid, tracks: $0.tracks.map { idMap[$0]! }, playback: $0.playback) }
        if target == .bnl || target == .piyoBNL || target == .bxl {
            for index in book.audio.indices {
                let audio = book.audio[index]
                if let bounds = MP3Structure.bounds(audio), bounds.padding > 0 {
                    book.audio[index] = Data(audio.prefix(bounds.contentEnd))
                }
            }
        }
        let output: Data
        let readback: ReadingPackage
        switch target {
        case .bnl:
            let points = book.points.map { BNLWritePoint(code: $0.oid, mediaIDs: $0.tracks) }
            let header = try template().readingSlice(0, 512)
            output = try BNLWriter.build(header: header, context: .v103, points: points, audio: book.audio)
            readback = try .readBNL(output, title: book.title)
            notes += BNLWriter.limitations
        case .bnf, .bnf10, .babyBusG3:
            let points = book.points.map { BNLWritePoint(code: $0.oid, mediaIDs: $0.tracks) }
            let modes = Dictionary(uniqueKeysWithValues: book.points.map { point -> (UInt32, UInt16) in
                if target == .bnf10 { return (point.oid, 1) }
                switch point.playback {
                case .cycle: return (point.oid, 0)
                case .ordered: return (point.oid, 1)
                case .shuffle: return (point.oid, 2)
                case .random: return (point.oid, 3)
                }
            })
            output = try BNFWriter.write(template: nativeTemplate, points: points, audio: book.audio, playbackModes: modes,
                                         legacyV10: target == .bnf10, babyBusBookID: target == .babyBusG3 ? book.bookID : nil)
            if target == .babyBusG3 {
                notes += BabyBusG3.notes
                if book.points.contains(where: { $0.tracks.count > 1 || $0.playback != .ordered }) {
                    notes.append("多段或非顺序播放沿用 BNF v11 播放表，现有 G3 样包只覆盖单段顺序播放。")
                }
                return output
            }
            // BNFWriter already verifies each command and exact MPEG bytes within
            // the padded allocation. The BNF input adapter removes source tags.
            notes.append("BNF 沿用模板设备和书籍身份字段，已回读播放模式、音频和点读码。")
            if target == .bnf10 { notes.append("BNF v10 保留低位码布局。目标笔选书、登记和纸面点读需要实测。") }
            return output
        case .nob:
            guard let cover = book.coverOIDs.first else { throw PenError.invalid("A8S NOB 需要指定已知的开书点读码。") }
            output = try PortableNOB.write(book, cover: cover)
            readback = try PortableNOB.read(output, title: book.title)
            notes.append("复制至 A8S 时请保留与封面码一致的数字文件名 \(cover).nob。")
        case .nod:
            let covers = Set(book.coverOIDs)
            guard let first = book.coverOIDs.first, let id = book.bookID,
                  let coverTrack = book.points.first(where: { $0.oid == first })?.tracks.first else {
                throw PenError.invalid("开放 NOD 需要已知的封面码和本地书号。")
            }
            try joinTracks(&book, limit: 1, allowLossy: options.allowLossy, changes: &changes)
            let coverPoints = book.points.filter { covers.contains($0.oid) }
            let clip = book.audio[coverPoints[0].tracks[0]]
            guard (coverPoints.count == 1 || coverPoints.allSatisfy({ book.audio[$0.tracks[0]] == clip })),
                  book.audio.indices.contains(coverTrack) else {
                throw PenError.invalid("开放 NOD 的多个封面码必须播放同一段音频。")
            }
            let regular = book.points.filter { !covers.contains($0.oid) }
            let params = NODOpenParameters(bookID: id, userID: "local", bookTime: date("yyyyMMddHHmmss"),
                                           secret64: NODOpenBook.random(64))
            output = try NODOpenBook.build(routes: regular.map { .init(code: $0.oid, audio: book.audio[$0.tracks[0]]) },
                                           coverAudio: clip, coverCodes: book.coverOIDs, parameters: params)
            readback = try PortableNOD.read(output, title: book.title)
            notes.append("实验性开放 NOD，需在目标设备上核对登记和点读。")
        case .t6nod:
            guard let id = book.bookID else { throw PenError.invalid("T6 NOD 需要一个未占用的本地书号。") }
            try joinTracks(&book, limit: 4, allowLossy: options.allowLossy, changes: &changes)
            output = try PortableNOD.writeT6(book, template: template(), bookID: id)
            readback = try PortableNOD.read(output, title: book.title)
            notes.append("T6 NOD 使用普通内容点位。安装前须核对目标笔上的本地书号和码段冲突。")
        case .gmv:
            guard let id = book.bookID else { throw PenError.invalid("GMV 需要目标书号。") }
            let profile = try PortableGMV(template())
            let mask = try profile.mask()
            output = try PortableGMV.write(book, bookID: id, revision: book.revision ?? 1, mode: profile.mode, mask: mask)
            readback = try PortableGMV(output).read(title: book.title, mask: mask)
            notes.append("GMV 使用模板的寻址模式与音频参数，目标笔登记及跨品牌原书点读仍需验证。")
        case .dab, .dab3:
            try prepareXDRTracks(&book, allowLossy: options.allowLossy, changes: &changes) { _ in target == .dab3 }
            output = try PortableXDRWriter.write(book, doubleTrack: target == .dab3)
            readback = try PortableXDR.read(output, title: book.title, sourceFormat: .dab)
            notes.append("输出小达人智能 DAB v\(target == .dab3 ? 3 : 2) 安装包，按实际纸面码制包。安装和点读需用麦芽客户端及目标笔验证。")
        case .piyoBNL, .bxl:
            guard let reference = try options.template == nil ? book.piyoContainer : template() else {
                throw PenError.invalid("请在「目标模板」选择小猴 Ver03 原包（BNL 或 BXL）。")
            }
            try joinTracks(&book, limit: 1, allowLossy: options.allowLossy,
                           normalizeChannels: options.normalizeChannels, changes: &changes)
            output = try PIYOBook.write(book, template: reference, as: target)
            readback = try PIYOBook.read(output, title: book.title)
            notes.append("小猴音频制包使用 Ver03 模板的设备和书籍身份字段。文件回读已校验，实物用笔登记及点读待验证。")
        case .dar, .das:
            guard let native = installedTemplate else { throw PenError.invalid("小达人安装包需要目标模板。") }
            if usesUNBInstallation {
                output = try PortableUNBTemplateWriter.rebuildInstalled(&book, template: native, as: target) { book, twoTrackOIDs in
                    try prepareXDRTracks(&book, allowLossy: options.allowLossy, changes: &changes, supportsTwoTracks: twoTrackOIDs.contains)
                }
            } else {
                let doubleTrack = try PortableXDR.installedTemplateUsesTwoTracks(native, as: target)
                try prepareXDRTracks(&book, allowLossy: options.allowLossy, changes: &changes) { _ in doubleTrack }
                output = try PortableXDR.rebuild(book, template: native, as: target)
            }
            notes.append("已用目标笔模板重建音频并回读核对。文件沿用该模板的开书设置、安装槽位、引导音频及无独立码的封面音频。请备份原文件后在同一目标笔上验证。")
            return output
        case .unb:
            try joinTracks(&book, limit: 1, allowLossy: options.allowLossy, changes: &changes) { point in
                point.playback != .cycle || point.tracks.count > 2
            }
            output = try PortableUNBTemplateWriter.write(book, template: template())
            notes.append("已按普通 UNB v2 模板重建正文码表和音频并回读核对。无独立点读码的封面音频沿用模板，请使用麦芽客户端安装。")
            return output
        case .penpkg:
            throw PenError.invalid("目标格式不支持上述音频转换。")
        }
        try book.verifyAudio(in: readback)
        guard readback.limitations.isEmpty, Set(readback.coverOIDs) == Set(book.coverOIDs) else {
            throw PenError.invalid("回读发现意外的动作或封面码变化。")
        }
        return output
    }

    private static func prepareXDRTracks(_ book: inout ReadingPackage, allowLossy: Bool, changes: inout [String],
                                         supportsTwoTracks: (UInt32) -> Bool) throws {
        let covers = Set(book.coverOIDs)
        try joinTracks(&book, limit: 1, allowLossy: allowLossy, changes: &changes) { point in
            !supportsTwoTracks(point.oid) || covers.contains(point.oid) || point.playback != .cycle || point.tracks.count > 2
        }
        var repeated = 0
        for i in book.points.indices {
            let point = book.points[i]
            guard point.tracks.count == 1, !covers.contains(point.oid), supportsTwoTracks(point.oid) else { continue }
            repeated += 1
            book.points[i] = .init(oid: point.oid, tracks: [point.tracks[0], point.tracks[0]], playback: .cycle)
        }
        if repeated > 0 {
            changes.append("小达人双音轨格式在 \(repeated) 个单音轨点的两槽写入同一段音频。")
        }
    }

    private static func joinTracks(_ book: inout ReadingPackage, limit: Int, allowLossy: Bool,
                                   normalizeChannels: Bool? = nil,
                                   changes: inout [String], where shouldJoin: (ReadingPackage.Point) -> Bool = { _ in true }) throws {
        var joinedCount = 0
        for i in book.points.indices {
            let point = book.points[i]
            guard point.tracks.count > limit, shouldJoin(point) else { continue }
            let clips = point.tracks.lazy.map { [audio = book.audio] id in audio[id] }
            guard allowLossy else {
                var message = "点读码 \(point.oid) 有 \(point.tracks.count) 段音频，超过目标的 \(limit) 个音频槽。要按顺序拼接，请启用「允许降级」。"
                #if os(macOS)
                if normalizeChannels != nil, try Set(clips.map { try MP3Decoder.validate($0).channels }).count > 1 {
                    message += "此点混用了单声道和双声道，还需统一声道，可勾选「用本机 FFmpeg 统一声道」。"
                }
                #endif
                throw PenError.invalid(message)
            }
            let joined: Data
            if let direct = MP3Structure.join(clips) {
                joined = direct
                joinedCount += 1
            } else if let normalizeChannels {
                let normalized = try MP3ChannelConversion.join(Array(clips), oid: point.oid, enabled: normalizeChannels)
                joined = normalized.audio
                changes.append("点读码 \(point.oid) 用本机 FFmpeg 将 \(normalized.count) 段单声道 MP3 重编码为双声道后按原顺序拼接。")
            } else {
                throw PenError.invalid("点读码 \(point.oid) 的音频无法安全拼接，请检查采样率、声道数和音频帧。")
            }
            _ = try MP3Decoder.validate(joined)
            book.points[i] = .init(oid: point.oid, tracks: [book.audio.count])
            book.audio.append(joined)
        }
        if joinedCount > 0 { changes.append("已无重编码拼接 \(joinedCount) 个超出目标音频槽限制的点位。") }
    }

    static func date(_ pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = pattern
        return formatter.string(from: Date())
    }

    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
