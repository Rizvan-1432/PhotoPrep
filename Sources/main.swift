import SwiftUI
import AppKit
import UniformTypeIdentifiers

final class AppViewModel: ObservableObject {
    @Published var settings: ProcessSettings = ProcessSettings.load() {
        didSet { settings.save() }
    }
    @Published var selectedFiles: [URL] = []
    @Published var isProcessing = false
    @Published var doneCount = 0
    @Published var totalCount = 0
    @Published var currentFileName = ""
    @Published var summary: ProcessSummary? = nil
    @Published var isDropTargeted = false
    @Published var checkReport: SizeCheckReport? = nil
    @Published var showCheckSheet = false
    @Published var isChecking = false
    @Published var showPreviewSheet = false
    @Published var previewVM: PreviewEditorViewModel? = nil

    private let processor = ImageProcessor()
    private var cancelToken: CancellationToken? = nil

    func applyPreset(_ preset: AppPreset) {
        var next = preset.settings
        next.autoStart = settings.autoStart
        settings = next
    }

    func addURLs(_ urls: [URL]) {
        let images = processor.collectImages(from: urls)
        guard !images.isEmpty else { return }
        selectedFiles = images
        summary = nil
        if settings.autoStart && !isProcessing {
            startProcessing()
        }
    }

    func pickFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image, .heic, .jpeg, .png]
        panel.prompt = "Выбрать"
        if panel.runModal() == .OK {
            addURLs(panel.urls)
        }
    }

    func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Выбрать папку"
        if panel.runModal() == .OK, let url = panel.url {
            addURLs([url])
        }
    }

    func startProcessing() {
        guard !selectedFiles.isEmpty, !isProcessing else { return }
        let files = selectedFiles
        let currentSettings = settings
        let token = CancellationToken()
        cancelToken = token
        isProcessing = true
        doneCount = 0
        totalCount = files.count
        currentFileName = ""
        summary = nil

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let result = self.processor.processBatch(files: files, settings: currentSettings, cancelToken: token) { done, total, name in
                DispatchQueue.main.async {
                    self.doneCount = done
                    self.totalCount = total
                    self.currentFileName = name
                }
            }
            DispatchQueue.main.async {
                self.isProcessing = false
                self.cancelToken = nil
                self.summary = result
            }
        }
    }

    func stopProcessing() {
        cancelToken?.cancel()
    }

    func openOutputFolder() {
        if let folder = summary?.outputFolder {
            NSWorkspace.shared.open(folder)
        }
    }

    func openPreviewEditor() {
        guard let s = summary, !s.items.isEmpty else { return }
        previewVM = PreviewEditorViewModel(appVM: self)
        showPreviewSheet = true
    }

    func updateProcessedItem(at index: Int, with item: ProcessedItem) {
        guard var s = summary, index >= 0 && index < s.items.count else { return }
        s.items[index] = item
        if let minB = s.items.map({ $0.outputBytes }).min(),
           let maxB = s.items.map({ $0.outputBytes }).max() {
            s.minKB = Double(minB) / 1000.0
            s.maxKB = Double(maxB) / 1000.0
        }
        summary = s
    }

    func pickAndCheckFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Проверить папку"
        if panel.runModal() == .OK, let url = panel.url {
            runCheck(on: url)
        }
    }

    func runCheck(on folder: URL) {
        let currentSettings = settings
        isChecking = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let report = self.processor.inspectImages(in: folder, settings: currentSettings)
            DispatchQueue.main.async {
                self.isChecking = false
                self.checkReport = report
                self.showCheckSheet = true
            }
        }
    }

    func fixIssuesInReport() {
        guard let report = checkReport else { return }
        let issueURLs = report.items.filter { $0.isIssue }.map { $0.url }
        guard !issueURLs.isEmpty else { return }
        let currentSettings = settings
        let folder = report.folder
        isChecking = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            _ = self.processor.fixOversizedInPlace(urls: issueURLs, settings: currentSettings)
            let updated = self.processor.inspectImages(in: folder, settings: currentSettings)
            DispatchQueue.main.async {
                self.isChecking = false
                self.checkReport = updated
            }
        }
    }
}

