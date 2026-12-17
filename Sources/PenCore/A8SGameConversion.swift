import Foundation

public enum A8SGameConversion {
    public struct Report: Codable, Sendable {
        public let sourceSHA256: String
        public let outputSHA256: String
        /// An ordinary point used to select the converted book.
        public let cover: UInt32
        public let stagedEntries: [String: Int]
        public let warnings: [String]
        public var variant: String? = nil
        public var variantCount: Int? = nil
        public var mappedRouteCount: Int? = nil
        /// Unique original audio references, excluding generated silence.
        public var sourceAudioCount: Int? = nil
    }

    public struct Output: Codable, Sendable {
        public let url: URL
        public let report: Report
    }

    struct Package {
        var label: String? { report.variant }
        let data: Data
        let report: Report
    }

    static func prefersNOB(_ data: Data) throws -> Bool {
        if try BNLBook.containsGameDirectory(data) { return true }
        let book = try BNLBook(data: data, context: .v103)
        return book.routes.contains { route in
            !route.mediaIDs.isEmpty && (route.code < 100_000 || route.cyclesAudio == true)
        }
    }

    public static func required(for source: URL) throws -> Bool {
        guard source.pathExtension.lowercased() == "bnl" else { return false }
        return try prefersNOB(Data(contentsOf: source, options: .mappedIfSafe))
    }

    public static func convert(_ source: URL, in folder: URL) throws -> (URL, Report) {
        let output = try convertAll(source, in: folder)[0]
        return (output.url, output.report)
    }

    public static func convertAll(_ source: URL, in folder: URL, sourceFormat: ReadingPackage.Format? = nil,
                                  progress: (@Sendable (String) -> Void)? = nil) throws -> [Output] {
        progress?("正在导入并校验 .penpkg 中间模型")
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        let format = sourceFormat ?? (source.pathExtension.lowercased() == "penpkg" ? .penpkg : .bnl)
        let model = try ReadingPackageConversion.read(data, suffix: source.pathExtension.lowercased(),
            title: source.deletingPathExtension().lastPathComponent, sourceTemplate: nil, as: format)
        guard model.sourceFormat == .bnl else { throw PenError.invalid("A8S 游戏与听写需要毛毛虫 BNL 或其点读中间包。") }
        progress?("中间模型包含 \(model.points.count) 个普通点位、\(model.audio.count) 段正文音频。")
        for note in model.importNotes ?? [] { progress?(note) }
        let date = ReadingPackageConversion.date("yyyyMMdd")
        progress?("正在生成 A8S 点读目录并回读校验")
        let packages: [Package]
        if let native = model.bnlGameContainer {
            if format == .penpkg {
                let original = try ReadingPackage.readBNL(native, title: model.title)
                guard model.coverOIDs == original.coverOIDs, model.bookID == original.bookID,
                      model.revision == original.revision, model.points == original.points,
                      model.audio == original.audio else {
                    throw PenError.invalid("中间包的点位或音频已修改，无法保证游戏与原答题码一致。")
                }
            }
            packages = try prepareGames(model, sourceHash: data.sha256, date: date)
        } else {
            guard model.limitations.isEmpty else { throw PenError.invalid("中间包缺少完整游戏目录，请从毛毛虫原包重新导入。") }
            packages = [try ordinary(model, sourceHash: data.sha256, date: date)]
        }
        progress?("正在保存 \(packages.count) 个 A8S 文件及转换报告")
        let manager = FileManager.default
        var saved: [Output] = []
        var created: [URL] = []
        do {
            for package in packages {
                var report = package.report
                if packages.count > 1 { report.variantCount = packages.count }
                let name = "\(report.cover).nob"
                let direct = folder.appendingPathComponent(name)
                if packages.count == 1, let existing = verifiedReport(at: direct),
                   existing.sourceSHA256 == report.sourceSHA256, existing.outputSHA256 == report.outputSHA256 {
                    saved.append(.init(url: direct, report: existing))
                    continue
                }
                var targetFolder = folder
                if packages.count > 1 || reserved(direct) {
                    targetFolder = folder.appendingPathComponent(source.deletingPathExtension().lastPathComponent + "-转换")
                    if let variant = report.variant { targetFolder.appendPathComponent(variant) }
                    try manager.createDirectory(at: targetFolder, withIntermediateDirectories: true)
                }
                let target = targetFolder.appendingPathComponent(name)
                if reserved(target), let existing = verifiedReport(at: target),
                   existing.sourceSHA256 == report.sourceSHA256, existing.outputSHA256 == report.outputSHA256,
                   existing.variant == report.variant {
                    saved.append(.init(url: target, report: existing))
                    continue
                }
                try ConversionFiles.save(package.data, report: report, to: target)
                saved.append(.init(url: target, report: report))
                created.append(target)
            }
            return saved
        } catch {
            for target in created {
                try? manager.removeItem(at: target.appendingPathExtension("conversion.json"))
                try? manager.removeItem(at: target)
            }
            throw error
        }
    }

