import SwiftUI
import AppKit
import Vision
import CoreImage
import CoreVideo
import ImageIO
import UniformTypeIdentifiers

enum OutputFormat: String, CaseIterable, Identifiable {
    case jpeg = "JPEG"
    case heic = "HEIC"
    case png = "PNG"
    var id: String { rawValue }
    var ext: String {
        switch self {
        case .jpeg: return "jpg"
        case .heic: return "heic"
        case .png: return "png"
        }
    }
}

struct ProcessSettings {
    var maxDim: Int = 1000
    var maxKB: Int = 100
    var format: OutputFormat = .jpeg
    var autoCrop: Bool = true
    var marginPercent: Double = 3.0
    var enhance: Bool = true
    var autoStart: Bool = false
}

struct ProcessSummary {
    var processed: Int = 0
    var failed: Int = 0
    var minKB: Double = 0
    var maxKB: Double = 0
    var outputFolder: URL?
}

struct SizeCheckItem: Identifiable {
    let id = UUID()
    let url: URL
    let name: String
    let bytes: Int
    let width: Int
    let height: Int
    let overWeight: Bool
    let overDim: Bool
    var isIssue: Bool { overWeight || overDim }
    var kbSI: Double { Double(bytes) / 1000.0 }
}

struct SizeCheckReport {
    let folder: URL
    let maxKB: Int
    let maxDim: Int
    let items: [SizeCheckItem]
    var issueCount: Int { items.filter { $0.isIssue }.count }
    var okCount: Int { items.count - issueCount }
}

final class ImageProcessor {
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private let supportedExts: Set<String> = ["heic", "heif", "jpg", "jpeg", "png", "webp", "tif", "tiff", "bmp"]

