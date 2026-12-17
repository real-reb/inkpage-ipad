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
                .onOpenURL { url in
                    // PDF shared from Files / other apps ("用 Markability 打开").
                    if url.pathExtension.lowercased() == "pdf" {
                        _ = store.importPDF(from: url)
                    }
                }
        }
    }
}
