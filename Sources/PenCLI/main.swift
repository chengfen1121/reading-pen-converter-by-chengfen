import Foundation
import PenCore
#if os(Windows)
import CRT
#endif

private func printJSON(_ value: some Encodable, escapingSlashes: Bool = false) throws {
    let data: Data
    if escapingSlashes {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        data = try encoder.encode(value)
    } else {
        data = try ReadingPackageConversion.encode(value)
    }
    print(String(decoding: data, as: UTF8.self))
}

private func portableOptions(_ arguments: ArraySlice<String>, forConversion: Bool = false) throws -> ReadingPackageConversion.Options {
    var options = ReadingPackageConversion.Options()
    var remaining = arguments
    var supplied = Set<String>()
    while let flag = remaining.popFirst() {
        guard supplied.insert(flag).inserted else { throw PenError.invalid("选项重复：\(flag)。") }
        if !forConversion, ["--template", "--cover", "--book-id", "--revision", "--allow-lossy", "--normalize-channels"].contains(flag) {
            throw PenError.invalid("选项 \(flag) 仅用于 convert-as。")
        }
        if flag == "--allow-lossy" {
            options.allowLossy = true
            continue
        }
        if flag == "--normalize-channels" {
            #if os(macOS)
            options.normalizeChannels = true
            continue
            #else
            throw PenError.invalid("当前仅 macOS 支持调用本机 FFmpeg 统一声道。")
            #endif
        }
        guard let value = remaining.popFirst(), !value.hasPrefix("--") else {
            throw PenError.invalid("选项 \(flag) 缺少参数。")
        }
        switch flag {
        case "--template": options.template = URL(fileURLWithPath: value)
        case "--source-template": options.sourceTemplate = URL(fileURLWithPath: value)
        case "--source-format":
            guard let format = ReadingPackage.Format(rawValue: value) else {
                throw PenError.invalid("未知源格式。请运行 penconvert formats。")
            }
            options.sourceFormat = format
        case "--oid-map":
            options.oidMap = try ReadingPackageConversion.readOIDMap(URL(fileURLWithPath: value))
        case "--cover", "--book-id", "--revision":
            guard value.utf8.allSatisfy({ (48...57).contains($0) }), let number = UInt32(value) else {
                throw PenError.invalid("选项 \(flag) 需要十进制无符号 32 位整数。")
            }
            if flag == "--cover" { options.coverOID = number }
            else if flag == "--book-id" { options.bookID = number }
            else { options.revision = number }
        default: throw PenError.invalid("未知选项：\(flag)。")
        }
    }
    return options
}

private func inputPaths(_ args: ArraySlice<String>) throws -> [URL] {
    let paths: [String]
    if args.elementsEqual(["--paths-stdin"]) {
        let data = try FileHandle.standardInput.readToEnd() ?? Data()
        paths = try JSONDecoder().decode([String].self, from: data)
    } else {
        paths = Array(args)
    }
    guard !paths.isEmpty, paths.allSatisfy({ !$0.isEmpty && !$0.utf8.contains(0) }) else {
        throw PenError.invalid("请选择有效的点读包或文件夹。")
    }
    return paths.map { URL(fileURLWithPath: $0) }
}

private func runSelection(_ args: [String]) throws {
    guard args.count >= 4, !args[2].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          let boundary = args[3...].firstIndex(where: { $0 == "--" || $0 == "--paths-stdin" }) else {
        throw PenError.invalid("请选择输出格式、存放目录和源点读包。")
    }
    let paths = try inputPaths(args[(args[boundary] == "--" ? boundary + 1 : boundary)...])
    let options = try portableOptions(args[3..<boundary], forConversion: true)
    // The Windows client sends an already previewed list. A source replaced
    // by a directory since preview must not add unseen files to the queue.
    let items = ConversionSession.identify(paths, expandFolders: args[boundary] == "--")
    try ConversionSession.run(items, target: args[1], directory: URL(fileURLWithPath: args[2], isDirectory: true),
                              options: options) { event in
        // A complete UTF-8 JSON record per event, including when stdout is a pipe.
        guard var line = try? JSONEncoder().encode(event) else { return }
        line.append(10)
        FileHandle.standardOutput.write(line)
    }
}

private struct PortableManifest: Decodable {
    struct Point: Decodable {
        let oid: UInt32
        let files: [String]
        let playback: ReadingPackage.Playback?
    }
    let title: String
    let bookID: UInt32?
    let revision: UInt32?
    let coverOIDs: [UInt32]?
    let points: [Point]

