import Foundation

/// Static v103 entry candidates for quizzes, assessments and timed dictation.
public struct BNLGameEntries: Codable, Sendable {
    public struct Candidate: Codable, Sendable {
        public let oid: Int
        public let source: String
        public let modes: [Int]?
        public var activeBookIDs: [Int]? = nil
    }

    public struct Slot: Codable, Sendable {
        public let index: Int
        public let questions: Int
        public let entries: [Candidate]
        public let filteredControls: [Int]
    }

    public var firmwareProfile = "v103"
    public var gameDirectoryOffset: Int? = nil
    public var mediaTableOffset: Int? = nil
    public let status: String
    public let slots: [Slot]
    public let issues: [String]

    public static func inspect(_ data: Data) -> Self {
        do {
            return try GameDirectory(data).inspect()
        } catch {
            return Self(status: "unsupported_or_invalid", slots: [], issues: [error.localizedDescription])
        }
    }

    /// Exports media and the ordinary first-mode routes of a validated game book.
    public static func extractAudio(source: URL, to destination: URL) throws -> BNLDecodedManifest {
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        let directory = try GameDirectory(data)
        let entries = try directory.inspect()
        guard entries.status == "static_candidates", !entries.slots.isEmpty else {
            throw PenError.invalid("未能验证游戏入口。" + entries.issues.joined(separator: " "))
        }
        return try directory.ordinaryAudioBook().extract(sourceFilename: source.lastPathComponent, to: destination)
    }

    static func ordinaryAudioBook(_ data: Data) throws -> BNLBook {
        try GameDirectory(data).ordinaryAudioBook()
    }

    struct ConversionVariant {
        let label: String?
        let routes: [NOBV3.Route]
        var games: [NOBV3.Game] = []
        var dictation: [NOBV3.Route] = []
        var entries: [String: Int] = [:]
        var conditionalEntries = false
    }