    private static func reserved(_ target: URL) -> Bool {
        let manager = FileManager.default
        return manager.fileExists(atPath: target.path)
            || manager.fileExists(atPath: target.appendingPathExtension("conversion.json").path)
    }

    private static func verifiedReport(at target: URL) -> Report? {
        guard let raw = try? Data(contentsOf: target.appendingPathExtension("conversion.json")),
              let report = try? JSONDecoder().decode(Report.self, from: raw),
              let data = try? Data(contentsOf: target, options: .mappedIfSafe),
              report.outputSHA256 == data.sha256 else { return nil }
        return report
    }

    private static func ordinary(_ book: ReadingPackage, sourceHash: String, date: String) throws -> Package {
        let routes = book.points.map { point in
            NOBV3.Route(code: point.oid, mediaIDs: point.tracks,
                        playback: point.playback == .cycle ? .cycle : .playlist)
        }
        guard let cover = book.coverOIDs.first ?? routes.lazy.filter({ $0.playback == .playlist }).map(\.code).min() else {
            throw PenError.invalid("未找到可用的开书点读码。")
        }
        var warnings = ["保留源包默认模式的普通点读码和音频。"]
        if book.coverOIDs.isEmpty {
            warnings.append("原书未标明封面，已自动选择 \(cover) 作为开书码，需在 A8S 上实测。")
        }
        if routes.contains(where: { $0.playback == .cycle }) {
            warnings.append("随机无重复播放列表改为固定顺序轮换，每次点读播一段。")
        }
        let output = try NOBV3.build(cover: cover, routes: routes, games: [], answersWithoutAudio: [], date: date) {
            book.audio[$0]
        }
        let readback = try PortableNOB.read(output, title: book.title)
        guard readback.coverOIDs == [cover] else { throw PenError.invalid("A8S 回读的开书码不一致。") }
        try book.verifyAudio(in: readback)
        return .init(data: output, report: .init(sourceSHA256: sourceHash, outputSHA256: output.sha256,
                                                cover: cover, stagedEntries: [:], warnings: warnings,
                                                mappedRouteCount: routes.count,
                                                sourceAudioCount: Set(routes.flatMap(\.mediaIDs)).count))
    }

    static func prepare(_ data: Data, date: String = "20250617") throws -> [Package] {
        let model = try ReadingPackage.readBNL(data, title: "")
        try model.validate()
        return try prepareGames(model, sourceHash: data.sha256, date: date)
    }

