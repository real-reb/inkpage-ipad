import SwiftUI

@main
struct InkPageApp: App {
    @StateObject private var store = DocumentStore()

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environmentObject(store)
                .onOpenURL { url in
                    // PDF shared from Files / other apps ("用墨页打开").
                    if url.pathExtension.lowercased() == "pdf" {
                        _ = store.importPDF(from: url)
                    }
                }
        }
    }
}
