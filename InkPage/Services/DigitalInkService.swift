import Foundation
import MLKitDigitalInkRecognition

/// Google ML Kit Digital Ink recognition for Chinese handwriting.
/// Feeds stroke trajectories (not images) to the zh-Hani model, which is
/// downloaded on first use (~20 MB) and then works fully offline.
final class DigitalInkService {
    static let shared = DigitalInkService()

    private var recognizer: MLKDigitalInkRecognizer?
    private var model: MLKDigitalInkRecognitionModel?
    private var downloadContinuation: CheckedContinuation<Bool, Never>?
    private var observers: [NSObjectProtocol] = []

    private init() {}

    /// Group strokes into text lines by vertical overlap, top to bottom.
    static func lines(from strokes: [InkStroke]) -> [[InkStroke]] {
        let sorted = strokes.sorted {
            InkGeometry.strokeBounds($0).minY < InkGeometry.strokeBounds($1).minY
        }
        var lines: [[InkStroke]] = []
        var lineBounds: [CGRect] = []
        for stroke in sorted {
            let bounds = InkGeometry.strokeBounds(stroke)
            if let index = lineBounds.firstIndex(where: { existing in
                let overlap = min(existing.maxY, bounds.maxY)
                    - max(existing.minY, bounds.minY)
                return overlap > min(existing.height, bounds.height) * 0.35
            }) {
                lines[index].append(stroke)
                lineBounds[index] = lineBounds[index].union(bounds)
            } else {
                lines.append([stroke])
                lineBounds.append(bounds)
            }
        }
        return lines.map { $0.sorted {
            InkGeometry.strokeBounds($0).minX < InkGeometry.strokeBounds($1).minX
        } }
    }

    static func lineBounds(_ line: [InkStroke]) -> CGRect {
        line.map { InkGeometry.strokeBounds($0) }
            .reduce(CGRect.null) { $0.union($1) }
    }

    private func makeModel() -> MLKDigitalInkRecognitionModel? {
        if let model { return model }
        for tag in ["zh-Hani-CN", "zh-Hani", "zh-CN"] {
            if let identifier = MLKMLKDigitalInkRecognitionModelIdentifier(
                forLanguageTag: tag) {
                let created = MLKDigitalInkRecognitionModel(
                    modelIdentifier: identifier)
                model = created
                return created
            }
        }
        return nil
    }

    func ensureModelDownloaded() async -> Bool {
        guard let model = makeModel() else { return false }
        let manager = MLKModelManager.modelManager()
        if manager.isModelDownloaded(model) { return true }
        return await withCheckedContinuation { continuation in
            downloadContinuation = continuation
            let center = NotificationCenter.default
            let success = center.addObserver(
                forName: Notification.Name("MLKModelDownloadDidSucceedNotification"),
                object: nil, queue: .main) { [weak self] _ in
                self?.finishDownload(true)
            }
            let failure = center.addObserver(
                forName: Notification.Name("MLKModelDownloadDidFailNotification"),
                object: nil, queue: .main) { [weak self] _ in
                self?.finishDownload(false)
            }
            observers = [success, failure]
            let conditions = MLKModelDownloadConditions(
                allowsCellularAccess: true,
                allowsBackgroundDownloading: true)
            manager.download(model, conditions: conditions)
            // Safety timeout so search never hangs forever.
            DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in
                self?.finishDownload(
                    MLKModelManager.modelManager().isModelDownloaded(model))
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

    private func makeRecognizer() -> MLKDigitalInkRecognizer? {
        if let recognizer { return recognizer }
        guard let model = makeModel() else { return nil }
        let options = MLKMLKDigitalInkRecognizerOptions(model: model)
        let created = MLKDigitalInkRecognizer.digitalInkRecognizer(options: options)
        recognizer = created
        return created
    }

    /// Recognize one line of strokes. Returns candidate text or nil.
    func recognizeLine(_ strokes: [InkStroke]) async -> String? {
        guard await ensureModelDownloaded(),
              let recognizer = makeRecognizer() else { return nil }
        let inkStrokes = strokes.map { stroke in
            MLKStroke(points: stroke.points.map { point in
                MLKStrokePoint(x: Float(point.x), y: Float(point.y),
                            t: Int(point.time * 1000))
            })
        }
        let ink = MLKInk(strokes: inkStrokes)
        let bounds = Self.lineBounds(strokes)
        let context = MLKDigitalInkRecognitionContext(
            preContext: "",
            writingArea: MLKWritingArea(width: Float(bounds.width + 40),
                                     height: Float(bounds.height + 40)))
        return await withCheckedContinuation { continuation in
            recognizer.recognize(ink: ink, context: context) { result, _ in
                continuation.resume(returning: result?.candidates.first?.text)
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
