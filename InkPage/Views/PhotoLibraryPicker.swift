import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Reliable UIKit PHPickerViewController bridge that handles HEIC, JPEG, PNG,
/// Live Photos, and iCloud-backed assets without failing silently on iPadOS.
struct PhotoLibraryPicker: UIViewControllerRepresentable {
    var selectionLimit: Int = 1
    var normalizeOrientation: Bool = true
    var onPick: ([UIImage]) -> Void
    var onError: ((String) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = selectionLimit
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private final class ResultAccumulator {
            private let lock = NSLock()
            var loaded: [(Int, UIImage)] = []
            var firstError: String?

            func append(index: Int, image: UIImage) {
                lock.lock()
                loaded.append((index, image))
                lock.unlock()
            }

            func recordError(_ message: String?) {
                guard let message, !message.isEmpty else { return }
                lock.lock()
                if firstError == nil { firstError = message }
                lock.unlock()
            }
        }

        let parent: PhotoLibraryPicker

        init(parent: PhotoLibraryPicker) {
            self.parent = parent
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard !results.isEmpty else { return }

            let group = DispatchGroup()
            let box = ResultAccumulator()

            for (index, result) in results.enumerated() {
                let provider = result.itemProvider
                group.enter()

                if provider.canLoadObject(ofClass: UIImage.self) {
                    provider.loadObject(ofClass: UIImage.self) { [weak self] object, error in
                        if let image = self?.normalizedImage(object as? UIImage) {
                            box.append(index: index, image: image)
                            group.leave()
                        } else {
                            self?.loadDataFallback(provider: provider, index: index,
                                                   fallbackError: error,
                                                   box: box, group: group)
                        }
                    }
                } else {
                    loadDataFallback(provider: provider, index: index,
                                     fallbackError: nil,
                                     box: box, group: group)
                }
            }

            group.notify(queue: .main) { [parent] in
                let ordered = box.loaded.sorted { $0.0 < $1.0 }.map(\.1)
                if ordered.isEmpty {
                    parent.onError?(box.firstError ?? L10n("无法读取所选相册图片，请确认图片已从 iCloud 下载到本地。"))
                } else {
                    parent.onPick(ordered)
                }
            }
        }

        private func loadDataFallback(
            provider: NSItemProvider,
            index: Int,
            fallbackError: Error?,
            box: ResultAccumulator,
            group: DispatchGroup
        ) {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] data, error in
                if let data, let raw = UIImage(data: data),
                   let image = self?.normalizedImage(raw) {
                    box.append(index: index, image: image)
                } else {
                    box.recordError((error ?? fallbackError)?.localizedDescription)
                }
                group.leave()
            }
        }

        private func normalizedImage(_ image: UIImage?) -> UIImage? {
            guard let image else { return nil }
            if !parent.normalizeOrientation || image.imageOrientation == .up { return image }
            let format = UIGraphicsImageRendererFormat()
            format.scale = max(1, image.scale)
            return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: image.size))
            }
        }
    }
}
