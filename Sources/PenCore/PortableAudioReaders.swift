import Foundation

extension ReadingPackage {
    static func readBNL(_ data: Data, title: String) throws -> Self {
        let hasGames = try BNLBook.containsGameDirectory(data)
        let book = try hasGames ? BNLGameEntries.ordinaryAudioBook(data) : BNLBook(data: data, context: .v103)
        var limitations: [Limitation] = []
        if hasGames {
            limitations.append(.init("含有游戏目录。要保留支持的游戏，请选择 A8S 游戏与听写。"))
        }
        func pointer(_ at: Int) throws -> Int {
            let raw = try data.u32(at)
            return raw == 0 || raw == .max ? Int(raw) : Int(BNLBook.decodePointer(raw, book.pointerKeys.0, book.pointerKeys.1))
        }
        let modes = try pointer(0x30)
        if (2...256).contains(modes) { limitations.append(.init("BNL 有 \(modes) 套播放模式，中间包保留第一套。")) }
        for field in BNLWriter.eventFields {
            let word = try data.u32(field)
            guard word != 0, word != .max else { continue }
            let offset = try pointer(field)
            if offset < 512 || offset > book.mediaTable - 2 {
                limitations.append(.init("BNL 事件字段 0x\(String(field, radix: 16)) 的布局无法识别。"))
            } else if try data.u16(offset) != 0 {
                limitations.append(.init("BNL 事件字段 0x\(String(field, radix: 16))。"))
            }
        }
        var index = ReadingAudioIndex()
        let decoded = try BNLToBNFConverter.decodeAudio(book, required: Set(book.routes.flatMap(\.mediaIDs)))
        let byID = Dictionary(uniqueKeysWithValues: decoded.audio.keys.sorted().map { ($0, index.insert(decoded.audio[$0]!)) })
        let points = try book.routes.filter { !$0.mediaIDs.isEmpty }.map { route in
            let ids = try route.mediaIDs.map { id in
                guard let mapped = byID[id] else { throw PenError.invalid("BNL 点读码引用了缺失的音频 \(id)。") }
                return mapped
            }
            return Point(oid: route.code, tracks: ids, playback: route.cyclesAudio == true ? .cycle : .ordered)
        }
        var notes = decoded.repairs.map { "已从同书媒体 \($0.donorMediaID) 修复媒体 \($0.mediaID) 的 MP3 帧。" }
        if !decoded.strippedHeaders.isEmpty {
            notes.append("已从媒体 \(decoded.strippedHeaders) 移除异常标记的元数据头。")
        }
        var package = Self(title: title, sourceFormat: .bnl, points: points, audio: index.audio, limitations: limitations,
                           importNotes: notes.isEmpty ? nil : notes)
        if hasGames {
            package.bnlGameContainer = data
            package.bnlGameSHA256 = book.sourceSHA256
        }
        return package
    }

    static func readBNF(_ data: Data, title: String) throws -> Self {
        let book = try BNFBook(data: data)
        let v10 = try data.u16(0) == 10
        let verifiedLegacy = v10 && (try? BNFTemplateProfile.validateV10(data, book: book, codec: BNFCodec(fileHeader: data))) != nil
        let g3ID = try? BabyBusG3.validate(data, book: book)
        let verifiedSelectors = !v10 && g3ID == nil && (try? BNFTemplateProfile.validate(data)) != nil
        var index = ReadingAudioIndex()
        var byID: [Int: Int] = [:]
        var points: [Point] = []
        var limitations: [Limitation] = []
        for command in book.commands {
            guard let oid = command.oid else { continue }
            if verifiedSelectors && ((oid == 1 && command.type == 30) || (oid == 2 && command.type == 3)) { continue }
            if verifiedLegacy && (command.isHighFlagged || oid == 99998 || oid == 99999) { continue }
            guard !command.isHighFlagged, command.type == 2, let ids = command.mediaIndices else {
                limitations.append(.init("BNF 命令类型 \(command.type)。", oid: oid))
                continue
            }
            guard !ids.isEmpty else { continue }
            let playback: Playback
            switch command.trailingWord {
            case 0: playback = .cycle
            case 1: playback = .ordered
            case 2: playback = .shuffle
            case 3: playback = .random
            default:
                playback = .ordered
                limitations.append(.init("BNF 播放模式 \(command.trailingWord) 未识别。", oid: oid))
            }
            let mapped = try ids.map { id in
                if let previous = byID[id] { return previous }
                let result = index.insert(try book.validatedAudio(at: id, includingTags: g3ID != nil))
                byID[id] = result
                return result
            }
            points.append(.init(oid: oid, tracks: mapped, playback: playback))
        }
        let notes = verifiedLegacy ? ["BNF v10 低位码布局的空槽和固定控制行 99998/99999 已从音频点表略去。"] : nil
        let format: Format = g3ID != nil ? .babyBusG3 : (v10 ? .bnf10 : .bnf)
        return .init(title: title, sourceFormat: format, bookID: g3ID, points: points, audio: index.audio,
                     limitations: limitations, importNotes: notes)
    }
}