    static func readForConversion(_ data: Data) throws -> (book: BNLBook, variants: [ConversionVariant]) {
        let directory = try GameDirectory(data)
        let report = try directory.inspect()
        let hasStableEntries = report.status == "needs_review" && !report.issues.isEmpty
            && report.issues.allSatisfy { $0.hasPrefix("入口 ") && $0.hasSuffix("取决于当前选书码。") }
            && report.slots.allSatisfy { $0.entries.contains { $0.activeBookIDs == nil } }
        guard report.status == "static_candidates" || hasStableEntries, !report.slots.isEmpty,
              let index = report.gameDirectoryOffset, let media = report.mediaTableOffset else {
            throw PenError.invalid("游戏入口尚未得到明确识别。" + report.issues.joined(separator: " "))
        }
        let registered = try directory.registration()
        let trackCount = try directory.pointer(0x20)
        let routes = try directory.playbackRoutes(registered, directory: index, media: media, tracks: trackCount)
        let slotCount = try directory.pointer(0x34)
        let starts = try (0..<slotCount).map { try directory.word(index + 4*$0) } + [media]
        let splitLanguages = try routes.ordinary.count == 2 && routes.ordinary[0].map(\.mediaIDs) != routes.ordinary[1].map(\.mediaIDs)
            && report.slots.allSatisfy { slot in
                let start = starts[slot.index]
                guard try directory.word(start) == 30, try directory.word(start+12) == 1 else { return false }
                let (vector, boundaries) = try directory.questionPositions(start: start, end: starts[slot.index+1], count: slot.questions, kind: 30)
                guard vector == start+72, let first = boundaries.first else { return false }
                return try directory.word(first+32) == 65535 && directory.word(first+36) == 65535
                    && directory.word(first+40) == 15 && directory.word(first+48) >= 2
            }

        let usesDefaultGameCode = try directory.word(0x1a4) == Int(UInt32.max)
        let singleMode = routes.ordinary.count == 1
        let hasAssessment = try report.slots.contains { try directory.word(starts[$0.index]) == 35 }
        let variants = try (0..<(splitLanguages ? 2 : 1)).map { mode in
            let ordinary = routes.ordinary[mode].filter { !$0.mediaIDs.isEmpty }
            var result = ConversionVariant(label: splitLanguages ? ["中文提问", "英文提问"][mode] : nil,
                                           routes: ordinary.map {
                .init(code: $0.code, mediaIDs: $0.mediaIDs, playback: routes.cycling[mode].contains($0.code) ? .cycle : .playlist)
            })
            let codes = Set(ordinary.map(\.code))
            for slot in report.slots {
                let start = starts[slot.index], end = starts[slot.index+1]
                let entryCodes = Set(slot.entries.filter { $0.activeBookIDs == nil }.map { UInt32($0.oid) }).sorted()
                result.conditionalEntries = hasStableEntries
                for code in entryCodes {
                    guard result.entries.updateValue(slot.index, forKey: String(code)) == nil else {
                        throw PenError.invalid("不同题组使用了同一个游戏入口 \(code)。")
                    }
                }
                let kind = try directory.word(start)
                if kind == 33 {
                    let playlist = try directory.dictation(start: start, end: end, media: media, tracks: trackCount)
                    result.dictation.append(contentsOf: entryCodes.map { .init(code: $0, mediaIDs: playlist) })
                    continue
                }

                let (vector, offsets) = try directory.questionPositions(start: start, end: end, count: slot.questions, kind: kind)
                let perRound = try directory.word(start+8), strategy = try directory.word(start+12)
                let pools = try directory.poolSizes(start: start, count: slot.questions, kind: kind, perRound: perRound)
                let staged = kind == 30 && pools == nil && !hasAssessment && usesDefaultGameCode && singleMode && vector == start+72 &&
                    slot.entries.allSatisfy { $0.source == "default_table" }
                let simpleGroups = try staged && (6..<18).allSatisfy { try directory.word(start+4*$0) == 0 }
                let validStrategy = simpleGroups || hasAssessment ? (0...3).contains(strategy) : (0...1).contains(strategy)
                guard pools != nil || (slot.questions <= UInt8.max && (1...slot.questions).contains(perRound)), validStrategy else {
                    throw PenError.invalid("题组 \(slot.index + 1) 的选题方式或题目数量超出 A8S 支持范围。")
                }
                let questions = try zip(offsets, offsets.dropFirst()).map { position, boundary in
                    try directory.readQuestion(at: position, end: boundary, kind: kind, allowedCodes: codes, inPool: pools != nil,
                                               preserveRetrySequence: hasAssessment, language: splitLanguages ? mode : nil, staged: simpleGroups, table: media, trackCount: trackCount)
                }
                let selectors = questions.compactMap(\.selector)
                let manual = strategy == 0
                guard manual ? selectors.count == questions.count && Set(selectors).count == selectors.count
                             : selectors.isEmpty, let first = questions.first else {
                    throw PenError.invalid("题组 \(slot.index + 1) 的选题点不唯一或与出题方式不符。")
                }
                let opening = try directory.word(start+16), ending = try directory.word(start+20)
                let selectAgain = kind == 35 ? try directory.word(start+68)
                    : (manual && vector > start+72 ? try directory.word(start+72) : first.error)
                let sourceTimeout = hasAssessment ? try directory.word(start + (kind == 35 ? 76 : 64)) : 0
                let timeout: UInt8 = pools != nil || splitLanguages ? 15 : (sourceTimeout == 0 ? 30 : UInt8(exactly: sourceTimeout) ?? 30)
                let answers = Set(questions.flatMap { $0.correct + $0.hints.map(\.code) + [$0.selector].compactMap { $0 } })
                for code in entryCodes {
                    guard !answers.contains(code) else {
                        throw PenError.invalid("游戏入口 \(code) 与答题点冲突。")
                    }
                    var game = NOBV3.Game(entry: code, manual: manual, perRound: UInt8(perRound), opening: opening,
                                          ending: ending, selectAgain: selectAgain, questions: questions,
                                          automaticPromptMode: strategy >= 2 ? 1 : 2, timeout: timeout)
                    if let pools {
                        var next = 0
                        game.groups = pools.enumerated().map { group, size in
                            let end = next + size
                            let pool = NOBV3.Game(entry: code, manual: false, perRound: 1, opening: opening,
                                                  ending: group + 1 == pools.count ? ending : NOBV3.silentTrack,
                                                  selectAgain: selectAgain, questions: Array(questions[next..<end]),
                                                  timeout: timeout, playOpening: group == 0)
                            next = end
                            return pool
                        }
                    }
                    result.games.append(game)
                }
            }
            return result
        }
        return (try BNLBook(data: data, context: .v103, validatedGameRoutes: routes.ordinary[0]), variants)
    }

}

