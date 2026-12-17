import SwiftUI
import AppKit
import UniformTypeIdentifiers
import PenCore

extension ReadingPackage.Format {
    var isPIYO: Bool { self == .bxl || self == .piyoBNL }
    var menuTitle: String {
        switch self {
        case .penpkg: "点读中间包 (.penpkg)"
        case .bnl: "毛毛虫 BNL"
        case .babyBusG3: "宝宝巴士 G3（BNF v11）"
        case .bnf: "通用 BNF v11"
        case .bnf10: "BNF v10（低位码）"
        case .nob: "小蝌蚪 A8S 普通点读 NOB"
        case .nod: "开放 NOD"
        case .t6nod: "小蝌蚪 T6 NOD"
        case .gmv: "宝宝巴士 GMV（需 GMV 模板）"
        case .bxl: "小猴皮皮 BXL"
        case .piyoBNL: "小猴皮皮 BNL"
        case .dab: "小达人 DAB v2"
        case .dab3: "小达人 DAB v3（双音轨）"
        case .dar, .das, .unb: "小达人 \(rawValue.uppercased())"
        }
    }
    var templateTitle: String {
        switch self {
        case .dar, .das: "目标笔已安装的 \(fileExtension.uppercased()) 包"
        case .unb: "普通 UNB v2 模板"
        case .bxl, .piyoBNL: "小猴 Ver03 模板"
        default: "\(fileExtension.uppercased()) 模板"
        }
    }
    var templateTypes: [String] { isPIYO ? ["bnl", "bxl"] : [fileExtension] }
}

struct ConversionSettings: Sendable, Equatable {
    var template: URL?
    var sourceTemplate: URL?
    var mapping: URL?
    var cover = ""
    var bookID = ""
    var allowLossy = false {
        didSet { if !allowLossy { normalizeChannels = false } }
    }
    var normalizeChannels = false

    static func bundled(_ format: ReadingPackage.Format) -> URL? {
        guard format == .bnl || format == .bnf else { return nil }
        return Bundle.main.url(forResource: "target", withExtension: format.fileExtension)
    }

    func options(for target: String, hasGMV: Bool) throws -> ReadingPackageConversion.Options {
        var options = ReadingPackageConversion.Options()
        guard let format = ReadingPackage.Format(rawValue: target) else { return options }
        func number(_ field: String, _ name: String) throws -> UInt32? {
            let value = field.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }
            guard value.utf8.allSatisfy({ (48...57).contains($0) }), let result = UInt32(value) else {
                throw PenError.invalid("\(name)必须是十进制无符号整数。")
            }
            return result
        }
        if format.targetTemplatePolicy != .none { options.template = template ?? Self.bundled(format) }
        if hasGMV { options.sourceTemplate = sourceTemplate }
        if format.storesCoverOIDs { options.coverOID = try number(cover, "封面点读码") }
        if format.supportsBookID { options.bookID = try number(bookID, "本地书号") }
        if let mapping { options.oidMap = try ReadingPackageConversion.readOIDMap(mapping) }
        options.allowLossy = allowLossy && format != .penpkg
        options.normalizeChannels = format.isPIYO && allowLossy && normalizeChannels
        return options
    }
}

struct FileChoice: View {
    let title: String
    let extensions: [String]
    @Binding var url: URL?

    var body: some View {
        HStack {
            Text(url?.lastPathComponent ?? title)
                .lineLimit(1).truncationMode(.middle)
                .foregroundStyle(url == nil ? .secondary : .primary)
                .help(url?.path ?? title)
            Spacer(minLength: 0)
            if url != nil {
                Button("移除", systemImage: "xmark.circle.fill") { url = nil }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
            }
            Button("选择…") {
                let panel = NSOpenPanel()
                panel.message = title
                panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) }
                if panel.runModal() == .OK { url = panel.url }
            }
            .accessibilityLabel("选择\(title)")
        }
    }
}

struct CrossBrandConversionView: View {
    @ObservedObject var model: Workspace
    @State private var showingOptions = false

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 12) {
            GridRow {
                Text("输出格式")
                HStack {
                    Picker("输出格式", selection: $model.target) {
                        Text("请选择输出格式").tag("")
                        Divider()
                        ForEach(ReadingPackage.Format.outputFormats, id: \.self) { format in
                            Text(format.menuTitle).tag(format.rawValue)
                            if format == .nob {
                                Text("小蝌蚪 A8S 保留游戏与听写 NOB").tag("a8s-game")
                            }
                        }
                    }.labelsHidden()
                    if let format = model.format {
                        Button("转换选项…") { showingOptions = true }
                            .popover(isPresented: $showingOptions) {
                                OptionsView(model: model, format: format)
                            }
                    }
                }
            }
            if let format = model.format, model.needsTemplate {
                GridRow {
                    Text("目标模板")
                    FileChoice(title: format.templateTitle, extensions: format.templateTypes, url: $model.settings.template)
                }
            }
            GridRow {
                Text("存放目录")
                HStack {
                    if let directory = model.directory {
                        Label(directory.path, systemImage: "folder").lineLimit(1)
                            .truncationMode(.middle).help(directory.path)
                    } else {
                        Text("请选择存放目录").foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button(model.directory == nil ? "选择目录…" : "更改目录…", action: model.chooseDirectory)
                }
            }
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .disabled(model.busy)
    }
}

private struct OptionsView: View {
    @ObservedObject var model: Workspace
    let format: ReadingPackage.Format
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("转换选项").font(.headline)
            if format.targetTemplatePolicy != .none && !model.needsTemplate {
                FileChoice(title: ConversionSettings.bundled(format) == nil ? format.templateTitle : "目标模板 · 默认使用内置模板",
                           extensions: format.templateTypes, url: $model.settings.template)
            }
            if model.hasGMV {
                FileChoice(title: "源 GMV 模板", extensions: ["gmv"], url: $model.settings.sourceTemplate)
            }
            FileChoice(title: "点读码映射表（JSON）", extensions: ["json"], url: $model.settings.mapping)
            if format.storesCoverOIDs {
                LabeledContent("封面点读码") { TextField("自动读取", text: $model.settings.cover) }
            }
            if format.supportsBookID {
                LabeledContent("本地书号") {
                    TextField(format == .babyBusG3 ? "留空逐本自动分配" : "自动读取", text: $model.settings.bookID)
                }
            }
            if format != .penpkg {
                Toggle("允许降级（简化不支持的播放方式或互动）", isOn: $model.settings.allowLossy)
                if format.isPIYO {
                    Toggle("用 FFmpeg 统一混合声道", isOn: $model.settings.normalizeChannels)
                        .disabled(!model.settings.allowLossy)
                }
            }
            Text(format == .babyBusG3
                 ? "批量转换请留空书号。保留输出文件名末尾的 _114_书号.bnf，复制到笔上时只需 .bnf 文件。"
                 : "选项应用于本批次的全部文件。留空时优先使用源包信息。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("恢复默认") { model.settings = ConversionSettings() }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 370)
    }
}
