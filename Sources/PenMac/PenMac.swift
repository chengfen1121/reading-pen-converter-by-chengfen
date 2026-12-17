import SwiftUI
import AppKit
import PenCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var writing = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard writing else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "仍有文件正在写入"
        alert.informativeText = "现在退出会中断当前任务，未完成的点读包可能无法使用。"
        alert.addButton(withTitle: "继续处理")
        alert.addButton(withTitle: "退出应用")
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
}

@main
struct PenMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = Workspace()

    var body: some Scene {
        Window("点读包转换", id: "book-converter") {
            ContentView(model: model)
                .onChange(of: model.writing) { delegate.writing = model.writing }
                .onOpenURL { model.add([$0]) }
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        .defaultSize(width: 720, height: 570)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("打开点读包或文件夹…", action: model.chooseFiles)
                    .keyboardShortcut("o").disabled(model.writing)
            }
            CommandMenu("工具") {
                Button("导出固件音频…", action: model.chooseFirmware).disabled(model.busy)
            }
        }
    }
}

@MainActor
final class Workspace: ObservableObject {
    typealias Input = ConversionSession.Input
    typealias Event = ConversionSession.Event

    @Published private(set) var inputs: [Input] = []
    @Published private(set) var scanning = false
    @Published var writing = false
    @Published var settings = ConversionSettings() {
        didSet { if settings != oldValue { resetIfFinished() } }
    }
    @Published var target = "" {
        didSet {
            if target != oldValue {
                settings = ConversionSettings()
                resetIfFinished()
            }
        }
    }
    @Published var directory: URL? {
        didSet { if directory != oldValue { resetIfFinished() } }
    }
    @Published var message: String?
    @Published var progressText = ""
    @Published private(set) var results: [String: Event] = [:]
    @Published private(set) var journal: [Event] = []
    @Published private(set) var summary: Event?
    @Published private(set) var activePath: String?
    @Published private(set) var lastDirectory: URL?
    private var pending: [URL] = []

    var busy: Bool { scanning || writing }
    var format: ReadingPackage.Format? { ReadingPackage.Format(rawValue: target) }
    var hasGMV: Bool { inputs.contains { $0.identification?.format == .gmv } }
    var needsTemplate: Bool {
        guard let format, ConversionSettings.bundled(format) == nil else { return false }
        switch format.targetTemplatePolicy {
        case .none: return false
        case .required: return true
        case .sourceOrTemplate:
            return inputs.contains { item in
                guard let info = item.identification else { return false }
                guard let source = info.format == .penpkg ? info.reusableTemplate : info.format else { return true }
                return format.isPIYO ? !source.isPIYO : source != format
            }
        }
    }
    var canStart: Bool {
        !busy && inputs.contains { $0.identification != nil } && directory != nil
            && (format != nil || target == "a8s-game") && (!needsTemplate || settings.template != nil)
    }

    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.prompt = "添加"
        if panel.runModal() == .OK { add(panel.urls) }
    }

    func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = directory
        panel.prompt = "选择存放目录"
        if panel.runModal() == .OK { directory = panel.url }
    }

    // Finder can send one open event per file, including during a previous scan.
    func add(_ urls: [URL]) {
        guard !writing else { message = "正在写入文件，请完成后再添加。"; return }
        if summary != nil { clear() }
        pending.append(contentsOf: urls.filter(\.isFileURL))
        guard !scanning, !pending.isEmpty else { return }
        scanning = true
        Task {
            while !pending.isEmpty {
                let batch = pending
                pending.removeAll()
                let found = await Task.detached(priority: .userInitiated) {
                    ConversionSession.identify(batch)
                }.value
                var seen = Set(inputs.map(\.path))
                inputs += found.filter { seen.insert($0.path).inserted }
            }
            scanning = false
            if inputs.isEmpty { message = "没有找到支持的点读包。压缩包请先解压。" }
        }
    }

    func remove(_ input: Input) {
        guard !busy else { return }
        inputs.removeAll { $0.path == input.path }
        if inputs.isEmpty { clear() }
        resetIfFinished()
        if !hasGMV { settings.sourceTemplate = nil }
    }

    func clear() {
        guard !busy else { return }
        inputs.removeAll()
        target = ""
        directory = nil
        resetResults()
    }

    private func resetResults() {
        results.removeAll()
        journal.removeAll()
        summary = nil
        activePath = nil
        lastDirectory = nil
    }

    private func resetIfFinished() {
        if summary != nil && !busy { resetResults() }
    }

    func convert() {
        guard canStart, let directory else { return }
        let batch = inputs, output = target, config = settings, usesGMV = hasGMV
        resetResults()
        lastDirectory = directory
        progressText = "正在准备转换…"
        writing = true
        Task {
            defer { writing = false; activePath = nil }
            let (events, channel) = AsyncStream<Event>.makeStream()
            let worker = Task.detached(priority: .userInitiated) {
                defer { channel.finish() }
                let options = try config.options(for: output, hasGMV: usesGMV)
                try ConversionSession.run(batch, target: output, directory: directory, options: options) {
                    channel.yield($0)
                }
            }
            for await event in events {
                journal.append(event)
                if journal.count > 300 { journal.removeFirst(50) }
                if let source = event.source {
                    activePath = source
                    progressText = "正在转换 \(event.index)/\(event.total) · \(URL(fileURLWithPath: source).lastPathComponent)"
                    if event.kind == "success" || event.kind == "failure" { results[source] = event }
                }
                if event.kind == "summary" { summary = event }
            }
            do { try await worker.value }
            catch { message = error.localizedDescription }
        }
    }
}
