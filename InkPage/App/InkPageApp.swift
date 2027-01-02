import SwiftUI
import UIKit

/// Requests iPadOS 26 `.unified` Liquid Glass windowing controls ("traffic lights")
/// so the system traffic-light pill renders at full unified height inline with our top toolbar row
/// instead of collapsing to the tiny `.minimal` top-corner dots when the default navigation bar is hidden.
final class InkPageSceneDelegate: NSObject, UIWindowSceneDelegate {
    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    func preferredWindowingControlStyle(for windowScene: UIWindowScene) -> UIWindowScene.WindowingControlStyle {
        .unified
    }
    #endif
}

final class InkPageAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = InkPageSceneDelegate.self
        return config
    }
}

@main
struct InkPageApp: App {
    @UIApplicationDelegateAdaptor(InkPageAppDelegate.self) private var appDelegate
    @AppStorage("keepAwake") private var keepAwake = false
    @Environment(\.scenePhase) private var phase
    @AppStorage("appearanceMode") private var appearanceMode = 0
    @StateObject private var store = DocumentStore()
    @StateObject private var cloudSync = CloudSyncService()
    @StateObject private var subscription = SubscriptionManager()
    @ObservedObject private var appTheme = AppTheme.shared
    @ObservedObject private var appLanguage = AppLanguageManager.shared

    /// Immediately synchronizes UIKit windows and all presented system popups/sheets/alerts/menus
    /// with the selected Light/Dark/System appearance mode.
    static func applyAppearance(_ mode: Int) {
        let style: UIUserInterfaceStyle = mode == 1 ? .light : (mode == 2 ? .dark : .unspecified)
        let apply: () -> Void = {
            func applyTree(_ vc: UIViewController?) {
                guard let vc else { return }
                vc.overrideUserInterfaceStyle = style
                for child in vc.children { applyTree(child) }
                if let presented = vc.presentedViewController { applyTree(presented) }
            }
            for scene in UIApplication.shared.connectedScenes {
                guard let windowScene = scene as? UIWindowScene else { continue }
                for window in windowScene.windows {
                    window.overrideUserInterfaceStyle = style
                    applyTree(window.rootViewController)
                }
            }
        }
        apply()
        DispatchQueue.main.async(execute: apply)
    }

    init() {
        // Cache invalidation anchor: bump when calibration tables change.
        let calibration = BrushMath.calibrationRevision + StrokeRenderer.grainRevision
            + InkStream.chunkRevision + PageMetrics.revision
        UserDefaults.standard.set(calibration, forKey: "calibrationRevision")
        AuthorInfo.touch()
        Task { @MainActor in InkDiagnostics.shared.installCrashAndHitchMonitors() }
        let defaults = UserDefaults.standard
        if defaults.object(forKey: ToolSettings.sharedKey) == nil {
            for key in ["noFocus"] where defaults.object(forKey: key) == nil {
                defaults.set(true, forKey: key)
            }
        }
    }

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
                .environmentObject(cloudSync)
                .environmentObject(subscription)
                .environmentObject(appLanguage)
                .environment(\.locale, appLanguage.resolvedLocale)
                .tint(Color(uiColor: AppTheme.accentUIColor))
                .id(appTheme.themeHex.isEmpty ? "default" : "root")
                .onAppear {
                    Self.applyAppearance(appearanceMode)
                    UIApplication.shared.isIdleTimerDisabled = keepAwake && phase == .active
                    cloudSync.attach(to: store)
                    PrivacyLockService.shared.syncFromLibraryItems(store.items)
                }
                .onChange(of: appearanceMode) { mode in
                    Self.applyAppearance(mode)
                }
                .onChange(of:keepAwake) { enabled in UIApplication.shared.isIdleTimerDisabled = enabled && phase == .active }
                .onChange(of:phase) { state in
                    InkDiagnostics.shared.handleScenePhaseChanged(isActive: state == .active, isBackground: state == .background)
                    if state == .background {
                        PrivacyLockService.shared.lockAllSessionItems()
                    }
                    if state == .active {
                        Self.applyAppearance(appearanceMode)
                        // Defer foreground cloud/entitlement sync off SwiftUI's scenePhase transaction
                        // to prevent iPadOS 27 SwiftUICore/Concurrency SIGTRAP on foreground resume.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            cloudSync.handleSceneDidBecomeActive()
                            Task { @MainActor in
                                await subscription.refreshEntitlements(userInitiated: false)
                            }
                        }
                    }
                    UIApplication.shared.isIdleTimerDisabled = keepAwake && state == .active
                }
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
                    if url.scheme?.lowercased() == "markable" {
                        let host = (url.host ?? "").lowercased()
                        switch host {
                        case "new-note":
                            if let item = store.createNotebook(template: CustomTemplateStore.defaultPaperStyle(board: false).template) {
                                store.pendingOpenAutoRecord = false
                                store.pendingOpenItemID = item.id
                            }
                        case "new-whiteboard":
                            if let item = store.createWhiteboard(template: CustomTemplateStore.defaultPaperStyle(board: true).template) {
                                store.pendingOpenAutoRecord = false
                                store.pendingOpenItemID = item.id
                            }
                        case "record":
                            if let item = store.createNotebook(template: CustomTemplateStore.defaultPaperStyle(board: false).template) {
                                store.pendingOpenAutoRecord = true
                                store.pendingOpenItemID = item.id
                            }
                        case "note":
                            let idStr = url.pathComponents.last ?? ""
                            if let uuid = UUID(uuidString: idStr) {
                                store.pendingOpenAutoRecord = false
                                store.pendingOpenItemID = uuid
                            }
                        default:
                            break
                        }
                        return
                    }
                    let ext = url.pathExtension.lowercased()
                    if ext == "mark" {
                        if let imported = store.importMarkArchive(from: url) {
                            store.pendingOpenItemID = imported.id
                        }
                    } else if ext == "ntb" {
                        if let imported = store.importNTBArchive(from: url) {
                            store.pendingOpenItemID = imported.id
                        }
                    } else if ext == "pdf" {
                        // PDF shared from Files / other apps ("用 Markable 打开") -> present unified Import Sheet!
                        let staged = DocumentStore.stageIncomingURLs([url])
                        if !staged.isEmpty {
                            store.pendingExternalImport = ImportRequest(
                                urls: staged,
                                currentNote: nil,
                                defaultFolder: "未分类"
                            )
                        }
                    }
                }
                .sheet(item: $store.pendingExternalImport) { req in
                    ImportSheetView(store: store, request: req) { result in
                        switch result {
                        case .createdNew(let item):
                            store.pendingOpenItemID = item.id
                        case .appendedToNote(let item, let atBeginning, let count):
                            let targetPage = atBeginning ? 0 : max(0, item.pageCount - count)
                            store.externalReloadNoteID = (item.id, targetPage, UUID())
                        }
                    }
                    .appLocaleScope()
                }
        }
    }
}