private struct GameDirectory {
    let data: Data
    let keys: (UInt8, UInt8)
    let invalid = PenError.invalid("游戏目录、点读映射或题目记录未通过结构校验。")

    func ordinaryAudioBook() throws -> BNLBook {
        let audio = try playbackRoutes(registration(), directory: pointer(0xa0),
                                       media: pointer(4), tracks: pointer(0x20))
        let routes = audio.ordinary[0].map { point in
            var result = point
            result.cyclesAudio = audio.cycling[0].contains(point.code)
            return result
        }
        return try BNLBook(data: data, context: .v103, validatedGameRoutes: routes)
    }

    init(_ data: Data) throws {
        self.data = data
        keys = try BNLBook.validatedPointerKeys(in: data, context: .v103)
    }

    func word(_ offset: Int) throws -> Int { Int(try data.u32(offset)) }

    func pointer(_ offset: Int) throws -> Int {
        let raw = try data.u32(offset)
        if raw == 0 || raw == .max { return Int(raw) }
        return Int(BNLBook.decodePointer(raw, keys.0, keys.1))
    }

    func inspect() throws -> BNLGameEntries {
        let count = try pointer(0x34), directory = try pointer(0xa0), media = try pointer(4)
        let tracks = try pointer(0x20)
        guard directory >= 0x200, directory <= media, media <= data.count,
              tracks > 0, tracks <= 65536, tracks <= (data.count-media)/8,
              count <= (media-directory)/4 else { throw invalid }
        if count == 0 {
            guard directory == media else { throw invalid }
            return .init(status: "no_game_directory", slots: [], issues: [])
        }
        let starts = try (0..<count).map { try word(directory + 4*$0) } + [media]
        guard starts[0] == directory + 4*count else { throw invalid }
        let questions = try (0..<count).map {
            try questionCount(start: starts[$0], end: starts[$0+1], media: media, tracks: tracks)
        }
        var issues: [String] = []
        let base = try word(0x1a4)
        let systemRange = 52100...52999 // Entire inverse of v103 commands 0x1000…0x1999.
        // The all-ones default marker follows the v103 zero-base system table.
        if base != 0 && base != Int(UInt32.max) && !systemRange.contains(base) {
            issues.append("游戏基值越界，v103 会按零基值处理。")
        }
        let registered = try registration()
        let overrides = [0x05c19ce1:0xcc6f, 0x05c42f98:0xcc6f, 0x05c1a0e3:0xcc70,
                         0x05c42ffb:0xcc70, 0x05c1a4c3:0xccda, 0x05c43067:0xccda, 0x05c1a8cb:0xcd55]
        let filters: [(ClosedRange<Int>, [Int])] = [
            (0xcb84...0xcc0d, [0x05c198a5,0x05c42f0e]), (0xcc0e...0xcc6e, [0x05c19ce1,0x05c42f98]),
            (0xcc71...0xccd9, [0x05c1a0e3,0x05c42ffb]), (0xccdd...0xcd0d, [0x05c1a4c3,0x05c43067]),
            (0xcd0e...0xcd54, [0x05c1a8cb,0x05c43098]), (0xcd56...0xcd6c, [0x05c1a8cb,0x05c430e0])
        ]
        let headerBase = systemRange.contains(base) ? base : 0
        if registered.contains(where: { range in overrides[range.lowerBound].map { $0 != headerBase } ?? false }) {
            issues.append("固件可能按当前书标识覆盖入口基值，需要核对选书状态。")
        }
        let tags = try playbackRoutes(registered, directory: directory, media: media, tracks: tracks).tags
        if tags.keys.contains(where: { !questions.indices.contains($0) || questions[$0] == 0 }) {
            issues.append("D 标签引用空槽或越界槽。")
        }
        var slots: [BNLGameEntries.Slot] = []
        for (index, n) in questions.enumerated() where n > 0 {
            var accepted: [Int: [String: [Int]]] = [:]
            var filtered = Set<Int>()
            for range in registered {
                let bookID = range.lowerBound
                let effective = overrides[bookID] ?? headerBase
                let oid = (effective == 0 ? systemRange.lowerBound : effective) + index
                guard systemRange.contains(oid) else { continue }
                if filters.contains(where: { $0.0.contains(oid) && $0.1.contains(bookID) }) {
                    filtered.insert(oid)
                    continue
                }
                let source = effective != headerBase ? "runtime_base" : (effective == 0 ? "default_table" : "header_base")
                accepted[oid, default: [:]][source, default: []].append(bookID)
            }
            var entries: [BNLGameEntries.Candidate] = []
            for (oid, bySource) in accepted.sorted(by: { $0.key < $1.key }) {
                for (source, ids) in bySource.sorted(by: { $0.key < $1.key }) {
                    let conditional = ids.count != registered.count
                    if conditional { issues.append("入口 \(oid) 取决于当前选书码。") }
                    entries.append(.init(oid: oid, source: source, modes: nil, activeBookIDs: conditional ? ids : nil))
                }
            }
            for (oid, modes) in (tags[index] ?? [:]).sorted(by: { $0.key < $1.key }) {
                entries.append(.init(oid: oid, source: "D_tag", modes: modes))
            }
            if entries.isEmpty { issues.append("槽 \(index) 未识别出入口。") }
            slots.append(.init(index: index, questions: n, entries: entries, filteredControls: filtered.sorted()))
        }
        let status = issues.isEmpty ? (slots.isEmpty ? "no_playable_slots" : "static_candidates") : "needs_review"
        return .init(gameDirectoryOffset: directory, mediaTableOffset: media, status: status, slots: slots, issues: issues)
    }

