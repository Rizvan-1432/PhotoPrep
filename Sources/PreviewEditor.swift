import SwiftUI
import AppKit
import CoreImage

enum PreviewMode: String, CaseIterable, Identifiable {
    case after = "Результат"
    case before = "До (оригинал)"
    case crop = "Правка рамки"
    var id: String { rawValue }
}

final class PreviewEditorViewModel: ObservableObject {
    @Published var selectedIndex: Int = 0
    @Published var mode: PreviewMode = .after
    @Published var sourceImage: NSImage? = nil
    @Published var outputImage: NSImage? = nil
    @Published var cropRect: CGRect = CGRect(x: 0.05, y: 0.05, width: 0.90, height: 0.90)
    @Published var rotationSteps: Int = 0
    @Published var isSaving = false
    @Published var statusMessage: String? = nil

    private let processor = ImageProcessor()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    weak var appVM: AppViewModel?

    init(appVM: AppViewModel) {
        self.appVM = appVM
        loadCurrent()
    }

    var items: [ProcessedItem] {
        appVM?.summary?.items ?? []
    }

    var currentItem: ProcessedItem? {
        guard selectedIndex >= 0 && selectedIndex < items.count else { return nil }
        return items[selectedIndex]
    }

    func select(_ idx: Int) {
        guard idx >= 0 && idx < items.count else { return }
        selectedIndex = idx
        statusMessage = nil
        loadCurrent()
    }

    func loadCurrent() {
        guard let item = currentItem else {
            sourceImage = nil
            outputImage = nil
            return
        }
        rotationSteps = item.rotationSteps
        cropRect = item.customNormCrop ?? CGRect(x: 0.05, y: 0.05, width: 0.90, height: 0.90)
        loadImages(for: item, rotation: rotationSteps)
    }

    private func loadImages(for item: ProcessedItem, rotation: Int) {
        // Load output image from disk without NSImage cache
        if let outData = try? Data(contentsOf: item.outputURL) {
            outputImage = NSImage(data: outData)
        } else {
            outputImage = nil
        }

        // Load rotated source preview
        if let rawCI = CIImage(contentsOf: item.sourceURL, options: [.applyOrientationProperty: true]) {
            let rotated = processor.applyRotation(rawCI, stepsCW: rotation)
            let maxPreview: CGFloat = 1200
            let scale = min(1.0, maxPreview / max(rotated.extent.width, rotated.extent.height))
            let previewCI = scale < 1.0
                ? rotated.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                : rotated
            if let cg = ciContext.createCGImage(previewCI, from: previewCI.extent) {
                sourceImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
    }

    func rotate(deltaCW: Int) {
        guard let item = currentItem else { return }
        rotationSteps = ((rotationSteps + deltaCW) % 4 + 4) % 4
        cropRect = CGRect(x: 0.05, y: 0.05, width: 0.90, height: 0.90)
        statusMessage = "Повёрнуто — нажми «Сохранить кадр»"
        loadImages(for: item, rotation: rotationSteps)
    }

    func resetCrop() {
        cropRect = CGRect(x: 0.05, y: 0.05, width: 0.90, height: 0.90)
        statusMessage = "Рамка сброшена"
    }

    func saveCurrent(useCustomCrop: Bool) {
        guard let appVM = appVM, let item = currentItem, !isSaving else { return }
        let idx = selectedIndex
        let settings = appVM.settings
        let rot = rotationSteps
        let crop: CGRect? = useCustomCrop ? cropRect : nil

        isSaving = true
        statusMessage = "Пересохраняю…"

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let updated = self.processor.processSingle(
                sourceURL: item.sourceURL,
                outputURL: item.outputURL,
                settings: settings,
                rotationSteps: rot,
                customNormCropTopLeft: crop
            )
            DispatchQueue.main.async {
                self.isSaving = false
                if let updated = updated {
                    appVM.updateProcessedItem(at: idx, with: updated)
                    self.loadImages(for: updated, rotation: rot)
                    self.mode = .after
                    self.statusMessage = String(format: "Сохранено: %d×%d px • %.1f КБ", updated.outputWidth, updated.outputHeight, updated.kbSI)
                } else {
                    self.statusMessage = "Ошибка сохранения"
                }
            }
        }
    }
}

struct InteractiveCropCanvas: View {
    let image: NSImage
    @ObservedObject var editorVM: PreviewEditorViewModel

    var body: some View {
        GeometryReader { geo in
            let fitted = fittedRect(imageSize: image.size, in: geo.size)
            ZStack(alignment: .topLeading) {
                Image(nsImage: image)
                    .resizable()
                    .frame(width: fitted.width, height: fitted.height)
                    .position(x: fitted.midX, y: fitted.midY)

                let rx = fitted.minX + editorVM.cropRect.minX * fitted.width
                let ry = fitted.minY + editorVM.cropRect.minY * fitted.height
                let rw = editorVM.cropRect.width * fitted.width
                let rh = editorVM.cropRect.height * fitted.height

                // Dimmed outer area
                Path { path in
                    path.addRect(fitted)
                    path.addRect(CGRect(x: rx, y: ry, width: rw, height: rh))
                }
                .fill(Color.black.opacity(0.45), style: FillStyle(eoFill: true))

                // Crop rectangle border
                Rectangle()
                    .stroke(Color.yellow, lineWidth: 2)
                    .frame(width: max(8, rw), height: max(8, rh))
                    .position(x: rx + rw / 2, y: ry + rh / 2)

                // Four draggable corner handles
                cornerHandle(x: rx, y: ry, fitted: fitted, corner: 0)
                cornerHandle(x: rx + rw, y: ry, fitted: fitted, corner: 1)
                cornerHandle(x: rx, y: ry + rh, fitted: fitted, corner: 2)
                cornerHandle(x: rx + rw, y: ry + rh, fitted: fitted, corner: 3)
            }
        }
    }

