import Foundation

/// Plain NOB V3 for ordinary audio, timed playback and native quizzes.
enum NOBV3 {
    enum Playback { case playlist, cycle }

    struct Route {
        let code: UInt32
        let mediaIDs: [Int]
        var playback: Playback = .playlist
    }

    struct Hint {
        let code: UInt32
        let media: Int
    }

    struct Feedback {
        let media: Int
        var continuation: Int? = nil
    }

    enum AnswerRule: UInt8 {
        case byOID = 1
        case ordered = 2
        case byHitCount = 3
    }

    struct Progress {
        let rule: AnswerRule
        let hits: [Int]
        let duplicate: Int
        let reminder: Int?
    }

    struct Question {
        let selector: UInt32?
        let prompt: Int
        let success: Int
        let failure: Int?
        let error: Int
        let attempts: UInt8
        let correct: [UInt32]
        let hints: [Hint]
        var praiseAlternatives: [Int] = []
        var correctFeedback: [Int] = []
        var timedFeedback = false
        var progress: Progress? = nil
        var retries: [Int]? = nil
        var feedback: [Feedback] = []
        var repeatMedia: Int? = nil
        var failureLead: Int? = nil
    }

    struct Game {
        let entry: UInt32
        let manual: Bool
        let perRound: UInt8
        let opening: Int
        let ending: Int
        let selectAgain: Int
        let questions: [Question]
        var automaticPromptMode: UInt8 = 2
        var timeout: UInt8 = 30
        var playOpening = true
        var groups: [Game] = []
    }

    private enum Clip: Hashable {
        case track(Int)
        case sequence(Int, Int)
    }

    private struct IndexEntry {
        let code: UInt32
        let kind: UInt16
        let headerSize: UInt16
        let position: Int
    }

    private static let prefixCRC = 0xc40
    private static let firstRoute = prefixCRC + 4
    private static let gameHeader = 184
    private static let questionHeader = 200
    private static let fileLimit = 0xf7ffffff
    static let silentTrack = -1
    static let supportedSilenceSeconds = 1...60
    // Three MP3 frames supply the required per-answer audio field.
    private static let silence = Data(base64Encoded: """
        //tQxAADwAABpAAAACAAADSAAAAETEFNRTQuMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
        VVVVVVVVVVVVVVVVVVVVVUxBTUU0LjBVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
        VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
        VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVf/7UsRdg8AAAaQAAAAgAAA0gAAA
        BFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
        VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
        VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
        VVVVVVVVVVVVVVVVVVVVVVVV//tSxKGDwAABpAAAACAAADSAAAAEVVVVVVVVVVVVVVVVVVVVVVVV
        VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
        VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
        VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVU=
        """, options: .ignoreUnknownCharacters)!

    static func pauseTrack(seconds: Int) -> Int { silentTrack - seconds }

    private static func timedSilence(seconds: Int) -> Data {
        // Each of the three MPEG-1 Layer III silence frames carries 1,152 samples at 44.1 kHz.
        let blocks = (seconds * 44_100 + 1_728) / 3_456
        var clip = Data(capacity: blocks * silence.count)
        for _ in 0..<blocks { clip.append(silence) }
        return clip
    }