    func validMedia(_ id: Int, table: Int, count: Int) throws -> Bool {
        guard (0..<count).contains(id) else { return false }
        let position = try pointer(table + id*8), meta = try pointer(table + id*8 + 4)
        let length = (meta & 0xffffff)*512
        return meta >> 24 == 1 && length > 0 && position >= table + count*8 && position <= data.count-length
    }

    func questionPositions(start: Int, end: Int, count: Int, kind: Int) throws -> (Int, [Int]) {
        let headerEnd = start + (kind == 35 ? 84 : 72)
        let vector: Int
        let perRound = try word(start + 8)
        if kind == 35 || perRound == 0 {
            guard headerEnd < end - 4*count, try word(headerEnd) == headerEnd + 4*count else { throw invalid }
            vector = headerEnd
        } else {
            let vectors = try stride(from: headerEnd, to: end-4*count, by: 4).filter { try word($0) == $0+4*count }
            guard vectors.count == 1, let candidate = vectors.first else { throw invalid }
            vector = candidate
        }
        return (vector, try (0..<count).map { try word(vector+4*$0) } + [end])
    }

    func poolSizes(start: Int, count: Int, kind: Int, perRound: Int) throws -> [Int]? {
        guard kind == 30, perRound == 0 else { return nil }
        let sizes = try [32, 36, 40].map { try word(start + $0) }
        guard try word(start + 12) == 1, try word(start + 24) == 1, try word(start + 28) == 1,
              sizes.allSatisfy({ (1...Int(UInt8.max)).contains($0) }), sizes.reduce(0, +) == count,
              try [44, 48, 52].allSatisfy({ try word(start + $0) == 1 }),
              try [56, 60, 64, 68].allSatisfy({ try word(start + $0) == 0 }) else { throw invalid }
        return sizes
    }

    private func questionLists(at position: Int, end: Int, kind: Int) throws -> [[UInt32]] {
        var cursor = try questionListsStart(position, end: end, kind: kind)
        var lists: [[UInt32]] = []
        for _ in 0..<11 {
            guard cursor+4 <= end else { throw invalid }
            let size = try word(cursor)
            cursor += 4
            guard size <= (end-cursor)/4 else { throw invalid }
            lists.append(try (0..<size).map { try data.u32(cursor+4*$0) })
            cursor += size*4
        }
        if cursor != end {
            guard cursor+4 == end, try word(cursor) == 0 else { throw invalid }
        }
        return lists
    }