    private static func prepareGames(_ model: ReadingPackage, sourceHash: String, date: String) throws -> [Package] {
        guard let data = model.bnlGameContainer else { throw PenError.invalid("中间包不含毛毛虫游戏目录。") }
        let (book, variants) = try BNLGameEntries.readForConversion(data)
        // Restore the native IDs for game actions while retaining any same-book
        // audio repairs already applied when importing ordinary points.
        var ordinaryAudio: [Int: Data] = [:]
        let points = Dictionary(uniqueKeysWithValues: model.points.map { ($0.oid, $0) })
        for route in book.routes where !route.mediaIDs.isEmpty {
            guard let point = points[route.code], point.tracks.count == route.mediaIDs.count else {
                throw PenError.invalid("中间包正文与毛毛虫游戏目录的音频引用不一致。")
            }
            for (id, track) in zip(route.mediaIDs, point.tracks) { ordinaryAudio[id] = model.audio[track] }
        }
        return try variants.map { variant in
            let entries = Set(variant.games.map(\.entry) + variant.dictation.map(\.code))
            var interactive = entries
            var answers = Set<UInt32>()
            for game in variant.games {
                for question in game.questions {
                    answers.formUnion(question.correct)
                    answers.formUnion(question.hints.map(\.code))
                    if let selector = question.selector { answers.insert(selector) }
                }
            }
            guard entries.isDisjoint(with: answers) else {
                throw PenError.invalid("游戏入口与答题点冲突。")
            }
            interactive.formUnion(answers)
            guard let cover = variant.routes.lazy.filter({ $0.playback == .playlist && $0.code > 0 && !interactive.contains($0.code) }).map(\.code).min() else {
                throw PenError.invalid("未找到可用的开书点读码。")
            }
            let dictationEntries = Set(variant.dictation.map(\.code))
            let routes = variant.routes.filter { !dictationEntries.contains($0.code) } + variant.dictation
            let answersWithoutAudio = answers.subtracting(variant.routes.lazy.map(\.code))
            let (output, audioCount) = try encode(book, ordinaryAudio: ordinaryAudio, cover: cover, routes: routes,
                                                  games: variant.games, answersWithoutAudio: answersWithoutAudio, date: date)
            let readback = try PortableNOB.read(output, title: model.title)
            let expected = Set(routes.map(\.code)).union(answersWithoutAudio).union(entries)
            guard readback.coverOIDs == [cover], Set(readback.limitations.compactMap(\.oid)) == Set(variant.games.map(\.entry)),
                  Set(readback.points.map(\.oid)).union(readback.limitations.compactMap(\.oid)) == expected else {
                throw PenError.invalid("A8S 回读的开书码或游戏点位不一致。")
            }
            var warnings = ["自动开书码选自原书可点读且不参与答题的点位，实体位置及笔上选书需实测。"]
            if variant.conditionalEntries {
                warnings.append("保留可在原书各选书状态下使用的游戏入口。另有依赖特定选书状态的入口未移植。")
            }
            if variant.label != nil {
                warnings.append("中文、英文提问版使用相同的纸面码。请在笔上只保留其中一个版本。")
            } else if !variant.games.isEmpty {
                warnings.append("部分原游戏参数和语言模式在目标格式中有所调整。")
            }
            let questions = variant.games.flatMap(\.questions)
            let omittedReminders = questions.count { $0.progress?.rule == .byOID && $0.progress?.reminder != nil }
            if omittedReminders > 0 {
                warnings.append("\(omittedReminders) 道多步题的部分继续提示有所简化，保留对应的点读码和判题规则。")
            }
            if questions.contains(where: { $0.progress?.rule == .ordered }) {
                warnings.append("顺序题按原顺序判题，重复点读时的反馈可能有差异。")
            }
            if variant.games.contains(where: { !$0.groups.isEmpty }) {
                warnings.append("三题池保留抽题、逐项反馈和计数。重复点击后的答错计数与原包有所差异。")
            }
            if !variant.dictation.isEmpty {
                warnings.append("听写沿用原书入口，并在每段题目后按源包记录留出停顿。")
            }
            if variant.routes.contains(where: { $0.playback == .cycle }) {
                warnings.append("轮换点位使用固定顺序，每次点读播一段。")
            }
            if !answersWithoutAudio.isEmpty {
                warnings.append("\(answersWithoutAudio.count) 个答题点在源包中没有普通点读音频。退出游戏后点这些位置会保持静音。")
            }
            return Package(data: output, report: .init(sourceSHA256: sourceHash, outputSHA256: output.sha256,
                                                      cover: cover, stagedEntries: variant.entries, warnings: warnings,
                                                      variant: variant.label, mappedRouteCount: expected.count,
                                                      sourceAudioCount: audioCount))
        }
    }

    private static func encode(_ book: BNLBook, ordinaryAudio: [Int: Data], cover: UInt32,
                               routes: [NOBV3.Route], games: [NOBV3.Game],
                               answersWithoutAudio: Set<UInt32>, date: String) throws -> (Data, Int) {
        let tracks = Dictionary(uniqueKeysWithValues: book.media.map { ($0.id, $0) })
        var used = Set<Int>()
        let output = try NOBV3.build(cover: cover, routes: routes, games: games,
                                    answersWithoutAudio: answersWithoutAudio, date: date) { id in
            used.insert(id)
            if let clip = ordinaryAudio[id] { return clip }
            guard let track = tracks[id] else { throw PenError.invalid("媒体 \(id) 不存在。") }
            let allocated = try book.allocatedAudio(track)
            guard let bounds = MP3Structure.bounds(allocated) else { throw PenError.invalid("媒体 \(id) 无法完整解码为 MP3。") }
            return Data(allocated.prefix(bounds.contentEnd))
        }
        return (output, used.count)
    }
}