    static func build(cover: UInt32, routes: [Route], games: [Game], answersWithoutAudio: Set<UInt32>, date: String,
                      loadAudio: (Int) throws -> Data) throws -> Data {
        let entries = Set(games.map(\.entry))
        // The player looks up every tap in the global index before dispatching it to the quiz.
        let silentRoutes = answersWithoutAudio.map { Route(code: $0, mediaIDs: [silentTrack]) }
        let ordinary = (routes.filter { !entries.contains($0.code) } + silentRoutes).sorted { $0.code < $1.code }
        guard cover > 0, ordinary.contains(where: { $0.code == cover && $0.playback == .playlist }),
              ordinary.allSatisfy({ $0.code > 0 && !$0.mediaIDs.isEmpty }),
              date.utf8.count == 8, date.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw PenError.invalid("NOB 缺少有效的开书点读码、音频路线或日期。")
        }
        var audio = Data()
        var references: [Clip: Data] = [:]
        func audioReference(_ source: Clip) throws -> Data {
            if let previous = references[source] { return previous }
            var clip: Data
            switch source {
            case .track(let id):
                if id == silentTrack {
                    clip = silence
                } else if id >= 0 {
                    clip = try loadAudio(id)
                } else if Self.supportedSilenceSeconds.contains(silentTrack - id) {
                    clip = timedSilence(seconds: silentTrack - id)
                } else {
                    throw PenError.invalid("NOB 的静音时长超出支持范围。")
                }
            case .sequence(let first, let second):
                guard let joined = MP3Structure.join(try loadAudio(first), try loadAudio(second)) else {
                    throw PenError.invalid("游戏反馈录音 \(first) 和 \(second) 无法保留原 MPEG 帧拼接。")
                }
                clip = joined
            }
            guard !clip.isEmpty, clip.count <= fileLimit - audio.count else {
                throw PenError.invalid("NOB 音频为空或超过最大文件大小。")
            }
            var reference = Data()
            append(UInt32(audio.count), to: &reference)
            append(UInt32(clip.count), to: &reference)
            audio.append(clip)
            references[source] = reference
            return reference
        }

        var output = Data(repeating: 0, count: firstRoute)
        var index: [IndexEntry] = []
        for route in ordinary {
            let position = output.count
            guard position <= fileLimit - 20 - route.mediaIDs.count*8 else {
                throw PenError.invalid("NOB 普通点读目录过大。")
            }
            index.append(.init(code: route.code, kind: route.code == cover ? 7 : 1, headerSize: 12, position: position))
            append(12 as UInt32, to: &output)
            append((route.playback == .cycle ? 0x102 : 0x101) as UInt32, to: &output)
            append(0 as UInt32, to: &output)
            append(UInt32(position+20), to: &output)
            append(UInt32(route.mediaIDs.count), to: &output)
            for media in route.mediaIDs { output.append(try audioReference(.track(media))) }
        }
        for game in games.sorted(by: { $0.entry < $1.entry }) {
            let position = output.count
            if game.groups.isEmpty {
                index.append(.init(code: game.entry, kind: 4, headerSize: UInt16(gameHeader), position: position))
                output.append(try encode(game, at: position, audioReference: audioReference))
            } else {
                let headerSize = 44
                index.append(.init(code: game.entry, kind: 20, headerSize: UInt16(headerSize), position: position))
                var header = Data(repeating: 0, count: headerSize)
                NODOpenBook.put(&header, 0, UInt32(headerSize))
                NODOpenBook.put(&header, 8, UInt32(game.groups.count))
                var body = Data()
                let bodyStart = position + headerSize + 4 * game.groups.count
                for group in game.groups {
                    guard bodyStart + body.count <= fileLimit else { throw PenError.invalid("NOB 游戏表过大。") }
                    let groupStart = bodyStart + body.count
                    append(UInt32(groupStart), to: &header)
                    body.append(try encode(group, at: groupStart, audioReference: audioReference))
                }
                output.append(header)
                output.append(body)
            }
        }
        guard Set(index.map(\.code)).count == index.count else { throw PenError.invalid("NOB 点读码重复。") }
        let indexOffset = (output.count + 0x1ff) & ~0x1ff
        let indexLength = 12 * index.count
        let audioOffset = indexOffset + indexLength + 16 + 0x1000
        let size = audioOffset + audio.count + 128
        guard size <= fileLimit else { throw PenError.invalid("NOB 超过最大文件大小。") }
        output.append(Data(repeating: 0, count: indexOffset - output.count))
        for entry in index.sorted(by: { $0.code < $1.code }) {
            append(entry.code, to: &output)
            append(entry.kind, to: &output)
            append(entry.headerSize, to: &output)
            append(UInt32(entry.position), to: &output)
        }
        output.append(contentsOf: "COMMON_AUDIO".utf8)
        output.append(Data(repeating: 0, count: 4 + 0x1000))
        output.append(audio)