    private func cornerHandle(x: CGFloat, y: CGFloat, fitted: CGRect, corner: Int) -> some View {
        Circle()
            .fill(Color.yellow)
            .overlay(Circle().stroke(Color.black.opacity(0.6), lineWidth: 1.5))
            .frame(width: 16, height: 16)
            .position(x: x, y: y)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        let nx = max(0, min(1, (val.location.x - fitted.minX) / max(1, fitted.width)))
                        let ny = max(0, min(1, (val.location.y - fitted.minY) / max(1, fitted.height)))
                        var r = editorVM.cropRect
                        let minSize: CGFloat = 0.08
                        switch corner {
                        case 0: // top-left
                            let newX = min(nx, r.maxX - minSize)
                            let newY = min(ny, r.maxY - minSize)
                            r = CGRect(x: newX, y: newY, width: r.maxX - newX, height: r.maxY - newY)
                        case 1: // top-right
                            let newMaxX = max(nx, r.minX + minSize)
                            let newY = min(ny, r.maxY - minSize)
                            r = CGRect(x: r.minX, y: newY, width: newMaxX - r.minX, height: r.maxY - newY)
                        case 2: // bottom-left
                            let newX = min(nx, r.maxX - minSize)
                            let newMaxY = max(ny, r.minY + minSize)
                            r = CGRect(x: newX, y: r.minY, width: r.maxX - newX, height: newMaxY - r.minY)
                        default: // bottom-right
                            let newMaxX = max(nx, r.minX + minSize)
                            let newMaxY = max(ny, r.minY + minSize)
                            r = CGRect(x: r.minX, y: r.minY, width: newMaxX - r.minX, height: newMaxY - r.minY)
                        }
                        editorVM.cropRect = r
                    }
            )
    }

    private func fittedRect(imageSize: NSSize, in container: CGSize) -> CGRect {
        guard imageSize.width > 0 && imageSize.height > 0 && container.width > 0 && container.height > 0 else {
            return .zero
        }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(x: (container.width - w) / 2, y: (container.height - h) / 2, width: w, height: h)
    }
}

struct PreviewEditorSheet: View {
    @ObservedObject var appVM: AppViewModel
    @ObservedObject var editorVM: PreviewEditorViewModel

    var body: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 12) {
                Text("Предпросмотр и правка")
                    .font(.title3.bold())
                Spacer()
                Picker("", selection: $editorVM.mode) {
                    ForEach(PreviewMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 310)
                Spacer()
                Button("Готово") {
                    appVM.showPreviewSheet = false
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            HStack(spacing: 0) {
                // Left file list
                List(Array(editorVM.items.enumerated()), id: \.element.id) { idx, item in
                    Button {
                        editorVM.select(idx)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.outputURL.lastPathComponent)
                                    .font(.subheadline)
                                    .lineLimit(1)
                                Text(String(format: "%d×%d • %.1f КБ", item.outputWidth, item.outputHeight, item.kbSI))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 4)
                        .padding(.horizontal, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(idx == editorVM.selectedIndex ? Color.accentColor.opacity(0.18) : Color.clear)
                        )
                    }
                    .buttonStyle(.plain)
                }
                .frame(width: 215)

                Divider()

                // Right canvas + controls
                VStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color(nsColor: .underPageBackgroundColor))

                        if editorVM.mode == .after, let img = editorVM.outputImage {
                            Image(nsImage: img)
                                .resizable()
                                .scaledToFit()
                                .padding(12)
                        } else if editorVM.mode == .before, let img = editorVM.sourceImage {
                            Image(nsImage: img)
                                .resizable()
                                .scaledToFit()
                                .padding(12)
                        } else if editorVM.mode == .crop, let img = editorVM.sourceImage {
                            InteractiveCropCanvas(image: img, editorVM: editorVM)
                                .padding(12)
                        } else {
                            Text("Нет изображения")
                                .foregroundColor(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    HStack(spacing: 10) {
                        Button {
                            editorVM.rotate(deltaCW: -1)
                        } label: {
                            Label("-90°", systemImage: "rotate.left")
                        }
                        .disabled(editorVM.isSaving)

                        Button {
                            editorVM.rotate(deltaCW: 1)
                        } label: {
                            Label("+90°", systemImage: "rotate.right")
                        }
                        .disabled(editorVM.isSaving)

                        if editorVM.mode == .crop {
                            Button("Сбросить рамку") {
                                editorVM.resetCrop()
                            }
                            .disabled(editorVM.isSaving)
                        }

                        Spacer()

                        if let msg = editorVM.statusMessage {
                            Text(msg)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else if let cur = editorVM.currentItem {
                            Text(String(format: "%d×%d px • %.1f КБ", cur.outputWidth, cur.outputHeight, cur.kbSI))
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }

                        Button(editorVM.isSaving ? "Сохраняю…" : "Сохранить кадр") {
                            editorVM.saveCurrent(useCustomCrop: editorVM.mode == .crop)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(editorVM.isSaving || editorVM.currentItem == nil)
                    }
                }
                .padding(14)
            }
        }
        .frame(width: 860, height: 600)
    }
}