    func collectImages(from urls: [URL]) -> [URL] {
        var result: [URL] = []
        let fm = FileManager.default
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if let items = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                        if supportedExts.contains(item.pathExtension.lowercased()) {
                            result.append(item)
                        }
                    }
                }
            } else if supportedExts.contains(url.pathExtension.lowercased()) {
                result.append(url)
            }
        }
        return result
    }

    private func findForegroundNormBox(ciImage: CIImage) -> CGRect? {
        let handler = VNImageRequestHandler(ciImage: ciImage, options: [:])
        if #available(macOS 14.0, *) {
            let req = VNGenerateForegroundInstanceMaskRequest()
            if (try? handler.perform([req])) != nil,
               let obs = req.results?.first, obs.allInstances.count > 0 {
                let mask = obs.instanceMask
                CVPixelBufferLockBaseAddress(mask, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
                let mw = CVPixelBufferGetWidth(mask)
                let mh = CVPixelBufferGetHeight(mask)
                let bpr = CVPixelBufferGetBytesPerRow(mask)
                if let base = CVPixelBufferGetBaseAddress(mask) {
                    let ptr = base.assumingMemoryBound(to: UInt8.self)
                    struct InstStat {
                        var count = 0
                        var minX = Int.max
                        var maxX = -1
                        var minY = Int.max
                        var maxY = -1
                    }
                    var stats: [UInt8: InstStat] = [:]
                    for y in 0..<mh {
                        let row = ptr + y * bpr
                        for x in 0..<mw {
                            let v = row[x]
                            if v != 0 {
                                var st = stats[v] ?? InstStat()
                                st.count += 1
                                if x < st.minX { st.minX = x }
                                if x > st.maxX { st.maxX = x }
                                if y < st.minY { st.minY = y }
                                if y > st.maxY { st.maxY = y }
                                stats[v] = st
                            }
                        }
                    }
                    if let main = stats.values.max(by: { $0.count < $1.count }), main.count > 0 {
                        var minX = main.minX, maxX = main.maxX, minY = main.minY, maxY = main.maxY
                        let gapX = Int(Double(mw) * 0.08)
                        let gapY = Int(Double(mh) * 0.08)
                        for st in stats.values {
                            if st.count == main.count && st.minX == main.minX && st.minY == main.minY { continue }
                            // Ignore small stray objects (fingers, shadows, specks) or distant edge blobs
                            guard Double(st.count) >= Double(main.count) * 0.22 else { continue }
                            let nearX = st.maxX >= main.minX - gapX && st.minX <= main.maxX + gapX
                            let nearY = st.maxY >= main.minY - gapY && st.minY <= main.maxY + gapY
                            let touchesEdge = st.minX <= 2 || st.maxX >= mw - 3 || st.minY <= 2 || st.maxY >= mh - 3
                            let mainTouchesSameEdge = (st.minX <= 2 && main.minX <= 2) ||
                                                      (st.maxX >= mw - 3 && main.maxX >= mw - 3) ||
                                                      (st.minY <= 2 && main.minY <= 2) ||
                                                      (st.maxY >= mh - 3 && main.maxY >= mh - 3)
                            if nearX && nearY && (!touchesEdge || mainTouchesSameEdge) {
                                minX = min(minX, st.minX)
                                maxX = max(maxX, st.maxX)
                                minY = min(minY, st.minY)
                                maxY = max(maxY, st.maxY)
                            }
                        }
                        if maxX >= minX && maxY >= minY {
                            let nx0 = CGFloat(minX) / CGFloat(mw)
                            let nx1 = CGFloat(maxX + 1) / CGFloat(mw)
                            let ny0 = 1.0 - CGFloat(maxY + 1) / CGFloat(mh)
                            let ny1 = 1.0 - CGFloat(minY) / CGFloat(mh)
                            let rect = CGRect(x: nx0, y: ny0, width: nx1 - nx0, height: ny1 - ny0)
                            if rect.width * rect.height >= 0.05 { return rect }
                        }
                    }
                }
            }
        }
        let salReq = VNGenerateAttentionBasedSaliencyImageRequest()
        if (try? handler.perform([salReq])) != nil,
           let objs = salReq.results?.first?.salientObjects, !objs.isEmpty {
            var u = objs[0].boundingBox
            for o in objs.dropFirst() { u = u.union(o.boundingBox) }
            if u.width * u.height >= 0.05 { return u }
        }
        return nil
    }

    private func enhanceFullRes(_ input: CIImage) -> CIImage {
        var img = input
        let extent = img.extent
        for f in img.autoAdjustmentFilters(options: [.redEye: false]) {
            f.setValue(img, forKey: kCIInputImageKey)
            if let out = f.outputImage { img = out.cropped(to: extent) }
        }
        if let vib = CIFilter(name: "CIVibrance") {
            vib.setValue(img, forKey: kCIInputImageKey)
            vib.setValue(0.12, forKey: "inputAmount")
            if let out = vib.outputImage { img = out.cropped(to: extent) }
        }
        return img
    }

    private func scaleImage(_ input: CIImage, targetMaxDim: CGFloat, sharpen: Bool) -> CIImage {
        let curW = input.extent.width
        let curH = input.extent.height
        let scale = min(1.0, targetMaxDim / max(curW, curH))
        var scaled = input
        if scale < 1.0, let lanczos = CIFilter(name: "CILanczosScaleTransform") {
            lanczos.setValue(input, forKey: kCIInputImageKey)
            lanczos.setValue(scale, forKey: kCIInputScaleKey)
            lanczos.setValue(1.0, forKey: kCIInputAspectRatioKey)
            if let out = lanczos.outputImage { scaled = out }
        }
        if sharpen {
            let sExt = scaled.extent
            if let sharp = CIFilter(name: "CISharpenLuminance") {
                sharp.setValue(scaled, forKey: kCIInputImageKey)
                sharp.setValue(0.45, forKey: kCIInputSharpnessKey)
                sharp.setValue(1.2, forKey: kCIInputRadiusKey)
                if let out = sharp.outputImage { scaled = out.cropped(to: sExt) }
            }
        }
        return scaled
    }

    private func encode(_ image: CIImage, settings: ProcessSettings) -> Data? {
        let rawMax = max(10, settings.maxKB) * 1000
        let maxBytes = max(8000, rawMax - 1500)
        let qKey = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        var dim = CGFloat(max(100, settings.maxDim))

        while dim >= 160 {
            let prepared = scaleImage(image, targetMaxDim: dim, sharpen: settings.enhance).settingProperties([:])

            if settings.format == .png {
                if let d = ciContext.pngRepresentation(of: prepared, format: .RGBA8, colorSpace: srgb, options: [:]) {
                    if d.count <= maxBytes || dim <= 250 { return d }
                }
                dim -= 100
                continue
            }

            func encodeAt(_ q: Double) -> Data? {
                if settings.format == .heic {
                    return ciContext.heifRepresentation(of: prepared, format: .RGBA8, colorSpace: srgb, options: [qKey: q])
                } else {
                    return ciContext.jpegRepresentation(of: prepared, colorSpace: srgb, options: [qKey: q])
                }
            }

            if let d88 = encodeAt(0.88), d88.count <= maxBytes {
                return d88
            }
            var lo: Double = 0.08
            var hi: Double = 0.87
            var best: Data? = nil
            for _ in 0..<10 {
                let mid = (lo + hi) / 2.0
                if let d = encodeAt(mid) {
                    if d.count <= maxBytes {
                        best = d
                        lo = mid
                    } else {
                        hi = mid
                    }
                } else {
                    break
                }
            }
            if let b = best { return b }
            dim -= 60
        }
        return nil
    }

    func process(files: [URL], settings: ProcessSettings, progress: @escaping (Int, Int, String) -> Void) -> ProcessSummary {
        guard let first = files.first else { return ProcessSummary() }
        let parentDir = first.deletingLastPathComponent()
        let folderName = "prepared_\(settings.format.ext)"
        let outDir = parentDir.appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        var summary = ProcessSummary(outputFolder: outDir)
        var minB = Int.max
        var maxB = 0

        for (idx, url) in files.enumerated() {
            progress(idx, files.count, url.lastPathComponent)
            guard let ci = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else {
                summary.failed += 1
                continue
            }
            let ext = ci.extent
            var cropRect = ext
            if settings.autoCrop, let nb = findForegroundNormBox(ciImage: ci) {
                let pad = CGFloat(settings.marginPercent / 100.0)
                let padX = nb.width * pad
                let padY = nb.height * pad
                let x0 = max(0.0, nb.minX - padX)
                let y0 = max(0.0, nb.minY - padY)
                let x1 = min(1.0, nb.maxX + padX)
                let y1 = min(1.0, nb.maxY + padY)
                cropRect = CGRect(
                    x: ext.origin.x + x0 * ext.width,
                    y: ext.origin.y + y0 * ext.height,
                    width: (x1 - x0) * ext.width,
                    height: (y1 - y0) * ext.height
                ).integral
            }

            var work = ci.cropped(to: cropRect)
                .transformed(by: CGAffineTransform(translationX: -cropRect.origin.x, y: -cropRect.origin.y))
            if settings.autoCrop, let nb2 = findForegroundNormBox(ciImage: work) {
                // Second pass: if a large empty margin (>22%) still remains on any side, tighten the crop
                if nb2.width < 0.78 || nb2.height < 0.78 {
                    let wExt = work.extent
                    let pad = CGFloat(settings.marginPercent / 100.0)
                    let padX = nb2.width * pad
                    let padY = nb2.height * pad
                    let x0 = max(0.0, nb2.minX - padX)
                    let y0 = max(0.0, nb2.minY - padY)
                    let x1 = min(1.0, nb2.maxX + padX)
                    let y1 = min(1.0, nb2.maxY + padY)
                    let r2 = CGRect(
                        x: wExt.origin.x + x0 * wExt.width,
                        y: wExt.origin.y + y0 * wExt.height,
                        width: (x1 - x0) * wExt.width,
                        height: (y1 - y0) * wExt.height
                    ).integral
                    if r2.width > 50 && r2.height > 50 {
                        work = work.cropped(to: r2)
                            .transformed(by: CGAffineTransform(translationX: -r2.origin.x, y: -r2.origin.y))
                    }
                }
            }
            if settings.enhance {
                work = enhanceFullRes(work)
            }

            if let data = encode(work, settings: settings) {
                let base = url.deletingPathExtension().lastPathComponent
                let dst = outDir.appendingPathComponent("\(base).\(settings.format.ext)")
                do {
                    try data.write(to: dst)
                    summary.processed += 1
                    minB = min(minB, data.count)
                    maxB = max(maxB, data.count)
                } catch {
                    summary.failed += 1
                }
            } else {
                summary.failed += 1
            }
        }
        progress(files.count, files.count, "Готово")
        if summary.processed > 0 {
            summary.minKB = Double(minB) / 1000.0
            summary.maxKB = Double(maxB) / 1000.0
        }
        return summary
    }

    func inspectImages(in folder: URL, settings: ProcessSettings) -> SizeCheckReport {
        let urls = collectImages(from: [folder])
        let maxBytes = max(10, settings.maxKB) * 1000
        let maxDim = max(100, settings.maxDim)
        var items: [SizeCheckItem] = []

        for url in urls {
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            var w = 0
            var h = 0
            if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
                let rawW = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
                let rawH = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
                let orient = (props[kCGImagePropertyOrientation] as? Int) ?? 1
                if orient >= 5 && orient <= 8 {
                    w = rawH; h = rawW
                } else {
                    w = rawW; h = rawH
                }
            }
            let overWeight = bytes > maxBytes
            let overDim = max(w, h) > maxDim
            items.append(SizeCheckItem(
                url: url,
                name: url.lastPathComponent,
                bytes: bytes,
                width: w,
                height: h,
                overWeight: overWeight,
                overDim: overDim
            ))
        }

        items.sort { a, b in
            if a.isIssue != b.isIssue { return a.isIssue && !b.isIssue }
            return a.bytes > b.bytes
        }

        return SizeCheckReport(folder: folder, maxKB: settings.maxKB, maxDim: settings.maxDim, items: items)
    }

    func fixOversizedInPlace(urls: [URL], settings: ProcessSettings) -> Int {
        var fixed = 0
        for url in urls {
            guard let ci = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { continue }
            var fixSettings = settings
            let ext = url.pathExtension.lowercased()
            if ext == "png" { fixSettings.format = .png }
            else if ext == "heic" || ext == "heif" { fixSettings.format = .heic }
            else { fixSettings.format = .jpeg }
            fixSettings.enhance = false
            if let data = encode(ci, settings: fixSettings) {
                if (try? data.write(to: url)) != nil {
                    fixed += 1
                }
            }
        }
        return fixed
    }
}

