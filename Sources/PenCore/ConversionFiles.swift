import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum ConversionFiles {
    /// Saves a newly generated package and its scope/validation receipt together.
    /// Existing files are never replaced.
    public static func save<T: Encodable>(_ data: Data, report: T, to destination: URL, bnlContext: BNLContext? = nil,
                                          skipUnverifiableSiblings: Bool = false, checkRegistrations: Bool = true) throws {
        let receipt = destination.appendingPathExtension("conversion.json")
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path), !fm.fileExists(atPath: receipt.path) else {
            throw PenError.invalid("输出包或转换报告已存在，请选择新的文件名。")
        }
        if checkRegistrations && destination.pathExtension.lowercased() == "bnf" {
            let candidate = try PackageConflicts.Package(name: destination.lastPathComponent, data: data)
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
            let siblings = try fm.contentsOfDirectory(at: destination.deletingLastPathComponent(), includingPropertiesForKeys: Array(keys))
                .filter { $0.pathExtension.lowercased() == "bnf" }.sorted { $0.path < $1.path }
            for sibling in siblings {
                let existing: PackageConflicts.Package
                do {
                    let values = try sibling.resourceValues(forKeys: keys)
                    guard values.isRegularFile == true, values.isSymbolicLink != true else {
                        throw PenError.invalid("仅检查普通文件，无法核对链接或目录。")
                    }
                    existing = try .init(name: sibling.lastPathComponent, data: Data(contentsOf: sibling, options: .mappedIfSafe))
                } catch {
                    if skipUnverifiableSiblings { continue }
                    throw PenError.unverifiableBNFSibling(name: sibling.lastPathComponent, reason: error.localizedDescription)
                }
                if let conflict = PackageConflicts.detect([existing, candidate]).first {
                    if conflict.kind == .babyBusBookIDDuplicate {
                        throw PenError.registrationConflict("与 \(sibling.lastPathComponent) 共用 G3 书号 \(conflict.affectedCodes.start)。请留空自动分配或填写其他书号。")
                    }
                    throw PenError.registrationConflict("与同目录的 \(sibling.lastPathComponent) 存在点读码冲突（\(conflict.affectedCodes.start)…\(conflict.affectedCodes.end)），未保存。改文件名不能消除码段冲突。")
                }
            }
        }
        if checkRegistrations && destination.pathExtension.lowercased() == "bnl" {
            guard let context = bnlContext else { throw PenError.invalid("保存 BNL 需要固件解码参数，以检查同目录码段冲突。") }
            try BNLPackageConflicts.validateCandidate(data: data, context: context, directory: destination.deletingLastPathComponent(),
                                                      skipUnverifiableSiblings: skipUnverifiableSiblings)
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let receiptData = try encoder.encode(report)
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".penconvert-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let stagedPackage = staging.appendingPathComponent("package")
        let stagedReceipt = staging.appendingPathComponent("receipt")
        try data.write(to: stagedPackage, options: .withoutOverwriting)
        try receiptData.write(to: stagedReceipt, options: .withoutOverwriting)

        // Publish the complete receipt before publishing the package.
        let stagedIdentity = FileIdentity(stagedReceipt)
        let receiptWasRenamed = try publish(stagedReceipt, bytes: receiptData, to: receipt)
        let receiptIdentity = receiptWasRenamed ? stagedIdentity : FileIdentity(receipt)
        do {
            try publish(stagedPackage, bytes: data, to: destination)
        } catch {
            if let receiptIdentity, FileIdentity(receipt) == receiptIdentity,
               (try? Data(contentsOf: receipt)) == receiptData {
                try? fm.removeItem(at: receipt)
            }
            throw error
        }
    }

    private struct FileIdentity: Equatable {
        let volume: UInt64
        let number: UInt64

        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let volume = attributes[.systemNumber] as? NSNumber,
                  let number = attributes[.systemFileNumber] as? NSNumber, number.uint64Value != 0,
                  attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
            self.volume = volume.uint64Value
            self.number = number.uint64Value
        }
    }

    @discardableResult
    private static func publish(_ staged: URL, bytes: Data, to final: URL) throws -> Bool {
        #if os(Windows)
        // Foundation's Windows move uses MoveFileExW without replacement.
        try FileManager.default.moveItem(at: staged, to: final)
        return true
        #elseif canImport(Darwin)
        return try staged.withUnsafeFileSystemRepresentation { from in
            try final.withUnsafeFileSystemRepresentation { to in
                guard let from, let to else { throw CocoaError(.fileWriteInvalidFileName) }
                guard renamex_np(from, to, UInt32(RENAME_EXCL)) != 0 else { return true }
                let failure = errno
                if failure == ENOTSUP || failure == EOPNOTSUPP {
                    // Removable volumes may lack an exclusive rename operation.
                    try bytes.write(to: final, options: .withoutOverwriting)
                    return false
                } else if failure == EEXIST {
                    throw CocoaError(.fileWriteFileExists)
                } else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure), userInfo: [NSFilePathErrorKey: final.path])
                }
            }
        }
        #else
        try bytes.write(to: final, options: .withoutOverwriting)
        return false
        #endif
    }
}
