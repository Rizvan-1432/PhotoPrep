import Foundation
import CoreGraphics

enum OutputFormat: String, CaseIterable, Identifiable, Codable {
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

enum BackgroundMode: String, CaseIterable, Identifiable, Codable {
    case keep = "Оставить"
    case white = "Белый фон"
    case transparent = "Прозрачный"
    var id: String { rawValue }
}

enum CanvasAspect: String, CaseIterable, Identifiable, Codable {
    case original = "Как есть"
    case square = "Квадрат 1:1"
    case portrait34 = "Карточка 3:4"
    var id: String { rawValue }

    var ratio: CGFloat? {
        switch self {
        case .original: return nil
        case .square: return 1.0
        case .portrait34: return 3.0 / 4.0
        }
    }
}

struct ProcessSettings: Codable, Equatable {
    var maxDim: Int = 1000
    var maxKB: Int = 100
    var format: OutputFormat = .jpeg
    var autoCrop: Bool = true
    var marginPercent: Double = 3.0
    var enhance: Bool = true
    var autoStart: Bool = false
    var backgroundMode: BackgroundMode = .keep
    var canvasAspect: CanvasAspect = .original

    var effectiveFormat: OutputFormat {
        backgroundMode == .transparent ? .png : format
    }

    static let defaultsKey = "PhotoPrep.ProcessSettings.v2"

    static func load() -> ProcessSettings {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(ProcessSettings.self, from: data) else {
            return ProcessSettings()
        }
        return decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

struct AppPreset: Identifiable {
    let id: String
    let title: String
    let icon: String
    let settings: ProcessSettings

    static let all: [AppPreset] = [
        AppPreset(
            id: "web100",
            title: "Сайт ≤100 КБ",
            icon: "globe",
            settings: ProcessSettings(
                maxDim: 1000, maxKB: 100, format: .jpeg,
                autoCrop: true, marginPercent: 3, enhance: true,
                autoStart: false, backgroundMode: .keep, canvasAspect: .original
            )
        ),
        AppPreset(
            id: "catalog11",
            title: "Каталог 1:1",
            icon: "square",
            settings: ProcessSettings(
                maxDim: 1000, maxKB: 100, format: .jpeg,
                autoCrop: true, marginPercent: 5, enhance: true,
                autoStart: false, backgroundMode: .white, canvasAspect: .square
            )
        ),
        AppPreset(
            id: "mp34",
            title: "Маркетплейс 3:4",
            icon: "rectangle.portrait",
            settings: ProcessSettings(
                maxDim: 1200, maxKB: 250, format: .jpeg,
                autoCrop: true, marginPercent: 4, enhance: true,
                autoStart: false, backgroundMode: .white, canvasAspect: .portrait34
            )
        ),
        AppPreset(
            id: "pngcutout",
            title: "Без фона PNG",
            icon: "sparkles",
            settings: ProcessSettings(
                maxDim: 1000, maxKB: 350, format: .png,
                autoCrop: true, marginPercent: 3, enhance: true,
                autoStart: false, backgroundMode: .transparent, canvasAspect: .original
            )
        )
    ]
}

struct ProcessedItem: Identifiable {
    let id = UUID()
    let sourceURL: URL
    var outputURL: URL
    var outputBytes: Int
    var outputWidth: Int
    var outputHeight: Int
    var rotationSteps: Int = 0 // 0, 1 (90 CW), 2 (180), 3 (270 CW)
    var customNormCrop: CGRect? = nil // normalized in top-left UI coordinates [0..1]
    var kbSI: Double { Double(outputBytes) / 1000.0 }
}

struct ProcessSummary {
    var processed: Int = 0
    var failed: Int = 0
    var cancelled: Bool = false
    var minKB: Double = 0
    var maxKB: Double = 0
    var outputFolder: URL?
    var items: [ProcessedItem] = []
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