final class AppViewModel: ObservableObject {
    @Published var settings = ProcessSettings()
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

    private let processor = ImageProcessor()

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
        isProcessing = true
        doneCount = 0
        totalCount = files.count
        summary = nil

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let result = self.processor.process(files: files, settings: currentSettings) { done, total, name in
                DispatchQueue.main.async {
                    self.doneCount = done
                    self.totalCount = total
                    self.currentFileName = name
                }
            }
            DispatchQueue.main.async {
                self.isProcessing = false
                self.summary = result
            }
        }
    }

    func openOutputFolder() {
        if let folder = summary?.outputFolder {
            NSWorkspace.shared.open(folder)
        }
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
        VStack(spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("PhotoPrep")
                        .font(.title2.bold())
                    Text("Автоматическая обрезка, улучшение и сжатие фото")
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

            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(vm.isDropTargeted ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor))
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(
                        vm.isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.35),
                        style: StrokeStyle(lineWidth: 2, dash: [7, 5])
                    )

                VStack(spacing: 10) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 34))
                        .foregroundColor(vm.isDropTargeted ? .accentColor : .secondary)
                    Text("Перетащи сюда фото или папку")
                        .font(.headline)
                    Text("Поддерживаются HEIC, JPG, PNG, WebP • Оригиналы не изменяются")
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
            .frame(height: 155)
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

            GroupBox("Настройки") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 16) {
                        HStack(spacing: 6) {
                            Text("Макс. сторона:")
                            TextField("1000", value: $vm.settings.maxDim, format: .number)
                                .frame(width: 68)
                                .textFieldStyle(.roundedBorder)
                            Text("px").foregroundColor(.secondary)
                        }
                        HStack(spacing: 6) {
                            Text("Макс. вес:")
                            TextField("100", value: $vm.settings.maxKB, format: .number)
                                .frame(width: 62)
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
                    }

                    Divider()

                    HStack {
                        Toggle("Обрезать лишние поля вокруг товара", isOn: $vm.settings.autoCrop)
                        Spacer()
                        if vm.settings.autoCrop {
                            HStack(spacing: 6) {
                                Text("Отступ: \(Int(vm.settings.marginPercent))%")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Slider(value: $vm.settings.marginPercent, in: 0...15, step: 1)
                                    .frame(width: 100)
                            }
                        }
                    }

                    Toggle("Улучшить качество (свет, баланс белого, резкость)", isOn: $vm.settings.enhance)
                    Toggle("Запускать обработку автоматически при добавлении", isOn: $vm.settings.autoStart)
                }
                .padding(8)
            }

            if vm.isProcessing {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: Double(vm.doneCount), total: Double(max(1, vm.totalCount)))
                    HStack {
                        Text("Обработка: \(vm.doneCount) из \(vm.totalCount)")
                            .font(.subheadline.monospacedDigit())
                        Spacer()
                        Text(vm.currentFileName)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
            } else if let s = vm.summary {
                HStack(spacing: 12) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Готово: обработано \(s.processed) фото" + (s.failed > 0 ? " (ошибок: \(s.failed))" : ""))
                            .font(.headline)
                        if s.processed > 0 {
                            Text(String(format: "Вес: %.1f – %.1f КБ • Папка: %@", s.minKB, s.maxKB, s.outputFolder?.lastPathComponent ?? ""))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    if let outFolder = s.outputFolder {
                        Button("Проверить") { vm.runCheck(on: outFolder) }
                    }
                    Button("Открыть в Finder") { vm.openOutputFolder() }
                        .buttonStyle(.borderedProminent)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.green.opacity(0.10)))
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
        .padding(20)
        .frame(width: 560, height: 470)
        .sheet(isPresented: $vm.showCheckSheet) {
            CheckReportSheet(vm: vm)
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
                                .font(.system(.body, design: .default))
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
        .frame(width: 520, height: 420)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        let contentView = ContentView()
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 470),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "PhotoPrep"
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
