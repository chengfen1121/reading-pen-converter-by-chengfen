import AppKit
import UniformTypeIdentifiers
import PenCore

extension Workspace {
    func chooseFirmware() {
        let panel = NSOpenPanel()
        panel.message = "选择要提取系统音频的固件文件"
        if panel.runModal() == .OK, let url = panel.url { extractFirmware(url) }
    }

    private func completed(destination: URL, title: String, summary: String, note: String = "") {
        NSWorkspace.shared.activateFileViewerSelecting([destination])
        message = [title, summary, note].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func exportReport(_ source: URL) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = source.lastPathComponent + ".json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        progressText = "正在保存检查报告…"
        writing = true
        Task {
            defer { writing = false }
            do {
                try await Task.detached {
                    try Inspector.saveReport(Inspector.inspect(source), to: url)
                }.value
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { message = error.localizedDescription }
        }
    }

    func extractFirmware(_ source: URL) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = source.deletingPathExtension().lastPathComponent + "-audio"
        panel.message = "选择一个尚不存在的目录名称，导出固件中的系统音频"
        if panel.runModal() == .OK, let destination = panel.url {
            progressText = "正在导出系统音频…"
            writing = true
            Task {
                do {
                    let count = try await Task.detached { try FirmwareAudio.extract(source, to: destination).clips.count }.value
                    completed(destination: destination, title: "系统音频已导出", summary: "已保存 \(count) 段 MP3。")
                } catch { message = error.localizedDescription }
                writing = false
            }
        }
    }
    func extractBNF(_ source: URL) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = source.deletingPathExtension().lastPathComponent + "-音频"
        panel.message = "选择新目录，保存 MP3 和点读码对应表"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        progressText = "正在解码并核验书籍音频…"
        writing = true
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try BNFBook(data: Data(contentsOf: source, options: .mappedIfSafe))
                        .extract(sourceFilename: source.lastPathComponent, to: destination)
                }.value
                let count = result.media.filter { $0.mp3Frames != nil }.count
                completed(destination: destination, title: "BNF 音频已导出",
                          summary: "已保存 \(count) 段 MP3 和完整点读命令表。",
                          note: result.media.count == count ? "导出音频已通过完整解码校验。" : "另有 \(result.media.count - count) 段媒体无法完整验证，已按原始数据保存。")
            } catch { message = error.localizedDescription }
            writing = false
        }
    }
    func extractBNL(_ source: URL) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = source.deletingPathExtension().lastPathComponent + "-decoded"
        panel.message = "导出书籍音频和点读码映射到新目录"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        progressText = "正在导出书籍音频…"
        writing = true
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    let context = BNLContext.v103
                    return try BNLBook(data: Data(contentsOf: source, options: .mappedIfSafe), context: context)
                        .extract(sourceFilename: source.lastPathComponent, to: destination)
                }.value
                let mp3 = result.media.filter { $0.mp3Frames != nil }.count
                completed(destination: destination, title: "书籍音频已导出", summary: "已保存 \(mp3) 段 MP3 和点读码对应表。", note: "另有 \(result.media.count - mp3) 段未识别媒体按原样保留。替换音频时，请保留导出目录内的同名文件与 manifest.json。")
            } catch { message = error.localizedDescription }
            writing = false
        }
    }
    func rebuildBNL(_ source: URL) {
        let input = NSOpenPanel()
        input.canChooseDirectories = true
        input.canChooseFiles = false
        input.message = "选择从这份 BNL 导出的音频目录。可替换同名 MP3，保留 manifest.json 与点读映射。"
        guard input.runModal() == .OK, let directory = input.url else { return }
        let output = NSSavePanel()
        output.nameFieldStringValue = source.deletingPathExtension().lastPathComponent + "-rebuilt.bnl"
        output.message = "保存重建 BNL 到新文件，当前保留原包的点读映射"
        guard output.runModal() == .OK, let destination = output.url else { return }
        progressText = "正在重建并核对音频…"
        writing = true
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    let context = BNLContext.v103
                    return try BNLBook(data: Data(contentsOf: source, options: .mappedIfSafe), context: context)
                        .rebuild(decodedDirectory: directory, to: destination)
                }.value
                completed(destination: destination, title: "新的毛毛虫点读包已保存", summary: "替换了 \(result.changedMediaIDs.count) 段音频，点读码对应关系保持一致。", note: "文件回读核对通过，尚未实机验证。")
            } catch { message = error.localizedDescription }
            writing = false
        }
    }
}
