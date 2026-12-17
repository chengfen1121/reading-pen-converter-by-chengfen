import Foundation

/// The desktop and command-line front ends share the same read-only preview
/// and explicit conversion step. A preview never chooses an output location.
public enum ConversionSession {
    public struct Input: Codable, Sendable {
        public let path: String
        public let identification: PackageIdentification?
        public let error: String?
    }

    public struct Event: Codable, Sendable {
        public let kind: String
        public let message: String
        public let index: Int
        public let total: Int
        public let source: String?
        public let outputs: [String]
        public let succeeded: Int
        public let failed: Int
        public let logPath: String?
        public let isolated: Bool
    }

    /// Inspect explicitly selected files even when their extension is unusual.
    /// Folder discovery considers only supported package extensions.
    public static func identify(_ urls: [URL], expandFolders: Bool = true) -> [Input] {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey]
        let extensions = Set(ReadingPackage.Format.allCases.map(\.fileExtension))
        var files = Set<URL>()
        var failures: [URL: String] = [:]
        for url in urls.map(\.standardizedFileURL) {
            do {
                let values = try url.resourceValues(forKeys: keys)
                guard values.isSymbolicLink != true else {
                    if !expandFolders { failures[url] = "源文件已变为符号链接，请重新添加。" }
                    continue
                }
                if values.isRegularFile == true {
                    files.insert(url)
                    continue
                }
                guard expandFolders else {
                    failures[url] = "源文件已变化，请重新添加。"
                    continue
                }
                guard values.isDirectory == true,
                      let directory = manager.enumerator(at: url, includingPropertiesForKeys: Array(keys),
                        options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { path, error in
                            failures[path.standardizedFileURL] = error.localizedDescription
                            return true
                        }) else {
                    failures[url] = "无法读取文件或文件夹。"
                    continue
                }
                for case let child as URL in directory {
                    guard extensions.contains(child.pathExtension.lowercased()) else { continue }
                    do {
                        let info = try child.resourceValues(forKeys: keys)
                        if info.isRegularFile == true, info.isSymbolicLink != true {
                            files.insert(child.standardizedFileURL)
                        }
                    } catch {
                        failures[child.standardizedFileURL] = error.localizedDescription
                    }
                }
            } catch {
                failures[url] = error.localizedDescription
            }
        }
        return files.union(failures.keys).sorted { $0.path < $1.path }.map { file in
            if let reason = failures[file] {
                return Input(path: file.path, identification: nil, error: reason)
            }
            do {
                return Input(path: file.path, identification: try PackageIdentification.inspect(file), error: nil)
            } catch {
                return Input(path: file.path, identification: nil, error: error.localizedDescription)
            }
        }
    }

    /// Only this explicit action can create a log or a package. The caller
    /// supplies the previewed list so files created during a run cannot join it.
    @discardableResult
    public static func run(_ inputs: [Input], target: String, directory: URL,
                           options: ReadingPackageConversion.Options,
                           onEvent: @escaping @Sendable (Event) -> Void) throws -> Event {
        guard !inputs.isEmpty else { throw PenError.invalid("请先添加要转换的点读包。") }
        let format = ReadingPackage.Format(rawValue: target)
        guard format != nil || target == "a8s-game" else { throw PenError.invalid("请选择有效的目标格式。") }
        var isFolder: ObjCBool = false
        guard directory.isFileURL, FileManager.default.fileExists(atPath: directory.path, isDirectory: &isFolder),
              isFolder.boolValue else { throw PenError.invalid("请先选择有效的存放目录。") }
        let started = Date()
        let log = try Journal(directory: directory, total: inputs.count, onEvent: onEvent)
        log.emit("start", "开始转换 \(inputs.count) 个点读包 · 目标 \(target) · 存放目录 \(directory.path)")
        var successes = 0
        var failures = 0
        var saved: [String] = []
        var isolatedCount = 0
        for input in inputs {
            let source = URL(fileURLWithPath: input.path)
            let progress: @Sendable (String) -> Void = { [successes, failures] text in
                log.emit("progress", text, source: input.path, succeeded: successes, failed: failures)
                options.progress?(text)
            }
            do {
                guard let info = input.identification, input.error == nil else {
                    throw PenError.invalid(input.error ?? "未能识别点读包。")
                }
                let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else {
                    throw PenError.invalid("源文件已变化，请重新添加。")
                }
                progress("正在处理 \(input.path) · \(info.device) · \(info.version)")
                var settings = options
                settings.sourceFormat = options.sourceFormat ?? info.format
                settings.progress = progress
                let result: (paths: [String], detail: String)
                if let format {
                    let (url, report) = try ReadingPackageConversion.convert(
                        source, as: format, options: settings, directory: directory, onConflict: separateDestination
                    ) { resolved, cover, bookID in
                        try destination(for: source, format: resolved, directory: directory, cover: cover, bookID: bookID)
                    }
                    result = ([url.path], "\(report.pointCount) 个点位、\(report.trackCount) 段音频")
                } else {
                    guard info.format == .bnl || info.format == .penpkg else {
                        throw PenError.invalid("A8S 游戏转换需要毛毛虫 BNL 或包含相应内容的中间包。")
                    }
                    let outputs = try A8SGameConversion.convertAll(source, in: directory, sourceFormat: settings.sourceFormat,
                                                                  progress: progress)
                    let details = outputs.map { output in
                        let report = output.report
                        for warning in report.warnings { progress(warning) }
                        let variant = report.variant.map { "\($0) · " } ?? ""
                        let count = report.mappedRouteCount.map { " · \($0) 个映射点位" } ?? ""
                        let audio = report.sourceAudioCount.map { " · 引用 \($0) 段原音频" } ?? ""
                        return "\(variant)开书码 \(report.cover)\(count)\(audio)"
                    }
                    result = (outputs.map { $0.url.path },
                              "A8S 共 \(outputs.count) 个输出包 · \(details.joined(separator: "、"))")
                }
                successes += 1
                saved += result.paths
                let isolated = format != nil && result.paths.contains {
                    URL(fileURLWithPath: $0).deletingLastPathComponent().standardizedFileURL.path
                        != directory.standardizedFileURL.path
                }
                if isolated { isolatedCount += 1 }
                log.emit("success", "\(source.lastPathComponent) 转换成功 · \(result.detail) · \(result.paths.joined(separator: "、"))",
                         source: input.path, outputs: result.paths, succeeded: successes, failed: failures, isolated: isolated)
            } catch {
                failures += 1
                log.emit("failure", "\(input.path) 转换失败 · \(error.localizedDescription)",
                         source: input.path, succeeded: successes, failed: failures)
            }
        }
        let elapsed = String(format: "%.1f", Date().timeIntervalSince(started))
        let warning = isolatedCount == 0 ? "" : " · \(isolatedCount) 个包已单独保存，请分开安装"
        return log.emit("summary", "转换完成 · 成功 \(successes) 个 · 失败 \(failures) 个 · 输出 \(saved.count) 个包 · 用时 \(elapsed) 秒\(warning)",
                        outputs: saved, succeeded: successes, failed: failures, isolated: isolatedCount > 0)
    }

    private static func separateDestination(_ file: URL) throws -> URL {
        let manager = FileManager.default
        let stem = file.deletingPathExtension().lastPathComponent + "（单独安装）"
        // Create a new directory for this output only. Never reuse or follow
        // any existing directory or link, including on a repeated run.
        var number = 1
        while true {
            let name = number == 1 ? stem : "\(stem) (\(number))"
            let folder = file.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
            do {
                try manager.createDirectory(at: folder, withIntermediateDirectories: false)
                return folder.appendingPathComponent(file.lastPathComponent)
            } catch CocoaError.fileWriteFileExists {
                number += 1
            }
        }
    }

    private static func destination(for source: URL, format: ReadingPackage.Format, directory: URL,
                                    cover: UInt32?, bookID: UInt32?) throws -> URL {
        func available(_ url: URL) -> Bool {
            let manager = FileManager.default
            return !manager.fileExists(atPath: url.path)
                && !manager.fileExists(atPath: url.appendingPathExtension("conversion.json").path)
        }
        if format == .nob {
            guard let code = cover else {
                throw PenError.invalid("源包没有已知开书码，请在转换选项中填写封面点读码。")
            }
            let file = directory.appendingPathComponent("\(code).nob")
            guard available(file) else {
                throw PenError.invalid("\(code).nob 或其报告已存在。A8S 需要使用开书码作文件名，请更换存放目录。")
            }
            return file
        }
        var stem = source.deletingPathExtension().lastPathComponent
        let suffix: String
        if format == .babyBusG3, let bookID {
            // Keep the sample naming convention even on repeated exports.
            stem = stem.replacingOccurrences(of: #"(?:-G3)?_114_[0-9]+$"#, with: "", options: .regularExpression)
            suffix = "-G3_114_\(bookID)"
        } else {
            stem += "-转换"
            suffix = ""
        }
        var number = 1
        while true {
            let name = number == 1 ? stem : "\(stem) (\(number))"
            let file = directory.appendingPathComponent(name + suffix).appendingPathExtension(format.fileExtension)
            if available(file) { return file }
            number += 1
        }
    }

    private struct Journal: Sendable {
        let url: URL
        let file: FileHandle
        let total: Int
        let onEvent: @Sendable (Event) -> Void

        init(directory: URL, total: Int, onEvent: @escaping @Sendable (Event) -> Void) throws {
            let stamp = ReadingPackageConversion.date("yyyyMMdd-HHmmss")
            let name = "转换记录-\(stamp)-\(UUID().uuidString.prefix(8)).log"
            url = directory.appendingPathComponent(name)
            self.total = total
            self.onEvent = onEvent
            do {
                try Data().write(to: url, options: .withoutOverwriting)
                file = try FileHandle(forWritingTo: url)
            } catch {
                throw PenError.invalid("无法在所选目录创建转换日志。\(error.localizedDescription)")
            }
        }

        @discardableResult
        func emit(_ kind: String, _ text: String, source: String? = nil, outputs: [String] = [],
                  succeeded: Int = 0, failed: Int = 0, isolated: Bool = false) -> Event {
            let completed = succeeded + failed
            let index = kind == "progress" || kind == "start" ? completed + 1 : completed
            let position = source == nil ? "" : "[\(index)/\(total)] "
            let stamp = ReadingPackageConversion.date("HH:mm:ss")
            let line = text.components(separatedBy: .newlines).joined(separator: " ")
            var message = "[\(stamp)] \(position)\(line)"
            var logPath: String? = url.path
            do {
                try file.write(contentsOf: Data((message + "\n").utf8))
                if kind == "summary" { try file.close() }
            } catch {
                logPath = nil
                message += " · 日志写入失败，\(error.localizedDescription)"
            }
            let event = Event(kind: kind, message: message, index: index, total: total, source: source,
                              outputs: outputs, succeeded: succeeded, failed: failed, logPath: logPath, isolated: isolated)
            onEvent(event)
            return event
        }
    }
}
