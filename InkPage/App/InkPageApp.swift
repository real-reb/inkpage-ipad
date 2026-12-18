import SwiftUI

@main
struct InkPageApp: App {
    @StateObject private var store = DocumentStore()

    var body: some Scene {
        WindowGroup {
            Group {
                if CommandLine.arguments.contains("-InkPageDemo") {
                    EditorView(item: store.demoItem(), store: store)
                } else {
                    LibraryView()
                }
            }
                .environmentObject(store)
                .task {
                    #if targetEnvironment(simulator)
                    if CommandLine.arguments.contains("-InkPageVerify") {
                        await InkCanvasView.verifyRendering()
                        return
                    }
                    #endif
                    DigitalInkService.installBundledModelSeedIfNeeded()
                    if CommandLine.arguments.contains("-InkPageDownloadModel") {
                        _ = await DigitalInkService.shared.ensureModelDownloaded()
                    }
                }
                .onOpenURL { url in
                    // PDF shared from Files / other apps ("用 Markable 打开").
                    if url.pathExtension.lowercased() == "pdf" {
                        _ = store.importPDF(from: url)
                    }
                }
        }
    }
}