    func readQuestion(at position: Int, end: Int, kind: Int, allowedCodes: Set<UInt32>, inPool: Bool,
                      preserveRetrySequence: Bool, language: Int?, staged: Bool, table: Int, trackCount: Int) throws -> NOBV3.Question {
        let selection = try data.u32(position)
        let prompt = try word(position+4)
        guard let attempts = UInt8(exactly: try word(position+20)), attempts > 0 else { throw invalid }
        let lists = try questionLists(at: position, end: end, kind: kind)
        let correct = lists[1], nearby = lists[2]
        if inPool {
            return try pooledQuestion(position: position, prompt: prompt,
                                      attempts: attempts, selection: selection, lists: lists)
        }
        // Some books place the answer icons in a companion registration range. The question
        // gives the paper OIDs directly, even when the current package has no ordinary audio for them.
        guard let error = lists[6].first, !correct.isEmpty,
              lists[5].count == nearby.count, Set(correct).isDisjoint(with: nearby),
              selection == 0 || kind == 35 || allowedCodes.contains(selection),
              (correct + nearby).allSatisfy({ $0 > 0 && $0 != .max }) else {
            throw PenError.invalid("题目 \(selection == 0 ? String(prompt) : String(selection)) 的答题点或反馈音不完整。")
        }
        let hints = zip(nearby, lists[5]).map { NOBV3.Hint(code: $0, media: Int($1)) }
        if let language {
            let fixedFields = try [0, 2, 3, 4, 6, 7, 8, 9, 10, 11].map { try word(position+4*$0) }
            let accepted = lists[3].filter { $0 != 65535 }
            let praise = lists[7]
            let sounds = lists[0] + accepted + lists[5] + lists[6] + praise + lists[8]
            guard fixedFields == [0, 0, 0, 0, 0, 0, 65535, 65535, 15, 0],
                  lists[0].count >= 2, lists[0].count <= 3, lists[4].isEmpty, lists[9].isEmpty, lists[10].isEmpty,
                  accepted.count <= 1, lists[6].count == 1, let success = praise.first, lists[8].count <= 1,
                  try sounds.allSatisfy({ try validMedia(Int($0), table: table, count: trackCount) }) else {
                throw PenError.invalid("双语言题目 \(prompt) 的模式或反馈音不在已验证范围内。")
            }
            return .init(selector: nil, prompt: Int(lists[0][language]), success: Int(success),
                         failure: lists[8].first.map(Int.init) ?? NOBV3.silentTrack, error: Int(error), attempts: attempts,
                         correct: correct, hints: hints, praiseAlternatives: praise.map(Int.init),
                         correctFeedback: accepted.map(Int.init), timedFeedback: true)
        }
        if staged {
            let answerMode = try word(position+16)
            let feedbackMode = try word(position+8)
            let reserved = try (6..<12).map { try word(position+4*$0) }
            guard selection == 0, reserved == [0, 0, 65535, 65535, 15, 0],
                  let repeatedPrompt = lists[0].first, repeatedPrompt != 65535,
                  lists[0].allSatisfy({ $0 == repeatedPrompt }),
                  lists[6].count >= attempts, lists[6].allSatisfy({ $0 != 65535 }),
                  lists[7].count == 1, let success = lists[7].first, success != 65535,
                  lists[8].count <= 1, lists[8].first != 65535, lists[9].isEmpty, lists[10].isEmpty else {
                throw PenError.invalid("题目 \(prompt) 的答题反馈布局尚未验证。")
            }
            let progress: NOBV3.Progress?
            switch answerMode {
            case 0:
                guard (1...2).contains(lists[3].count), lists[3].dropFirst().allSatisfy({ $0 == 65535 }),
                      (lists[4].isEmpty || (feedbackMode == 0 && lists[4].count == 1)),
                      (0...2).contains(feedbackMode) else { throw invalid }
                progress = nil
            case 1, 2:
                guard correct.count >= 2, Set(correct).count == correct.count,
                      lists[3].count == correct.count + 1, lists[3].dropLast().allSatisfy({ $0 != 65535 }),
                      let reminder = lists[3].last, lists[4].count == 1,
                      let duplicate = lists[4].first, duplicate != 65535, (1...2).contains(feedbackMode) else { throw invalid }
                let hits = lists[3].dropLast().map(Int.init)
                // Identical OID replies can use progress indexing while keeping the original sound for any hit.
                let rule: NOBV3.AnswerRule = answerMode == 2 ? .ordered
                    : ((feedbackMode == 2 || Set(hits).count == 1) ? .byHitCount : .byOID)
                progress = .init(rule: rule, hits: hits, duplicate: Int(duplicate), reminder: reminder == 65535 ? nil : Int(reminder))
            default:
                throw invalid
            }
            return .init(selector: nil, prompt: prompt, success: Int(success), failure: lists[8].first.map(Int.init),
                         error: Int(error), attempts: attempts, correct: correct, hints: hints,
                         progress: progress, retries: lists[6].map(Int.init), failureLead: Int(lists[6][Int(attempts) - 1]))
        }
        guard let success = (lists[3] + lists[7]).first(where: { $0 != 65535 }), let failure = lists[8].first else {
            throw PenError.invalid("题目 \(prompt) 的完成或失败音不完整。")
        }
        let retries = preserveRetrySequence && attempts > 1 ? lists[6].prefix(Int(attempts) - 1).map(Int.init) : nil
        return .init(selector: selection == 0 ? nil : selection, prompt: prompt, success: Int(success),
                     failure: Int(failure), error: Int(error), attempts: kind == 35 ? 2 : attempts,
                     correct: correct, hints: hints, timedFeedback: kind == 35, retries: retries)
    }

