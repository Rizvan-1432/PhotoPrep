import Foundation
import AppKit
import Vision
import CoreImage
import CoreVideo
import ImageIO

final class CancellationToken {
    private let lock = NSLock()
    private var _cancelled = false
    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _cancelled
    }
    func cancel() {
        lock.lock(); _cancelled = true; lock.unlock()
    }
}

struct ForegroundAnalysis {
    let normBox: CGRect // CoreImage normalized coordinates (origin bottom-left)
    let maskImage: CIImage? // Full-res alpha mask if background removal requested
}

final class ImageProcessor {
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private let supportedExts: Set<String> = ["heic", "heif", "jpg", "jpeg", "png", "webp", "tif", "tiff", "bmp"]

    private func makeContext() -> CIContext {
        CIContext(options: [.useSoftwareRenderer: false])
    }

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

    private func analyzeForeground(ciImage: CIImage, needMask: Bool) -> ForegroundAnalysis? {
        let handler = VNImageRequestHandler(ciImage: ciImage, options: [:])
        if #available(macOS 14.0, *) {
            let req = VNGenerateForegroundInstanceMaskRequest()
            if (try? handler.perform([req])) != nil,
               let obs = req.results?.first, obs.allInstances.count > 0 {
                let mask = obs.instanceMask
                CVPixelBufferLockBaseAddress(mask, .readOnly)
                let mw = CVPixelBufferGetWidth(mask)
                let mh = CVPixelBufferGetHeight(mask)
                let bpr = CVPixelBufferGetBytesPerRow(mask)

                struct InstStat {
                    var count = 0
                    var minX = Int.max
                    var maxX = -1
                    var minY = Int.max
                    var maxY = -1
                }
                var stats: [UInt8: InstStat] = [:]
                if let base = CVPixelBufferGetBaseAddress(mask) {
                    let ptr = base.assumingMemoryBound(to: UInt8.self)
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
                }
                CVPixelBufferUnlockBaseAddress(mask, .readOnly)

                if let mainPair = stats.max(by: { $0.value.count < $1.value.count }), mainPair.value.count > 0 {
                    let main = mainPair.value
                    var selectedIds = IndexSet(integer: Int(mainPair.key))
                    var minX = main.minX, maxX = main.maxX, minY = main.minY, maxY = main.maxY
                    let gapX = Int(Double(mw) * 0.08)
                    let gapY = Int(Double(mh) * 0.08)

                    for (id, st) in stats {
                        if id == mainPair.key { continue }
                        guard Double(st.count) >= Double(main.count) * 0.22 else { continue }
                        let nearX = st.maxX >= main.minX - gapX && st.minX <= main.maxX + gapX
                        let nearY = st.maxY >= main.minY - gapY && st.minY <= main.maxY + gapY
                        let touchesEdge = st.minX <= 2 || st.maxX >= mw - 3 || st.minY <= 2 || st.maxY >= mh - 3
                        let mainTouchesSameEdge = (st.minX <= 2 && main.minX <= 2) ||
                                                  (st.maxX >= mw - 3 && main.maxX >= mw - 3) ||
                                                  (st.minY <= 2 && main.minY <= 2) ||
                                                  (st.maxY >= mh - 3 && main.maxY >= mh - 3)
                        if nearX && nearY && (!touchesEdge || mainTouchesSameEdge) {
                            selectedIds.insert(Int(id))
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
                        if rect.width * rect.height >= 0.04 {
                            var maskCI: CIImage? = nil
                            if needMask, let scaledPB = try? obs.generateScaledMaskForImage(forInstances: selectedIds, from: handler) {
                                var m = CIImage(cvPixelBuffer: scaledPB)
                                // Align mask extent with ciImage extent
                                let sx = ciImage.extent.width / max(1, m.extent.width)
                                let sy = ciImage.extent.height / max(1, m.extent.height)
                                if abs(sx - 1.0) > 0.001 || abs(sy - 1.0) > 0.001 {
                                    m = m.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                                }
                                m = m.transformed(by: CGAffineTransform(translationX: ciImage.extent.origin.x - m.extent.origin.x,
                                                                        y: ciImage.extent.origin.y - m.extent.origin.y))
                                maskCI = m.cropped(to: ciImage.extent)
                            }
                            return ForegroundAnalysis(normBox: rect, maskImage: maskCI)
                        }
                    }
                }
            }
        }
        let salReq = VNGenerateAttentionBasedSaliencyImageRequest()
        if (try? handler.perform([salReq])) != nil,
           let objs = salReq.results?.first?.salientObjects, !objs.isEmpty {
            let best = objs.max(by: { ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height) })!
            if best.boundingBox.width * best.boundingBox.height >= 0.05 {
                return ForegroundAnalysis(normBox: best.boundingBox, maskImage: nil)
            }
        }
        return nil
    }

    func applyRotation(_ image: CIImage, stepsCW: Int) -> CIImage {
        let s = ((stepsCW % 4) + 4) % 4
        var out = image
        switch s {
        case 1: out = image.oriented(.right)
        case 2: out = image.oriented(.down)
        case 3: out = image.oriented(.left)
        default: break
        }
        return out.transformed(by: CGAffineTransform(translationX: -out.extent.origin.x, y: -out.extent.origin.y))
    }

    private func applyBackground(_ image: CIImage, mask: CIImage?, mode: BackgroundMode) -> CIImage {
        guard mode != .keep, let mask = mask else { return image }
        let bg: CIImage
        switch mode {
        case .white:
            bg = CIImage(color: CIColor.white).cropped(to: image.extent)
        case .transparent:
            bg = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: image.extent)
        case .keep:
            return image
        }
        if let blend = CIFilter(name: "CIBlendWithMask") {
            blend.setValue(image, forKey: kCIInputImageKey)
            blend.setValue(bg, forKey: kCIInputBackgroundImageKey)
            blend.setValue(mask, forKey: kCIInputMaskImageKey)
            if let out = blend.outputImage {
                return out.cropped(to: image.extent)
            }
        }
        return image
    }

    private func fitToCanvas(_ image: CIImage, aspect: CanvasAspect, marginPercent: Double, transparent: Bool) -> CIImage {
        guard let targetRatio = aspect.ratio else { return image }
        let w = image.extent.width
        let h = image.extent.height
        guard w > 1 && h > 1 else { return image }

        let padFactor = 1.0 + CGFloat(max(0, marginPercent)) / 100.0 * 2.0
        let reqW = w * padFactor
        let reqH = h * padFactor

        var canvasW = reqW
        var canvasH = reqH
        if reqW / reqH > targetRatio {
            canvasW = reqW
            canvasH = ceil(reqW / targetRatio)
        } else {
            canvasH = reqH
            canvasW = ceil(reqH * targetRatio)
        }

        let canvasRect = CGRect(x: 0, y: 0, width: canvasW, height: canvasH)
        let bgColor = transparent ? CIColor(red: 0, green: 0, blue: 0, alpha: 0) : CIColor.white
        let bg = CIImage(color: bgColor).cropped(to: canvasRect)

        let dx = floor((canvasW - w) / 2.0) - image.extent.origin.x
        let dy = floor((canvasH - h) / 2.0) - image.extent.origin.y
        let positioned = image.transformed(by: CGAffineTransform(translationX: dx, y: dy))
        return positioned.composited(over: bg).cropped(to: canvasRect)
    }

    private func enhanceFullRes(_ input: CIImage, preserveAlpha: Bool) -> CIImage {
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
        if preserveAlpha {
            // Re-apply original alpha if any filter touched it
            return img.cropped(to: extent)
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

    private func encode(_ image: CIImage, settings: ProcessSettings, ctx: CIContext) -> (Data, Int, Int)? {
        let fmt = settings.effectiveFormat
        let rawMax = max(10, settings.maxKB) * 1000
        let maxBytes = max(8000, rawMax - 1500)
        let qKey = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        var dim = CGFloat(max(100, settings.maxDim))

        while dim >= 160 {
            let doSharpen = settings.enhance && (settings.backgroundMode != .transparent)
            let prepared = scaleImage(image, targetMaxDim: dim, sharpen: doSharpen).settingProperties([:])
            let w = Int(round(prepared.extent.width))
            let h = Int(round(prepared.extent.height))

            if fmt == .png {
                // PNG is lossless: keep full requested resolution (maxDim) so quality is never crushed to tiny thumbnails
                if let d = ctx.pngRepresentation(of: prepared, format: .RGBA8, colorSpace: srgb, options: [:]) {
                    return (d, w, h)
                }
                return nil
            }

            func encodeAt(_ q: Double) -> Data? {
                if fmt == .heic {
                    return ctx.heifRepresentation(of: prepared, format: .RGBA8, colorSpace: srgb, options: [qKey: q])
                } else {
                    return ctx.jpegRepresentation(of: prepared, colorSpace: srgb, options: [qKey: q])
                }
            }

            if let d88 = encodeAt(0.88), d88.count <= maxBytes {
                return (d88, w, h)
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
            if let b = best { return (b, w, h) }
            dim -= 60
        }
        return nil
    }

    private func cropWithPad(_ image: CIImage, normBox: CGRect, marginPercent: Double) -> CIImage {
        let ext = image.extent
        let pad = CGFloat(marginPercent / 100.0)
        let padX = normBox.width * pad
        let padY = normBox.height * pad
        let x0 = max(0.0, normBox.minX - padX)
        let y0 = max(0.0, normBox.minY - padY)
        let x1 = min(1.0, normBox.maxX + padX)
        let y1 = min(1.0, normBox.maxY + padY)
        let r = CGRect(
            x: ext.origin.x + x0 * ext.width,
            y: ext.origin.y + y0 * ext.height,
            width: (x1 - x0) * ext.width,
            height: (y1 - y0) * ext.height
        ).integral
        guard r.width > 30 && r.height > 30 else { return image }
        return image.cropped(to: r)
            .transformed(by: CGAffineTransform(translationX: -r.origin.x, y: -r.origin.y))
    }

    func processSingle(
        sourceURL: URL,
        outputURL: URL,
        settings: ProcessSettings,
        rotationSteps: Int = 0,
        customNormCropTopLeft: CGRect? = nil
    ) -> ProcessedItem? {
        guard let rawCI = CIImage(contentsOf: sourceURL, options: [.applyOrientationProperty: true]) else {
            return nil
        }
        let ctx = makeContext()
        var work = applyRotation(rawCI, stepsCW: rotationSteps)
        let needMask = (settings.backgroundMode != .keep)

        if let customTL = customNormCropTopLeft {
            let ciNorm = CGRect(
                x: max(0, min(1, customTL.origin.x)),
                y: max(0, min(1, 1.0 - customTL.origin.y - customTL.height)),
                width: max(0.05, min(1, customTL.width)),
                height: max(0.05, min(1, customTL.height))
            )
            work = cropWithPad(work, normBox: ciNorm, marginPercent: 0)
            let maskImg = needMask ? analyzeForeground(ciImage: work, needMask: true)?.maskImage : nil
            if settings.enhance {
                work = enhanceFullRes(work, preserveAlpha: false)
            }
            if needMask {
                work = applyBackground(work, mask: maskImg, mode: settings.backgroundMode)
            }
        } else if settings.autoCrop || needMask {
            if let fg = analyzeForeground(ciImage: work, needMask: needMask) {
                let pad = (settings.canvasAspect == .original) ? settings.marginPercent : 0.5
                var croppedMask = fg.maskImage
                if settings.autoCrop {
                    let ext = work.extent
                    let p = CGFloat(pad / 100.0)
                    let px = fg.normBox.width * p
                    let py = fg.normBox.height * p
                    let x0 = max(0.0, fg.normBox.minX - px)
                    let y0 = max(0.0, fg.normBox.minY - py)
                    let x1 = min(1.0, fg.normBox.maxX + px)
                    let y1 = min(1.0, fg.normBox.maxY + py)
                    let r = CGRect(
                        x: ext.origin.x + x0 * ext.width,
                        y: ext.origin.y + y0 * ext.height,
                        width: (x1 - x0) * ext.width,
                        height: (y1 - y0) * ext.height
                    ).integral
                    if r.width > 30 && r.height > 30 {
                        work = work.cropped(to: r)
                            .transformed(by: CGAffineTransform(translationX: -r.origin.x, y: -r.origin.y))
                        if let m = croppedMask {
                            croppedMask = m.cropped(to: r)
                                .transformed(by: CGAffineTransform(translationX: -r.origin.x, y: -r.origin.y))
                        }
                    }
                    // Second pass if large empty margin remains (when keeping background)
                    if settings.backgroundMode == .keep, let fg2 = analyzeForeground(ciImage: work, needMask: false) {
                        if fg2.normBox.width < 0.78 || fg2.normBox.height < 0.78 {
                            work = cropWithPad(work, normBox: fg2.normBox, marginPercent: pad)
                        }
                    }
                }
                if settings.enhance {
                    work = enhanceFullRes(work, preserveAlpha: false)
                }
                if needMask {
                    work = applyBackground(work, mask: croppedMask, mode: settings.backgroundMode)
                }
            } else if settings.enhance {
                work = enhanceFullRes(work, preserveAlpha: false)
            }
        } else if settings.enhance {
            work = enhanceFullRes(work, preserveAlpha: false)
        }

        if settings.canvasAspect != .original {
            work = fitToCanvas(
                work,
                aspect: settings.canvasAspect,
                marginPercent: settings.marginPercent,
                transparent: settings.backgroundMode == .transparent
            )
        }

        guard let (data, w, h) = encode(work, settings: settings, ctx: ctx) else { return nil }
        do {
            try data.write(to: outputURL)
            return ProcessedItem(
                sourceURL: sourceURL,
                outputURL: outputURL,
                outputBytes: data.count,
                outputWidth: w,
                outputHeight: h,
                rotationSteps: rotationSteps,
                customNormCrop: customNormCropTopLeft
            )
        } catch {
            return nil
        }
    }

    func processBatch(
        files: [URL],
        settings: ProcessSettings,
        cancelToken: CancellationToken,
        progress: @escaping (Int, Int, String) -> Void
    ) -> ProcessSummary {
        guard let first = files.first else { return ProcessSummary() }
        let parentDir = first.deletingLastPathComponent()
        let fmt = settings.effectiveFormat
        let outDir = parentDir.appendingPathComponent("prepared_\(fmt.ext)", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let lock = NSLock()
        var doneCount = 0
        var failedCount = 0
        var results: [(Int, ProcessedItem)] = []

        let group = DispatchGroup()
        let sem = DispatchSemaphore(value: 4) // 4 concurrent workers on Apple Silicon
        let queue = DispatchQueue(label: "local.rizvan.photoprep.workers", qos: .userInitiated, attributes: .concurrent)

        for (idx, url) in files.enumerated() {
            if cancelToken.isCancelled { break }
            sem.wait()
            if cancelToken.isCancelled {
                sem.signal()
                break
            }
            group.enter()
            queue.async {
                defer {
                    sem.signal()
                    group.leave()
                }
                if cancelToken.isCancelled { return }
                let base = url.deletingPathExtension().lastPathComponent
                let dst = outDir.appendingPathComponent("\(base).\(fmt.ext)")
                let item = self.processSingle(sourceURL: url, outputURL: dst, settings: settings)
                lock.lock()
                doneCount += 1
                let curDone = doneCount
                if let item = item {
                    results.append((idx, item))
                } else {
                    failedCount += 1
                }
                lock.unlock()
                progress(curDone, files.count, url.lastPathComponent)
            }
        }

        group.wait()
        let ordered = results.sorted(by: { $0.0 < $1.0 }).map { $0.1 }
        var summary = ProcessSummary(
            processed: ordered.count,
            failed: failedCount,
            cancelled: cancelToken.isCancelled,
            outputFolder: outDir,
            items: ordered
        )
        if let minB = ordered.map({ $0.outputBytes }).min(),
           let maxB = ordered.map({ $0.outputBytes }).max() {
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
            items.append(SizeCheckItem(
                url: url,
                name: url.lastPathComponent,
                bytes: bytes,
                width: w,
                height: h,
                overWeight: bytes > maxBytes,
                overDim: max(w, h) > maxDim
            ))
        }

        items.sort { a, b in
            if a.isIssue != b.isIssue { return a.isIssue && !b.isIssue }
            return a.bytes > b.bytes
        }
        return SizeCheckReport(folder: folder, maxKB: settings.maxKB, maxDim: settings.maxDim, items: items)
    }

    func fixOversizedInPlace(urls: [URL], settings: ProcessSettings) -> Int {
        let ctx = makeContext()
        var fixed = 0
        for url in urls {
            guard let ci = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { continue }
            var fixSettings = settings
            let ext = url.pathExtension.lowercased()
            if ext == "png" { fixSettings.format = .png }
            else if ext == "heic" || ext == "heif" { fixSettings.format = .heic }
            else { fixSettings.format = .jpeg }
            fixSettings.backgroundMode = .keep
            fixSettings.enhance = false
            if let (data, _, _) = encode(ci, settings: fixSettings, ctx: ctx) {
                if (try? data.write(to: url)) != nil { fixed += 1 }
            }
        }
        return fixed
    }
}