    func package(relativeTo folder: URL) throws -> ReadingPackage {
        var audio: [Data] = [], byPath: [URL: Int] = [:]
        let resolved = try points.map { point in
            let tracks = try point.files.map { path in
                let url = URL(fileURLWithPath: path, relativeTo: folder).standardizedFileURL
                if let known = byPath[url] { return known }
                let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
                let index = audio.count
                audio.append(bytes)
                byPath[url] = index
                return index
            }
            return ReadingPackage.Point(oid: point.oid, tracks: tracks, playback: point.playback ?? .ordered)
        }
        let package = ReadingPackage(title: title, bookID: bookID, revision: revision,
                                     coverOIDs: coverOIDs ?? [], points: resolved, audio: audio)
        try package.validate()
        return package
    }
}

func run() throws {
    var args = Array(CommandLine.arguments.dropFirst())
    if args == ["formats"] {
        print(ReadingPackage.Format.outputFormats.map(\.rawValue).joined(separator: "\n"))
        return
    }
    if args.first == "identify" {
        try printJSON(ConversionSession.identify(inputPaths(args.dropFirst())))
        return
    }
    if args.first == "convert-selected" {
        try runSelection(args)
        return
    }
    guard args.count >= 2 else {
        print("""
        用法：penconvert inspect <文件>
              penconvert scan <目录>
              penconvert audit-bnf <目录>
              penconvert extract-firmware <固件> <新目录>
              penconvert convert-bnf-to-bnl <BNF> <The-Journey原始BNL模板> <新BNL> --audio-only
              penconvert convert-bnl-to-bnf <BNL> <已验证v11单组BNF模板> <新BNF> --audio-only
              penconvert extract-bnf <BNF文件> <新目录>
              penconvert extract-bnl <BNL文件> <新目录>
              penconvert rebuild-bnl <模板BNL> <解码目录> <新BNL文件>
              penconvert convert-bnl-to-nod <BNL> <封面点读码十进制> <本地bookID十进制> <新NOD>
              penconvert convert-kind <BNF或BNL>
              penconvert convert-bnl-to-a8s <BNL> <输出文件夹>
              penconvert convert-folder <模板目录> <文件夹> [其他文件夹或点读包…]
              penconvert formats
              penconvert identify <源包或文件夹… | --paths-stdin>
              penconvert convert-selected <目标格式或a8s-game> <存放目录> [转换选项] -- <源包或文件夹…>
              penconvert convert-selected babybus-g3 <存放目录> -- <源包或文件夹…>  （宝宝巴士 G3，BNF v11，免模板）
              penconvert convert-as <源包> <目标格式> <输出> [--source-format 格式] [--template 文件] [--source-template 文件] [--cover 码] [--book-id 书号] [--revision 版本] [--oid-map JSON] [--allow-lossy] [--normalize-channels]
              penconvert make-package <自制书清单.json> <输出.penpkg>
              penconvert inspect-package <源包> [--source-format 格式] [--source-template GMV] [--oid-map JSON]
        inspect、scan、rebuild-bnl、convert-bnl-to-nod、convert-folder 输出 JSON；extract 输出结果摘要。不修改输入文件。
        """)
        exit(1)
    }
    // Retain the explicit firmware argument accepted by previous CLI versions.
    let legacyFirmwareIndex: Int?
    switch (args[0], args.count) {
    case ("convert-bnl-to-bnf", 6), ("convert-bnf-to-bnl", 6):
        legacyFirmwareIndex = 3
    case ("extract-bnl", 4), ("rebuild-bnl", 5), ("convert-bnl-to-nod", 6):
        legacyFirmwareIndex = 2
    default:
        legacyFirmwareIndex = nil
    }
    let context: BNLContext
    if let legacyFirmwareIndex {
        let firmware = URL(fileURLWithPath: args.remove(at: legacyFirmwareIndex))
        context = try BNLContext(firmware: Data(contentsOf: firmware, options: .mappedIfSafe))
    } else {
        context = .v103
    }
    let url = URL(fileURLWithPath: args[1])
    if args[0] == "convert-as", args.count >= 4 {
        guard let target = ReadingPackage.Format(rawValue: args[2]) else {
            throw PenError.invalid("未知目标格式。请运行 penconvert formats。")
        }
        let options = try portableOptions(args.dropFirst(4), forConversion: true)
        let receipt = try ReadingPackageConversion.convert(url, to: URL(fileURLWithPath: args[3]), as: target, options: options)
        try printJSON(receipt)
    } else if args[0] == "make-package", args.count == 3 {
        let output = URL(fileURLWithPath: args[2])
        guard output.pathExtension.lowercased() == "penpkg" else { throw PenError.invalid("输出文件扩展名应为 .penpkg。") }
        let manifest = try JSONDecoder().decode(PortableManifest.self, from: Data(contentsOf: url))
        let package = try manifest.package(relativeTo: url.deletingLastPathComponent())
        try ReadingPackageConversion.encode(package).write(to: output, options: .withoutOverwriting)
    } else if args[0] == "inspect-package" {
        struct PackageSummary: Encodable {
            let title: String
            let format: ReadingPackage.Format?
            let bookID: UInt32?
            let covers: [UInt32]
            let points: [ReadingPackage.Point]
            let trackCount: Int
            let limitations: [ReadingPackage.Limitation]
            let importNotes: [String]?
        }
        let options = try portableOptions(args.dropFirst(2))
        let original = try ReadingPackageConversion.read(url, sourceTemplate: options.sourceTemplate, as: options.sourceFormat)
        let book = try original.remapping(options.oidMap)
        let summary = PackageSummary(title: book.title, format: book.sourceFormat, bookID: book.bookID, covers: book.coverOIDs,
                                     points: book.points, trackCount: book.audio.count, limitations: book.limitations,
                                     importNotes: book.importNotes)
        try printJSON(summary)
    } else if args[0] == "inspect" {
        try printJSON(Inspector.inspect(url))
    } else if args[0] == "extract-firmware", args.count == 3 {
        let result = try FirmwareAudio.extract(url, to: URL(fileURLWithPath: args[2]))
        print("已导出 \(result.clips.count) 段 MP3。")
    } else if args[0] == "convert-bnl-to-bnf", args.count == 5, args[4] == "--audio-only" {
        let source = try BNLBook(data: Data(contentsOf: url, options: .mappedIfSafe), context: context)
        let template = try Data(contentsOf: URL(fileURLWithPath: args[2]), options: .mappedIfSafe)
        let result = try BNLToBNFConverter.convert(source, template: template, nonAudio: .omitWithReport)
        try ConversionFiles.save(result.data, report: result.report, to: URL(fileURLWithPath: args[3]))
        try printJSON(result.report, escapingSlashes: true)
    } else if args[0] == "convert-bnf-to-bnl", args.count == 5, args[4] == "--audio-only" {
        let template = try BNLBook(data: Data(contentsOf: URL(fileURLWithPath: args[2]), options: .mappedIfSafe), context: context)
        let book = try BNFBook(data: Data(contentsOf: url, options: .mappedIfSafe))
        let result = try BNFToBNLConverter.convert(book, template: template, systemControls: .omitWithReport)
        let destination = URL(fileURLWithPath: args[3])
        try ConversionFiles.save(result.data, report: result.report, to: destination, bnlContext: context)
        try printJSON(result.report, escapingSlashes: true)
    } else if args[0] == "convert-folder", args.count >= 3 {
        let sources = args.dropFirst(2).map { URL(fileURLWithPath: $0) }
        let report = FolderPackageConversion.convert(sources, templates: url)
        try printJSON(report)
    } else if args[0] == "convert-kind", args.count == 2 {
        if try A8SGameConversion.required(for: url) { print("nob") }
        else { print(try AudioPackageConversion.targetExtension(for: url)) }
    } else if args[0] == "convert-bnl-to-a8s", args.count == 3 || args.count == 4 {
        let outputs = try A8SGameConversion.convertAll(url, in: URL(fileURLWithPath: args[2], isDirectory: true))
        for output in outputs { print(output.url.path) }
    } else if args[0] == "extract-a8s-source", args.count == 3 {
        let result = try BNLGameEntries.extractAudio(source: url, to: URL(fileURLWithPath: args[2]))
        print("已导出 \(result.media.count) 段源媒体。")
    } else if args[0] == "extract-bnf", args.count == 3 {
        let book = try BNFBook(data: Data(contentsOf: url, options: .mappedIfSafe))
        let result = try book.extract(sourceFilename: url.lastPathComponent, to: URL(fileURLWithPath: args[2]))
        let mp3 = result.media.filter { $0.mp3Frames != nil }.count
        print("已导出 \(mp3) 段 MP3、\(result.media.count - mp3) 段原始媒体，以及完整点读命令表。")
    } else if args[0] == "extract-bnl", args.count == 3 {
        let book = try BNLBook(data: Data(contentsOf: url, options: .mappedIfSafe), context: context)
        let result = try book.extract(sourceFilename: url.lastPathComponent, to: URL(fileURLWithPath: args[2]))
        print("已导出 \(result.media.filter { $0.mp3Frames != nil }.count) 段 MP3、\(result.media.filter { $0.mp3Frames == nil }.count) 段未识别媒体，以及 \(result.routes.count) 个注册映射槽。")
    } else if args[0] == "rebuild-bnl", args.count == 4 {
        let book = try BNLBook(data: Data(contentsOf: url, options: .mappedIfSafe), context: context)
        let result = try book.rebuild(decodedDirectory: URL(fileURLWithPath: args[2]), to: URL(fileURLWithPath: args[3]))
        try printJSON(result, escapingSlashes: true)
    } else if args[0] == "convert-bnl-to-nod", args.count == 5 {
        guard !args[2].isEmpty, args[2].utf8.allSatisfy({ (48...57).contains($0) }), let coverCode = UInt32(args[2]),
              !args[3].isEmpty, args[3].utf8.allSatisfy({ (48...57).contains($0) }), let bookID = UInt32(args[3]) else {
            throw PenError.invalid("封面点读码和本地 bookID 必须是 UInt32 范围内的十进制整数。")
        }
        let book = try BNLBook(data: Data(contentsOf: url, options: .mappedIfSafe), context: context)
        let result = try book.convertToOpenNOD(coverCode: coverCode, bookID: bookID, to: URL(fileURLWithPath: args[4]))
        try printJSON(result)
    } else if args[0] == "audit-bnf", args.count == 2 {
        struct Failure: Codable { let path: String; let reason: String }
        struct Report: Codable {
            let evidenceScope: String
            let complete: Bool
            let packages: [PackageConflicts.Package]
            let conflicts: [PackageConflicts.Conflict]
            let failures: [Failure]
        }
        var failures: [Failure] = [], packages: [PackageConflicts.Package] = []
        guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw PenError.invalid("audit-bnf 需要目录路径。")
        }
        guard let entries = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], errorHandler: { path, error in
            failures.append(Failure(path: path.path, reason: error.localizedDescription)); return true
        }) else { throw PenError.invalid("无法递归读取审计目录。") }
        var files: [URL] = []
        for case let path as URL in entries {
            do {
                let values = try path.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if values.isSymbolicLink == true {
                    failures.append(Failure(path: path.path, reason: "未跟随符号链接；目标未纳入审计。"))
                } else if path.pathExtension.lowercased() == "bnf" {
                    if values.isRegularFile == true { files.append(path) }
                    else { failures.append(Failure(path: path.path, reason: "BNF 路径不是普通文件。")) }
                }
            } catch { failures.append(Failure(path: path.path, reason: error.localizedDescription)) }
        }
        for path in files.sorted(by: { $0.path < $1.path }) {
            do { packages.append(try PackageConflicts.Package(name: path.path, data: Data(contentsOf: path, options: .mappedIfSafe))) }
            catch { failures.append(Failure(path: path.path, reason: error.localizedDescription)) }
        }
        let report = Report(evidenceScope: PackageConflicts.evidenceScope + " 首匹配模型按报告 packages 顺序；不代表设备实际目录排序。", complete: failures.isEmpty,
                            packages: packages, conflicts: PackageConflicts.detect(packages), failures: failures)
        try printJSON(report)
    } else if args[0] == "scan" {
        guard let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey]) else { throw PenError.invalid("无法读取目录") }
        var reports: [ArtifactReport] = []
        for case let path as URL in files where ["bnl", "bnf", "bin", "chp", "nob", "nod", "nos", "noc"].contains(path.pathExtension.lowercased()) {
            reports.append(try Inspector.inspect(path))
        }
        try printJSON(reports)
    } else { throw PenError.invalid("未知命令：\(args[0])") }
}
do { try run() } catch {
    FileHandle.standardError.write(Data("错误：\(error.localizedDescription)\n".utf8)); exit(1)
}