    private func pooledQuestion(position: Int, prompt: Int, attempts: UInt8,
                                selection: UInt32, lists: [[UInt32]]) throws -> NOBV3.Question {
        let correct = lists[1]
        let mode = try word(position + 8), required = try word(position + 12)
        let feedbackMode = try word(position + 16)
        let feedback = lists[3], repeated = lists[4], retries = lists[6], success = lists[7], failure = lists[8]
        let isCounting = mode == 2 && correct.count > 1
        let promptRepetitions = 3 * (isCounting ? correct.count : 1)
        guard selection == 0, attempts == 3, retries.count == 3, failure.count == 1,
              !correct.isEmpty, correct.count <= UInt8.max, Set(correct).count == correct.count,
              correct.allSatisfy({ $0 != 0 && $0 != .max }), lists[2].isEmpty, lists[5].isEmpty,
              lists[0].count == promptRepetitions, lists[0].allSatisfy({ $0 == UInt32(prompt) }),
              lists[9].isEmpty, lists[10] == (feedbackMode == 3 ? [0] : []),
              try [24, 28, 44].allSatisfy({ try word(position + $0) == 0 }),
              try [32, 36].allSatisfy({ try word(position + $0) == 65535 }),
              try word(position + 40) == 15 else { throw invalid }
        let successMedia: Int
        let answers: [NOBV3.Feedback]
        if isCounting {
            guard required == 2, feedbackMode == 1, correct.count + 1 == feedback.count,
                  feedback.allSatisfy({ $0 < 65535 }), repeated.count == 1, repeated[0] < 65535,
                  success.count == 1 else { throw invalid }
            successMedia = Int(success[0])
            answers = feedback.dropLast().enumerated().map { index, media in
                .init(media: Int(media), continuation: index + 1 < correct.count ? Int(feedback[correct.count]) : nil)
            }
        } else if feedbackMode == 3 {
            guard mode == 1, required == 1, feedback.count == correct.count + 1, feedback.last == 65535,
                  repeated.isEmpty, success.isEmpty, feedback.dropLast().allSatisfy({ $0 < 65535 }) else { throw invalid }
            successMedia = NOBV3.silentTrack // Native player requires an entry even after specific-answer feedback.
            answers = feedback.dropLast().map { .init(media: Int($0)) }
        } else {
            guard mode == required, mode <= 2, feedbackMode == 0, feedback == [65535],
                  repeated.isEmpty, success.count == 1 else { throw invalid }
            successMedia = Int(success[0])
            answers = []
        }
        return .init(selector: nil, prompt: prompt, success: successMedia, failure: Int(failure[0]),
                     error: Int(retries[0]), attempts: attempts, correct: correct, hints: [],
                     retries: retries.dropLast().map(Int.init), feedback: answers, repeatMedia: repeated.first.map(Int.init),
                     failureLead: Int(retries[2]))
    }

