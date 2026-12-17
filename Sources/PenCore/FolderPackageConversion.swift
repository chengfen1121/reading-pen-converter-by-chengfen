import Foundation

public enum FolderPackageConversion {
    public struct Issue: Codable, Sendable {
        public let path: String
        public let reason: String
    }

    public struct Report: Codable, Sendable {
        public let converted: Int
        public let alreadyConverted: Int
        public let repaired: Int
        public let skipped: [Issue]
    }

    private struct Receipt: Decodable {
        let sourceSHA256: String
        let outputSHA256: String
        let variant: String?
        let languageVariant: String?
        let variantCount: Int?
    }

    /// Batch discovery finishes before writing any new packages into the source directories.
    public static func convert(_ urls: [URL], templates: URL,
                               progress: ((Int, Int, URL) -> Void)? = nil) -> Report {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        var skipped: [Issue] = []
        var packages = Set<URL>()
        let supported = ["bnf", "bnl", "nob"]
        for root in urls {
            do {
                let values = try root.resourceValues(forKeys: keys)
                if values.isSymbolicLink == true { continue }
                if values.isDirectory == true {
                    guard let contents = manager.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                        options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { url, error in
                            skipped.append(.init(path: url.path, reason: error.localizedDescription))
                            return true
                        }) else {
                        skipped.append(.init(path: root.path, reason: "无法读取文件夹。"))
                        continue
                    }
                    for case let url as URL in contents {
                        guard supported.contains(url.pathExtension.lowercased()) else { continue }
                        do {
                            let values = try url.resourceValues(forKeys: keys)
                            if values.isRegularFile == true, values.isSymbolicLink != true {
                                packages.insert(url.standardizedFileURL)
                            }
                        } catch {
                            skipped.append(.init(path: url.path, reason: error.localizedDescription))
                        }
                    }
                } else if values.isRegularFile == true, supported.contains(root.pathExtension.lowercased()) {
                    packages.insert(root.standardizedFileURL)
                }
            } catch {
                skipped.append(.init(path: root.path, reason: error.localizedDescription))
            }
        }

        // Existing output receipts distinguish generated files from new inputs on repeated drops.
        // Check the output hash before trusting a receipt from a previous conversion.
        var sources: [URL] = []
        var existing: [String: [(URL, Receipt)]] = [:]
        for package in packages.sorted(by: { $0.path < $1.path }) {
            let ext = package.pathExtension.lowercased()
            let receiptURL = package.appendingPathExtension("conversion.json")
            if let raw = try? Data(contentsOf: receiptURL),
               let receipt = try? JSONDecoder().decode(Receipt.self, from: raw),
               let data = try? Data(contentsOf: package, options: .mappedIfSafe),
               data.sha256 == receipt.outputSHA256 {
                existing[receipt.sourceSHA256, default: []].append((package, receipt))
            } else if ext != "nob" {
                sources.append(package)
            }
        }

        var converted = 0, alreadyConverted = 0, repaired = 0
        for (index, source) in sources.enumerated() {
            progress?(index + 1, sources.count, source)
            do {
                let folder = source.deletingLastPathComponent()
                let templateExtension = try AudioPackageConversion.targetExtension(for: source)
                let data = try Data(contentsOf: source, options: .mappedIfSafe)
                let useNOB = try templateExtension == "bnf" && A8SGameConversion.prefersNOB(data)
                let outputExtension = useNOB ? "nob" : templateExtension
                let split = folder.appendingPathComponent(source.deletingPathExtension().lastPathComponent + "-转换")
                if alreadySaved(existing[data.sha256] ?? [], extension: outputExtension, in: folder, split: split) {
                    alreadyConverted += 1
                    continue
                }
                if useNOB {
                    _ = try A8SGameConversion.convertAll(source, in: folder)
                } else {
                    let template = templates.appendingPathComponent("target").appendingPathExtension(templateExtension)
                    guard manager.isReadableFile(atPath: template.path) else {
                        throw PenError.invalid("应用缺少目标格式模板。")
                    }
                    let destination = try AudioPackageConversion.batchDestination(for: source, in: folder)
                    do {
                        repaired += try AudioPackageConversion.convert(source, template: template, to: destination,
                                                                       skipUnverifiableSiblings: true).repaired
                    } catch PenError.registrationConflict {
                        try manager.createDirectory(at: split, withIntermediateDirectories: true)
                        let isolated = try AudioPackageConversion.batchDestination(for: source, in: split)
                        repaired += try AudioPackageConversion.convert(source, template: template, to: isolated,
                                                                       skipUnverifiableSiblings: true).repaired
                    }
                }
                converted += 1
            } catch {
                skipped.append(.init(path: source.path, reason: error.localizedDescription))
            }
        }
        return Report(converted: converted, alreadyConverted: alreadyConverted, repaired: repaired, skipped: skipped)
    }

    private static func alreadySaved(_ artifacts: [(URL, Receipt)], extension ext: String, in folder: URL, split: URL) -> Bool {
        let splitPrefix = split.path + "/"
        let receipts = artifacts.compactMap { url, receipt -> Receipt? in
            guard url.pathExtension.lowercased() == ext,
                  url.deletingLastPathComponent().path == folder.path || url.path.hasPrefix(splitPrefix) else { return nil }
            return receipt
        }
        if receipts.contains(where: { $0.variant == nil && $0.languageVariant == nil && ($0.variantCount ?? 1) == 1 }) {
            return true
        }
        let variants = Set(receipts.compactMap { $0.variant ?? $0.languageVariant })
        return variants.count >= max(2, receipts.compactMap(\.variantCount).max() ?? 2)
    }
}
