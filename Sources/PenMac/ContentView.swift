import AppKit
import SwiftUI
import PenCore

struct ContentView: View {
    @ObservedObject var model: Workspace
    @State private var dropActive = false
    private static let artwork = Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
        .flatMap(NSImage.init(contentsOf:)) ?? NSApp.applicationIconImage!

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Text("点读包").font(.title3.bold())
                if !model.inputs.isEmpty { Text("\(model.inputs.count) 个").foregroundStyle(.secondary) }
                Spacer()
                if !model.inputs.isEmpty {
                    Button("清空", action: model.clear).disabled(model.busy)
                    Button("添加…", systemImage: "plus", action: model.chooseFiles).disabled(model.writing)
                }
            }
            Group {
                if model.inputs.isEmpty { emptyView }
                else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(model.inputs, id: \.path) { input in
                                row(input)
                                if input.path != model.inputs.last?.path { Divider().padding(.leading, 44) }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: model.inputs.isEmpty ? 168 : 108, maxHeight: .infinity)
            .background(.background, in: RoundedRectangle(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .stroke(dropActive ? Color.accentColor : Color.secondary.opacity(0.32),
                            style: StrokeStyle(lineWidth: dropActive ? 2 : 1, dash: model.inputs.isEmpty ? [6, 5] : []))
                    .allowsHitTesting(false)
            }
            CrossBrandConversionView(model: model)
            if !model.journal.isEmpty { JournalView(model: model) }
            Divider()
            HStack(spacing: 12) {
                status
                Spacer(minLength: 0)
                Button("开始转换", action: model.convert)
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .keyboardShortcut(.defaultAction).disabled(!model.canStart)
            }
        }
        .padding(22)
        .frame(minWidth: 620, minHeight: 520)
        .background(Color(nsColor: .windowBackgroundColor))
        .background(WindowCloseGuard(writing: model.writing))
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.writing, urls.contains(where: \.isFileURL) else { return false }
            model.add(urls)
            return true
        } isTargeted: { dropActive = $0 && !model.writing }
        .alert("点读包转换", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(model.message ?? "") }
    }

    private var emptyView: some View {
        Button(action: model.chooseFiles) {
            VStack(spacing: 8) {
                Image(nsImage: Self.artwork)
                    .resizable().scaledToFit().frame(width: 104, height: 104).accessibilityHidden(true)
                Text(dropActive ? "松开即可添加" : "拖入点读包或文件夹").font(.title2.weight(.semibold))
                Text("或点此选择文件，自动识别机型和版本").foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(model.busy)
    }

    private func row(_ input: Workspace.Input) -> some View {
        let source = URL(fileURLWithPath: input.path)
        let result = model.results[input.path]
        return HStack(spacing: 12) {
            Group {
                if result?.kind == "success" {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("已转换")
                } else if result?.kind == "failure" || input.error != nil {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red).accessibilityLabel("失败")
                } else if model.activePath == input.path {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "book.closed").foregroundStyle(.secondary)
                }
            }.font(.title3).frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(source.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(input.path)
                if let info = input.identification {
                    Text("\(info.device) · \(info.version) · \(info.detail)")
                        .foregroundStyle(.secondary).font(.callout).lineLimit(2)
                }
                if let reason = input.error ?? (result?.kind == "failure" ? result?.message : nil) {
                    Text(reason).foregroundStyle(.red).font(.callout).lineLimit(2).help(reason).textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
            if let result, !result.outputs.isEmpty {
                if result.isolated {
                    Text("单独安装").font(.callout).foregroundStyle(.orange)
                }
                Button("显示结果") {
                    NSWorkspace.shared.activateFileViewerSelecting(result.outputs.map { URL(fileURLWithPath: $0) })
                }.controlSize(.small)
            }
            Menu {
                Button("在访达中显示源文件") { NSWorkspace.shared.activateFileViewerSelecting([source]) }
                Button("保存检查报告…") { model.exportReport(source) }
                if input.identification?.format == .bnl {
                    Button("导出音频与点读码…") { model.extractBNL(source) }
                    Button("从音频目录重建原包…") { model.rebuildBNL(source) }
                } else if input.identification?.format.fileExtension == "bnf" {
                    Button("导出音频与点读码…") { model.extractBNF(source) }
                }
            } label: { Label("更多操作", systemImage: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().labelStyle(.iconOnly)
                .disabled(model.busy)
            Button("移除", systemImage: "xmark") { model.remove(input) }
                .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(.secondary)
                .disabled(model.busy).help("移除 \(source.lastPathComponent)")
        }.padding(.horizontal, 14).padding(.vertical, 11)
    }

    @ViewBuilder private var status: some View {
        if model.scanning {
            ProgressView().controlSize(.small)
            Text("正在识别机型与版本…")
        } else if model.writing {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.progressText).lineLimit(1).truncationMode(.middle)
                Text("正在写入，请保持窗口打开").font(.caption).foregroundStyle(.secondary)
            }
        } else if let result = model.summary {
            VStack(alignment: .leading, spacing: 2) {
                Label("成功 \(result.succeeded) 个，失败 \(result.failed) 个",
                      systemImage: result.failed == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(result.failed == 0 ? Color.green : Color.orange)
                if result.isolated { Text("标为「单独安装」的包请分开安装").font(.caption) }
            }
            if let folder = model.lastDirectory {
                Button("打开存放目录") { NSWorkspace.shared.open(folder) }
            }
        } else if !model.inputs.isEmpty && !model.inputs.contains(where: { $0.identification != nil }) {
            Text("未识别到可转换的点读包。").foregroundStyle(.secondary)
        } else if model.inputs.contains(where: { $0.error != nil }) {
            Text("有文件未能识别，其他文件仍可转换。").foregroundStyle(.secondary)
        } else if model.format == .nob && model.inputs.contains(where: { $0.identification?.requiresGameExport == true }) {
            Text("如需保留游戏，请选择 A8S 保留游戏与听写。").foregroundStyle(.secondary)
        } else if model.format == .babyBusG3 {
            Text("G3 使用 .bnf，无需模板。书号留空可逐本自动分配。").foregroundStyle(.secondary)
        } else if model.format == .gmv {
            Text("GMV 需要 .gmv 模板和书号。G3 请选「宝宝巴士 G3（BNF v11）」。").foregroundStyle(.secondary)
        } else if model.needsTemplate && model.settings.template == nil {
            Text("请选择与目标笔兼容的原包作为模板。").foregroundStyle(.secondary)
        } else if model.format == .nod {
            Text("开放 NOD 需要封面码和书号，缺少时请在转换选项中填写。").foregroundStyle(.secondary)
        } else if model.format == .t6nod {
            Text("若源包没有书号，请在转换选项中填写可用书号。").foregroundStyle(.secondary)
        } else {
            Text("开始转换后会在存放目录保存日志。").foregroundStyle(.secondary)
        }
    }
}

/// Keep the last window open during file writes, including on macOS 14.
private struct WindowCloseGuard: NSViewRepresentable {
    let writing: Bool

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        view.window?.standardWindowButton(.closeButton)?.isEnabled = !writing
    }
}

private struct JournalView: View {
    @ObservedObject var model: Workspace

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text("转换日志").font(.headline)
                Spacer()
                if let path = model.summary?.logPath {
                    Button("查看完整日志") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                        .buttonStyle(.link)
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(model.journal.enumerated()), id: \.offset) { _, event in
                            Text(event.message).font(.system(.caption, design: .monospaced))
                                .foregroundStyle(event.kind == "failure" ? Color.red : Color.primary)
                                .textSelection(.enabled)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
                .onChange(of: model.journal.count, initial: true) { proxy.scrollTo("end", anchor: .bottom) }
            }.frame(minHeight: 70, idealHeight: 105, maxHeight: 155)
        }
    }
}