    private func questionListsStart(_ position: Int, end: Int, kind: Int) throws -> Int {
        if kind == 35 {
            guard position + 52 <= end, try word(position + 44) == 1,
                  try word(position) == word(position + 48), try word(position) > 0 else { throw invalid }
            return position + 52
        }
        return position + 48
    }

    func dictation(start: Int, end: Int, media: Int, tracks: Int) throws -> [Int] {
        let count = try word(start+4), opening = try word(start+16)
        let records = start+20+4*count
        guard count > 0, count <= UInt8.max, count <= (end-start-20)/80, end == records + 76*count,
              try word(start+8) == count, try word(start+12) == 1,
              try validMedia(opening, table: media, count: tracks) else { throw invalid }
        var audio = [opening]
        let closing = try word(records+44)
        guard try validMedia(closing, table: media, count: tracks) else { throw invalid }
        for index in 0..<count {
            let at = records+76*index
            let prompt = try word(at+4), pause = try word(at+20)
            let expected = [0, prompt, 0, 0, 0, pause, 65535, 65535, 0, 0, 2, closing, 65535, 0, 0, 0, 0, 0, 0]
            guard try word(start+20+4*index) == at,
                  try (0..<19).allSatisfy({ try word(at + 4*$0) == expected[$0] }),
                  NOBV3.supportedSilenceSeconds.contains(pause),
                  try validMedia(prompt, table: media, count: tracks) else { throw invalid }
            audio.append(prompt)
            audio.append(NOBV3.pauseTrack(seconds: pause))
        }
        audio.append(closing)
        return audio
    }

    func questionCount(start: Int, end: Int, media: Int, tracks: Int) throws -> Int {
        if end == start + 20, end <= media,
           try (0..<4).allSatisfy({ try word(start+4*$0) == 0 }), try word(start+16) == 65535 {
            return 0
        }
        guard end <= media, start+20 <= end else { throw invalid }
        if try word(start) == 33 {
            _ = try dictation(start: start, end: end, media: media, tracks: tracks)
            return try word(start+4)
        }
        guard end <= media, start + 72 <= end else { throw invalid }
        let kind = try word(start)
        guard kind == 30 || kind == 35 else { throw invalid }
        let count = try word(start+4), opening = try word(start+16), ending = try word(start+20)
        if count == 0 {
            guard kind == 30, end == start+72, opening == 65535, ending == 65535 else { throw invalid }
            return 0
        }
        guard count <= (end-start-72)/96, try validMedia(opening, table: media, count: tracks),
              try validMedia(ending, table: media, count: tracks) else { throw invalid }
        if kind == 35 {
            guard start + 84 <= end, try word(start + 12) == 0,
                  try word(start + 8) == count, try word(start + 56) == 255,
                  try word(start + 60) == 3, try word(start + 80) == 0,
                  try (64...72).filter({ $0 % 4 == 0 }).allSatisfy({
                      try validMedia(word(start + $0), table: media, count: tracks)
                  }) else { throw invalid }
        }
        let (_, breaks) = try questionPositions(start: start, end: end, count: count, kind: kind)
        for i in 0..<count {
            let start = breaks[i], limit = breaks[i+1]
            guard limit <= end, start+92 <= limit, (limit-start)%4 == 0,
                  try validMedia(word(start+4), table: media, count: tracks) else { throw invalid }
            _ = try questionLists(at: start, end: limit, kind: kind)
        }
        return count
    }

    func registration() throws -> [ClosedRange<Int>] {
        let table = try pointer(0), begin = try pointer(0x194), end = try pointer(0x198)
        guard begin <= end, table >= 0x200, table <= data.count else { throw invalid }
        if table == 0x200 { return [begin...end] }
        let n = Int(try data.u16(0x200))
        guard n > 0, n <= (table-0x202)/8 else { throw invalid }
        let ranges = try (0..<n).map { index -> ClosedRange<Int> in
            let a = try word(0x202+index*8), b = try word(0x206+index*8)
            guard a <= b else { throw invalid }
            return a...b
        }
        guard ranges.first == begin...end else { throw invalid }
        let sorted = ranges.sorted { $0.lowerBound < $1.lowerBound }
        guard zip(sorted, sorted.dropFirst()).allSatisfy({ $0.upperBound < $1.lowerBound }) else { throw invalid }
        return ranges
    }