        output.replaceSubrange(0..<3, with: "NOB".utf8)
        output.replaceSubrange(8..<10, with: "V3".utf8)
        output.replaceSubrange(0x14..<0x1c, with: "20250617".utf8)
        output.replaceSubrange(0x24..<0x2c, with: date.utf8)
        output[0x40] = 1
        output[0x43] = 1
        for (field, value) in [(0x10, 0xb0), (0x3c, Int(cover)), (0x44, audioOffset),
                               (0x4c, indexOffset), (0x50, indexLength), (0x6c, size)] {
            NODOpenBook.put(&output, field, UInt32(value))
        }
        // The writer's verification marker participates in the CRC and is cleared before delivery.
        var checksumHeader = Data(output.prefix(prefixCRC))
        checksumHeader.replaceSubrange(0x300..<0x340, with: NODOpenBook.verification)
        NODOpenBook.put(&output, prefixCRC, NODOpenBook.crc(checksumHeader))
        output.append(NODOpenBook.digest(output.dropFirst(firstRoute)))
        return output
    }

    private static func encode(_ game: Game, at start: Int, audioReference: (Clip) throws -> Data) throws -> Data {
        var header = Data(repeating: 0, count: gameHeader)
        let variableStart = start + gameHeader
        var variable = Data()
        var questions = Data()
        NODOpenBook.put(&header, 0, UInt32(gameHeader))
        header[4] = 1 // Type 1 quiz.
        header[6] = game.manual ? 2 : 1
        guard let count = UInt8(exactly: game.questions.count), let first = game.questions.first,
              (1...count).contains(game.perRound) else {
            throw PenError.invalid("游戏 \(game.entry) 的题目数量无效。")
        }
        header[7] = count
        header[8] = game.manual ? 0 : game.automaticPromptMode
        header[9] = game.perRound
        header[11] = game.timeout
        header[12] = 2 // Number of timeouts before exit.
        NODOpenBook.put(&header, 0x10, UInt32(questionHeader))
        func references(_ media: [Clip]) throws -> Data {
            var result = Data()
            for clip in media { result.append(try audioReference(clip)) }
            return result
        }

        func playlist(_ media: [Clip]) throws -> Data {
            var list = Data()
            append(UInt32(media.count), to: &list)
            list.append(try references(media))
            return list
        }
        for item in game.questions {
            var question = Data(repeating: 0, count: questionHeader)
            NODOpenBook.put(&question, 0, UInt32(questionHeader))
            NODOpenBook.put(&question, 4, item.selector ?? 0)
            let rule = item.progress?.rule ?? (item.repeatMedia == nil ? .byOID : .byHitCount)
            guard item.feedback.isEmpty || item.feedback.count == item.correct.count,
                  item.repeatMedia == nil || (2...Int(UInt8.max)).contains(item.correct.count) else {
                throw PenError.invalid("游戏题目的答案与反馈数量不一致。")
            }
            var hits = Array(repeating: Clip.track(silentTrack), count: item.correct.count)
            question[9] = item.repeatMedia == nil ? 1 : UInt8(item.correct.count)
            if let progress = item.progress {
                guard progress.hits.count == item.correct.count, progress.hits.count >= 2,
                      Set(item.correct).count == item.correct.count,
                      let required = UInt8(exactly: progress.hits.count) else {
                    throw PenError.invalid("多步题必须为每个答题步骤提供音频。")
                }
                question[9] = required
                hits = progress.hits.enumerated().map { index, track in
                    if let hint = progress.reminder, rule != .byOID, index + 1 < progress.hits.count {
                        return .sequence(track, hint)
                    }
                    return .track(track)
                }
                try place(try audioReference(.track(progress.duplicate)), count: 1, at: 0x78,
                          in: &question, body: &variable, base: variableStart)
            }
            if !item.feedback.isEmpty {
                hits = item.feedback.map { answer in
                    answer.continuation.map { .sequence(answer.media, $0) } ?? .track(answer.media)
                }
            }
            question[10] = item.attempts
            question[11] = 1 // Built-in praise strategy.
            question[13] = rule.rawValue
            if item.timedFeedback { question[14] = 1 }
            let wrong = item.retries ?? [item.error]
            let failure: Clip
            if let lead = item.failureLead {
                failure = item.failure.map { .sequence(lead, $0) } ?? .track(lead)
            } else {
                failure = .track(item.failure ?? silentTrack)
            }
            let praise = item.praiseAlternatives.isEmpty ? [item.success] : item.praiseAlternatives
            let feedback: [(Int, [Clip])] = [
                (0x18, [.track(item.prompt)]), (0x28, praise.map(Clip.track)), (0x30, [failure]), (0x40, [.track(item.error)])
            ]
            for (offset, clips) in feedback {
                try place(try references(clips), count: clips.count, at: offset,
                          in: &question, body: &variable, base: variableStart)
            }
            var correct = Data()
            for (code, clip) in zip(item.correct, hits) {
                append(code, to: &correct)
                let reply = item.correctFeedback.isEmpty ? [clip] : item.correctFeedback.map(Clip.track)
                correct.append(try playlist(reply))
            }
            try place(correct, count: item.correct.count, at: 0x80, in: &question, body: &variable, base: variableStart)
            var hints = Data()
            for hint in item.hints {
                append(hint.code, to: &hints)
                hints.append(try playlist([.track(hint.media)]))
            }
            try place(hints, count: item.hints.count, at: 0x88, in: &question, body: &variable, base: variableStart)
            let reminder = try playlist(wrong.map(Clip.track))
            let reminders = item.correct.reduce(into: Data()) { data, _ in data.append(reminder) }
            try place(reminders, count: item.correct.count, at: 0x90, in: &question, body: &variable, base: variableStart)
            if let repeated = item.repeatMedia {
                try place(try audioReference(.track(repeated)), count: 1, at: 0x78,
                          in: &question, body: &variable, base: variableStart)
                // After the repeat prompt the SDK checks this list before adding a wrong attempt.
                var ignored = Data()
                for code in item.correct { append(code, to: &ignored) }
                try place(ignored, count: item.correct.count, at: 0x98, in: &question, body: &variable, base: variableStart)
                try place(try audioReference(.track(silentTrack)), count: 1, at: 0xa0,
                          in: &question, body: &variable, base: variableStart)
            }
            questions.append(question)
        }
        let questionStart = variableStart + variable.count
        let gameAudioStart = questionStart + questions.count
        guard gameAudioStart <= fileLimit else { throw PenError.invalid("NOB 游戏表过大。") }
        NODOpenBook.put(&header, 0x14, UInt32(questionStart))
        var gameAudio = Data()
        var sounds = [game.opening, game.ending, first.error, game.ending, game.ending, game.ending]
        if game.manual { sounds.append(game.selectAgain) }
        for (index, media) in sounds.enumerated() {
            if index == 0 && !game.playOpening { continue }
            try place(try audioReference(.track(media)), count: 1, at: 0x18 + 8*index,
                      in: &header, body: &gameAudio, base: gameAudioStart)
        }
        header.append(variable)
        header.append(questions)
        header.append(gameAudio)
        return header
    }

    private static func place(_ data: Data, count: Int, at offset: Int,
                              in header: inout Data, body: inout Data, base: Int) throws {
        guard count > 0 else { return }
        guard base + body.count <= fileLimit - data.count else { throw PenError.invalid("NOB 游戏列表过大。") }
        NODOpenBook.put(&header, offset, UInt32(base + body.count))
        NODOpenBook.put(&header, offset + 4, UInt32(count))
        body.append(data)
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var bytes = value.littleEndian
        withUnsafeBytes(of: &bytes) { data.append(contentsOf: $0) }
    }
}
