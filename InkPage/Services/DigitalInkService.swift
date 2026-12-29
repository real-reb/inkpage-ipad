import Foundation
import MLKitDigitalInkRecognition

/// Google ML Kit Digital Ink recognition for Chinese handwriting.
/// Feeds stroke trajectories (not images) to the zh-Hani model, which is
/// seeded in the app bundle (or downloaded on first use) and works offline.
final class DigitalInkService {
    static let english = DigitalInkService()
    static let shared = DigitalInkService()

    private var recognizer: DigitalInkRecognizer?
    private var model: DigitalInkRecognitionModel?
    private var downloadContinuation: CheckedContinuation<Bool, Never>?
    private var observers: [NSObjectProtocol] = []

    private init() {}

    /// Copy a model seed bundled in the app (downloaded at build time in CI)
    /// into the app container so recognition works offline immediately.
    static func installBundledModelSeedIfNeeded() {
        guard let seedRoot = Bundle.main.url(
            forResource: "MLKitModelSeed", withExtension: nil) else { return }
        let fm = FileManager.default
        let home = URL(fileURLWithPath: NSHomeDirectory())
        guard let enumerator = fm.enumerator(
            at: seedRoot, includingPropertiesForKeys: [.isDirectoryKey])
        else { return }
        for case let file as URL in enumerator {
            let isDir = (try? file.resourceValues(
                forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir { continue }
            let relative = file.path.replacingOccurrences(
                of: seedRoot.path + "/", with: "")
            let destination = home.appendingPathComponent(relative)
            if fm.fileExists(atPath: destination.path) { continue }
            try? fm.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try? fm.copyItem(at: file, to: destination)
        }
    }

    /// Group strokes into spatial text lines by vertical overlap AND horizontal
    /// proximity so distant clusters on an infinite whiteboard stay separate.
    static func lines(from strokes: [InkStroke]) -> [[InkStroke]] {
        // Sorting by a stable row key avoids a non-transitive "within 12pt" comparator.
        let boxes = strokes.map { InkGeometry.strokeBounds($0) }
        let sorted = strokes.indices.filter { !boxes[$0].isNull }.sorted {
            let a = boxes[$0], b = boxes[$1]
            let rowA = floor(a.minY / 12), rowB = floor(b.minY / 12)
            if rowA != rowB { return rowA < rowB }
            return a.minX < b.minX
        }
        var lines: [[Int]] = []
        var lineBounds: [CGRect] = []
        for stroke in sorted {
            let bounds = boxes[stroke]
            if let index = lineBounds.firstIndex(where: { existing in
                let overlapY = min(existing.maxY, bounds.maxY)
                    - max(existing.minY, bounds.minY)
                let minH = max(8, min(existing.height, bounds.height))
                guard overlapY > minH * 0.32 else { return false }
                let gapX = max(0, max(existing.minX - bounds.maxX, bounds.minX - existing.maxX))
                let maxGap = max(180, max(existing.height, bounds.height) * 3.5)
                return gapX <= maxGap
            }) {
                lines[index].append(stroke)
                lineBounds[index] = lineBounds[index].union(bounds)
            } else {
                lines.append([stroke])
                lineBounds.append(bounds)
            }
        }
        return lines.map { line in
            line.sorted { strokes[$0].createdAt < strokes[$1].createdAt }.map { strokes[$0] }
        }
    }

    static func lineBounds(_ line: [InkStroke]) -> CGRect {
        line.map { InkGeometry.strokeBounds($0) }
            .reduce(CGRect.null) { $0.union($1) }
    }

    private func makeModel() -> DigitalInkRecognitionModel? {
        if let model { return model }
        for tag in (self === Self.english ? ["en-US","en"] : ["zh-Hani-CN", "zh-Hani", "zh-CN"]) {
            if let identifier = DigitalInkRecognitionModelIdentifier(
                forLanguageTag: tag) {
                let created = DigitalInkRecognitionModel(
                    modelIdentifier: identifier)
                model = created
                return created
            }
        }
        return nil
    }

    var isModelReady: Bool {
        guard let model = makeModel() else { return false }
        return ModelManager.modelManager().isModelDownloaded(model)
    }

    @MainActor func ensureModelDownloaded() async -> Bool {
        guard let model = makeModel() else { return false }
        let manager = ModelManager.modelManager()
        if manager.isModelDownloaded(model) { return true }
        if downloadContinuation != nil { return false }
        return await withCheckedContinuation { continuation in
            downloadContinuation = continuation
            let center = NotificationCenter.default
            let success = center.addObserver(
                forName: Notification.Name("MLKModelDownloadDidSucceedNotification"),
                object: nil, queue: .main) { [weak self] _ in
                if ModelManager.modelManager().isModelDownloaded(model) { self?.finishDownload(true) }
            }
            let failure = center.addObserver(
                forName: Notification.Name("MLKModelDownloadDidFailNotification"),
                object: nil, queue: .main) { [weak self] _ in
                self?.finishDownload(false)
            }
            observers = [success, failure]
            let conditions = ModelDownloadConditions(
                allowsCellularAccess: true,
                allowsBackgroundDownloading: true)
            manager.download(model, conditions: conditions)
            let timeout: Double = (self === Self.english) ? 6.0 : 15.0
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.finishDownload(
                    ModelManager.modelManager().isModelDownloaded(model))
            }
        }
    }

    private func finishDownload(_ success: Bool) {
        guard let continuation = downloadContinuation else { return }
        downloadContinuation = nil
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers = []
        continuation.resume(returning: success)
    }

    private func makeRecognizer() -> DigitalInkRecognizer? {
        if let recognizer { return recognizer }
        guard let model = makeModel() else { return nil }
        let options = DigitalInkRecognizerOptions(model: model)
        let created = DigitalInkRecognizer.digitalInkRecognizer(options: options)
        recognizer = created
        return created
    }

    /// Recognize one line of strokes. Normalizes coordinates relative to `lineBounds`
    /// so recognition works identically even at negative or huge infinite-whiteboard coordinates.
    func recognizeLine(_ strokes: [InkStroke], math: Bool = false) async -> String? {
        guard await ensureModelDownloaded(),
              let recognizer = makeRecognizer() else { return nil }
        let bounds = Self.lineBounds(strokes)
        let originX = bounds.isNull ? 0 : bounds.minX - 20
        let originY = bounds.isNull ? 0 : bounds.minY - 20
        var lastTime = -1
        let inkStrokes = strokes.compactMap { stroke -> Stroke? in
            guard !stroke.points.isEmpty else { return nil }
            let base = lastTime + 25
            return Stroke(points: stroke.points.map { point in
                lastTime = max(lastTime + 1,base + Int(max(0,point.time)*1000))
                return StrokePoint(x: Float(point.x - originX),
                            y: Float(point.y - originY),
                            t: lastTime)
            })
        }
        guard !inkStrokes.isEmpty else { return nil }
        let ink = Ink(strokes: inkStrokes)
        let context = DigitalInkRecognitionContext(
            preContext: "",
            writingArea: WritingArea(width: Float(max(40, bounds.width) + 40),
                                     height: Float(max(40, bounds.height) + 40)))
        return await withCheckedContinuation { continuation in
            recognizer.recognize(ink: ink, context: context) { result, _ in
                let options = result?.candidates.prefix(8).map(\.text) ?? []
                if math {
                    // Prefer clean ASCII/math-symbol candidates free of CJK hallucinations.
                    let cleanMath = options.first { cand in
                        !cand.isEmpty
                            && cand.range(of: "[\\u4E00-\\u9FFF]", options: .regularExpression) == nil
                            && cand.range(of: "^[A-Za-z0-9+\\-*/=()\\[\\]{}.,^_×÷±√ππα-ωΑ-Ω\\s]+$", options: .regularExpression) != nil
                    }
                    let nonCJK = options.first {
                        !$0.isEmpty && $0.range(of: "[一-鿿]", options: .regularExpression) == nil
                    }
                    continuation.resume(returning: cleanMath ?? nonCJK ?? options.first)
                } else {
                    continuation.resume(returning: options.first)
                }
            }
        }
    }

    /// Recognize multiple lines, joined with newlines.
    func recognize(strokes: [InkStroke]) async -> String? {
        var texts: [String] = []
        for line in Self.lines(from: strokes) {
            if let text = await recognizeLine(line), !text.isEmpty {
                texts.append(text)
            }
        }
        return texts.isEmpty ? nil : texts.joined(separator: "\n")
    }
}