    func playbackRoutes(_ ranges: [ClosedRange<Int>], directory: Int, media: Int, tracks: Int) throws
        -> (tags: [Int: [Int: [Int]]], ordinary: [[BNLRoute]], cycling: [Set<UInt32>]) {
        let table = try pointer(0), mapEnd = try word(0x19c)
        let mapStart = mapEnd - 4*ranges.reduce(0) { $0 + $1.count }
        let listEnd = try directory - pointer(0x190), modes = try pointer(0x30)
        guard mapEnd <= listEnd, listEnd <= directory, (1...256).contains(modes) else { throw invalid }
        guard table >= 0x200, mapStart >= table + 4, mapEnd <= data.count else { throw invalid }
        let pointerCount = (mapStart - table) / 4 - 1
        let playlists = try (0..<pointerCount).map { index in
            (index: index, offset: try pointer(table + (index + 1) * 4))
        }.sorted { $0.offset < $1.offset }
        guard playlists.allSatisfy({ $0.offset >= mapEnd && $0.offset < listEnd }) else { throw invalid }
        let firstList = playlists.first?.offset ?? listEnd
        let sequence = try pointer(0x1b4)
        let declaredPointerCount: Int?
        if pointerCount > 0, sequence >= mapEnd, sequence <= firstList - 2,
           firstList <= listEnd, pointerCount <= (firstList - sequence - 2) / 2,
           try Int(data.u16(sequence)) == pointerCount {
            let ids = try (0..<pointerCount).map { Int(try data.u16(sequence + 2 + 2*$0)) }
            declaredPointerCount = ids.elementsEqual(1...pointerCount) ? pointerCount : nil
        } else {
            declaredPointerCount = nil
        }
        let indices = try BNLBook.registrationIndices(in: data, routeTable: table,
                                                     mappingStart: mapStart, mappingEnd: mapEnd,
                                                     verifiedPointerCount: declaredPointerCount)
        var oids = [Int?](repeating: nil, count: pointerCount)
        var slot = 0
        for range in ranges {
            for oid in range {
                if let index = indices[slot] { oids[Int(index)] = oid }
                slot += 1
            }
        }
        var tags: [Int:[Int:[Int]]] = [:]
        var ordinary = [[BNLRoute]](repeating: [], count: modes)
        var cycling = [Set<UInt32>](repeating: [], count: modes)
        for (i, playlist) in playlists.enumerated() {
            let offset = playlist.offset
            var p = offset
            let end = i + 1 < playlists.count ? playlists[i + 1].offset : listEnd
            guard p < end, modes <= (end-p)/2 else { throw invalid }
            for mode in 0..<modes {
                guard p+2 <= end else { throw invalid }
                let tag = Int(try data.u16(p)), tagged = tag >> 12 == 13
                p += 2
                let isCycle = tag & 0xffe0 == 0xf820
                let cycleCount = tag & 0x1f
                let n: Int
                switch tag {
                case 0xfc22, 0xfc23:
                    n = tag & 0x1f
                case 0xf201, 0xf202, 0xf501:
                    n = 1
                default:
                    n = tagged ? 1 : isCycle ? (cycleCount == 0 ? 32 : cycleCount) : tag
                }
                guard n <= (end-p)/2 else { throw invalid }
                if tagged, let oid = oids[playlist.index] {
                    tags[max(0, (tag & 0xfff)-1), default: [:]][oid, default: []].append(mode)
                }
                var clips: [Int] = []
                for _ in 0..<n {
                    let id = Int(try data.u16(p))
                    guard try validMedia(id, table: media, count: tracks) else { throw invalid }
                    if !tagged { clips.append(id) }
                    p += 2
                }
                if let oid = oids[playlist.index] {
                    let code = UInt32(oid)
                    if isCycle { cycling[mode].insert(code) }
                    ordinary[mode].append(.init(code: code, index: UInt32(playlist.index), playlistOffset: offset, mediaIDs: clips))
                }
            }
            guard p == end else { throw invalid }
        }
        return (tags, ordinary.map { $0.sorted { $0.code < $1.code } }, cycling)
    }
}