struct ContentView: View {
    @StateObject private var vm = AppViewModel()

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("PhotoPrep 2.0")
                        .font(.title2.bold())
                    Text("Обрезка, удаление фона, холст и сжатие под лимит")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button {
                    vm.pickAndCheckFolder()
                } label: {
                    Label("Проверить размеры…", systemImage: "ruler")
                }
                .disabled(vm.isProcessing || vm.isChecking)
            }

            // Drop zone
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(vm.isDropTargeted ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor))
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(
                        vm.isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.35),
                        style: StrokeStyle(lineWidth: 2, dash: [7, 5])
                    )

                VStack(spacing: 8) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 30))
                        .foregroundColor(vm.isDropTargeted ? .accentColor : .secondary)
                    Text("Перетащи сюда фото или папку")
                        .font(.headline)
                    Text("HEIC, JPG, PNG, WebP • Оригиналы не изменяются")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    HStack(spacing: 10) {
                        Button("Выбрать фото…") { vm.pickFiles() }
                            .disabled(vm.isProcessing)
                        Button("Выбрать папку…") { vm.pickFolder() }
                            .disabled(vm.isProcessing)
                    }
                    .padding(.top, 2)
                }
                .padding()
            }
            .frame(height: 138)
            .onDrop(of: [UTType.fileURL], isTargeted: $vm.isDropTargeted) { providers in
                let group = DispatchGroup()
                var urls: [URL] = []
                let lock = NSLock()
                for provider in providers {
                    group.enter()
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                        defer { group.leave() }
                        if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                            lock.lock(); urls.append(url); lock.unlock()
                        } else if let url = item as? URL {
                            lock.lock(); urls.append(url); lock.unlock()
                        }
                    }
                }
                group.notify(queue: .main) {
                    vm.addURLs(urls)
                }
                return true
            }

            // Presets bar
            HStack(spacing: 8) {
                Text("Пресеты:")
                    .font(.caption)
                    .foregroundColor(.secondary)
                ForEach(AppPreset.all) { preset in
                    Button {
                        vm.applyPreset(preset)
                    } label: {
                        Label(preset.title, systemImage: preset.icon)
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(vm.isProcessing)
                }
                Spacer()
            }

            // Settings
            GroupBox("Настройки") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 14) {
                        HStack(spacing: 5) {
                            Text("Сторона:")
                            TextField("1000", value: $vm.settings.maxDim, format: .number)
                                .frame(width: 64)
                                .textFieldStyle(.roundedBorder)
                            Text("px").foregroundColor(.secondary)
                        }
                        HStack(spacing: 5) {
                            Text("Лимит:")
                            TextField("100", value: $vm.settings.maxKB, format: .number)
                                .frame(width: 58)
                                .textFieldStyle(.roundedBorder)
                            Text("КБ").foregroundColor(.secondary)
                        }
                        Spacer()
                        Picker("Формат:", selection: $vm.settings.format) {
                            ForEach(OutputFormat.allCases) { f in
                                Text(f.rawValue).tag(f)
                            }
                        }
                        .frame(width: 145)
                        .disabled(vm.settings.backgroundMode == .transparent)
                    }

                    HStack(spacing: 14) {
                        Picker("Фон:", selection: $vm.settings.backgroundMode) {
                            ForEach(BackgroundMode.allCases) { m in
                                Text(m.rawValue).tag(m)
                            }
                        }
                        .frame(width: 185)

                        Picker("Холст:", selection: $vm.settings.canvasAspect) {
                            ForEach(CanvasAspect.allCases) { a in
                                Text(a.rawValue).tag(a)
                            }
                        }
                        .frame(width: 195)
                        Spacer()
                    }

                    Divider()

                    HStack {
                        Toggle("Обрезать лишние поля вокруг товара", isOn: $vm.settings.autoCrop)
                        Spacer()
                        if vm.settings.autoCrop || vm.settings.canvasAspect != .original {
                            HStack(spacing: 6) {
                                Text("Отступ: \(Int(vm.settings.marginPercent))%")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Slider(value: $vm.settings.marginPercent, in: 0...15, step: 1)
                                    .frame(width: 95)
                            }
                        }
                    }

                    HStack {
                        Toggle("Улучшить качество (свет, цвет, резкость)", isOn: $vm.settings.enhance)
                        Spacer()
                        Toggle("Автостарт", isOn: $vm.settings.autoStart)
                    }
                }
                .padding(8)
            }
            .disabled(vm.isProcessing)

            // Bottom action / progress / result bar
            if vm.isProcessing {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        ProgressView(value: Double(vm.doneCount), total: Double(max(1, vm.totalCount)))
                        HStack {
                            Text("Обработка (4 потока): \(vm.doneCount) из \(vm.totalCount)")
                                .font(.subheadline.monospacedDigit())
                            Spacer()
                            Text(vm.currentFileName)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Button(role: .destructive) {
                        vm.stopProcessing()
                    } label: {
                        Label("Стоп", systemImage: "stop.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
            } else if let s = vm.summary {
                HStack(spacing: 10) {
                    Image(systemName: s.cancelled ? "stop.circle.fill" : "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(s.cancelled ? .orange : .green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text((s.cancelled ? "Остановлено: " : "Готово: ") + "\(s.processed) фото" + (s.failed > 0 ? " (ошибок: \(s.failed))" : ""))
                            .font(.headline)
                        if s.processed > 0 {
                            Text(String(format: "Вес: %.1f – %.1f КБ • %@", s.minKB, s.maxKB, s.outputFolder?.lastPathComponent ?? ""))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    if !s.items.isEmpty {
                        Button("Предпросмотр") { vm.openPreviewEditor() }
                    }
                    if let outFolder = s.outputFolder {
                        Button("Проверить") { vm.runCheck(on: outFolder) }
                    }
                    Button("Finder") { vm.openOutputFolder() }
                        .buttonStyle(.borderedProminent)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill((s.cancelled ? Color.orange : Color.green).opacity(0.10)))
            } else if !vm.selectedFiles.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "photo.stack")
                        .foregroundColor(.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Готово к обработке: \(vm.selectedFiles.count) фото")
                            .font(.subheadline.bold())
                        if let dir = vm.selectedFiles.first?.deletingLastPathComponent().lastPathComponent {
                            Text("Папка: \(dir)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    Button("Очистить") {
                        vm.selectedFiles = []
                        vm.summary = nil
                    }
                    Button {
                        vm.startProcessing()
                    } label: {
                        Label("Старт", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
            }

            Spacer(minLength: 0)
        }
        .padding(18)
        .frame(width: 610, height: 535)
        .sheet(isPresented: $vm.showCheckSheet) {
            CheckReportSheet(vm: vm)
        }
        .sheet(isPresented: $vm.showPreviewSheet) {
            if let pvm = vm.previewVM {
                PreviewEditorSheet(appVM: vm, editorVM: pvm)
            }
        }
    }
}

struct CheckReportSheet: View {
    @ObservedObject var vm: AppViewModel

    var body: some View {
        VStack(spacing: 14) {
            if let report = vm.checkReport {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Проверка размеров")
                            .font(.title3.bold())
                        Text("\(report.folder.lastPathComponent) • Лимит: до \(report.maxDim) px и до \(report.maxKB) КБ")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    if report.issueCount == 0 {
                        Label("Все \(report.items.count) в норме", systemImage: "checkmark.seal.fill")
                            .foregroundColor(.green)
                            .font(.subheadline.bold())
                    } else {
                        Label("Превышают: \(report.issueCount) из \(report.items.count)", systemImage: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                            .font(.subheadline.bold())
                    }
                }

                if report.items.isEmpty {
                    Spacer()
                    Text("В этой папке нет поддерживаемых картинок")
                        .foregroundColor(.secondary)
                    Spacer()
                } else {
                    List(report.items) { item in
                        HStack(spacing: 10) {
                            Image(systemName: item.isIssue ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                                .foregroundColor(item.isIssue ? .orange : .green)
                            Text(item.name)
                                .lineLimit(1)
                            Spacer()
                            Text("\(item.width) × \(item.height) px")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(item.overDim ? .red : .secondary)
                            Text(String(format: "%.1f КБ", item.kbSI))
                                .font(.subheadline.monospacedDigit().bold())
                                .foregroundColor(item.overWeight ? .red : .primary)
                                .frame(width: 72, alignment: .trailing)
                        }
                        .padding(.vertical, 2)
                    }
                    .listStyle(.inset(alternatesRowBackgrounds: true))
                }

                HStack {
                    Button("Открыть в Finder") {
                        NSWorkspace.shared.open(report.folder)
                    }
                    Spacer()
                    if report.issueCount > 0 {
                        Button(vm.isChecking ? "Сжимаю…" : "Дожать проблемные (\(report.issueCount))") {
                            vm.fixIssuesInReport()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(vm.isChecking)
                    }
                    Button("Закрыть") {
                        vm.showCheckSheet = false
                    }
                }
            }
        }
        .padding(18)
        .frame(width: 540, height: 430)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        let contentView = ContentView()
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 610, height: 535),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "PhotoPrep 2.0"
        window.center()
        window.contentView = NSHostingView(rootView: contentView)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
