import SwiftUI

@main
struct InkPageApp: App {
    @AppStorage("keepAwake") private var keepAwake = false
    @Environment(\.scenePhase) private var phase
    @AppStorage("appearanceMode") private var appearanceMode = 0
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
                .preferredColorScheme(appearanceMode == 0 ? nil : (appearanceMode == 1 ? .light : .dark))
                .onAppear { UIApplication.shared.isIdleTimerDisabled = keepAwake && phase == .active }
                .onChange(of:keepAwake) { enabled in UIApplication.shared.isIdleTimerDisabled = enabled && phase == .active }
                .onChange(of:phase) { state in UIApplication.shared.isIdleTimerDisabled = keepAwake && state == .active }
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
