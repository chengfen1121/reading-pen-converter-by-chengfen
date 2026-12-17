import Foundation

/// Optional fallback for single-slot PIYO points. Never change a shared source clip.
enum MP3ChannelConversion {
    static func join(_ clips: [Data], oid: UInt32, enabled: Bool) throws -> (audio: Data, count: Int) {
        let formats = try clips.map(MP3Decoder.validate)
        guard Set(formats.map(\.sampleRate)).count == 1 else {
            throw PenError.invalid("点读码 \(oid) 的 MP3 采样率不同，请先统一采样率。")
        }
        let unsafeJoin = PenError.invalid("点读码 \(oid) 的音频无法安全拼接，未写出。")
        guard Set(formats.map(\.channels)) == [1, 2] else { throw unsafeJoin }
        #if os(macOS)
        guard enabled else {
            throw PenError.invalid("点读码 \(oid) 混用了单声道和双声道 MP3。请先统一声道，或在转换选项中启用「用本机 FFmpeg 统一声道」。")
        }
        guard let executable = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
            .first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw PenError.invalid("未找到本机 FFmpeg，无法为点读码 \(oid) 统一声道。请先安装 FFmpeg 或自行统一声道。")
        }
        var result = clips
        var count = 0
        for index in formats.indices where formats[index].channels == 1 {
            result[index] = try stereo(clips[index], original: formats[index], executable: executable, oid: oid)
            count += 1
        }
        guard let audio = MP3Structure.join(result) else { throw unsafeJoin }
        return (audio, count)
        #else
        throw PenError.invalid("点读码 \(oid) 混用了单声道和双声道 MP3，请先统一声道再拼接。")
        #endif
    }

    #if os(macOS)
    private static func stereo(_ data: Data, original: MP3Decoder.Validation, executable: String, oid: UInt32) throws -> Data {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let source = folder.appendingPathComponent("mono.mp3")
        let output = folder.appendingPathComponent("stereo.mp3")
        let failed = PenError.invalid("点读码 \(oid) 的单声道 MP3 转换或时长验证失败，未写出。")
        guard let bounds = MP3Structure.bounds(data) else { throw failed }
        try data[bounds.audioStart..<bounds.frameEnd].write(to: source)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-nostdin", "-v", "error", "-xerror", "-protocol_whitelist", "file",
                             "-f", "mp3", "-i", source.path, "-map", "0:a:0", "-map_metadata", "-1",
                             "-af", "pan=stereo|c0=c0|c1=c0", "-c:a", "libmp3lame", "-b:a", "128k",
                             "-write_xing", "0", "-id3v2_version", "0", "-f", "mp3", output.path]
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        let timeout = max(60, Double(original.sampleFrames) / original.sampleRate)
        guard finished.wait(timeout: .now() + timeout) == .success else {
            if process.isRunning { process.terminate() }
            throw PenError.invalid("点读码 \(oid) 的 FFmpeg 声道转换超时，未写出。")
        }
        // Allow up to two MP3 frames for encoder delay and end padding.
        guard process.terminationStatus == 0, let audio = try? Data(contentsOf: output),
              let decoded = try? MP3Decoder.validate(audio), decoded.channels == 2,
              decoded.sampleRate == original.sampleRate,
              abs(Double(decoded.sampleFrames) - Double(original.sampleFrames)) <= 2304 else { throw failed }
        return audio
    }
    #endif
}
