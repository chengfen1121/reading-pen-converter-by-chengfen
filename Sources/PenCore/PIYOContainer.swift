import Foundation

/// Header-only PIYO interoperability. The media and all other bytes remain
/// intact. The supported signatures and marker checks describe PIYO books.
enum PIYOContainer {
    static let signature = Data([
        0xc3, 0xe8, 0xef, 0xed, 0xf0, 0xf4, 0xe5, 0xe3, 0xe8, 0x7f, 0x7f, 0x7f, 0x7f, 0x7f, 0x7f, 0x7f,
        0x32, 0x30, 0x32, 0x31, 0x30, 0x38, 0x31, 0x36, 0x56, 0x33, 0x2e, 0x35, 0x2e, 0x30, 0x20, 0x20
    ])
    static let versions: Set<String> = ["20210926Ver03", "20220913Ver04", "20251224Ver09"]
    static let modes: [ReadingPackage.Format: UInt32] = [.piyoBNL: 0xfffeff3f, .bxl: 0x1ff33f3f]
    private static let parameters = Dictionary(grouping: (0...255).map(UInt8.init)) { encode(0x1f1f1fdf, parameter: $0) }

    static func recognizes(_ data: Data) -> Bool {
        data.count >= 512 && data[448..<480] == signature
    }

    static func encode(_ word: UInt32, parameter: UInt8) -> UInt32 {
        func conditionalXOR(_ byte: UInt8, _ key: UInt8) -> UInt8 {
            if byte == 0 || byte == 255 || byte == key || byte == (255 ^ key) { return byte }
            return byte ^ key
        }
        var result: UInt32 = 0
        for shift in stride(from: 0, to: 32, by: 8) {
            let byte = UInt8(truncatingIfNeeded: word >> shift)
            let transformed = conditionalXOR(conditionalXOR(byte, parameter), 68) &+ 2
            result |= UInt32(transformed) << shift
        }
        return result &+ 0x3523eb8a
    }

    static func inspect(_ source: Data) throws -> (format: ReadingPackage.Format, parameter: UInt8, version: String) {
        let data = Data(source)
        guard recognizes(data), data.count.isMultiple(of: 512) else {
            throw PenError.invalid("小猴包头签名或文件长度无效。")
        }
        let version = String(decoding: data[480..<493], as: UTF8.self)
        guard versions.contains(version), data[493..<496].allSatisfy({ $0 == 255 }) else {
            throw PenError.invalid("小猴包版本不受支持：\(version)。")
        }
        guard let keys = parameters[try data.u32(0)], keys.count == 1, let parameter = keys.first else {
            throw PenError.invalid("小猴包头参数无法唯一识别。")
        }
        let observed = try data.u32(184)
        guard let format = modes.first(where: { encode($0.value, parameter: parameter) == observed })?.key,
              format != .piyoBNL || parameter != 81 else {
            throw PenError.invalid("小猴包模式字不受支持，BNL 参数 81 不在兼容范围内。")
        }
        return (format, parameter, version)
    }

    static func write(_ source: Data, as target: ReadingPackage.Format) throws -> Data {
        let input = try inspect(source)
        guard let mode = modes[target], target != .piyoBNL || input.parameter != 81 else {
            throw PenError.invalid("该小猴包无法写成所选格式。")
        }
        var output = Data(source)
        NODOpenBook.put(&output, 184, encode(mode, parameter: input.parameter))
        guard try inspect(output).format == target else { throw PenError.invalid("小猴输出回读模式不一致。") }
        return output
    }
}
