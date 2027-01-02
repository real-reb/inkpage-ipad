import SafariServices
import Translation
import UniformTypeIdentifiers
import CoreTransferable
import os
import SwiftUI
import UIKit
import Vision

enum SplitPaneSide {
    case primary
    case secondary
}

/// Holds the secondary note's ViewModel and AudioService during dual-note split view.
final class SecondaryNoteSession: Identifiable {
    let id: UUID
    let item: LibraryItem
    let viewModel: EditorViewModel
    let audio: AudioService

    init(shared:EditorViewModel,audio:AudioService) {
        id = UUID()
        item = shared.item
        viewModel = shared
        self.audio = audio
    }

    init(item: LibraryItem, store: DocumentStore, initialSettings: ToolSettings) {
        self.id = UUID()
        self.item = item
        let vm = EditorViewModel(item: item, store: store)
        vm.receiveSyncedSettings(initialSettings)
        self.viewModel = vm
        self.audio = AudioService(folder: store.audioFolderURL(for: item))
        vm.replayAudio = self.audio
    }
}

private struct PersistedSplitState: Codable {
    var secondaryItemID: UUID
    var ratio: Double
    var reversed: Bool
    var splitVertical: Bool
    var activeSide: String
}

/// Top-level Editor container managing single-note and dual-note split view
/// with a SINGLE unified navigation bar & toolbox that operates on whichever side is active.
struct EditorView: View {
    @State private var promoted: SecondaryNoteSession?
    @State private var recorded = false
    @State private var restoredSplitChecked = false
    private var primaryViewModel:EditorViewModel { promoted?.viewModel ?? initialModel }
    private var primaryAudio:AudioService { promoted?.audio ?? initialAudio }
    @StateObject private var initialModel: EditorViewModel
    @StateObject private var initialAudio: AudioService
    @State private var secondarySession: SecondaryNoteSession?
    @State private var activeSide: SplitPaneSide = .primary
    @State private var splitRatio: CGFloat = 0.5
    @State private var splitReversed: Bool = false
    @State private var splitVertical: Bool = false
    @ObservedObject private var linkNav = LinkNavigationCoordinator.shared

    private static func splitStateKey(for primaryID: UUID) -> String {
        "splitSession." + primaryID.uuidString
    }

    private func saveSplitState() {
        let key = Self.splitStateKey(for: primaryViewModel.item.id)
        guard let sec = secondarySession else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        let payload = PersistedSplitState(
            secondaryItemID: sec.item.id,
            ratio: Double(max(0.05, min(0.95, splitRatio))),
            reversed: splitReversed,
            splitVertical: splitVertical,
            activeSide: activeSide == .secondary ? "secondary" : "primary"
        )
        if let data = try? JSONEncoder().encode(payload) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private func clearSplitState(for id: UUID) {
        UserDefaults.standard.removeObject(forKey: Self.splitStateKey(for: id))
    }

    let store: DocumentStore

    @State private var beginRecording = false
    private let initialPage: Int?
    private let initialSearchQuery: String?
    private let initialSearchHits: [GlobalSearchService.SearchHit]
    init(
        item: LibraryItem,
        store: DocumentStore,
        startRecording: Bool = false,
        initialPage: Int? = nil,
        initialSearchQuery: String? = nil,
        initialSearchHits: [GlobalSearchService.SearchHit] = []
    ) {
        _beginRecording = State(initialValue: startRecording)
        self.initialPage = initialPage
        self.initialSearchQuery = initialSearchQuery
        self.initialSearchHits = initialSearchHits
        self.store = store
        _initialModel = StateObject(wrappedValue: EditorViewModel(item: item, store: store))
        _initialAudio = StateObject(wrappedValue: AudioService(folder: store.audioFolderURL(for: item)))
    }

    private var activeViewModel: EditorViewModel {
        if activeSide == .secondary, let secondarySession {
            return secondarySession.viewModel
        }
        return primaryViewModel
    }

    private var activeAudio: AudioService {
        if activeSide == .secondary, let secondarySession {
            return secondarySession.audio
        }
        return primaryAudio
    }

    var body: some View {
        EditorWorkspaceView(
            activeViewModel: activeViewModel,
            activeAudio: activeAudio,
            primaryViewModel: primaryViewModel,
            primaryAudio: primaryAudio,
            secondarySession: $secondarySession,
            activeSide: $activeSide,
            store: store,
            onSwitch: { item in
                guard item.id != primaryViewModel.item.id else { return }
                primaryViewModel.flushPendingSave()
                clearSplitState(for: primaryViewModel.item.id)
                primaryAudio.stopPlayback()
                primaryAudio.stopRecording()
                primaryViewModel.onSettingsChanged = nil
                store.recordOpening(item)
                promoted = SecondaryNoteSession(item:item,store:store,initialSettings:primaryViewModel.settings)
                splitRatio = 0.5
                splitReversed = false
                splitVertical = false
                activeSide = .primary
            },
            onOpenSplit: { splitTarget in
                primaryViewModel.flushPendingSave()
                if splitTarget.id != primaryViewModel.item.id {
                    store.recordOpening(splitTarget)
                }
                let session = splitTarget.id == primaryViewModel.item.id
                    ? SecondaryNoteSession(shared:primaryViewModel,audio:primaryAudio)
                    : SecondaryNoteSession(
                    item: splitTarget,
                    store: store,
                    initialSettings: primaryViewModel.settings
                )
                wireSettingsSync(secondary: session.viewModel)
                secondarySession = session
                activeSide = .secondary
                saveSplitState()
            },
            onCloseSplit: {
                secondarySession?.viewModel.flushPendingSave()
                if secondarySession?.audio !== primaryAudio {
                    secondarySession?.audio.stopRecording()
                    secondarySession?.audio.stopPlayback()
                }
                primaryViewModel.onSettingsChanged = nil
                secondarySession = nil
                activeSide = .primary
                splitRatio = 0.5
                splitReversed = false
                clearSplitState(for: primaryViewModel.item.id)
            },
            onClosePrimary: {
                guard let session = secondarySession else { return }
                let oldPrimaryID = primaryViewModel.item.id
                clearSplitState(for: oldPrimaryID)
                if session.viewModel !== primaryViewModel {
                    primaryViewModel.flushPendingSave()
                    primaryAudio.stopRecording()
                    primaryAudio.stopPlayback()
                    primaryViewModel.onSettingsChanged = nil
                    session.viewModel.onSettingsChanged = nil
                    promoted = session
                }
                secondarySession = nil
                activeSide = .primary
                splitRatio = 0.5
                splitReversed = false
            },
            ratio: $splitRatio,
            reversed: $splitReversed,
            splitVertical: $splitVertical,
            initialPage: initialPage,
            initialSearchQuery: initialSearchQuery,
            initialSearchHits: initialSearchHits
        )
        .id(primaryViewModel.item.id)
        .onAppear {
            if !recorded {
                recorded = true
                store.recordOpening(primaryViewModel.item)
                if let targetPage = initialPage, targetPage > 0, !primaryViewModel.item.isWhiteboard {
                    let hasSearch = !(initialSearchQuery?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                    if hasSearch {
                        primaryViewModel.goToPage(targetPage)
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                            primaryViewModel.goToPage(targetPage)
                        }
                    }
                }
            }
            if !restoredSplitChecked {
                restoredSplitChecked = true
                let key = Self.splitStateKey(for: primaryViewModel.item.id)
                if secondarySession == nil,
                   let data = UserDefaults.standard.data(forKey: key),
                   let saved = try? JSONDecoder().decode(PersistedSplitState.self, from: data) {
                    if let partner = store.items.first(where: { $0.id == saved.secondaryItemID }) {
                        let session = partner.id == primaryViewModel.item.id
                            ? SecondaryNoteSession(shared: primaryViewModel, audio: primaryAudio)
                            : SecondaryNoteSession(item: partner, store: store, initialSettings: primaryViewModel.settings)
                        wireSettingsSync(secondary: session.viewModel)
                        splitVertical = saved.splitVertical
                        splitReversed = saved.reversed
                        splitRatio = CGFloat(max(0.05, min(0.95, saved.ratio)))
                        secondarySession = session
                        activeSide = (saved.activeSide == "secondary") ? .secondary : .primary
                    } else {
                        UserDefaults.standard.removeObject(forKey: key)
                    }
                }
            }
            primaryViewModel.replayAudio = primaryAudio
            if beginRecording {
                beginRecording = false
                primaryAudio.toggleRecording()
            }
            if let sec = secondarySession?.viewModel {
                wireSettingsSync(secondary: sec)
            }
        }
        .onChange(of: splitRatio) { _ in saveSplitState() }
        .onChange(of: splitReversed) { _ in saveSplitState() }
        .onChange(of: splitVertical) { _ in saveSplitState() }
        .onChange(of: activeSide) { _ in saveSplitState() }
        .onChange(of: linkNav.pendingCrossNoteJump) { jump in
            guard let jump else { return }
            linkNav.pendingCrossNoteJump = nil
            guard let targetItem = store.items.first(where: { $0.id == jump.noteID && $0.deletedAt == nil }) else { return }
            Task { @MainActor in
                if PrivacyLockService.shared.isNoteCurrentlyLocked(targetItem) {
                    let ok = await PrivacyLockService.shared.unlockNote(targetItem)
                    guard ok else { return }
                }
                if targetItem.id == primaryViewModel.item.id {
                    primaryViewModel.goToPage(jump.pageIndex)
                    return
                }
                primaryViewModel.flushPendingSave()
                clearSplitState(for: primaryViewModel.item.id)
                primaryAudio.stopPlayback()
                primaryAudio.stopRecording()
                primaryViewModel.onSettingsChanged = nil
                store.recordOpening(targetItem)
                let nextSession = SecondaryNoteSession(item: targetItem, store: store, initialSettings: primaryViewModel.settings)
                promoted = nextSession
                secondarySession = nil
                splitRatio = 0.5
                splitReversed = false
                splitVertical = false
                activeSide = .primary
                if jump.pageIndex > 0 && !targetItem.isWhiteboard {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                        nextSession.viewModel.goToPage(jump.pageIndex)
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            saveSplitState()
            primaryViewModel.flushPendingSave()
            secondarySession?.viewModel.flushPendingSave()
        }
        .onDisappear {
            saveSplitState()
            primaryViewModel.flushPendingSave()
            secondarySession?.viewModel.flushPendingSave()
            primaryAudio.stopRecording()
            primaryAudio.stopPlayback()
            secondarySession?.audio.stopRecording()
            secondarySession?.audio.stopPlayback()
        }
    }

    private func wireSettingsSync(secondary: EditorViewModel) {
        guard secondary !== primaryViewModel else { return }
        primaryViewModel.onSettingsChanged = { [weak secondary] updated in
            secondary?.receiveSyncedSettings(updated)
        }
        secondary.onSettingsChanged = { [weak primaryViewModel] updated in
            primaryViewModel?.receiveSyncedSettings(updated)
        }
    }
}

// MARK: - Unified Workspace View (observes activeViewModel & activeAudio live)

/// Isolated lightweight HUD overlay subscribing ONLY to ViewportHUDState so pinch-zoom
/// percentage updates and gesture toasts never trigger EditorWorkspaceView or canvas re-renders.
private struct ViewportHUDOverlay: View {
    @ObservedObject var hud: ViewportHUDState
    let onResetZoom: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            if hud.isShowingZoomBadge {
                Button(action: onResetZoom) {
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption2.weight(.semibold))
                        Text("\(hud.zoomPercentage)%")
                            .font(.caption.monospacedDigit().weight(.semibold))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .liquidGlass(cornerRadius: 999, interactive: false)
                }
                .buttonStyle(.plain)
                .transition(.opacity.combined(with: .move(edge: .top)))
                .accessibilityLabel("缩放比例 \(hud.zoomPercentage)%，点按重置为 100%")
            }
            if let toast = hud.gestureToast {
                Text(LocalizedStringKey(toast))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .liquidGlass(cornerRadius: 999, interactive: false)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .animation(.easeOut(duration: 0.18), value: hud.isShowingZoomBadge)
        .animation(.easeOut(duration: 0.16), value: hud.gestureToast)
    }
}

private struct SelectionAnchor<Content: View>: View {
    let model: EditorViewModel
    @ViewBuilder let content: (CGRect) -> Content
    @State private var anchor: CGRect?

    var body: some View {
        ZStack {
            if let anchor { content(anchor) }
            TimelineView(.animation(minimumInterval: 1.0/24)) { tick in
                Color.clear.frame(width: 1,height: 1).allowsHitTesting(false)
                    .onAppear {
                        if let initial = model.selectionCanvas?.toolbarRect, !initial.isEmpty {
                            anchor = initial
                        }
                    }
                    .onChange(of: tick.date) { _ in
                        // Never overwrite `anchor` with nil or .zero so dismissing/deleting never drifts to top-left (0,0)!
                        if let next = model.selectionCanvas?.toolbarRect, !next.isEmpty, next != anchor {
                            anchor = next
                        }
                    }
            }
        }
    }
}

private struct SwatchReorderDropDelegate: DropDelegate {
    let targetHex: String
    let tool: ToolKind
    @ObservedObject var viewModel: EditorViewModel
    @Binding var draggingHex: String?

    func dropEntered(info: DropInfo) {
        guard let draggingHex, draggingHex != targetHex else { return }
        withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
            viewModel.settings.moveSwatch(from: draggingHex, to: targetHex, for: tool)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingHex = nil
        return true
    }
}

private struct EditorWorkspaceView: View {
    @ObservedObject private var appTheme = AppTheme.shared
    @ObservedObject private var appLanguage = AppLanguageManager.shared
    @AppStorage(NightPaper.enabledKey) private var nightPaperEnabled = true
    @AppStorage(NightPaper.grayKey) private var nightPaperGray = NightPaper.defaultGray
    @AppStorage("toolbarTopInset") private var toolbarTopInset = 24.0
    @AppStorage("hideStatusBar") private var hideStatusBar = false
    @AppStorage("alignObjects") private var alignObjects = true
    @AppStorage("noSwitcher") private var noSwitcher = false
    @ObservedObject var activeViewModel: EditorViewModel
    @ObservedObject var activeAudio: AudioService
    @ObservedObject var primaryViewModel: EditorViewModel
    @ObservedObject var primaryAudio: AudioService
    @Binding var secondarySession: SecondaryNoteSession?
    @Binding var activeSide: SplitPaneSide
    let store: DocumentStore
    @State private var focused = false
    @State private var showingNoteSwitcher = false
    @State private var switcherMounted = false
    @State private var noteSwitcherSplitMode = false
    @State private var isFullScreenWindowState = true
    @State private var switcherSafeTop: CGFloat = 0
    @State private var switcherSafeBottom: CGFloat = 0
    @State private var switcherWindowControlsLeading: CGFloat = 0
    @State private var switcherDragOffset: CGFloat = 0
    @State private var isDraggingSwitcher = false
    @AppStorage("library.starred") private var switcherStarredRaw = ""
    @AppStorage("library.recent") private var switcherRecentRaw = ""
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("colorfulFolders") private var switcherColorfulFolders = false
    @State private var switcherSearchText = ""
    @State private var switcherTab: String = "__all__" // "__all__" | "__recent__" | "__starred__" | "__unfiled__"
    @State private var switcherSelectedFolder: String? = nil // nil = use switcherTab; non-nil = specific folder path
    @State private var showingSwitcherFolderDrawer = false
    @State private var switcherExpandedFolders: Set<String> = []
    @State private var switcherCollapsedFolders: Set<String> = []
    @State private var switcherDraggedNote: LibraryItem? = nil
    @State private var switcherDragPoint: CGPoint = .zero
    let onSwitch:(LibraryItem)->Void
    let onOpenSplit: (LibraryItem) -> Void
    let onCloseSplit: () -> Void
    let onClosePrimary: () -> Void
    @Binding var ratio: CGFloat
    @Binding var reversed: Bool

    private let minHorizontalSplitPane: CGFloat = 320
    private let minHorizontalSplitTotal: CGFloat = 680
    private let minVerticalSplitPane: CGFloat = 240
    private let splitCloseEdgeThreshold: CGFloat = 115
    private var canHorizontalSplit: Bool { containerWidth >= minHorizontalSplitTotal }
    @State private var details = false
    @State private var history = false
    @State private var showingInNoteImporter = false
    @State private var showingInNoteScanner = false
    @State private var pendingInNoteImport: ImportRequest?
    @State private var showingPDFMarkupColors = false
    @State private var pdfMarkupPopoverArrowEdge: Edge = .bottom
    @State private var lookupTerm: String?
    @State private var translateShareText: String?
    @State private var webSearchPayload: SafariSearchPayload?
    @State private var writingToolsPayload: PDFWritingToolsPayload?
    @State private var learnTerm: String?

    @Environment(\.dismiss) private var dismiss
    @State private var showingBoxDefaults = false
    @State private var showingGlobalSettings = false
    @State private var showingBrushPopover = false
    @State private var showingWidthFinePopover = false
    @State private var preparingDiagnostics = false
    @State private var quickExporting = false
    @State private var isEditingInlineTitle = false
    @State private var inlineTitleDraft = ""
    @FocusState private var inlineTitleFocused: Bool
    @State private var isEditingPageJump = false
    @State private var pageJumpInput = ""
    @FocusState private var pageJumpFocused: Bool
    @State private var keyboardMinY: CGFloat = .greatestFiniteMagnitude

    private func quickPDF() {
        let model = activeViewModel
        let item = model.item
        let ink = model.ink
        let pages = item.isWhiteboard ? [0] : Array(0..<model.pageCount)
        guard !quickExporting, !pages.isEmpty else { return }
        quickExporting = true
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        DispatchQueue.global(qos: .userInitiated).async {
            let urls = model.exportInBackground(itemSnapshot: item, inkSnapshot: ink, options: DocumentStore.ExportOptions(pages: pages))
            DispatchQueue.main.async {
                quickExporting = false
                model.trace.add("quickPDF",urls.isEmpty ? "failed" : "ok",model.currentPage)
                if urls.isEmpty { model.errorMessage = "无法导出 PDF" }
                else { exportPayload = ExportActivityPayload(urls: urls) }
            }
        }
    }

    private func quickMark() {
        let model = activeViewModel
        let item = model.item
        let ink = model.ink
        guard !quickExporting else { return }
        quickExporting = true
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        DispatchQueue.global(qos: .userInitiated).async {
            var opts = DocumentStore.ExportOptions(pages: [0])
            opts.asMark = true
            let urls = model.exportInBackground(itemSnapshot: item, inkSnapshot: ink, options: opts)
            DispatchQueue.main.async {
                quickExporting = false
                model.trace.add("quickMark", urls.isEmpty ? "failed" : "ok", model.currentPage)
                if urls.isEmpty { model.errorMessage = "无法导出 .mark 文件" }
                else { exportPayload = ExportActivityPayload(urls: urls) }
            }
        }
    }
    @State private var exportPayload: ExportActivityPayload?
    @State private var confirmingClearPage = false
    @State private var confirmingDeletePage = false
    @State private var overview = false
    @State private var showingThumbnails = false
    @State private var sidebarTileFrames: [Int: CGRect] = [:]
    @State private var sidebarDeletedToast: (id: UUID, count: Int)? = nil
    @State private var editorDeletedToast: (id: UUID, count: Int)? = nil
    @State private var showingAudio = false
    @State private var showingPlaybackSettingsPopover = false
    @State private var showingTranscriptSidebar = false
    @State private var showingSearch = false
    @State private var sidebarSearchQuery = ""
    @State private var sidebarSearchHits: [EditorViewModel.SearchHit] = []
    @State private var selectedSidebarHitID: UUID? = nil
    @State private var sidebarSearchScope = 0
    @State private var sidebarSearchingOCR = false
    @State private var sidebarSearched = false
    @State private var sidebarSearchTask: Task<Void, Never>?
    @State private var sidebarHitResolveTask: Task<Void, Never>?
    @State private var didTriggerInitialSearch = false
    @State private var suppressNextSidebarSearchOnChange = false
    @FocusState private var sidebarSearchFocused: Bool
    @State private var showingExportOptions = false
    @State private var exportInitialPages: [Int]? = nil
    @State private var showingPhotoPicker = false
    @State private var showingLayers = false
    @State private var showingPalette = false
    @State private var palettePopoverSlot: Int? = nil
    @State private var draggingSwatchHex: String? = nil
    @State private var showFilters = false
    @State private var showingLassoColorPopover = false
    @State private var showingLassoFillColorPopover = false
    @State private var selectionPopoverArrowEdge: Edge = .bottom
    @State private var eyedropperSession: EyedropperSession? = nil
    @State private var showColorRow = true
    @State private var selectionBarWidth:CGFloat = 600
    @State private var showingSplitPicker = false
    @State private var conversion: ConversionRequest?
    @State private var sidebarTab = 0
    @State private var showingAddOutline = false
    @State private var newOutlineTitle = ""
    @State private var templatePickerPage: Int? = nil
    @State private var marginEditorPage: Int? = nil
    @State private var templatePickerSingleDefault = false
    @State private var tagEditorPage: Int? = nil
    @State private var croppingImage: ImageAnnotation? = nil
    @State private var showingEraserSettings = false
    @State private var showingLinkPicker = false
    @State private var pendingLinkBounds: CGRect? = nil
    @ObservedObject private var linkNav = LinkNavigationCoordinator.shared
    @ObservedObject private var measuringTool = MeasuringToolController.shared
    @ObservedObject private var tagColors = TagColorStore.shared
    @State private var containerWidth: CGFloat = 1200
    @Binding var splitVertical: Bool
    let initialPage: Int?
    let initialSearchQuery: String?
    let initialSearchHits: [GlobalSearchService.SearchHit]
    @State private var topPaletteHeight: CGFloat = 0
    @State private var bottomPaletteHeight: CGFloat = 0
    @State private var rightPaletteWidth: CGFloat = 0

    private var settings: ToolSettings { activeViewModel.settings }
    private var tool: ToolKind { settings.selectedTool }
    private var isSplit: Bool { secondarySession != nil }
    private var isEyedropperActive: Bool { eyedropperSession != nil }
    private var rightSidebarShadowColor: Color { Color.black.opacity(colorScheme == .dark ? 0.30 : 0.08) }

    private var windowStatusBarTopInset: CGFloat {
        guard !hideStatusBar else { return 0 }
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene,
                  ws.activationState == .foregroundActive || ws.activationState == .foregroundInactive else { continue }
            if let win = ws.windows.first(where: { $0.isKeyWindow }) ?? ws.windows.first,
               win.safeAreaInsets.top > 0 {
                return win.safeAreaInsets.top
            }
        }
        return max(CGFloat(toolbarTopInset), 24)
    }

    var body: some View {
        GeometryReader { rootGeo in
        let narrowRightOverlay = rootGeo.size.width < 700
        let rightDrawerWidth = max(240, min(340, rootGeo.size.width - 32))
        let hasRightSidebar = showingTranscriptSidebar || showingSearch || showingThumbnails
        ZStack(alignment: .trailing) {
        HStack(spacing: 0) {
            ZStack {
                // Canvas area: single note or side-by-side / top-bottom split notes under ONE top bar.
                Group {
                    if let secondary = secondarySession {
                        splitCanvas(secondary)
                    } else {
                        notePane(viewModel:primaryViewModel,side:.primary,isSplit:false,isActive:true,onClosePane:nil)
                    }
                }
                .onChange(of:secondarySession?.id) { _ in
                    SplitResizeCoordinator.shared.endResize()
                }
                .ignoresSafeArea()

                // Precision digital Ruler & Protractor overlay (Pencil passes through for edge-hugging ink)
                MeasuringToolHostView()
                    .zIndex(2)

                // Single unified top chrome, floating audio bar, zoom indicator, gesture toast, and page pill.
                GeometryReader { chrome in
                    VStack(spacing: 8) {
                        if focused {
                            let focusLead = chrome.windowControlsLeadingInset > 0 ? max(0, chrome.windowControlsLeadingInset - 4) : 0
                            HStack {
                                Button { focused = false } label: { Image(systemName:"arrow.down.right.and.arrow.up.left").padding(12).background(.regularMaterial,in:Circle()) }
                                    .accessibilityLabel("退出专注模式")
                                    .padding(.leading, focusLead)
                                Spacer()
                            }
                        } else {
                            unifiedTopBar(windowControlsLeading: chrome.windowControlsLeadingInset, availableWidth: chrome.size.width)
                        }
                        if activeAudio.isRecording || activeAudio.playingURL != nil {
                            floatingAudioBar
                                .padding(.top, (!focused && effectiveToolbarDockEdge == .top) ? max(0, topPaletteHeight - 44) : 0)
                        }
                        if let jumpBack = linkNav.activeBanner {
                            linkJumpBackBanner(jumpBack)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                        ViewportHUDOverlay(hud: activeViewModel.hud) {
                            activeViewModel.resetZoom()
                        }
                        .padding(.top, (!focused && effectiveToolbarDockEdge == .top && !(activeAudio.isRecording || activeAudio.playingURL != nil)) ? max(0, topPaletteHeight - 44) : 0)
                        .animation(.easeOut(duration: 0.18), value: topPaletteHeight)
                        Spacer()
                        if !activeViewModel.item.isWhiteboard {
                            let chromeBottom = chrome.frame(in: .global).maxY
                            let kbOverlap = keyboardMinY.isFinite ? max(0, chromeBottom - keyboardMinY + 12) : 0
                            let pillVisible = activeViewModel.isPageIndicatorVisible || isEditingPageJump
                            HStack {
                                if paletteDockEdge == .right {
                                    pageIndicator
                                    Spacer()
                                } else {
                                    Spacer()
                                    pageIndicator
                                }
                            }
                            .opacity(pillVisible ? 1 : 0)
                            .allowsHitTesting(pillVisible)
                            .padding(.bottom, isEditingPageJump ? kbOverlap : 0)
                            .animation(.easeInOut(duration: 0.25), value: pillVisible)
                            .animation(.spring(response: 0.36, dampingFraction: 0.86), value: paletteDockEdgeRaw)
                            .animation(.spring(response: 0.34, dampingFraction: 0.86), value: isEditingPageJump)
                            .animation(.spring(response: 0.34, dampingFraction: 0.86), value: kbOverlap)
                            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
                                if let rect = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect {
                                    keyboardMinY = rect.minY
                                }
                            }
                            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                                keyboardMinY = .greatestFiniteMagnitude
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, topBarTopPadding(in: chrome))
                    .padding(.bottom, 14)
                    .onAppear {
                        switcherSafeTop = chrome.safeAreaInsets.top
                        switcherSafeBottom = chrome.safeAreaInsets.bottom
                        switcherWindowControlsLeading = chrome.windowControlsLeadingInset
                        if !hideStatusBar && chrome.safeAreaInsets.top > 0 {
                            toolbarTopInset = Double(chrome.safeAreaInsets.top)
                        }
                    }
                    .onChange(of:chrome.safeAreaInsets.top) { inset in
                        switcherSafeTop = inset
                        if !hideStatusBar && inset > 0 { toolbarTopInset = Double(inset) }
                    }
                    .onChange(of: chrome.safeAreaInsets.bottom) { switcherSafeBottom = $0 }
                    .onChange(of: chrome.windowControlsLeadingInset) { switcherWindowControlsLeading = $0 }
                    if !focused { movablePalette(in: chrome) }
                    if let toast = editorDeletedToast {
                        VStack {
                            Spacer()
                            PageDeletedToastView(count: toast.count)
                                .padding(.bottom, effectiveToolbarDockEdge == .bottom ? 92 : 24)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                        .zIndex(90)
                    }
                }
                .ignoresSafeArea(.keyboard)
                .coordinateSpace(name: "editorChrome")
                .opacity(isEyedropperActive ? 0 : 1)
                .allowsHitTesting(!isEyedropperActive)
                .animation(.easeOut(duration: 0.18), value: isEyedropperActive)

                // Full-screen edge-to-edge Note Switcher layer (truly ignores safe area so neither
                // the dimmed scrim nor the sidebar ever leaves a white strip behind the status bar!)
                switcherOverlay
                quickEmptyNotebookOverlay
                if activeViewModel.selection != nil && activeViewModel.isSelectionToolbarVisible {
                    GeometryReader { geo in
                        SelectionAnchor(model: activeViewModel) { frame in
                                let origin = geo.frame(in: .global).origin
                                let x = frame.midX - origin.x
                                let top = frame.minY - origin.y
                                let bottom = frame.maxY - origin.y
                                let half = min(selectionBarWidth/2 + 4, geo.size.width / 2)
                                let topClearance: CGFloat = effectiveToolbarDockEdge == .top ? 128 : 80
                                let y = top > topClearance ? (top - 48) : (bottom + 114 < geo.size.height ? bottom + 74 : max(topClearance - 32, top - 48))
                                let resolvedBarY = min(max(40, y), geo.size.height - 38)
                                let desiredArrowEdge = awayPopoverEdge(
                                    barMidY: resolvedBarY,
                                    targetMidY: (top + bottom) * 0.5,
                                    containerHeight: geo.size.height
                                )
                                let needsScroll = selectionBarWidth > geo.size.width - 16
                                Group {
                                    if needsScroll {
                                        ScrollView(.horizontal, showsIndicators: false) {
                                            selectionBar.fixedSize().background(GeometryReader { bar in
                                                Color.clear.onAppear { selectionBarWidth = bar.size.width }
                                                    .onChange(of: bar.size.width) { selectionBarWidth = $0 }
                                            })
                                        }
                                        .frame(width: max(1, geo.size.width - 16), height: 54)
                                        .clipShape(Capsule())
                                    } else {
                                        selectionBar.fixedSize().background(GeometryReader { bar in
                                            Color.clear.onAppear { selectionBarWidth = bar.size.width }
                                                .onChange(of: bar.size.width) { selectionBarWidth = $0 }
                                        })
                                        .frame(height: 54)
                                    }
                                }
                                    #if targetEnvironment(simulator)
                                    .onAppear {
                                        if CommandLine.arguments.contains("-InkPageLassoPreview") {
                                            Self.signalPreview("lasso")
                                        }
                                    }
                                    #endif
                                .position(x: min(max(half, x), geo.size.width - half),
                                          y: resolvedBarY)
                                .onAppear {
                                    if selectionPopoverArrowEdge != desiredArrowEdge {
                                        selectionPopoverArrowEdge = desiredArrowEdge
                                    }
                                }
                                .onChange(of: desiredArrowEdge) { nextEdge in
                                    selectionPopoverArrowEdge = nextEdge
                                }
                        }
                    }
                    .opacity(isEyedropperActive ? 0 : 1)
                    .allowsHitTesting(!isEyedropperActive)
                    .transition(.identity).transaction { $0.disablesAnimations = true }
                }
                if let pdfSel = activeViewModel.activePDFTextSelection {
                    pdfTextSelectionOverlay(pdfSel)
                }
                if let markupSel = activeViewModel.selectedPDFMarkup,
                   let markup = activeViewModel.currentSelectedMarkup() {
                    GeometryReader { geo in
                        let origin = geo.frame(in: .global).origin
                        let x = markupSel.screenBounds.midX - origin.x
                        let top = markupSel.screenBounds.minY - origin.y
                        let bottom = markupSel.screenBounds.maxY - origin.y
                        let y = top > 96 ? top - 36 : min(geo.size.height - 44, bottom + 36)
                        let resolvedY = min(max(44, y), geo.size.height - 40)
                        let desiredMarkupEdge = awayPopoverEdge(
                            barMidY: resolvedY,
                            targetMidY: (top + bottom) * 0.5,
                            containerHeight: geo.size.height,
                            neededPopHeight: 110
                        )
                        pdfMarkupEditBar(markup)
                            .position(x: min(max(165, x), max(165, geo.size.width - 165)),
                                      y: resolvedY)
                            .onAppear {
                                if pdfMarkupPopoverArrowEdge != desiredMarkupEdge {
                                    pdfMarkupPopoverArrowEdge = desiredMarkupEdge
                                }
                            }
                            .onChange(of: desiredMarkupEdge) { nextEdge in
                                pdfMarkupPopoverArrowEdge = nextEdge
                            }
                    }
                    .opacity(isEyedropperActive ? 0 : 1)
                    .allowsHitTesting(!isEyedropperActive)
                    .transition(.identity)
                    .transaction { $0.disablesAnimations = true }
                }
                if let session = eyedropperSession, session.snapshot != nil {
                    NotabilityEyedropperOverlay(
                        session: Binding(
                            get: { eyedropperSession ?? session },
                            set: { eyedropperSession = $0 }
                        ),
                        topInset: windowStatusBarTopInset,
                        onCancel: { finishEyedropper(apply: false) },
                        onConfirm: { finishEyedropper(apply: true) }
                    )
                    .zIndex(90)
                    .transition(.opacity.animation(.easeOut(duration: 0.16)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            if !narrowRightOverlay && !isEyedropperActive {
                if showingTranscriptSidebar {
                    TranscriptSidebarView(audio: activeAudio, topInset: windowStatusBarTopInset) {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                            showingTranscriptSidebar = false
                        }
                    }
                    .frame(width: 320)
                    .shadow(color: rightSidebarShadowColor, radius: 14, x: -4, y: 0)
                    .zIndex(20)
                    .transition(.move(edge: .trailing))
                } else if showingThumbnails {
                    thumbnailSidebar(width: 268)
                        .shadow(color: rightSidebarShadowColor, radius: 14, x: -4, y: 0)
                        .zIndex(20)
                        .transition(.move(edge: .trailing))
                }
            }
        }
        .frame(width: rootGeo.size.width, height: rootGeo.size.height)

        // In narrow Slide Over / Split View (< 700pt), present right sidebars (Page Manager, Search, Transcript)
        // as non-blocking slide-over drawers with soft edge shadows and NO dimming scrim so the note canvas
        // stays full-brightness and supports simultaneous writing, scrolling, and toolbar actions.
        if narrowRightOverlay && !isEyedropperActive && showingTranscriptSidebar {
            TranscriptSidebarView(audio: activeAudio, topInset: windowStatusBarTopInset) {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                    showingTranscriptSidebar = false
                }
            }
            .frame(width: rightDrawerWidth)
            .frame(maxHeight: .infinity)
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .shadow(color: rightSidebarShadowColor, radius: 14, x: -4, y: 0)
            .zIndex(21)
            .transition(.move(edge: .trailing))
        } else if narrowRightOverlay && !isEyedropperActive && showingThumbnails {
            thumbnailSidebar(width: rightDrawerWidth)
                .frame(maxHeight: .infinity)
                .background(Color(uiColor: .secondarySystemGroupedBackground))
                .shadow(color: rightSidebarShadowColor, radius: 14, x: -4, y: 0)
                .zIndex(21)
                .transition(.move(edge: .trailing))
        }
        }
        .frame(width: rootGeo.size.width, height: rootGeo.size.height)
        }
        .ignoresSafeArea(.keyboard)
        .onAppear {
            triggerInitialSearchIfNeeded()
        }
        .onChange(of: primaryViewModel.isLoadingInk) { _ in
            triggerInitialSearchIfNeeded()
        }
        #if targetEnvironment(simulator)
        .onAppear {
            if CommandLine.arguments.contains("-InkPageSearchPreview") {
                showingThumbnails = true
                sidebarTab = 0
                sidebarSearchQuery = "Markable"
            }
        }
        #endif
        .onChange(of: showingThumbnails) { isOpen in
            if !isOpen {
                sidebarSearchFocused = false
                sidebarSearchTask?.cancel()
                if !sidebarSearchQuery.isEmpty {
                    sidebarSearchQuery = ""
                    sidebarSearchHits = []
                    sidebarSearched = false
                    sidebarSearchingOCR = false
                }
                activeViewModel.clearSearchHighlights()
            }
        }
        .onChange(of: activeViewModel.item.id) { _ in
            sidebarSearchTask?.cancel()
            sidebarSearchQuery = ""
            sidebarSearchHits = []
            sidebarSearched = false
            sidebarSearchingOCR = false
            activeViewModel.clearSearchHighlights()
        }
        .environment(\.glassSurfaceOpacity, settings.glassOpacity)
        .animation(.spring(response: 0.36, dampingFraction: 0.86, blendDuration: 0.12), value: showingThumbnails)
        .animation(.spring(response: 0.36, dampingFraction: 0.86, blendDuration: 0.12), value: showingSearch)
        .animation(.spring(response: 0.36, dampingFraction: 0.86, blendDuration: 0.12), value: showingTranscriptSidebar)
        .onChange(of: activeAudio.isRecording) { recording in
            if recording {
                showingAudio = false
                showingSearch = false
                showingThumbnails = false
                showingTranscriptSidebar = true
            }
        }
        .fileImporter(isPresented: $showingInNoteImporter,
                      allowedContentTypes: [.pdf, .markableDocument, .notabilityNTB],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                let markURLs = urls.filter { $0.pathExtension.lowercased() == "mark" }
                let ntbURLs = urls.filter { $0.pathExtension.lowercased() == "ntb" }
                let pdfURLs = urls.filter { !["mark", "ntb"].contains($0.pathExtension.lowercased()) }
                var lastImported: LibraryItem?
                for url in markURLs {
                    if let imported = store.importMarkArchive(from: url, targetFolder: activeViewModel.item.folder) {
                        lastImported = imported
                    }
                }
                for url in ntbURLs {
                    if let imported = store.importNTBArchive(from: url, targetFolder: activeViewModel.item.folder) {
                        lastImported = imported
                    }
                }
                if !pdfURLs.isEmpty && !activeViewModel.item.isWhiteboard {
                    let staged = DocumentStore.stageIncomingURLs(pdfURLs)
                    if !staged.isEmpty {
                        pendingInNoteImport = ImportRequest(
                            urls: staged,
                            currentNote: activeViewModel.item,
                            defaultFolder: activeViewModel.item.folder
                        )
                    }
                } else if let lastImported {
                    onSwitch(lastImported)
                }
            case .failure(let error):
                activeViewModel.errorMessage = L10nFormat("导入失败：%@", error.localizedDescription)
            }
        }
        .fullScreenCover(isPresented: $showingInNoteScanner) {
            DocumentScannerView { images in
                showingInNoteScanner = false
                guard !images.isEmpty else { return }
                let data = DocumentStore.makeImageAspectPDFData(from: images, title: "Markable 扫描")
                let tempDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("scan-\(UUID().uuidString)", isDirectory: true)
                try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let pdfURL = tempDir.appendingPathComponent("扫描文档.pdf")
                if (try? data.write(to: pdfURL, options: .atomic)) != nil {
                    activeViewModel.markCanvasWritingStarted()
                    pendingInNoteImport = ImportRequest(
                        urls: [pdfURL],
                        currentNote: activeViewModel.item,
                        defaultFolder: activeViewModel.item.folder
                    )
                }
            }
            .ignoresSafeArea()
        }
        .sheet(item: $pendingInNoteImport) { req in
            ImportSheetView(store: store, request: req) { result in
                switch result {
                case .createdNew(let item):
                    onSwitch(item)
                case .appendedToNote(let item, let atBeginning, let count):
                    let targetPage = atBeginning ? 0 : max(0, item.pageCount - count)
                    if primaryViewModel.item.id == item.id {
                        primaryViewModel.reloadFromDisk()
                        primaryViewModel.goToPage(targetPage)
                    } else if let sec = secondarySession, sec.viewModel.item.id == item.id {
                        sec.viewModel.reloadFromDisk()
                        sec.viewModel.goToPage(targetPage)
                    } else {
                        onSwitch(item)
                    }
                }
            }
        }
        .ignoresSafeArea(.container, edges: [.top, .bottom])
        .onReceive(store.$externalReloadNoteID) { event in
            guard let event else { return }
            if primaryViewModel.item.id == event.id {
                primaryViewModel.reloadFromDisk()
                primaryViewModel.goToPage(event.targetPage)
            } else if let sec = secondarySession, sec.viewModel.item.id == event.id {
                sec.viewModel.reloadFromDisk()
                sec.viewModel.goToPage(event.targetPage)
            }
        }
        // NOTE: Do NOT attach `.animation(..., value: isSelectionToolbarVisible)` or `isShowingZoomBadge`
        // on the outer workspace view, preventing SwiftUI transaction storms into UIViewRepresentable!
        .navigationBarHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .toolbarBackground(.hidden, for: .navigationBar)
        .statusBarHidden(hideStatusBar)
        .sheet(item: $exportPayload) { payload in
            ActivityView(items: payload.urls, cleanup: payload.temporary ? payload.urls.first : nil)
        }
        .sheet(isPresented:$details) { NoteDetails(item:store.items.first(where:{ $0.id == activeViewModel.item.id }) ?? activeViewModel.item,store:store,history:false) }
        .sheet(isPresented:$history) {
            NoteDetails(item:activeViewModel.item,store:store,history:true) {
                activeViewModel.reloadFromDisk()
            }
        }
        .modifier(PDFTextSystemActionsModifier(
            lookupTerm: $lookupTerm,
            webSearchPayload: $webSearchPayload,
            writingToolsPayload: $writingToolsPayload,
            learnTerm: $learnTerm,
            translateShareText: $translateShareText,
            activeViewModel: activeViewModel,
            onWebSearch: presentWebSearch(for:)
        ))
        .onChange(of:activeViewModel.focusToken) { _ in focused.toggle() }
        .onChange(of:activeViewModel.switchToken) { _ in
            guard !noSwitcher, !focused else { return }
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                noteSwitcherSplitMode = false
                showingNoteSwitcher = true
                switcherDragOffset = 0
                isDraggingSwitcher = false
            }
        }
        .onChange(of: showingSplitPicker) { open in
            guard open else { return }
            showingSplitPicker = false
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                if showingNoteSwitcher && noteSwitcherSplitMode {
                    showingNoteSwitcher = false
                } else {
                    noteSwitcherSplitMode = true
                    showingNoteSwitcher = true
                }
                switcherDragOffset = 0
                isDraggingSwitcher = false
            }
        }
        .sheet(isPresented: $showingGlobalSettings) {
            EditorSettingsSheet(settings: $activeViewModel.settings)
        }
        .sheet(isPresented: $showingExportOptions, onDismiss: { exportInitialPages = nil }) {
            ExportOptionsView(viewModel: activeViewModel, initialPages: exportInitialPages) { urls in
                showingExportOptions = false
                exportInitialPages = nil
                if !urls.isEmpty {
                    exportPayload = ExportActivityPayload(urls: urls)
                }
            }
            .appLocaleScope()
            .presentationDetents([.large])
        }

        .sheet(item: $croppingImage) { target in
            if let uiImage = StrokeRenderer.uiImage(for: target) {
                ImageCropSheet(annotation: target, sourceImage: uiImage) { cropRect, maskPoints in
                    activeViewModel.cropSelectedImage(cropRect: cropRect, cropMaskPoints: maskPoints)
                }
                .appLocaleScope()
            } else {
                NavigationStack {
                    VStack(spacing: 12) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("无法读取图片数据")
                            .font(.headline)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(uiColor: .systemGroupedBackground))
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { croppingImage = nil }
                        }
                    }
                }
                .appLocaleScope()
            }
        }
        .sheet(isPresented: $showingPhotoPicker) {
            PhotoLibraryPicker(
                selectionLimit: 1,
                normalizeOrientation: false,
                onPick: { images in
                    if let first = images.first {
                        activeViewModel.insertImage(first)
                    }
                },
                onError: { message in
                    activeViewModel.errorMessage = message
                }
            )
            .ignoresSafeArea()
        }
        .sheet(item: $conversion) { request in
            WritingConversion(request: request)
        }
        .sheet(isPresented: Binding(get: { marginEditorPage != nil }, set: { if !$0 { marginEditorPage = nil } })) {
            let targetPage = marginEditorPage ?? activeViewModel.currentPage
            PageMarginExpansionSheet(viewModel: activeViewModel, targetPage: targetPage)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: Binding(get: { templatePickerPage != nil }, set: { if !$0 { templatePickerPage = nil } })) {
            let targetPage = templatePickerPage ?? activeViewModel.currentPage
            NoteTemplatePickerSheet(
                isWhiteboard: activeViewModel.item.isWhiteboard,
                targetPageIndex: targetPage,
                totalPages: activeViewModel.pageCount,
                initialStyle: activeViewModel.paperStyleForPicker(targetPage),
                initialCoverStyle: activeViewModel.ink.pagePaperStyles["0"]?.coverStyle != nil ? activeViewModel.ink.pagePaperStyles["0"] : nil,
                hasPageOverride: activeViewModel.ink.pagePaperStyles[String(targetPage)] != nil,
                defaultSinglePage: templatePickerSingleDefault,
                allowsResizing: activeViewModel.item.isNotebook,
                onResize: { style, applyAll in
                    activeViewModel.resizePaper(style, forPage: applyAll ? nil : targetPage)
                },
                onApplyCover: { coverStyle in
                    if let coverStyle {
                        activeViewModel.setPaperStyle(coverStyle, forPage: 0)
                    } else if activeViewModel.ink.pagePaperStyles["0"]?.coverStyle != nil {
                        activeViewModel.clearPaperStyleOverride(for: 0)
                    }
                },
                onApply: { style, applyAll in
                    activeViewModel.setPaperStyle(style, forPage: applyAll ? nil : targetPage)
                },
                onClearOverride: {
                    activeViewModel.clearPaperStyleOverride(for: targetPage)
                }
            )
            .presentationDetents([.large])
        }
        .sheet(isPresented: Binding(get: { tagEditorPage != nil }, set: { if !$0 { tagEditorPage = nil } })) {
            let targetPage = tagEditorPage ?? activeViewModel.currentPage
            PageTagsEditorSheet(
                pageNumber: targetPage + 1,
                isWhiteboard: activeViewModel.item.isWhiteboard,
                tags: activeViewModel.ink.tags(for: targetPage),
                suggestedTags: GlobalSearchService.shared.allTagSummaries(for: store.items).map(\.tag)
            ) { updated in
                activeViewModel.setTags(updated, for: targetPage)
            }
            .modifier(OpaqueSheetBackgroundModifier())
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showingLinkPicker) {
            LinkTargetPickerSheet(
                currentItemID: activeViewModel.item.id,
                currentPageCount: max(1, activeViewModel.pageCount),
                currentOutline: activeViewModel.ink.outline,
                allItems: store.items,
                initialLabel: "",
                initialTarget: nil,
                initialColorHex: "#0A5CFF",
                allowRemove: false
            ) { target, label, colorHex in
                let page = activeViewModel.selection?.pageIndex ?? activeViewModel.currentPage
                let rect: CGRect
                let showBorder: Bool
                if let selRect = pendingLinkBounds, !selRect.isEmpty {
                    rect = selRect.insetBy(dx: -4, dy: -4)
                    showBorder = true
                } else {
                    let pageBounds = activeViewModel.document?.page(at: page)?.bounds(for: .mediaBox)
                        ?? CGRect(x: 0, y: 0, width: 612, height: 792)
                    let pillW: CGFloat = min(220, max(120, CGFloat(label.count) * 13 + 44))
                    let pillH: CGFloat = 34
                    rect = CGRect(
                        x: pageBounds.midX - pillW * 0.5,
                        y: pageBounds.midY - pillH * 0.5,
                        width: pillW,
                        height: pillH
                    )
                    showBorder = true
                }
                activeViewModel.addCustomLink(page: page, rect: rect, label: label, target: target, colorHex: colorHex, showBorder: showBorder)
                pendingLinkBounds = nil
            }
            .modifier(OpaqueSheetBackgroundModifier())
            .presentationDetents([.medium, .large])
        }
        .alert("出错了", isPresented: Binding(
            get: { activeViewModel.errorMessage != nil },
            set: { if !$0 { activeViewModel.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { activeViewModel.errorMessage = nil }
        } message: {
            Text(activeViewModel.errorMessage ?? "")
        }
        .alert("提示", isPresented: Binding(
            get: { activeViewModel.noticeMessage != nil },
            set: { if !$0 { activeViewModel.noticeMessage = nil } }
        )) {
            Button("好", role: .cancel) { activeViewModel.noticeMessage = nil }
        } message: {
            Text(activeViewModel.noticeMessage ?? "")
        }
        .confirmationDialog("清空本页所有批注？", isPresented: $confirmingClearPage,
                            titleVisibility: .visible) {
            Button("清空本页", role: .destructive) { activeViewModel.clearCurrentPage() }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("删除第 \(activeViewModel.currentPage + 1) 页？", isPresented: $confirmingDeletePage,
                            titleVisibility: .visible) {
            Button("删除第 \(activeViewModel.currentPage + 1) 页", role: .destructive) {
                let before = activeViewModel.pageCount
                activeViewModel.deleteCurrentPage()
                let deleted = max(0, before - activeViewModel.pageCount)
                if deleted > 0 { showEditorDeletedToast(count: deleted) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除后可通过撤销恢复。")
        }
        .alert("添加大纲条目", isPresented: $showingAddOutline) {
            TextField("标题", text: $newOutlineTitle)
            Button("添加") {
                let title = newOutlineTitle.trimmingCharacters(in: .whitespaces)
                if !title.isEmpty {
                    activeViewModel.addOutlineItem(title: title, level: 0)
                }
                newOutlineTitle = ""
            }
            Button("取消", role: .cancel) { newOutlineTitle = "" }
        } message: {
            Text("将添加到第 \(activeViewModel.currentPage + 1) 页")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            // Safe checkpoint already persisted per stroke.
        }
    }

    #if targetEnvironment(simulator)
    static func signalPreview(_ name: String) {
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? Data("ready".utf8).write(to: folder.appendingPathComponent(name + "-ready"), options: .atomic)
    }
    #endif

    // MARK: - Note Pane (Single or Split Half)

    @ViewBuilder
    private func splitCanvas(_ secondary: SecondaryNoteSession) -> some View {
        SplitCanvasContainer(
            secondarySessionID: secondary.id,
            ratio: $ratio,
            reversed: $reversed,
            splitVertical: $splitVertical,
            minHorizontalSplitTotal: minHorizontalSplitTotal,
            minHorizontalSplitPane: minHorizontalSplitPane,
            minVerticalSplitPane: minVerticalSplitPane,
            splitCloseEdgeThreshold: splitCloseEdgeThreshold,
            onClosePrimary: onClosePrimary,
            onCloseSplit: onCloseSplit,
            primaryPane: notePane(
                viewModel: primaryViewModel,
                side: .primary,
                isSplit: true,
                isActive: activeSide == .primary,
                onClosePane: onClosePrimary
            ),
            secondaryPane: notePane(
                viewModel: secondary.viewModel,
                side: .secondary,
                isSplit: true,
                isActive: activeSide == .secondary,
                onClosePane: onCloseSplit
            )
        )
    }

    // MARK: - Native PDF Text Floating Action Bars (Screenshots 1 & 2, Notability + Apple System Actions)

    @ViewBuilder
    private func pdfTextSelectionOverlay(_ pdfSel: ActivePDFTextSelection) -> some View {
        GeometryReader { geo in
            let origin = geo.frame(in: .global).origin
            let x = pdfSel.screenBounds.midX - origin.x
            let top = pdfSel.screenBounds.minY - origin.y
            let bottom = pdfSel.screenBounds.maxY - origin.y
            let y = bottom + 72 < geo.size.height ? bottom + 34 : max(44, top - 34)
            let halfW = min(max(120, (geo.size.width - 16) * 0.5), 210)
            pdfTextSelectionActionBar(pdfSel, maxWidth: geo.size.width - 16)
                .position(x: min(max(halfW + 8, x), max(halfW + 8, geo.size.width - halfW - 8)),
                          y: min(max(44, y), geo.size.height - 40))
        }
        .opacity(isEyedropperActive ? 0 : 1)
        .allowsHitTesting(!isEyedropperActive)
        .transition(.identity)
        .transaction { $0.disablesAnimations = true }
    }

    private static func availableSystemSymbol(_ candidates: [String], fallback: String) -> String {
        for name in candidates where UIImage(systemName: name) != nil {
            return name
        }
        return fallback
    }

    private static var isAppleIntelligenceWritingToolsAvailable: Bool {
        if #available(iOS 18.2, *) {
            return UIWritingToolsCoordinator.isWritingToolsAvailable
        }
        return false
    }

    private func presentWebSearch(for rawText: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let direct = URL(string: trimmed),
           let scheme = direct.scheme?.lowercased(),
           (scheme == "http" || scheme == "https"),
           direct.host != nil {
            webSearchPayload = SafariSearchPayload(url: direct)
            return
        }
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "www.bing.com"
        comps.path = "/search"
        comps.queryItems = [URLQueryItem(name: "q", value: trimmed)]
        if let url = comps.url {
            webSearchPayload = SafariSearchPayload(url: url)
        }
    }

    private func openWritingTools(for pdfSel: ActivePDFTextSelection) {
        let trimmed = pdfSel.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var minX = CGFloat.greatestFiniteMagnitude
        var maxY: CGFloat = 120
        for r in pdfSel.lineRects {
            minX = min(minX, r.minX)
            maxY = max(maxY, r.maxY)
        }
        let anchor = CGPoint(
            x: minX.isFinite ? minX : 80,
            y: maxY + 14
        )
        let pageIndex = pdfSel.pageIndex
        activeViewModel.clearPDFTextOverlays()
        writingToolsPayload = PDFWritingToolsPayload(
            text: trimmed,
            pageIndex: pageIndex,
            anchorPoint: anchor
        )
    }

    private func pdfTextSelectionActionBar(_ pdfSel: ActivePDFTextSelection, maxWidth: CGFloat = 420) -> some View {
        let hasAppleIntelligence = Self.isAppleIntelligenceWritingToolsAvailable
        let writingToolsSymbol = Self.availableSystemSymbol(["apple.writing.tools", "apple.intelligence"], fallback: "sparkles")
        let translateSymbol = Self.availableSystemSymbol(["translate"], fallback: "character.bubble")
        let learnSymbol = Self.availableSystemSymbol(["character.book.closed"], fallback: "book.closed")
        let btnCount = 4 + (hasAppleIntelligence ? 1 : 0) + 4 + 1 // highlight, underline, strikethrough, copy + [writingTools] + lookup, translate, search, learn + more
        let btnW: CGFloat = max(30, min(38, floor((maxWidth - 26) / CGFloat(btnCount))))
        let iconPt: CGFloat = btnW <= 33 ? 17 : 19

        return HStack(spacing: 1) {
            Button {
                activeViewModel.addPDFMarkup(page: pdfSel.pageIndex, kind: .highlight, rects: pdfSel.lineRects, text: pdfSel.text)
            } label: {
                MarkTool(tool: .highlighter, hex: settings.colorHex(for: .highlighter))
                    .frame(width: 21, height: 21)
                    .frame(width: btnW, height: 38)
            }
            .accessibilityLabel("高亮")

            Button {
                activeViewModel.addPDFMarkup(page: pdfSel.pageIndex, kind: .underline, rects: pdfSel.lineRects, text: pdfSel.text)
            } label: {
                Image(systemName: "underline")
                    .font(.system(size: iconPt + 1, weight: .regular))
                    .frame(width: btnW, height: 38)
            }
            .accessibilityLabel("下划线")

            Button {
                activeViewModel.addPDFMarkup(page: pdfSel.pageIndex, kind: .strikethrough, rects: pdfSel.lineRects, text: pdfSel.text)
            } label: {
                Image(systemName: "strikethrough")
                    .font(.system(size: iconPt + 1, weight: .regular))
                    .frame(width: btnW, height: 38)
            }
            .accessibilityLabel("删除线")

            Button {
                UIPasteboard.general.string = pdfSel.text
                activeViewModel.clearPDFTextOverlays()
            } label: {
                MarkActionIcon(kind: .copy, size: btnW <= 33 ? 24 : 26)
                    .frame(width: btnW, height: 38)
            }
            .accessibilityLabel("拷贝")

            Divider().frame(height: 18).padding(.horizontal, 2)

            if hasAppleIntelligence {
                Button {
                    openWritingTools(for: pdfSel)
                } label: {
                    Image(systemName: writingToolsSymbol)
                        .font(.system(size: iconPt, weight: .regular))
                        .frame(width: btnW, height: 38)
                }
                .accessibilityLabel("写作工具")
            }

            Button {
                let term = pdfSel.text.trimmingCharacters(in: .whitespacesAndNewlines)
                activeViewModel.clearPDFTextOverlays()
                if !term.isEmpty { lookupTerm = term }
            } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: iconPt, weight: .regular))
                    .frame(width: btnW, height: 38)
            }
            .accessibilityLabel("查询")

            Button {
                let txt = pdfSel.text.trimmingCharacters(in: .whitespacesAndNewlines)
                activeViewModel.clearPDFTextOverlays()
                if !txt.isEmpty { translateShareText = txt }
            } label: {
                Image(systemName: translateSymbol)
                    .font(.system(size: iconPt, weight: .regular))
                    .frame(width: btnW, height: 38)
            }
            .accessibilityLabel("翻译")

            Button {
                let query = pdfSel.text
                activeViewModel.clearPDFTextOverlays()
                presentWebSearch(for: query)
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: iconPt, weight: .regular))
                    .frame(width: btnW, height: 38)
            }
            .accessibilityLabel("搜索网页")

            Button {
                let term = pdfSel.text.trimmingCharacters(in: .whitespacesAndNewlines)
                activeViewModel.clearPDFTextOverlays()
                if !term.isEmpty { learnTerm = term }
            } label: {
                Image(systemName: learnSymbol)
                    .font(.system(size: iconPt, weight: .regular))
                    .frame(width: btnW, height: 38)
            }
            .accessibilityLabel("学习...")

            Menu {
                Section {
                    Button {
                        activeViewModel.addPDFMarkup(page: pdfSel.pageIndex, kind: .highlight, rects: pdfSel.lineRects, text: pdfSel.text)
                    } label: {
                        Label("高亮", systemImage: "highlighter")
                    }
                    Button {
                        activeViewModel.addPDFMarkup(page: pdfSel.pageIndex, kind: .underline, rects: pdfSel.lineRects, text: pdfSel.text)
                    } label: {
                        Label("下划线", systemImage: "underline")
                    }
                    Button {
                        activeViewModel.addPDFMarkup(page: pdfSel.pageIndex, kind: .strikethrough, rects: pdfSel.lineRects, text: pdfSel.text)
                    } label: {
                        Label("删除线", systemImage: "strikethrough")
                    }
                    Button {
                        UIPasteboard.general.string = pdfSel.text
                        activeViewModel.clearPDFTextOverlays()
                    } label: {
                        Label { Text("拷贝") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.copy, size: 17)) }
                    }
                }
                if hasAppleIntelligence {
                    Section {
                        Button {
                            openWritingTools(for: pdfSel)
                        } label: {
                            Label("写作工具", systemImage: writingToolsSymbol)
                        }
                    }
                }
                Section {
                    Button {
                        let term = pdfSel.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        activeViewModel.clearPDFTextOverlays()
                        if !term.isEmpty { lookupTerm = term }
                    } label: {
                        Label("查询", systemImage: "info.circle")
                    }
                    Button {
                        let txt = pdfSel.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        activeViewModel.clearPDFTextOverlays()
                        if !txt.isEmpty { translateShareText = txt }
                    } label: {
                        Label("翻译", systemImage: translateSymbol)
                    }
                    Button {
                        let query = pdfSel.text
                        activeViewModel.clearPDFTextOverlays()
                        presentWebSearch(for: query)
                    } label: {
                        Label("搜索网页", systemImage: "magnifyingglass")
                    }
                }
                Section {
                    Button {
                        let term = pdfSel.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        activeViewModel.clearPDFTextOverlays()
                        if !term.isEmpty { learnTerm = term }
                    } label: {
                        Label("学习...", systemImage: learnSymbol)
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: iconPt, weight: .regular))
                    .frame(width: btnW, height: 38)
            }
            .contentShape(Capsule())
            .contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
            .accessibilityLabel("更多")
        }
        .buttonStyle(SelectionIconStyle())
        .foregroundStyle(Color.primary)
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .frame(height: 44)
        .liquidGlass(cornerRadius: 999, interactive: true, opacity: min(0.95, settings.glassOpacity + 0.08))
    }

    private func pdfMarkupEditBar(_ markup: PDFTextMarkup) -> some View {
        // PDF text markup palette syncs with the highlighter's own swatches:
        // show exactly as many colors as the highlighter has (no padding to six).
        let swatches = settings.swatches(for: .highlighter)
        let ownerLayerID = markup.layerID ?? activeViewModel.ink.layers.first?.id
        return HStack(spacing: 1) {
            // Leftmost circular color swatch button
            Button {
                showingPDFMarkupColors.toggle()
            } label: {
                Circle()
                    .fill(Color(hex: markup.colorHex).opacity(markup.hasHighlight ? max(0.45, markup.opacity) : 0.92))
                    .frame(width: 22, height: 22)
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.22), lineWidth: 1))
                    .frame(width: 40, height: 38)
            }
            .popover(isPresented: $showingPDFMarkupColors, arrowEdge: pdfMarkupPopoverArrowEdge) {
                HStack(spacing: 11) {
                    ForEach(swatches, id: \.self) { hex in
                        Button {
                            activeViewModel.recolorSelectedPDFMarkup(colorHex: hex)
                            showingPDFMarkupColors = false
                        } label: {
                            Circle()
                                .fill(Color.markSample(hex))
                                .frame(width: 28, height: 28)
                                .overlay(
                                    Circle().strokeBorder(
                                        markup.colorHex.uppercased() == hex.uppercased() ? Color.primary : Color.primary.opacity(0.14),
                                        lineWidth: markup.colorHex.uppercased() == hex.uppercased() ? 2 : 1
                                    )
                                )
                                .shadow(color: .black.opacity(0.10), radius: 2, y: 1)
                        }
                        .buttonStyle(.plain)
                    }

                    Divider().frame(height: 22)

                    ColorPicker(
                        "",
                        selection: Binding(
                            get: { Color(hex: markup.colorHex) },
                            set: { activeViewModel.recolorSelectedPDFMarkup(colorHex: $0.hexString) }
                        ),
                        supportsOpacity: false
                    )
                    .labelsHidden()
                    .frame(width: 28, height: 28)
                    .accessibilityLabel("自定义颜色")

                    Button {
                        beginEyedropper(for: .pdfMarkupColor(markupID: markup.id), initialHex: markup.colorHex)
                    } label: {
                        Image(systemName: "eyedropper")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.markAccent)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Color.secondary.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("吸取颜色")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .accessibilityLabel("修改标记颜色")

            ForEach(PDFMarkupKind.allCases) { kind in
                let symbolPt: CGFloat = kind == .strikethrough ? 21 : (kind == .underline ? 20 : 19)
                Button {
                    activeViewModel.restyleSelectedPDFMarkup(kind: kind)
                } label: {
                    Image(systemName: kind.systemImage)
                        .font(.system(size: symbolPt, weight: .regular))
                        .foregroundStyle(markup.effectiveStyles.contains(kind) ? Color.markAccent : Color.primary)
                        .frame(width: 40, height: 38)
                }
                .accessibilityLabel(Text(LocalizedStringKey(kind.title)))
            }

            Button {
                activeViewModel.duplicateSelectedPDFMarkup()
            } label: {
                MarkActionIcon(kind: .copy, size: 27)
                    .frame(width: 40, height: 38)
            }
            .accessibilityLabel("原位复制标记")

            Menu {
                Button { activeViewModel.moveSelectedPDFMarkup() } label: {
                    Label("新建上层并移入", systemImage: "rectangle.stack.badge.plus")
                }
                Divider()
                ForEach(Array(activeViewModel.ink.layers.reversed())) { layer in
                    Button { activeViewModel.moveSelectedPDFMarkup(to: layer) } label: {
                        Label(layer.name, systemImage: ownerLayerID == layer.id ? "checkmark" : "square.3.layers.3d")
                    }
                    .disabled(!layer.visible)
                }
            } label: {
                MarkActionIcon(kind: .layers, size: 22)
                    .frame(width: 40, height: 38)
            }
            .accessibilityLabel("移到图层")

            Button {
                activeViewModel.deleteSelectedPDFMarkup()
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.red)
                    .frame(width: 40, height: 38)
            }
            .accessibilityLabel("删除标记")
        }
        .buttonStyle(SelectionIconStyle())
        .foregroundStyle(Color.primary)
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .frame(height: 44)
        .liquidGlass(cornerRadius: 999, interactive: true, opacity: min(0.95, settings.glassOpacity + 0.08))
    }

    private func notePane(
        viewModel: EditorViewModel,
        side: SplitPaneSide,
        isSplit: Bool,
        isActive: Bool,
        onClosePane: (() -> Void)?
    ) -> some View {
        let edge = effectiveToolbarDockEdge
        let bottomToolbarOccupied = !focused && edge == .bottom && (!isSplit || !splitVertical || side == .secondary)
        let rightToolbarOccupied = !focused && edge == .right && (!isSplit || splitVertical || side == .secondary)
        let wbCenterBottom: CGFloat = bottomToolbarOccupied
            ? (max(bottomPaletteHeight, hasVisibleSecondaryOptions ? 92 : 48) + 16 + 12)
            : 24
        let wbCenterTrailing: CGFloat = rightToolbarOccupied
            ? (max(rightPaletteWidth, hasVisibleSecondaryOptions ? 92 : 48) + 12 + 12)
            : 20
        return ZStack(alignment: .bottomLeading) {
            Group {
                if viewModel.item.isWhiteboard {
                    WhiteboardCanvasView(
                        viewModel: viewModel,
                        isActive: isActive,
                        isSecondaryPane: isSplit && side == .secondary,
                        centerBottomInset: wbCenterBottom,
                        centerTrailingInset: wbCenterTrailing
                    ) {
                        if activeSide != side { activeSide = side }
                    }
                } else {
                    PDFCanvasView(viewModel: viewModel, isActive: isActive, isSecondaryPane: isSplit && side == .secondary) {
                        if activeSide != side { activeSide = side }
                    }
                }
            }
            .ignoresSafeArea(.keyboard)
            .overlay(alignment: .top) {
                if isSplit {
                    Rectangle()
                        .fill(isActive
                              ? Color.markAccent.opacity(0.85)
                              : Color.clear)
                        .frame(height: 3)
                        .allowsHitTesting(false)
                }
            }


        }
        .contentShape(Rectangle())
    }

    // MARK: - Top Navigation Bar & Floating Notability Toolbox

    private func topBarTopPadding(in chrome: GeometryProxy) -> CGFloat {
        let statusOffset: CGFloat = hideStatusBar
            ? max(0, CGFloat(toolbarTopInset) - chrome.safeAreaInsets.top)
            : max(0, windowStatusBarTopInset - chrome.safeAreaInsets.top)
        return 6 + statusOffset
    }

    private func topBarMetrics(forWidth width: CGFloat, trafficLightReserve: CGFloat) -> (leftOccupied: CGFloat, rightOccupied: CGFloat, gapWidth: CGFloat, usableWidth: CGFloat) {
        let usableWidth = max(200, width - trafficLightReserve)
        let showTitle = usableWidth >= 560 && width >= 1180
        let leftW: CGFloat = showTitle ? 276 : 132
        let hideStandaloneSettings = usableWidth < 1080
        let compactExport = usableWidth < 1100
        let rightW: CGFloat = (hideStandaloneSettings ? 214 : 254) + (compactExport ? 0 : 44)
        let leftOccupied = 12 + trafficLightReserve + leftW
        let rightOccupied = 12 + rightW
        let gapWidth = width - leftOccupied - rightOccupied - 24
        return (leftOccupied, rightOccupied, gapWidth, usableWidth)
    }

    private func resolvedToolbarDockEdge(forWidth width: CGFloat, trafficLightReserve: CGFloat = 0) -> ToolbarDockEdge {
        let saved = paletteDockEdge
        guard saved == .top else { return saved }
        let m = topBarMetrics(forWidth: width, trafficLightReserve: trafficLightReserve)
        let neededPrimaryW = min(540, CGFloat(primaryBarEntries.count) * 40 + 28)
        if m.usableWidth < 920 || m.gapWidth < min(neededPrimaryW, 470) {
            return .bottom
        }
        return .top
    }

    private var effectiveToolbarDockEdge: ToolbarDockEdge {
        let reserve: CGFloat = switcherWindowControlsLeading > 0 ? max(0, switcherWindowControlsLeading - 4) : 0
        return resolvedToolbarDockEdge(forWidth: containerWidth, trafficLightReserve: reserve)
    }

    private var toolbarPopoverArrowEdge: Edge {
        switch effectiveToolbarDockEdge {
        case .top: return .top
        case .bottom: return .bottom
        case .left: return .leading
        case .right: return .trailing
        }
    }

    private func unifiedTopBar(windowControlsLeading: CGFloat, availableWidth: CGFloat? = nil) -> some View {
        let effEdge = effectiveToolbarDockEdge
        let measuredWidth = (availableWidth ?? containerWidth) > 0 ? (availableWidth ?? containerWidth) : containerWidth
        // Clear iPadOS 26 top-leading traffic light pill (outer VStack already has 12pt horizontal padding)
        let leadingAvoidance: CGFloat = windowControlsLeading > 0 ? max(0, windowControlsLeading - 12 + 8) : 0
        let availableBarWidth = max(160, measuredWidth - leadingAvoidance)
        let showTitleInCapsule = availableBarWidth >= 560 && (measuredWidth >= 1180 || effEdge != .top)
        let compactExport = availableBarWidth < 1100
        let hideStandaloneSettings = availableBarWidth < 1080
        let ultraCompactRight = availableBarWidth < 460
        let ultraNarrow = availableBarWidth < 360
        return HStack(alignment: .top, spacing: ultraNarrow ? 4 : 8) {
            leftNavCapsule(showTitle: showTitleInCapsule, compact: ultraNarrow)
                .padding(.leading, leadingAvoidance)
            Spacer(minLength: 0)
            rightNavCapsule(compactExport: compactExport, hideStandaloneSettings: hideStandaloneSettings, ultraCompact: ultraCompactRight)
        }
        .frame(maxWidth: .infinity)
        .animation(.easeOut(duration: 0.20), value: leadingAvoidance)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { containerWidth = geo.size.width }
                    .onChange(of: geo.size.width) { containerWidth = $0 }
            }
        )
    }

    private func commitInlineTitle() {
        let trimmed = inlineTitleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && trimmed != activeViewModel.item.title {
            store.rename(activeViewModel.item, to: trimmed)
            activeViewModel.item.title = trimmed
        }
        isEditingInlineTitle = false
        inlineTitleFocused = false
    }

    private func commitPageJump() {
        let maxPage = max(1, activeViewModel.pageCount)
        let digits = pageJumpInput.filter(\.isNumber)
        if let entered = Int(digits) {
            let clamped = min(max(1, entered), maxPage)
            activeViewModel.goToPage(clamped - 1)
        }
        isEditingPageJump = false
        pageJumpFocused = false
        activeViewModel.setPageJumpEditing(false)
    }

    private func cancelPageJump() {
        isEditingPageJump = false
        pageJumpFocused = false
        activeViewModel.setPageJumpEditing(false)
    }

    private func leftNavCapsule(showTitle: Bool, compact: Bool = false) -> some View {
        let btnW: CGFloat = compact ? 28 : 32
        return HStack(spacing: compact ? 2 : 4) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.headline)
                    .frame(width: btnW, height: 36)
            }
            .accessibilityLabel("返回")

            if showTitle {
                if isEditingInlineTitle {
                    TextField("笔记标题", text: $inlineTitleDraft)
                        .font(.subheadline.weight(.semibold))
                        .textFieldStyle(.plain)
                        .focused($inlineTitleFocused)
                        .submitLabel(.done)
                        .frame(minWidth: 92, maxWidth: 168, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .onSubmit { commitInlineTitle() }
                        .onChange(of: inlineTitleFocused) { focused in
                            if !focused && isEditingInlineTitle {
                                commitInlineTitle()
                            }
                        }
                } else {
                    Button {
                        inlineTitleDraft = activeViewModel.item.title
                        isEditingInlineTitle = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                            inlineTitleFocused = true
                        }
                    } label: {
                        Text(activeViewModel.item.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .frame(maxWidth: 120, alignment: .leading)
                            .padding(.horizontal, 4)
                            .frame(height: 36)
                            .contentShape(Capsule())
                            .contentShape(.hoverEffect, Capsule())
                            .hoverEffect(.highlight)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("重命名笔记标题")
                }
            }

            Button { activeViewModel.undo() } label: {
                Image(systemName: "arrow.uturn.backward")
                    .frame(width: btnW, height: 36)
            }
            .disabled(!activeViewModel.canUndo)
            .accessibilityLabel("撤销")

            Button { activeViewModel.redo() } label: {
                Image(systemName: "arrow.uturn.forward")
                    .frame(width: btnW, height: 36)
            }
            .disabled(!activeViewModel.canRedo)
            .accessibilityLabel("重做")
        }
        .buttonStyle(SelectionIconStyle())
        .padding(.horizontal, compact ? 6 : 10)
        .padding(.vertical, 5)
        .liquidGlass(cornerRadius: 999, interactive: false)
    }

    private func rightNavCapsule(compactExport: Bool, hideStandaloneSettings: Bool = false, ultraCompact: Bool = false) -> some View {
        let _ = appTheme.themeHex
        return HStack(spacing: 2) {
            // 1) Layers (moves into menu on ultra-compact Slide Over so nav bar stays clean)
            if !ultraCompact {
                Button { showingLayers = true } label: {
                    MarkActionIcon(kind: .layers, size: 18)
                        .frame(width: 34, height: 36)
                }
                .accessibilityLabel("图层")
            }

            // 2) Settings (moves into `...` menu early when width is constrained to prevent toolbar collision)
            if !ultraCompact && !hideStandaloneSettings {
                Button { showingGlobalSettings = true } label: {
                    Image(systemName: "slider.horizontal.3")
                        .frame(width: 34, height: 36)
                }
                .accessibilityLabel("偏好与工具栏设置")
            }

            // 3) Page / Canvas menu (reorganized into 4 clean logical groups)
            Menu {
                if ultraCompact {
                    Section("快捷面板") {
                        Button { showingLayers = true } label: {
                            Label {
                                Text("图层管理")
                            } icon: {
                                Image(uiImage: MarkActionIcon.templateUIImage(.layers, size: 18))
                            }
                        }
                        Button { showingSplitPicker = true } label: {
                            Label(LocalizedStringKey(isSplit ? "管理双开笔记" : "双开笔记"), systemImage: "rectangle.split.2x1")
                        }
                        if isSplit && canHorizontalSplit {
                            Button {
                                withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                                    splitVertical.toggle()
                                    ratio = 0.5
                                }
                            } label: {
                                Label(LocalizedStringKey(splitVertical ? "切换为左右分屏" : "切换为上下分屏"),
                                      systemImage: splitVertical ? "rectangle.split.2x1" : "rectangle.split.1x2")
                            }
                        }
                    }
                }
                Section("纸张与内容") {
                    Button {
                        templatePickerSingleDefault = false
                        templatePickerPage = activeViewModel.currentPage
                    } label: {
                        Label(LocalizedStringKey(activeViewModel.item.isWhiteboard ? "白板背景与网格…" : "纸张与模板…"),
                              systemImage: "square.grid.3x3")
                    }
                    if !activeViewModel.item.isWhiteboard {
                        Menu {
                            Button {
                                activeViewModel.expandPageMargins(
                                    pageIndex: activeViewModel.currentPage,
                                    leftRatio: 0.40, rightRatio: 0, topRatio: 0, bottomRatio: 0,
                                    applyToAllPages: false, usePageTemplate: true
                                )
                            } label: {
                                Label("左侧拓展", systemImage: "arrow.left.to.line")
                            }
                            Button {
                                activeViewModel.expandPageMargins(
                                    pageIndex: activeViewModel.currentPage,
                                    leftRatio: 0, rightRatio: 0.40, topRatio: 0, bottomRatio: 0,
                                    applyToAllPages: false, usePageTemplate: true
                                )
                            } label: {
                                Label("右侧拓展", systemImage: "arrow.right.to.line")
                            }
                            Button {
                                activeViewModel.expandPageMargins(
                                    pageIndex: activeViewModel.currentPage,
                                    leftRatio: 0.35, rightRatio: 0.35, topRatio: 0, bottomRatio: 0,
                                    applyToAllPages: false, usePageTemplate: true
                                )
                            } label: {
                                Label("两侧拓展", systemImage: "arrow.left.and.right")
                            }
                            Divider()
                            Button {
                                marginEditorPage = activeViewModel.currentPage
                            } label: {
                                Label("拓展设置 / 应用至所有页面…", systemImage: "slider.horizontal.3")
                            }
                        } label: {
                            Label("页面留白（拓展页面）", systemImage: "arrow.up.left.and.arrow.down.right")
                        }
                    }
                    Button {
                        tagEditorPage = activeViewModel.currentPage
                    } label: {
                        let pageTags = activeViewModel.ink.tags(for: activeViewModel.currentPage)
                        if pageTags.isEmpty {
                            Label("管理本页标签 (#)", systemImage: "number")
                        } else {
                            Label("本页标签（\(pageTags.count)）", systemImage: "number")
                        }
                    }
                    Button {
                        pendingLinkBounds = nil
                        showingLinkPicker = true
                    } label: {
                        Label("插入跳转链接…", systemImage: "link.badge.plus")
                    }
                    Menu {
                        Button {
                            measuringTool.toggle(.ruler)
                        } label: {
                            Label("数字直尺", systemImage: measuringTool.kind == .ruler ? "checkmark" : "ruler")
                        }
                        Button {
                            measuringTool.toggle(.protractor)
                        } label: {
                            Label("量角器", systemImage: measuringTool.kind == .protractor ? "checkmark" : "angle")
                        }
                        if measuringTool.kind != .none {
                            Divider()
                            Button {
                                measuringTool.kind = .none
                            } label: {
                                Label("关闭测量工具", systemImage: "xmark")
                            }
                        }
                    } label: {
                        Label("数字尺规", systemImage: "ruler")
                    }
                    Button {
                        withAnimation(.spring(response: 0.36, dampingFraction: 0.86, blendDuration: 0.12)) {
                            showingTranscriptSidebar = false
                            showingThumbnails = true
                            sidebarTab = 0
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                            sidebarSearchFocused = true
                        }
                    } label: {
                        Label("搜索文本与手写", systemImage: "magnifyingglass")
                    }
                    if activeViewModel.currentPageHasTapes {
                        Button {
                            activeViewModel.revealAllTapes(revealed: !activeViewModel.allCurrentTapesRevealed)
                        } label: {
                            Label(LocalizedStringKey(activeViewModel.allCurrentTapesRevealed ? "全部遮盖胶带" : "全部揭示胶带"),
                                  systemImage: activeViewModel.allCurrentTapesRevealed ? "eye.slash" : "eye")
                        }
                    }
                    if !activeViewModel.item.isWhiteboard {
                        Menu {
                            Button {
                                activeViewModel.setNoteSinglePage(false)
                            } label: {
                                Label("无缝（上下连续）", systemImage: !activeViewModel.effectiveSinglePage ? "checkmark" : "rectangle.split.1x2")
                            }
                            Button {
                                activeViewModel.setNoteSinglePage(true)
                            } label: {
                                Label("单页（左右翻页）", systemImage: activeViewModel.effectiveSinglePage ? "checkmark" : "book.pages")
                            }
                        } label: {
                            Label("视图设置（\(L10n(activeViewModel.effectiveSinglePage ? "单页" : "无缝"))）",
                                  systemImage: activeViewModel.effectiveSinglePage ? "book.pages" : "rectangle.split.1x2")
                        }
                        Menu {
                            Button { activeViewModel.addBlankPageAfterCurrent() } label: {
                                Label("添加空白页（在后面）", systemImage: "doc.badge.plus")
                            }
                            Button { activeViewModel.duplicateCurrentPage() } label: {
                                Label {
                                    Text("复制当前页（含批注）")
                                } icon: {
                                    Image(uiImage: MarkActionIcon.templateUIImage(.duplicate, size: 18))
                                }
                            }
                            Button { activeViewModel.toggleBookmarkCurrentPage() } label: {
                                Label(LocalizedStringKey(activeViewModel.ink.bookmarks.contains {
                                          $0.page == activeViewModel.currentPage
                                      } ? "移除本页页签" : "为本页添加页签"),
                                      systemImage: "bookmark")
                            }
                            Button { showingAddOutline = true } label: {
                                Label("添加大纲条目", systemImage: "list.bullet.indent")
                            }
                            Divider()
                            Button(role: .destructive) {
                                confirmingDeletePage = true
                            } label: {
                                Label("删除当前页", systemImage: "trash")
                            }
                        } label: {
                            Label("页面操作", systemImage: "doc.on.doc")
                        }
                    }
                }

                Section("导入与导出") {
                    if !activeViewModel.item.isWhiteboard {
                        Button { showingInNoteImporter = true } label: {
                            Label("导入文件", systemImage: "square.and.arrow.down")
                        }
                    }
                    Button(action: quickPDF) {
                        Label(LocalizedStringKey(quickExporting ? "正在导出…" : "快速导出 PDF"), systemImage: "square.and.arrow.up")
                    }.disabled(quickExporting)
                    Button { showingExportOptions = true } label: {
                        Label("导出为…", systemImage: "square.and.arrow.up.on.square")
                    }
                }

                Section("辅助与笔记") {
                    Toggle(isOn: $alignObjects) {
                        Label("智能对齐参考线", systemImage: "align.horizontal.center")
                    }
                    Button { history = true } label: { Label("版本历史", systemImage: "clock.arrow.circlepath") }
                    Button { details = true } label: { Label("笔记信息", systemImage: "info.circle") }
                    Button { showingGlobalSettings = true } label: { Label("笔记设置", systemImage: "gearshape") }
                }

                Section {
                    Button(role: .destructive) {
                        confirmingClearPage = true
                    } label: {
                        Label(LocalizedStringKey(activeViewModel.item.isWhiteboard ? "清空当前图层白板" : "清空本页批注"),
                              systemImage: "xmark.circle")
                    }
                    Button {
                        let model = activeViewModel
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        preparingDiagnostics = true
                        Task { @MainActor in
                        do {
                            let url = try await model.diagnosticArchive()
                            exportPayload = ExportActivityPayload(urls: [url], temporary: true)
                        } catch {
                            model.errorMessage = L10nFormat("无法生成诊断日志：%@", error.localizedDescription)
                        }
                        preparingDiagnostics = false
                        }
                    } label: {
                        Label(LocalizedStringKey(preparingDiagnostics ? "正在打包…" : "导出诊断日志"), systemImage: "waveform.path.ecg")
                    }.disabled(preparingDiagnostics)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .frame(width: 34, height: 36)
            }
            .modifier(NavMenuHoverModifier())
            .accessibilityLabel("页面操作")

            // 4) Dual-note split toggle + Orientation switch (左右/上下)
            if !ultraCompact {
                if isSplit && canHorizontalSplit {
                    Button {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                            splitVertical.toggle()
                            ratio = 0.5
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: splitVertical ? "arrow.left.and.right" : "arrow.up.and.down")
                                .font(.system(size: 11, weight: .bold))
                            Image(systemName: splitVertical ? "rectangle.split.2x1" : "rectangle.split.1x2")
                                .font(.system(size: 14, weight: .medium))
                        }
                        .foregroundStyle(Color.markAccent)
                        .padding(.horizontal, 8)
                        .frame(height: 28)
                        .background(Color.markAccent.opacity(0.12), in: Capsule())
                        .frame(height: 36)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(SelectionIconStyle())
                    .accessibilityLabel(Text(LocalizedStringKey(splitVertical ? "切换为左右分屏" : "切换为上下分屏")))
                }

                Button {
                    showingSplitPicker = true
                } label: {
                    Image(systemName: isSplit
                          ? (splitVertical || !canHorizontalSplit ? "rectangle.split.1x2.fill" : "rectangle.split.2x1.fill")
                          : "rectangle.split.2x1")
                        .foregroundStyle(isSplit ? Color.markAccent : Color.primary)
                        .frame(width: 34, height: 36)
                }
                .accessibilityLabel("双开笔记")
            }

            // 5) Right sidebar (Pages / Bookmarks / Outline / Layers + Inline Search)
            Button {
                withAnimation(.spring(response: 0.36, dampingFraction: 0.86, blendDuration: 0.12)) {
                    showingTranscriptSidebar = false
                    showingThumbnails.toggle()
                }
            } label: {
                Image(systemName: "sidebar.right")
                    .foregroundStyle(showingThumbnails ? Color.markAccent : Color.primary)
                    .frame(width: 34, height: 36)
            }
            .accessibilityLabel("侧栏")

            // 6) Export
            Button { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil); showingExportOptions = true } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.and.arrow.up")
                    if !compactExport {
                        Text("导出")
                    }
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, compactExport ? 10 : 12)
                .frame(height: 34)
                .background(Color(hex: appTheme.themeHex).opacity(0.90),
                            in: Capsule())
                .foregroundStyle(AppTheme.contrastingTextColor(for: appTheme.themeHex))
                .contentShape(Capsule())
            }
            .buttonStyle(NavExportButtonStyle())
            .accessibilityLabel("导出")
        }
        .buttonStyle(SelectionIconStyle())
        .foregroundStyle(.primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .liquidGlass(cornerRadius: 999, interactive: false)
        .popover(isPresented: $showingLayers) {
            LayersPanel(viewModel: activeViewModel)
                .frame(width: 340, height: 480)
        }
    }

    // MARK: - Floating Notability Audio Bar (Recording & Note Replay Playback)

    @ViewBuilder
    private func linkJumpBackBanner(_ record: LinkJumpRecord) -> some View {
        let sameNote = record.sourceNoteID == activeViewModel.item.id
        let titleText = sameNote
            ? L10nFormat("返回第 %d 页", record.sourcePage + 1)
            : L10nFormat("返回「%@」第 %d 页", record.sourceTitle, record.sourcePage + 1)
        HStack(spacing: 8) {
            Button {
                if let back = linkNav.popJumpBack() {
                    if back.sourceNoteID == activeViewModel.item.id {
                        activeViewModel.goToPage(back.sourcePage)
                    } else {
                        linkNav.requestCrossNoteJump(
                            noteID: back.sourceNoteID,
                            pageIndex: back.sourcePage,
                            title: back.sourceTitle
                        )
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.markAccent)
                    Text(titleText)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)

            Button {
                withAnimation(.easeOut(duration: 0.18)) {
                    linkNav.dismissBanner()
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .padding(4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭返回提示")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .liquidGlass(cornerRadius: 999, interactive: true)
    }

    private var floatingAudioBar: some View {
        FloatingAudioBarView(
            audio: activeAudio,
            clock: activeAudio.clock,
            showingTranscriptSidebar: $showingTranscriptSidebar,
            showingPlaybackSettingsPopover: $showingPlaybackSettingsPopover,
            onOpenTranscript: {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                    showingThumbnails = false
                    showingSearch = false
                    showingTranscriptSidebar = true
                }
            },
            onToggleTranscript: {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                    showingThumbnails = false
                    showingSearch = false
                    showingTranscriptSidebar.toggle()
                }
            }
        )
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    // MARK: - Zoom Percentage Indicator Below Toolbar

    private var zoomBadge: some View {
        Button {
            activeViewModel.resetZoom()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.caption2.weight(.semibold))
                Text("\(activeViewModel.zoomPercentage)%")
                    .font(.caption.monospacedDigit().weight(.semibold))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .liquidGlass(cornerRadius: 999, interactive: false)
        }
        .buttonStyle(.plain)
        .transition(.opacity.combined(with: .move(edge: .top)))
        .accessibilityLabel("缩放比例 \(activeViewModel.zoomPercentage)%，点按重置为 100%")
    }

    // MARK: - Floating Notability-Style 4-Edge Dockable Toolbox

    private enum ToolbarDockEdge: String, CaseIterable {
        case top, bottom, left, right
        var isVertical: Bool { self == .left || self == .right }
    }

    @AppStorage("palette.dockEdge") private var paletteDockEdgeRaw = ToolbarDockEdge.top.rawValue
    @State private var verticalMainBarHeight: CGFloat = 0
    @State private var paletteDragTranslation = CGSize.zero
    @State private var isDraggingPalette = false
    @State private var hoveredDockEdge: ToolbarDockEdge? = nil
    @State private var toolbarPageIndex: Int = 0
    @State private var toolbarPageDragOffset: CGFloat = 0
    @State private var showingVerticalWidthPopover = false
    @State private var showingVerticalOpacityPopover = false
    @State private var showingVerticalFontPopover = false

    private var paletteDockEdge: ToolbarDockEdge {
        ToolbarDockEdge(rawValue: paletteDockEdgeRaw) ?? .top
    }

    private enum PrimaryBarEntry: Identifiable {
        case tool(ToolKind)
        case ruler
        case photo
        case audio
        case search

        var id: String {
            switch self {
            case .tool(let k): return "tool.\(k.rawValue)"
            case .ruler: return "util.ruler"
            case .photo: return "util.photo"
            case .audio: return "util.audio"
            case .search: return "util.search"
            }
        }
    }

    private var primaryBarEntries: [PrimaryBarEntry] {
        settings.visibleOrderedTools.map { .tool($0) } + [.ruler, .photo, .audio, .search]
    }

    private func detectHoveredDockEdge(for point: CGPoint, in chrome: GeometryProxy, topInset: CGFloat) -> ToolbarDockEdge? {
        let snapThreshold = min(160.0, min(chrome.size.width, chrome.size.height) * 0.25)
        let candidates: [(ToolbarDockEdge, CGFloat)] = [
            (.top, abs(point.y - (topInset + 24))),
            (.bottom, abs((chrome.size.height - 32) - point.y)),
            (.left, abs(point.x - 32)),
            (.right, abs((chrome.size.width - 32) - point.x))
        ]
        guard let nearest = candidates.min(by: { $0.1 < $1.1 }), nearest.1 <= snapThreshold else {
            return nil
        }
        return nearest.0
    }

    @ViewBuilder
    private func dockPreviewOverlay(in chrome: GeometryProxy, topInset: CGFloat) -> some View {
        let horizW = min(max(280, chrome.size.width - 140), 560)
        let horizH: CGFloat = 46
        let vertW: CGFloat = 50
        let vertH = min(max(260, chrome.size.height - topInset - 120), 460)
        let midY = (topInset + chrome.size.height) * 0.5

        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .opacity(0.76)
                .overlay(Color.black.opacity(0.05))
                .ignoresSafeArea()
                .allowsHitTesting(false)

            ForEach(ToolbarDockEdge.allCases, id: \.self) { edge in
                let isTarget = hoveredDockEdge == edge
                let slotSize = edge.isVertical ? CGSize(width: vertW, height: vertH) : CGSize(width: horizW, height: horizH)
                let center: CGPoint = {
                    switch edge {
                    case .top: return CGPoint(x: chrome.size.width * 0.5, y: topInset + horizH * 0.5)
                    case .bottom: return CGPoint(x: chrome.size.width * 0.5, y: chrome.size.height - 16 - horizH * 0.5)
                    case .left: return CGPoint(x: 12 + vertW * 0.5, y: midY)
                    case .right: return CGPoint(x: chrome.size.width - 12 - vertW * 0.5, y: midY)
                    }
                }()
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(isTarget ? Color.markAccent.opacity(0.22) : Color.primary.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .strokeBorder(
                                isTarget ? Color.markAccent : Color.primary.opacity(0.26),
                                style: StrokeStyle(lineWidth: isTarget ? 2.4 : 1.5, dash: isTarget ? [] : [6, 5])
                            )
                    )
                    .frame(width: slotSize.width, height: slotSize.height)
                    .scaleEffect(isTarget ? 1.03 : 1.0)
                    .shadow(color: isTarget ? Color.markAccent.opacity(0.25) : .clear, radius: 12, y: 2)
                    .position(center)
                    .animation(.spring(response: 0.24, dampingFraction: 0.8), value: isTarget)
                    .allowsHitTesting(false)
            }
        }
        .transition(.opacity)
    }

    private func movablePalette(in chrome: GeometryProxy) -> some View {
        let top = topBarTopPadding(in: chrome)
        let width = chrome.size.width
        let trafficLightReserve: CGFloat = chrome.windowControlsLeadingInset > 0 ? max(0, chrome.windowControlsLeadingInset - 4) : 0
        let edge: ToolbarDockEdge = resolvedToolbarDockEdge(forWidth: width, trafficLightReserve: trafficLightReserve)
        // Top stays single-row only when there is clean clearance from both corner capsules; otherwise auto-docks to bottom.
        let verticalSafeTop = top + 54
        let bottomMargin: CGFloat = 16
        let sideMargin: CGFloat = 12
        let topMetrics = topBarMetrics(forWidth: width, trafficLightReserve: trafficLightReserve)
        let maxTopBarWidth = max(200, topMetrics.gapWidth)
        let topCenterOffsetX: CGFloat = edge == .top ? (topMetrics.leftOccupied - topMetrics.rightOccupied) * 0.5 : 0
        let bottomReserve: CGFloat = width < 500 ? 20 : (width < 700 ? 32 : 120)
        let maxHorizontalBarWidth = edge == .top ? maxTopBarWidth
            : max(180, width - bottomReserve)
        let maxSecondaryWidth = maxHorizontalBarWidth
        let maxVerticalHeight = max(240, chrome.size.height - verticalSafeTop - bottomMargin - 12)

        let dockAlignment: Alignment = {
            switch edge {
            case .top: return .top
            case .bottom: return .bottom
            case .left: return .leading
            case .right: return .trailing
            }
        }()

        // Repositioning the toolbar ONLY triggers after a long-press on the primary toolbar
        // (finger or Apple Pencil) followed by dragging; taps and direct swipes never move it.
        let dragGesture = LongPressGesture(minimumDuration: 0.35, maximumDistance: 12)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named("editorChrome")))
            .onChanged { phase in
                switch phase {
                case .first:
                    break
                case .second(true, let drag):
                    if !isDraggingPalette {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.easeOut(duration: 0.16)) {
                            isDraggingPalette = true
                        }
                    }
                    if let value = drag {
                        paletteDragTranslation = value.translation
                        let nextHover = detectHoveredDockEdge(for: value.location, in: chrome, topInset: top)
                        if nextHover != hoveredDockEdge {
                            hoveredDockEdge = nextHover
                            if nextHover != nil {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            }
                        }
                    }
                case .second(false, _):
                    break
                }
            }
            .onEnded { phase in
                let dragValue: DragGesture.Value? = {
                    if case .second(true, let drag) = phase { return drag }
                    return nil
                }()
                let finalTarget: ToolbarDockEdge? = {
                    guard isDraggingPalette, let value = dragValue else { return nil }
                    return hoveredDockEdge
                        ?? detectHoveredDockEdge(for: value.predictedEndLocation, in: chrome, topInset: top)
                        ?? detectHoveredDockEdge(for: value.location, in: chrome, topInset: top)
                }()
                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                    if let target = finalTarget {
                        paletteDockEdgeRaw = target.rawValue
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    }
                    paletteDragTranslation = .zero
                    isDraggingPalette = false
                    hoveredDockEdge = nil
                }
            }

        return ZStack {
            if isDraggingPalette {
                dockPreviewOverlay(in: chrome, topInset: top)
            }
            // Anchor strictly to the docked edge via native SwiftUI frame alignment (NOT delayed
            // GeometryReader .position) so expanding/collapsing Layer 2 causes 0.0 pt jitter on Layer 1!
            Group {
                if edge.isVertical {
                    verticalToolPalette(edge: edge, maxHeight: maxVerticalHeight, dragGesture: dragGesture)
                } else {
                    toolPalette(
                        expandUpward: edge == .bottom,
                        maxPrimaryWidth: maxHorizontalBarWidth,
                        maxSecondaryWidth: maxSecondaryWidth,
                        dragGesture: dragGesture
                    )
                }
            }
            .scaleEffect(isDraggingPalette ? 0.94 : 1.0)
            .shadow(color: isDraggingPalette ? Color.black.opacity(0.22) : .clear, radius: 18, y: 6)
            .offset(
                x: paletteDragTranslation.width + topCenterOffsetX,
                y: paletteDragTranslation.height
            )
            .padding(.top, edge == .top ? top : (edge.isVertical ? verticalSafeTop : 0))
            .padding(.bottom, edge == .bottom ? bottomMargin : (edge.isVertical ? bottomMargin : 0))
            .padding(.leading, edge == .left ? sideMargin : 0)
            .padding(.trailing, edge == .right ? sideMargin : 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: dockAlignment)
            .animation(.easeOut(duration: 0.16), value: isDraggingPalette)
        }
    }

    private var hasVisibleSecondaryOptions: Bool {
        showColorRow && tool.hasSecondaryOptionsRow
    }

    @ViewBuilder
    private func primaryUtilityButton(_ entry: PrimaryBarEntry, vertical: Bool) -> some View {
        let w: CGFloat = vertical ? 34 : 32
        let h: CGFloat = vertical ? 32 : 34
        switch entry {
        case .tool(let kind):
            toolButton(kind)
        case .ruler:
            let active = measuringTool.kind != .none
            Button {
                if measuringTool.kind == .none {
                    measuringTool.kind = .ruler
                } else {
                    measuringTool.kind = .none
                }
            } label: {
                Image(systemName: measuringTool.kind == .protractor ? "angle" : "ruler")
                    .font(.system(size: 16, weight: active ? .semibold : .regular))
                    .foregroundStyle(active ? Color.markAccent : .primary)
                    .frame(width: w, height: h)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(active ? Color.markAccent.opacity(0.16) : Color.clear)
                    )
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button { measuringTool.kind = .ruler } label: { Label("数字直尺", systemImage: "ruler") }
                Button { measuringTool.kind = .protractor } label: { Label("量角器", systemImage: "angle") }
                if active {
                    Button { measuringTool.kind = .none } label: { Label("关闭尺规", systemImage: "xmark") }
                }
            }
            .accessibilityLabel("数字直尺与量角器")
        case .photo:
            Button { showingPhotoPicker = true } label: {
                Image(systemName: "plus.circle")
                    .font(.system(size: 18))
                    .frame(width: w, height: h)
            }
            .accessibilityLabel("插入相册图片")
        case .audio:
            Button { showingAudio = true } label: {
                ToolbarMicIcon(isRecording: activeAudio.isRecording)
                    .frame(width: 24, height: 24)
                    .frame(width: w, height: h)
            }
            .accessibilityLabel("录音")
            .popover(isPresented: $showingAudio, arrowEdge: toolbarPopoverArrowEdge) {
                AudioNotesView(audio: activeAudio) {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                        showingThumbnails = false
                        showingSearch = false
                        showingTranscriptSidebar = true
                    }
                }
                .frame(width: 360, height: 480)
            }
        case .search:
            Button {
                if showingThumbnails && (!sidebarSearchQuery.isEmpty || sidebarSearchFocused) {
                    withAnimation(.easeOut(duration: 0.22)) {
                        sidebarSearchFocused = false
                        sidebarSearchQuery = ""
                        showingThumbnails = false
                    }
                } else {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                        showingTranscriptSidebar = false
                        showingThumbnails = true
                        sidebarTab = 0
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                        sidebarSearchFocused = true
                    }
                }
            } label: {
                ToolbarSearchIcon(isActive: showingThumbnails && (!sidebarSearchQuery.isEmpty || sidebarSearchFocused))
                    .frame(width: 24, height: 24)
                    .frame(width: w, height: h)
            }
            .accessibilityLabel("搜索手写与文本")
        }
    }

    // Unified single-container vertical toolbar (Left expands Right, Right expands Left) —
    // identical design language to Top/Bottom rotated 90°, with zero Layer-1 jitter!
    private func verticalToolPalette(edge: ToolbarDockEdge, maxHeight: CGFloat, dragGesture: some Gesture) -> AnyView {
        let mainBarContent = AnyView(VStack(spacing: 5) {
            ForEach(settings.visibleOrderedTools) { kind in
                toolButton(kind)
            }
            Divider().frame(width: 24)
            primaryUtilityButton(.photo, vertical: true)
            primaryUtilityButton(.audio, vertical: true)
            primaryUtilityButton(.search, vertical: true)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 6))

        let mainColumn = AnyView(ViewThatFits(in: .vertical) {
            mainBarContent
            ScrollView(.vertical, showsIndicators: false) {
                mainBarContent
            }
            .frame(maxHeight: maxHeight)
        }
        .fixedSize(horizontal: true, vertical: false)
        .simultaneousGesture(dragGesture)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { verticalMainBarHeight = geo.size.height }
                    .onChange(of: geo.size.height) { verticalMainBarHeight = $0 }
            }
        ))

        let clampedSecondaryHeight = min(maxHeight, verticalMainBarHeight > 60 ? verticalMainBarHeight : maxHeight)
        let erasedSecondaryStrip = AnyView(verticalSecondaryStrip)
        let secondaryColumn = AnyView(ViewThatFits(in: .vertical) {
            erasedSecondaryStrip
            ScrollView(.vertical, showsIndicators: false) {
                erasedSecondaryStrip
            }
            .frame(maxHeight: clampedSecondaryHeight)
        }
        .frame(maxHeight: clampedSecondaryHeight)
        .fixedSize(horizontal: true, vertical: false))

        return AnyView(HStack(alignment: .center, spacing: 0) {
            if edge == .right && hasVisibleSecondaryOptions {
                secondaryColumn
                    .transition(.opacity)
                Divider()
                    .frame(height: min(maxHeight - 28, 320))
                    .padding(.vertical, 10)
            }
            mainColumn
            if edge == .left && hasVisibleSecondaryOptions {
                Divider()
                    .frame(height: min(maxHeight - 28, 320))
                    .padding(.vertical, 10)
                secondaryColumn
                    .transition(.opacity)
            }
        }
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        if edge == .right { rightPaletteWidth = geo.size.width }
                    }
                    .onChange(of: geo.size.width) { w in
                        if edge == .right { rightPaletteWidth = w }
                    }
            }
        )
        .background(Color.black.opacity(0.001))
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .liquidGlass(cornerRadius: 22, interactive: false))
    }

    private var verticalColorColumn: some View {
        let hexes = settings.swatches(for: tool)
        let activeHex = settings.colorHex(for: tool).uppercased()
        let isCustomColor = !hexes.contains(activeHex)
        return VStack(spacing: 7) {
            ForEach(Array(hexes.enumerated()), id: \.element) { idx, hex in
                let selected = activeHex == hex
                Button {
                    if selected {
                        palettePopoverSlot = idx
                    } else {
                        activeViewModel.settings.setColorHex(hex, for: tool)
                    }
                } label: {
                    Circle()
                        .fill(Color.markSample(hex))
                        .frame(width: 22, height: 22)
                        .opacity(draggingSwatchHex == hex ? 0.55 : 1.0)
                        .scaleEffect(draggingSwatchHex == hex ? 1.12 : 1.0)
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white, lineWidth: selected ? 2 : 0)
                        )
                        .overlay(
                            Circle()
                                .stroke(selected ? Color.markAccent : Color.primary.opacity(0.15),
                                        lineWidth: selected ? 2 : 0.8)
                                .padding(selected ? -2 : 0)
                        )
                }
                .buttonStyle(.plain)
                .onDrag {
                    draggingSwatchHex = hex
                    return NSItemProvider(object: hex as NSString)
                }
                .onDrop(of: [.text], delegate: SwatchReorderDropDelegate(
                    targetHex: hex,
                    tool: tool,
                    viewModel: activeViewModel,
                    draggingHex: $draggingSwatchHex
                ))
                .popover(isPresented: Binding(
                    get: { palettePopoverSlot == idx },
                    set: { if !$0 && palettePopoverSlot == idx { palettePopoverSlot = nil } }
                ), arrowEdge: toolbarPopoverArrowEdge) {
                    PalettePanel(
                        viewModel: activeViewModel,
                        editingSlotIndex: idx,
                        onStartEyedropper: {
                            beginEyedropper(
                                for: .toolColor(editingSlot: idx, wasShowingPalette: false),
                                initialHex: hex
                            )
                        }
                    )
                    .frame(minWidth: 270, idealWidth: 340, maxWidth: 360, minHeight: 200, idealHeight: 450, maxHeight: 470)
                    .modifier(CompactPopoverAdaptation())
                }
                .contextMenu {
                    Button {
                        activeViewModel.settings.setColorHex(hex, for: tool)
                        palettePopoverSlot = idx
                    } label: {
                        Label("编辑颜色…", systemImage: "paintpalette")
                    }
                    Button(role: .destructive) {
                        activeViewModel.settings.removeSwatch(hex, for: tool)
                    } label: {
                        Label("删除颜色", systemImage: "trash")
                    }.disabled(hexes.count == 1)
                }
                .accessibilityLabel("颜色 \(hex)")
            }
            Button { palettePopoverSlot = -1 } label: {
                ZStack {
                    Circle()
                        .fill(isCustomColor ? Color.markSample(activeHex) : Color.secondary.opacity(0.16))
                        .frame(width: 23, height: 23)
                        .overlay(
                            Circle()
                                .stroke(isCustomColor ? Color.markAccent : Color.clear, lineWidth: 2)
                                .padding(isCustomColor ? -2 : 0)
                        )
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(isCustomColor ? .white : .secondary)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("更多颜色")
            .popover(isPresented: Binding(
                get: { palettePopoverSlot == -1 || showingPalette },
                set: {
                    if !$0 {
                        if palettePopoverSlot == -1 { palettePopoverSlot = nil }
                        showingPalette = false
                    }
                }
            ), arrowEdge: toolbarPopoverArrowEdge) {
                PalettePanel(
                    viewModel: activeViewModel,
                    editingSlotIndex: nil,
                    onStartEyedropper: {
                        beginEyedropper(
                            for: .toolColor(editingSlot: nil, wasShowingPalette: showingPalette),
                            initialHex: activeHex
                        )
                    }
                )
                .frame(minWidth: 270, idealWidth: 340, maxWidth: 360, minHeight: 200, idealHeight: 450, maxHeight: 470)
                .modifier(CompactPopoverAdaptation())
            }
        }
    }

    private func isLowContrastInk(_ hex: String) -> Bool {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        guard UIColor(hex: hex).getRed(&r, green: &g, blue: &b, alpha: &a) else { return false }
        let lum = 0.299 * r + 0.587 * g + 0.114 * b
        return colorScheme == .dark ? (lum < 0.18) : (lum > 0.84)
    }

    private var verticalThicknessDots: some View {
        let activeSlot = settings.selectedWidthSlot(for: tool)
        let activeHex = settings.colorHex(for: tool)
        let lowContrast = tool != .eraser && isLowContrastInk(activeHex)
        let dotColor: Color = tool == .eraser
            ? Color.primary.opacity(0.75)
            : Color.markSample(activeHex)

        return VStack(spacing: 8) {
            ForEach(0..<3, id: \.self) { slot in
                let isSelected = activeSlot == slot
                let diameter = settings.dotDiameter(for: tool, slot: slot)
                Button {
                    if isSelected {
                        showingVerticalWidthPopover = true
                    } else {
                        activeViewModel.settings.selectWidthSlot(slot, for: tool)
                    }
                } label: {
                    if tool == .pencil {
                        let pencilBg: Color = lowContrast
                            ? (colorScheme == .dark ? Color.white.opacity(isSelected ? 0.24 : 0.14)
                                                    : Color.black.opacity(isSelected ? 0.28 : 0.18))
                            : Color.primary.opacity(isSelected ? 0.1 : 0)
                        StrokeRenderer.graphiteSwatch(width: diameter * 0.68, color: dotColor, density: settings.pencilOpacity)
                            .frame(width: 28, height: 28)
                            .background(pencilBg, in: RoundedRectangle(cornerRadius: 9))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9)
                                    .strokeBorder(isSelected && lowContrast ? Color.markAccent : Color.clear, lineWidth: 1.4)
                            )
                            .contentShape(Rectangle())
                    } else {
                        ZStack {
                            if isSelected {
                                Circle()
                                    .stroke(Color.markAccent, lineWidth: 1.5)
                                    .frame(width: 24, height: 24)
                            }
                            Circle()
                                .fill(dotColor)
                                .overlay(
                                    Circle()
                                        .strokeBorder(
                                            lowContrast ? Color.primary.opacity(colorScheme == .dark ? 0.42 : 0.34) : Color.clear,
                                            lineWidth: 1.0
                                        )
                                )
                                .shadow(color: lowContrast && colorScheme != .dark ? Color.black.opacity(0.10) : .clear, radius: 1, y: 0.5)
                                .frame(width: diameter, height: diameter)
                        }
                        .frame(width: 25, height: 25)
                        .contentShape(Circle())
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("预设粗细 \(slot + 1)，再次点击微调")
            }
        }
        .popover(isPresented: $showingVerticalWidthPopover, arrowEdge: toolbarPopoverArrowEdge) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("\(L10n(tool.title))粗细")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(String(format: "%.2f pt", settings.width(for: tool)))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Group {
                    if let ticks = tool.widthTicks {
                        Slider(value: Binding(
                            get: { Double(ticks.firstIndex(of: settings.width(for: tool)) ?? 0) },
                            set: { activeViewModel.settings.setWidth(ticks[Int($0.rounded())], for: tool) }
                        ), in: 0...Double(ticks.count - 1), step: 1)
                    } else {
                        Slider(value: Binding(
                            get: { settings.width(for: tool) },
                            set: { activeViewModel.settings.setWidth($0, for: tool) }
                        ), in: tool.widthRange)
                    }
                }.tint(Color.markAccent)
            }
            .padding(16)
            .frame(width: 260)
        }
    }

    private var verticalFavoritesBar: some View {
        VStack(spacing: 5) {
            ForEach(0..<settings.favorites.count, id: \.self) { slot in
                let favorite = settings.favorites[slot]
                if let favorite {
                    let isCurrent = settings.selectedTool == favorite.tool
                        && settings.colorHex(for: favorite.tool).uppercased() == favorite.colorHex.uppercased()
                        && abs(settings.width(for: favorite.tool) - favorite.width) < 0.15
                    Button {
                        activeViewModel.applyFavorite(slot: slot)
                    } label: {
                        ZStack(alignment: .bottomTrailing) {
                            MarkTool(tool: favorite.tool, hex: favorite.colorHex).frame(width: 20, height: 20)
                                .frame(width: 28, height: 28)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(isCurrent ? Color.markAccent.opacity(0.15) : Color.secondary.opacity(0.10))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(isCurrent ? Color.markAccent : Color.clear, lineWidth: 1.2)
                                )
                            Circle()
                                .fill(Color.markSample(favorite.colorHex))
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.24), lineWidth: 0.7))
                                .frame(width: 7, height: 7)
                                .offset(x: 1, y: 1)
                        }
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button {
                            activeViewModel.saveFavorite(slot: slot)
                        } label: {
                            Label("替换为当前笔刷", systemImage: "arrow.triangle.2.circlepath")
                        }
                        Button(role: .destructive) {
                            activeViewModel.removeFavorite(slot: slot)
                        } label: {
                            Label("取消收藏（删除）", systemImage: "trash")
                        }
                    }
                } else {
                    Button {
                        activeViewModel.saveFavorite(slot: slot)
                    } label: {
                        Image(systemName: "star")
                            .font(.system(size: 13))
                            .frame(width: 28, height: 28)
                            .foregroundStyle(Color.secondary.opacity(0.75))
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color.secondary.opacity(0.22),
                                                  style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var verticalSecondaryStrip: some View {
        VStack(alignment: .center, spacing: 8) {
            if tool.usesColor {
                verticalColorColumn
                Divider().frame(width: 24)
                if tool == .laserPointer {
                    Button { showingVerticalWidthPopover = true } label: {
                        Text(String(format: "%.0f", settings.width(for: .laserPointer)))
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .frame(width: 30, height: 26)
                            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showingVerticalWidthPopover, arrowEdge: toolbarPopoverArrowEdge) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("激光笔粗细").font(.subheadline.weight(.semibold))
                            Slider(value: Binding(get: { settings.width(for: .laserPointer) },
                                                  set: { activeViewModel.settings.setWidth($0, for: .laserPointer) }),
                                   in: 1...12, step: 0.2)
                                .tint(Color.markAccent)
                        }
                        .padding(16)
                        .frame(width: 240)
                    }
                    ForEach(LaserPointerMode.allCases) { mode in
                        let selected = settings.laserMode == mode
                        Button {
                            activeViewModel.settings.laserMode = mode
                        } label: {
                            Image(systemName: mode.systemImage)
                                .font(.system(size: 14, weight: .semibold))
                                .frame(width: 30, height: 28)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(selected ? Color.markAccent.opacity(0.18) : Color.secondary.opacity(0.10))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(selected ? Color.markAccent : Color.clear, lineWidth: 1.3)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(mode.title)
                    }
                } else if tool == .text {
                    Button { showingVerticalFontPopover = true } label: {
                        Text("\(Int(settings.width(for: .text)))")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .frame(width: 30, height: 26)
                            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showingVerticalFontPopover, arrowEdge: toolbarPopoverArrowEdge) {
                        fontSizeSlider.padding(16)
                    }
                    Button {
                        activeViewModel.settings.textBold.toggle()
                    } label: {
                        Text("B")
                            .font(.system(size: 14, weight: .bold))
                            .frame(width: 30, height: 28)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(settings.textBold ? Color.markAccent.opacity(0.18) : Color.secondary.opacity(0.10))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(settings.textBold ? Color.markAccent : Color.clear, lineWidth: 1.3)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("粗体")
                    Button { showingBoxDefaults = true } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 15))
                            .frame(width: 30, height: 28)
                    }
                    .popover(isPresented: $showingBoxDefaults, arrowEdge: toolbarPopoverArrowEdge) {
                        BoxDefaults(settings: $activeViewModel.settings, paper: nil).frame(width: 360, height: 420)
                    }
                } else if tool == .highlighter {
                    verticalThicknessDots
                    Divider().frame(width: 24)
                    notabilityWaveStyleButton
                        .scaleEffect(0.84)
                        .frame(width: 34, height: 22)
                    Button { showingVerticalOpacityPopover = true } label: {
                        Text("\(Int((settings.highlighterOpacity * 100).rounded()))%")
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .frame(width: 32, height: 24)
                            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showingVerticalOpacityPopover, arrowEdge: toolbarPopoverArrowEdge) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("荧光笔不透明度").font(.subheadline.weight(.semibold))
                            HStack {
                                Slider(value: Binding(get: { settings.highlighterOpacity },
                                                      set: { activeViewModel.settings.highlighterOpacity = $0 }),
                                       in: 0.05...1, step: 0.01)
                                    .tint(Color.markAccent)
                                Text(settings.highlighterOpacity, format: .percent.precision(.fractionLength(0)))
                                    .font(.caption.monospacedDigit())
                                    .frame(width: 38)
                            }
                        }
                        .padding(16)
                        .frame(width: 240)
                    }
                } else if tool == .tape {
                    verticalThicknessDots
                    if activeViewModel.currentPageHasTapes {
                        Divider().frame(width: 24)
                        Button {
                            activeViewModel.revealAllTapes(revealed: !activeViewModel.allCurrentTapesRevealed)
                        } label: {
                            Image(systemName: activeViewModel.allCurrentTapesRevealed ? "eye.slash" : "eye")
                                .font(.system(size: 14, weight: .semibold))
                                .frame(width: 30, height: 28)
                                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(LocalizedStringKey(activeViewModel.allCurrentTapesRevealed ? "全部遮盖" : "全部揭示")))
                    }
                } else if tool == .shape {
                    verticalThicknessDots
                    Divider().frame(width: 24)
                    ForEach(ShapeKind.allCases) { kind in
                        let selected = settings.shapeKind == kind
                        Button {
                            activeViewModel.settings.shapeKind = kind
                        } label: {
                            Image(systemName: kind.systemImage)
                                .font(.system(size: 14, weight: .semibold))
                                .frame(width: 30, height: 26)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(selected ? Color.markAccent.opacity(0.16) : Color.secondary.opacity(0.08))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(selected ? Color.markAccent : Color.clear, lineWidth: 1.3)
                                )
                                .foregroundStyle(selected ? Color.markAccent : .primary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(LocalizedStringKey(kind.title)))
                    }
                    if settings.shapeKind.supportsCornerStyle {
                        Divider().frame(width: 24)
                        Button {
                            activeViewModel.settings.shapeRoundedCorners.toggle()
                        } label: {
                            Image(systemName: settings.shapeRoundedCorners ? "app" : "square")
                                .font(.system(size: 14, weight: .semibold))
                                .frame(width: 30, height: 26)
                                .background(Color.markAccent.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                                .foregroundStyle(Color.markAccent)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(LocalizedStringKey(settings.shapeRoundedCorners ? "圆角" : "方角")))
                    }
                } else {
                    verticalThicknessDots
                    Divider().frame(width: 24)
                    notabilityWaveStyleButton
                        .scaleEffect(0.84)
                        .frame(width: 34, height: 22)
                    Divider().frame(width: 24)
                    verticalFavoritesBar
                }
            } else if tool == .lasso {
                Button { showFilters.toggle() } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 30, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("选择内容")
                .popover(isPresented: $showFilters, arrowEdge: toolbarPopoverArrowEdge) {
                    VStack(spacing: 14) {
                        ForEach(["手写", "荧光笔", "形状", "图片", "文本框", "胶带"], id: \.self) { kind in
                            Toggle(kind, isOn: Binding(get: { !activeViewModel.settings.excludedKinds.contains(kind) }, set: { enabled in
                                if enabled { activeViewModel.settings.excludedKinds.remove(kind) }
                                else { activeViewModel.settings.excludedKinds.insert(kind) }
                            }))
                        }
                    }.toggleStyle(.switch).frame(width: 220).padding(18)
                }
                Divider().frame(width: 24)
                Button { activeViewModel.settings.rectangularLasso = false } label: {
                    Image(systemName: "lasso")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 30, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(!settings.rectangularLasso ? Color.markAccent.opacity(0.18) : Color.clear)
                        )
                        .foregroundStyle(!settings.rectangularLasso ? Color.markAccent : .primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("自由套索")
                Button { activeViewModel.settings.rectangularLasso = true } label: {
                    Image(systemName: "rectangle.dashed")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 30, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(settings.rectangularLasso ? Color.markAccent.opacity(0.18) : Color.clear)
                        )
                        .foregroundStyle(settings.rectangularLasso ? Color.markAccent : .primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("矩形套索")
            } else if tool == .eraser {
                ForEach(EraserMode.allCases) { mode in
                    let selected = settings.eraserMode == mode
                    Button {
                        activeViewModel.settings.eraserMode = mode
                    } label: {
                        Text(LocalizedStringKey(mode == .whole ? "整笔" : "精准"))
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 32, height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(selected ? Color.markAccent.opacity(0.18) : Color.secondary.opacity(0.10))
                            )
                            .foregroundStyle(selected ? Color.markAccent : .primary)
                    }
                    .buttonStyle(.plain)
                }
                Divider().frame(width: 24)
                verticalThicknessDots
                Divider().frame(width: 24)
                Button {
                    activeViewModel.settings.eraserHighlighterOnly.toggle()
                } label: {
                    MarkTool(tool: .highlighter, hex: settings.colorHex(for: .highlighter))
                        .frame(width: 18, height: 18)
                        .frame(width: 30, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(settings.eraserHighlighterOnly ? Color.markAccent.opacity(0.18) : Color.secondary.opacity(0.10))
                        )
                        .foregroundStyle(settings.eraserHighlighterOnly ? Color.markAccent : .primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("仅擦荧光笔")
                Button {
                    showingEraserSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 30, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill((settings.scribbleToEraseEnabled || settings.pressureEraserEnabled) ? Color.markAccent.opacity(0.14) : Color.secondary.opacity(0.10))
                        )
                        .foregroundStyle((settings.scribbleToEraseEnabled || settings.pressureEraserEnabled) ? Color.markAccent : .primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("橡皮擦高级设置")
                .popover(isPresented: $showingEraserSettings, arrowEdge: toolbarPopoverArrowEdge) {
                    EraserSettingsPopover(settings: $activeViewModel.settings)
                }
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 6)
    }

    @ViewBuilder
    private var horizontalSecondaryRows: some View {
        // Row 2 (Only for tools that genuinely support color!)
        if showColorRow && tool.usesColor {
            HStack(spacing: 10) {
                colorPalette
                if tool == .laserPointer {
                    Slider(value: Binding(get: { settings.width(for:.laserPointer) }, set: { activeViewModel.settings.setWidth($0,for:.laserPointer) }), in:1...12,step:0.2).frame(width:110).accessibilityLabel("激光笔粗细")
                    Divider().frame(height: 22)
                    HStack(spacing: 4) {
                        ForEach(LaserPointerMode.allCases) { mode in
                            let selected = settings.laserMode == mode
                            Button {
                                activeViewModel.settings.laserMode = mode
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: mode.systemImage)
                                        .font(.caption.weight(.semibold))
                                    Text(LocalizedStringKey(mode.title))
                                        .font(.caption.weight(.semibold))
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    Capsule()
                                        .fill(selected ? Color.markAccent.opacity(0.18) : Color.secondary.opacity(0.10))
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(selected ? Color.markAccent : Color.clear, lineWidth: 1.4)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else {
                    Divider().frame(height: 22)
                    if tool == .text {
                        fontSizeSlider
                        Button { showingBoxDefaults = true } label: { Image(systemName:"gearshape").frame(width:36,height:36) }.popover(isPresented: $showingBoxDefaults, arrowEdge: toolbarPopoverArrowEdge) { BoxDefaults(settings:$activeViewModel.settings, paper:nil).appLocaleScope().frame(width:360,height:420) }
                        Toggle("粗体", isOn: Binding(
                            get: { settings.textBold },
                            set: { activeViewModel.settings.textBold = $0 }
                        ))
                        .toggleStyle(.button)
                        .font(.caption.weight(.semibold))
                    } else if tool == .highlighter {
                        notabilityThicknessDots
                        Divider().frame(height: 22)
                        notabilityWaveStyleButton
                        Divider().frame(height: 22)
                        Slider(value: Binding(get: { settings.highlighterOpacity },
                                              set: { activeViewModel.settings.highlighterOpacity = $0 }),
                               in: 0.05...1, step: 0.01)
                            .frame(width: 96).accessibilityLabel("荧光笔不透明度")
                        Text(settings.highlighterOpacity, format: .percent.precision(.fractionLength(0)))
                            .font(.caption.monospacedDigit()).frame(width: 40)
                    } else if tool == .tape {
                        notabilityThicknessDots
                        if activeViewModel.currentPageHasTapes {
                            Divider().frame(height: 22)
                            Button {
                                activeViewModel.revealAllTapes(revealed: !activeViewModel.allCurrentTapesRevealed)
                            } label: {
                                Label(LocalizedStringKey(activeViewModel.allCurrentTapesRevealed ? "全部遮盖" : "全部揭示"),
                                      systemImage: activeViewModel.allCurrentTapesRevealed ? "eye.slash" : "eye")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.secondary.opacity(0.12), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    } else if tool == .shape {
                        notabilityThicknessDots
                    } else {
                        notabilityThicknessDots
                        Divider().frame(height: 22)
                        notabilityWaveStyleButton
                        Divider().frame(height: 22)
                        favoritesBar
                    }
                }
            }
        }

        // Row 3 (Shape tool): 7 crisp icon buttons (no text truncation!) + Sharp/Rounded corner selector
        if showColorRow && tool == .shape {
            HStack(spacing: 6) {
                ForEach(ShapeKind.allCases) { kind in
                    let selected = settings.shapeKind == kind
                    Button {
                        activeViewModel.settings.shapeKind = kind
                    } label: {
                        Image(systemName: kind.systemImage)
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 32, height: 28)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(selected ? Color.markAccent.opacity(0.16) : Color.secondary.opacity(0.08))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(selected ? Color.markAccent : Color.clear, lineWidth: 1.3)
                            )
                            .foregroundStyle(selected ? Color.markAccent : .primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(LocalizedStringKey(kind.title)))
                }

                if settings.shapeKind.supportsCornerStyle {
                    Divider().frame(height: 20)
                    HStack(spacing: 4) {
                        cornerStyleButton(title: "方角", systemImage: "square", rounded: false)
                        cornerStyleButton(title: "圆角", systemImage: "app", rounded: true)
                    }
                }
            }
        }

        // Row 2 (Lasso tool)
        if showColorRow && tool == .lasso {
            HStack(spacing:12) {
            Button("选择内容") { showFilters.toggle() }
            .popover(isPresented: $showFilters, arrowEdge: toolbarPopoverArrowEdge) {
                VStack(spacing:14) {
                ForEach(["手写","荧光笔","形状","图片","文本框","胶带"],id: \.self) { kind in
                    Toggle(LocalizedStringKey(kind),isOn:Binding(get:{ !activeViewModel.settings.excludedKinds.contains(kind) },set:{ enabled in
                        if enabled { activeViewModel.settings.excludedKinds.remove(kind) }
                        else { activeViewModel.settings.excludedKinds.insert(kind) }
                    }))
                }
                }.toggleStyle(.switch).frame(width:220).padding(18)
            }
            Picker("套索", selection: Binding(
                get: { settings.rectangularLasso },
                set: { activeViewModel.settings.rectangularLasso = $0 }
            )) {
                Text("自由套索").tag(false)
                Text("矩形套索").tag(true)
            }.pickerStyle(.segmented).frame(width: 200)
            }
        }

        // Row 2 (Eraser tool)
        if showColorRow && tool == .eraser {
            HStack(spacing: 10) {
                Picker("橡皮擦模式", selection: Binding(
                    get: { settings.eraserMode },
                    set: { activeViewModel.settings.eraserMode = $0 }
                )) {
                    ForEach(EraserMode.allCases) { mode in
                        Text(LocalizedStringKey(mode.title)).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 120)

                Divider().frame(height: 22)
                notabilityThicknessDots
                Divider().frame(height: 22)

                Toggle("仅擦荧光笔", isOn: Binding(
                    get: { settings.eraserHighlighterOnly },
                    set: { activeViewModel.settings.eraserHighlighterOnly = $0 }
                ))
                .toggleStyle(.button)
                .font(.caption)

                Divider().frame(height: 22)

                Button {
                    showingEraserSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 32, height: 30)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill((settings.scribbleToEraseEnabled || settings.pressureEraserEnabled) ? Color.markAccent.opacity(0.14) : Color.secondary.opacity(0.10))
                        )
                        .foregroundStyle((settings.scribbleToEraseEnabled || settings.pressureEraserEnabled) ? Color.markAccent : .primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("橡皮擦高级设置")
                .popover(isPresented: $showingEraserSettings, arrowEdge: toolbarPopoverArrowEdge) {
                    EraserSettingsPopover(settings: $activeViewModel.settings)
                }
            }
        }
    }

    private func toolPalette(expandUpward: Bool, maxPrimaryWidth: CGFloat, maxSecondaryWidth: CGFloat, dragGesture: some Gesture) -> AnyView {
        let allEntries = primaryBarEntries
        let slotStride: CGFloat = 38
        let fullWidth = CGFloat(allEntries.count) * slotStride + 32
        let needsPaging = fullWidth > maxPrimaryWidth
        let perPage = max(3, Int(floor((maxPrimaryWidth - 56) / slotStride)))
        let pageCount = needsPaging ? max(1, Int(ceil(Double(allEntries.count) / Double(perPage)))) : 1
        let safePage = min(max(0, toolbarPageIndex), pageCount - 1)
        // Fixed-width paging viewport: every entry stays in one continuous row
        // and paging only animates its horizontal offset (ease-out), so the
        // row scrolls smoothly instead of swapping slices, and the arrow —
        // pinned in its own fixed slot after the viewport — never moves,
        // even on the last page where fewer entries remain.
        let pageViewportWidth = min(max(slotStride * 3 - 3, maxPrimaryWidth - 56), CGFloat(perPage) * slotStride - 3)

        let mainRow = AnyView(Group {
            if needsPaging {
                HStack(spacing: 3) {
                    HStack(spacing: 3) {
                        ForEach(Array(allEntries.enumerated()), id: \.element.id) { idx, entry in
                            primaryUtilityButton(entry, vertical: false)
                                .frame(width: 35, height: 34)
                                .allowsHitTesting(idx >= safePage * perPage
                                    && idx < min(allEntries.count, (safePage + 1) * perPage))
                        }
                    }
                    .offset(x: -CGFloat(safePage * perPage) * slotStride + toolbarPageDragOffset)
                    .frame(width: pageViewportWidth, height: 34, alignment: .leading)
                    .contentShape(Rectangle())
                    .clipped()
                    .animation(.spring(response: 0.30, dampingFraction: 0.86), value: safePage)
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 10, coordinateSpace: .local)
                            .onChanged { value in
                                guard !isDraggingPalette else { return }
                                guard abs(value.translation.width) > abs(value.translation.height) * 1.1 else { return }
                                let dx = value.translation.width
                                let atLeadingEdge = safePage == 0 && dx > 0
                                let atTrailingEdge = safePage >= pageCount - 1 && dx < 0
                                toolbarPageDragOffset = (atLeadingEdge || atTrailingEdge) ? dx * 0.25 : dx
                            }
                            .onEnded { value in
                                guard !isDraggingPalette else {
                                    toolbarPageDragOffset = 0
                                    return
                                }
                                let dx = value.translation.width
                                let predicted = value.predictedEndTranslation.width
                                var nextPage = safePage
                                if (dx < -28 || predicted < -55), safePage < pageCount - 1 {
                                    nextPage = safePage + 1
                                } else if (dx > 28 || predicted > 55), safePage > 0 {
                                    nextPage = safePage - 1
                                }
                                withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                                    toolbarPageIndex = nextPage
                                    toolbarPageDragOffset = 0
                                }
                            }
                    )

                    Divider().frame(height: 20)
                    Button {
                        withAnimation(.easeOut(duration: 0.32)) {
                            toolbarPageIndex = (safePage + 1) % pageCount
                        }
                    } label: {
                        Image(systemName: safePage < pageCount - 1 ? "chevron.right" : "chevron.left")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(LocalizedStringKey(safePage < pageCount - 1 ? "下一页工具" : "返回首页工具")))
                }
            } else {
                HStack(spacing: 3) {
                    ForEach(Array(allEntries.enumerated()), id: \.element.id) { idx, entry in
                        if idx == settings.visibleOrderedTools.count {
                            Divider().frame(height: 22)
                        }
                        primaryUtilityButton(entry, vertical: false)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .simultaneousGesture(dragGesture))

        let compactPrimaryWidth = needsPaging
            ? (pageViewportWidth + 56)
            : (CGFloat(allEntries.count) * slotStride + 26)
        let effectiveCapWidth = min(maxPrimaryWidth, max(compactPrimaryWidth, 180))

        let erasedHorizontalSecondary = AnyView(VStack(spacing: 6) {
            horizontalSecondaryRows
        })
        let secondaryRow = AnyView(ViewThatFits(in: .horizontal) {
            erasedHorizontalSecondary
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)

            ScrollView(.horizontal, showsIndicators: false) {
                erasedHorizontalSecondary
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
            }
            .frame(maxWidth: effectiveCapWidth)
        })

        return AnyView(VStack(spacing: 0) {
            if expandUpward && hasVisibleSecondaryOptions {
                secondaryRow
                    .transition(.opacity)
                Divider()
                    .padding(.horizontal, 10)
            }
            mainRow
                .fixedSize(horizontal: !needsPaging, vertical: false)
            if !expandUpward && hasVisibleSecondaryOptions {
                Divider()
                    .padding(.horizontal, 10)
                secondaryRow
                    .transition(.opacity)
            }
        }
        .fixedSize(horizontal: !needsPaging && !hasVisibleSecondaryOptions, vertical: false)
        .frame(maxWidth: effectiveCapWidth)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        if expandUpward {
                            bottomPaletteHeight = geo.size.height
                        } else {
                            topPaletteHeight = geo.size.height
                        }
                    }
                    .onChange(of: geo.size.height) { h in
                        if expandUpward {
                            bottomPaletteHeight = h
                        } else {
                            topPaletteHeight = h
                        }
                    }
            }
        )
        .background(Color.black.opacity(0.001))
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .liquidGlass(cornerRadius: 22, interactive: false))
    }

    private func cornerStyleButton(title: LocalizedStringKey, systemImage: String, rounded: Bool) -> some View {
        let isSelected = settings.shapeRoundedCorners == rounded
        return Button {
            activeViewModel.settings.shapeRoundedCorners = rounded
        } label: {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.caption.weight(.semibold))
                Text(title)
                    .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isSelected ? Color.markAccent.opacity(0.16) : Color.secondary.opacity(0.10))
                    .overlay {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(isSelected ? Color.markAccent : Color.clear, lineWidth: 1.4)
                    }
            }
            .foregroundStyle(isSelected ? Color.markAccent : Color.primary)
        }
        .buttonStyle(.plain)
    }

    private func toolButton(_ kind: ToolKind) -> some View {
        let selected = tool == kind
        return Button {
            if selected {
                if kind.hasSecondaryOptionsRow {
                    withAnimation(.easeOut(duration: 0.20)) {
                        showColorRow.toggle()
                    }
                }
            } else {
                activeViewModel.settings.selectedTool = kind
                if kind.hasSecondaryOptionsRow {
                    showColorRow = true
                }
            }
        } label: {
            MarkTool(
                tool: kind,
                hex: settings.colorHex(for: kind),
                lineStyle: settings.lineStyle(for: kind)
            )
            .frame(width: 26, height: 26)
                .font(.system(size: 19, weight: .semibold))
                .frame(width: 35, height: 34)
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color(uiColor: .systemBackground).opacity(0.92))
                            .overlay {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(Color.markAccent, lineWidth: 1.8)
                            }
                            .shadow(color: Color.black.opacity(0.14), radius: 4, y: 1)
                    }
                }
                .foregroundStyle(selected ? Color.markAccent : Color.primary)
        }
        .accessibilityLabel(Text(LocalizedStringKey(kind.title)))
    }

    // MARK: - Per-Tool Color Swatches (Tap Selected for Palette + Drag to Reorder)

    private var colorPalette: some View {
        let hexes = settings.swatches(for: tool)
        let activeHex = settings.colorHex(for: tool).uppercased()
        let isCustomColor = !hexes.contains(activeHex)
        return HStack(spacing: 7) {
            ForEach(Array(hexes.enumerated()), id: \.element) { idx, hex in
                let selected = activeHex == hex
                Button {
                    if selected {
                        palettePopoverSlot = idx
                    } else {
                        activeViewModel.settings.setColorHex(hex, for: tool)
                    }
                } label: {
                    Circle()
                        .fill(Color.markSample(hex))
                        .frame(width: 22, height: 22)
                        .opacity(draggingSwatchHex == hex ? 0.55 : 1.0)
                        .scaleEffect(draggingSwatchHex == hex ? 1.12 : 1.0)
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white, lineWidth: selected ? 2 : 0)
                        )
                        .overlay(
                            Circle()
                                .stroke(selected ? Color.markAccent : Color.primary.opacity(0.15),
                                        lineWidth: selected ? 2 : 0.8)
                                .padding(selected ? -2 : 0)
                        )
                }
                .buttonStyle(.plain)
                .onDrag {
                    draggingSwatchHex = hex
                    return NSItemProvider(object: hex as NSString)
                }
                .onDrop(of: [.text], delegate: SwatchReorderDropDelegate(
                    targetHex: hex,
                    tool: tool,
                    viewModel: activeViewModel,
                    draggingHex: $draggingSwatchHex
                ))
                .popover(isPresented: Binding(
                    get: { palettePopoverSlot == idx },
                    set: { if !$0 && palettePopoverSlot == idx { palettePopoverSlot = nil } }
                ), arrowEdge: toolbarPopoverArrowEdge) {
                    PalettePanel(
                        viewModel: activeViewModel,
                        editingSlotIndex: idx,
                        onStartEyedropper: {
                            beginEyedropper(
                                for: .toolColor(editingSlot: idx, wasShowingPalette: false),
                                initialHex: hex
                            )
                        }
                    )
                    .frame(minWidth: 270, idealWidth: 340, maxWidth: 360, minHeight: 200, idealHeight: 450, maxHeight: 470)
                    .modifier(CompactPopoverAdaptation())
                }
                .contextMenu {
                    Button {
                        activeViewModel.settings.setColorHex(hex, for: tool)
                        palettePopoverSlot = idx
                    } label: {
                        Label("编辑颜色…", systemImage: "paintpalette")
                    }
                    Button(role: .destructive) {
                        activeViewModel.settings.removeSwatch(hex, for: tool)
                    } label: {
                        Label("删除颜色", systemImage: "trash")
                    }.disabled(hexes.count == 1)
                }
                .accessibilityLabel("颜色 \(hex)")
            }
            Button { palettePopoverSlot = -1 } label: {
                ZStack {
                    Circle()
                        .fill(isCustomColor ? Color.markSample(activeHex) : Color.secondary.opacity(0.16))
                        .frame(width: 23, height: 23)
                        .overlay(
                            Circle()
                                .stroke(isCustomColor ? Color.markAccent : Color.clear, lineWidth: 2)
                                .padding(isCustomColor ? -2 : 0)
                        )
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(isCustomColor ? .white : .secondary)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("更多颜色")
            .popover(isPresented: Binding(
                get: { palettePopoverSlot == -1 || showingPalette },
                set: {
                    if !$0 {
                        if palettePopoverSlot == -1 { palettePopoverSlot = nil }
                        showingPalette = false
                    }
                }
            ), arrowEdge: toolbarPopoverArrowEdge) {
                PalettePanel(
                    viewModel: activeViewModel,
                    editingSlotIndex: nil,
                    onStartEyedropper: {
                        beginEyedropper(
                            for: .toolColor(editingSlot: nil, wasShowingPalette: showingPalette),
                            initialHex: activeHex
                        )
                    }
                )
                .frame(minWidth: 270, idealWidth: 340, maxWidth: 360, minHeight: 200, idealHeight: 450, maxHeight: 470)
                .modifier(CompactPopoverAdaptation())
            }
        }
    }

    // MARK: - Notability 3-Dot Thickness Selector (tap active dot to fine-tune)

    private var notabilityThicknessDots: some View {
        let activeSlot = settings.selectedWidthSlot(for: tool)
        let activeHex = settings.colorHex(for: tool)
        let lowContrast = tool != .eraser && isLowContrastInk(activeHex)
        let dotColor: Color = tool == .eraser
            ? Color.primary.opacity(0.75)
            : Color.markSample(activeHex)

        return HStack(spacing: 10) {
            ForEach(0..<3, id: \.self) { slot in
                let isSelected = activeSlot == slot
                let diameter = settings.dotDiameter(for: tool, slot: slot)
                Button {
                    if isSelected {
                        showingWidthFinePopover = true
                    } else {
                        activeViewModel.settings.selectWidthSlot(slot, for: tool)
                    }
                } label: {
                    if tool == .pencil {
                        let pencilBg: Color = lowContrast
                            ? (colorScheme == .dark ? Color.white.opacity(isSelected ? 0.24 : 0.14)
                                                    : Color.black.opacity(isSelected ? 0.28 : 0.18))
                            : Color.primary.opacity(isSelected ? 0.1 : 0)
                        StrokeRenderer.graphiteSwatch(width:diameter*0.68,color:dotColor,density:settings.pencilOpacity)
                            .frame(width:32,height:32)
                            .background(pencilBg,in:RoundedRectangle(cornerRadius:10))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .strokeBorder(isSelected && lowContrast ? Color.markAccent : Color.clear, lineWidth: 1.4)
                            )
                            .contentShape(Rectangle())
                    } else {
                        ZStack {
                            if isSelected {
                                Circle()
                                    .stroke(Color.markAccent, lineWidth: 1.5)
                                    .frame(width: 24, height: 24)
                            }
                            Circle()
                                .fill(dotColor)
                                .overlay(
                                    Circle()
                                        .strokeBorder(
                                            lowContrast ? Color.primary.opacity(colorScheme == .dark ? 0.42 : 0.34) : Color.clear,
                                            lineWidth: 1.0
                                        )
                                )
                                .shadow(color: lowContrast && colorScheme != .dark ? Color.black.opacity(0.10) : .clear, radius: 1, y: 0.5)
                                .frame(width: diameter, height: diameter)
                        }
                        .frame(width: 25, height: 25)
                        .contentShape(Circle())
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("预设粗细 \(slot + 1)，再次点击微调")
            }
        }
        .popover(isPresented: $showingWidthFinePopover, arrowEdge: toolbarPopoverArrowEdge) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("\(L10n(tool.title))粗细")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(String(format: "%.2f pt", settings.width(for: tool)))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Group {
                    if let ticks = tool.widthTicks {
                        Slider(value:Binding(
                            get:{ Double(ticks.firstIndex(of:settings.width(for:tool)) ?? 0) },
                            set:{ activeViewModel.settings.setWidth(ticks[Int($0.rounded())],for:tool) }
                        ),in:0...Double(ticks.count-1),step:1)
                        .accessibilityValue(String(format:"%.2f pt",settings.width(for:tool)))
                    } else {
                        Slider(value:Binding(
                            get:{ settings.width(for:tool) },
                            set:{ activeViewModel.settings.setWidth($0,for:tool) }
                        ),in:tool.widthRange)
                    }
                }.tint(Color.markAccent)
            }
            .padding(16)
            .frame(width: 260)
        }
    }

    private var fontSizeSlider: some View {
        HStack(spacing: 6) {
            Text("字号")
                .font(.caption)
                .foregroundStyle(.secondary)
            Slider(
                value: Binding(
                    get: { settings.width(for: .text) },
                    set: { activeViewModel.settings.setWidth($0, for: .text) }
                ),
                in: ToolKind.text.widthRange
            )
            .frame(width: 100)
            Text("\(Int(settings.width(for: .text)))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 24)
        }
    }

    // MARK: - Notability Wavy Stroke Preview Button & Brush Popover

    private var notabilityWaveStyleButton: some View {
        let activeHex = settings.colorHex(for: tool)
        let lowContrast = isLowContrastInk(activeHex)
        let pillFill: Color = lowContrast
            ? (colorScheme == .dark ? Color.white.opacity(showingBrushPopover ? 0.28 : 0.18)
                                    : Color.black.opacity(showingBrushPopover ? 0.32 : 0.22))
            : (showingBrushPopover ? Color.secondary.opacity(0.14) : Color.clear)
        return Button {
            showingBrushPopover.toggle()
        } label: {
            NotabilityWaveShapeView(
                style: settings.lineStyle(for: tool),
                color: Color.markSample(activeHex)
            )
            .frame(width: 46, height: 24)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(pillFill)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("笔刷样式与笔画稳定设置")
        .popover(isPresented: $showingBrushPopover, arrowEdge: toolbarPopoverArrowEdge) {
            NotabilityBrushPopover(viewModel: activeViewModel)
        }
    }

    // MARK: - Favorites Bar (Tap to apply/save, Long-press context menu to Delete or Update)

    private var favoritesBar: some View {
        HStack(spacing: 5) {
            ForEach(0..<settings.favorites.count, id: \.self) { slot in
                let favorite = settings.favorites[slot]
                if let favorite {
                    let isCurrent = settings.selectedTool == favorite.tool
                        && settings.colorHex(for: favorite.tool).uppercased() == favorite.colorHex.uppercased()
                        && abs(settings.width(for: favorite.tool) - favorite.width) < 0.15
                    Button {
                        activeViewModel.applyFavorite(slot: slot)
                    } label: {
                        ZStack(alignment: .bottomTrailing) {
                            MarkTool(tool:favorite.tool,hex:favorite.colorHex).frame(width:20,height:20)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Color.markSample(favorite.colorHex))
                                .frame(width: 28, height: 28)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(isCurrent
                                              ? Color.markAccent.opacity(0.15)
                                              : Color.secondary.opacity(0.10))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(isCurrent
                                                      ? Color.markAccent
                                                      : Color.clear, lineWidth: 1.2)
                                )
                            Circle()
                                .fill(Color.markSample(favorite.colorHex))
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.24), lineWidth: 0.7))
                                .frame(width: 7, height: 7)
                                .offset(x: 1, y: 1)
                        }
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button {
                            activeViewModel.saveFavorite(slot: slot)
                        } label: {
                            Label("替换为当前笔刷", systemImage: "arrow.triangle.2.circlepath")
                        }
                        Button(role: .destructive) {
                            activeViewModel.removeFavorite(slot: slot)
                        } label: {
                            Label("取消收藏（删除）", systemImage: "trash")
                        }
                    }
                    .accessibilityLabel("收藏笔刷 \(slot + 1)，长按可取消收藏")
                } else {
                    Button {
                        activeViewModel.saveFavorite(slot: slot)
                    } label: {
                        Image(systemName: "star")
                            .font(.system(size: 13))
                            .frame(width: 28, height: 28)
                            .foregroundStyle(Color.secondary.opacity(0.75))
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color.secondary.opacity(0.22),
                                                  style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("空收藏位 \(slot + 1)，点击收藏当前笔刷")
                }
            }
        }
    }

    // MARK: - Page Indicator & Lasso Action Bar

    private var pageIndicator: some View {
        let maxPage = max(1, activeViewModel.pageCount)
        return VStack(spacing: 4) {
            Button {
                activeViewModel.goToPage(activeViewModel.currentPage - 1)
                activeViewModel.keepPageIndicatorAlive()
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(activeViewModel.currentPage <= 0 ? Color.secondary.opacity(0.35) : Color.primary)
                    .frame(width: 34, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(activeViewModel.currentPage <= 0)
            .accessibilityLabel("上一页")

            if isEditingPageJump {
                TextField("\(activeViewModel.currentPage + 1)", text: $pageJumpInput)
                    .keyboardType(.numberPad)
                    .focused($pageJumpFocused)
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .multilineTextAlignment(.center)
                    .frame(width: 40, height: 26)
                    .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.markAccent.opacity(0.7), lineWidth: 1.2)
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                    .onChange(of: pageJumpInput) { value in
                        activeViewModel.setPageJumpEditing(true)
                        let filtered = value.filter(\.isNumber)
                        if let num = Int(filtered), num > maxPage {
                            pageJumpInput = "\(maxPage)"
                        } else if filtered != value {
                            pageJumpInput = filtered
                        }
                    }
                    .onChange(of: pageJumpFocused) { focused in
                        if !focused && isEditingPageJump {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                                commitPageJump()
                            }
                        }
                    }
                    .onSubmit {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                            commitPageJump()
                        }
                    }
                    .toolbar {
                        ToolbarItemGroup(placement: .keyboard) {
                            if isEditingPageJump {
                                Text("1 - \(maxPage) 页")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("取消") {
                                    withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                                        cancelPageJump()
                                    }
                                }
                                Button("跳转") {
                                    withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                                        commitPageJump()
                                    }
                                }
                                .fontWeight(.semibold)
                            }
                        }
                    }
            } else {
                Button {
                    pageJumpInput = ""
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                        isEditingPageJump = true
                    }
                    activeViewModel.setPageJumpEditing(true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        pageJumpFocused = true
                    }
                } label: {
                    Text("\(activeViewModel.currentPage + 1)")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(minWidth: 30, minHeight: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .transition(.opacity)
                .accessibilityLabel("输入页码跳转")
            }
            Rectangle()
                .fill(Color.secondary.opacity(0.4))
                .frame(width: 16, height: 1)
            Text("\(activeViewModel.pageCount)")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
            Button {
                activeViewModel.goToPage(activeViewModel.currentPage + 1)
                activeViewModel.keepPageIndicatorAlive()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(activeViewModel.currentPage >= activeViewModel.pageCount - 1 ? Color.secondary.opacity(0.35) : Color.primary)
                    .frame(width: 34, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(activeViewModel.currentPage >= activeViewModel.pageCount - 1)
            .accessibilityLabel("下一页")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.001))
        .contentShape(Capsule())
        .liquidGlass(cornerRadius: 999, interactive: false)
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: isEditingPageJump)
    }

    private func convertWriting() {
        let strokes = activeViewModel.conversionStrokes()
        guard let page = activeViewModel.selection?.pageIndex, !strokes.isEmpty else {
            activeViewModel.errorMessage = "请圈选可编辑的手写笔迹"
            return
        }
        conversion = ConversionRequest(model: activeViewModel,page: page,strokes: strokes)
    }

    @ViewBuilder private var editButtons: some View {
        Button { activeViewModel.duplicateSelection() } label: {
            MarkActionIcon(kind: .duplicate, size: 27).frame(width: 40, height: 38)
        }.accessibilityLabel("复制")
        Button { activeViewModel.copyInk(cut: true) } label: {
            MarkActionIcon(kind: .cut, size: 27).frame(width: 40, height: 38)
        }.accessibilityLabel("剪切")
        Button { activeViewModel.copyInk() } label: {
            MarkActionIcon(kind: .copy, size: 27).frame(width: 40, height: 38)
        }.accessibilityLabel("拷贝")
        Button { activeViewModel.pasteInk() } label: {
            MarkActionIcon(kind: .paste, size: 27).frame(width: 40, height: 38)
        }.accessibilityLabel("粘贴")
        Button { activeViewModel.deleteSelection() } label: {
            Image(systemName: "trash").foregroundStyle(.red).frame(width: 40, height: 38)
        }.accessibilityLabel("删除")
    }

    private var imageSelected: Bool {
        guard let selection = activeViewModel.selection else { return false }
        return selection.count == 1 && !selection.imageIDs.isEmpty
    }

    private var singleText: Bool {
        guard let selection = activeViewModel.selection else { return false }
        return selection.count == 1 && !selection.textIDs.isEmpty
    }

    private var singleShape: Bool {
        guard let selection = activeViewModel.selection,
              selection.count == 1,
              let sid = selection.strokeIDs.first else { return false }
        let pageContent = activeViewModel.ink.content(for: selection.pageIndex)
        guard let stroke = pageContent.strokes.first(where: { $0.id == sid }) else { return false }
        return stroke.tool == .shape || stroke.shapeKind != nil || stroke.shapeFilled == true
    }

    @ViewBuilder private var stepButtons: some View {
        Button { activeViewModel.reorderSelection(.up) } label: {
            MarkActionIcon(kind: .moveUp, size: 27).frame(width: 40, height: 38).contentShape(Rectangle())
        }.accessibilityLabel("上移一层")
        Button { activeViewModel.reorderSelection(.down) } label: {
            MarkActionIcon(kind: .moveDown, size: 27).frame(width: 40, height: 38).contentShape(Rectangle())
        }.accessibilityLabel("下移一层")
    }

    @ViewBuilder private var layerTargets: some View {
        Button { activeViewModel.reorderSelection(.front) } label: {
            Label { Text("置于本层顶层") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.bringToFront, size: 19)) }
        }
        Button { activeViewModel.reorderSelection(.back) } label: {
            Label { Text("置于本层底层") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.sendToBack, size: 19)) }
        }
        Menu {
            Button { activeViewModel.moveSelectedObjects() } label: {
                Label("新建上层并移入", systemImage: "rectangle.stack.badge.plus")
            }
            Divider()
            ForEach(Array(activeViewModel.ink.layers.reversed())) { layer in
                Button { activeViewModel.moveSelectedObjects(to: layer) } label: {
                    Label { Text(layer.name) } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.layers, size: 18)) }
                }
                .disabled(!layer.visible || layer.locked)
            }
        } label: {
            Label { Text("移到图层") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.layers, size: 18)) }
        }
    }

    @ViewBuilder private func lassoTextLabel(_ title: LocalizedStringKey, destructive: Bool = false) -> some View {
        Text(title)
            .font(.system(size: 13.5, weight: .medium))
            .foregroundStyle(destructive ? Color.red : Color.primary)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 11)
            .frame(height: 40)
            .contentShape(Rectangle())
    }

    @ViewBuilder private var lassoStylePopoverContent: some View {
        let primaryStroke = activeViewModel.selectedPrimaryStroke
        let activeTool = primaryStroke?.tool ?? activeViewModel.settings.selectedTool
        let swatchTool: ToolKind = activeTool.usesColor ? activeTool : .aeroPen
        let swatches = Array(activeViewModel.settings.swatches(for: swatchTool).prefix(6))
        let currentColorHex = primaryStroke?.colorHex ?? activeViewModel.settings.colorHex(for: swatchTool)
        let activeStyle = activeViewModel.selectedStrokeLineStyle

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                ForEach(swatches, id: \.self) { hex in
                    let isSelectedColor = currentColorHex.uppercased() == hex.uppercased()
                    Button {
                        activeViewModel.recolorSelection(hex: hex)
                        showingLassoColorPopover = false
                    } label: {
                        Circle()
                            .fill(Color.markSample(hex))
                            .frame(width: 28, height: 28)
                            .overlay(
                                Circle()
                                    .strokeBorder(isSelectedColor ? Color.primary : Color.primary.opacity(0.14),
                                                  lineWidth: isSelectedColor ? 2 : 1)
                            )
                            .shadow(color: .black.opacity(0.10), radius: 2, y: 1)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .contentShape(.hoverEffect, Circle())
                    .hoverEffect(.highlight)
                }

                Divider().frame(height: 22)

                ColorPicker(
                    "",
                    selection: Binding(
                        get: { Color(hex: currentColorHex) },
                        set: { activeViewModel.recolorSelection(hex: $0.hexString) }
                    ),
                    supportsOpacity: false
                )
                .labelsHidden()
                .frame(width: 30, height: 30)
                .accessibilityLabel("自定义颜色")

                Button {
                    beginEyedropper(
                        for: .lassoStrokeColor(tool: swatchTool),
                        initialHex: currentColorHex
                    )
                } label: {
                    Image(systemName: "eyedropper")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.markAccent)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Color.secondary.opacity(0.14)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .contentShape(.hoverEffect, Circle())
                .hoverEffect(.highlight)
                .accessibilityLabel("吸取颜色")
            }

            if let sel = activeViewModel.selection, !sel.strokeIDs.isEmpty {
                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        ForEach(StrokeLineStyle.allCases) { style in
                            let selected = activeStyle == style
                            Button {
                                activeViewModel.restyleSelection(lineStyle: style)
                            } label: {
                                NotabilityWaveShapeView(
                                    style: style,
                                    color: selected ? Color.markAccent : .primary.opacity(0.85)
                                )
                                .frame(maxWidth: .infinity)
                                .frame(height: 34)
                                .background(
                                    Capsule()
                                        .fill(selected ? Color.markAccent.opacity(0.14) : Color.secondary.opacity(0.12))
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(selected ? Color.markAccent.opacity(0.75) : .clear, lineWidth: 1.5)
                                )
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .contentShape(.hoverEffect, Capsule())
                            .hoverEffect(.highlight)
                            .accessibilityLabel(Text(LocalizedStringKey(style.title)))
                        }
                    }

                    HStack(spacing: 10) {
                        Text("粗细")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                        Spacer(minLength: 8)
                        Button {
                            activeViewModel.adjustSelectionStrokeWidth(factor: 0.82)
                        } label: {
                            Image(systemName: "minus")
                                .font(.system(size: 13, weight: .bold))
                                .frame(width: 36, height: 34)
                                .background(Capsule().fill(Color.secondary.opacity(0.12)))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .contentShape(.hoverEffect, Capsule())
                        .hoverEffect(.highlight)
                        .accessibilityLabel("变细")

                        if let widthPt = primaryStroke?.baseWidth {
                            Text(String(format: "%.2f mm", widthPt / 2.83465))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 56, alignment: .center)
                                .fixedSize()
                        }

                        Button {
                            activeViewModel.adjustSelectionStrokeWidth(factor: 1.22)
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 13, weight: .bold))
                                .frame(width: 36, height: 34)
                                .background(Capsule().fill(Color.secondary.opacity(0.12)))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .contentShape(.hoverEffect, Capsule())
                        .hoverEffect(.highlight)
                        .accessibilityLabel("变粗")
                    }

                    if activeViewModel.selectedHasFilledStroke {
                        Divider()

                        HStack(spacing: 10) {
                            Text("填充不透明度")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                                .fixedSize()
                            Slider(
                                value: Binding(
                                    get: { activeViewModel.selectedFillOpacity },
                                    set: { activeViewModel.setSelectionFillOpacity($0, recordUndo: false) }
                                ),
                                in: 0.05...1.0,
                                step: 0.02,
                                onEditingChanged: { editing in
                                    if editing {
                                        activeViewModel.beginSelectionFillOpacityEdit()
                                    }
                                }
                            )
                            .tint(Color.markAccent)
                            Text("\(Int((activeViewModel.selectedFillOpacity * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 40, alignment: .trailing)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(minWidth: 348, idealWidth: 356)
        .modifier(CompactPopoverAdaptation())
    }

    @ViewBuilder private var lassoFillColorPopoverContent: some View {
        let swatchTool: ToolKind = activeViewModel.settings.selectedTool.usesColor ? activeViewModel.settings.selectedTool : .aeroPen
        let swatches = Array(activeViewModel.settings.swatches(for: swatchTool).prefix(6))
        let curFillTool = activeViewModel.selectedFillTool
        let isFilled = activeViewModel.selectedFillColorHex != nil
        ScrollView(.vertical, showsIndicators: true) {
            VStack(spacing: 14) {
                // Top: 3 fill style options
            HStack(spacing: 10) {
                let styles: [(title: String, tool: ToolKind)] = [
                    ("纯色", .aeroPen),
                    ("荧光", .highlighter),
                    ("石墨", .pencil)
                ]
                ForEach(styles, id: \.title) { entry in
                    let activeStyle: Bool = {
                        guard isFilled else { return false }
                        if entry.tool == .aeroPen {
                            return curFillTool != .highlighter && curFillTool != .pencil
                        }
                        return curFillTool == entry.tool
                    }()
                    Button {
                        activeViewModel.setSelectionFillStyle(tool: entry.tool)
                    } label: {
                        Text(LocalizedStringKey(entry.title))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(activeStyle ? Color.markAccent : .primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(
                                Capsule().fill(activeStyle ? Color.markAccent.opacity(0.16) : Color.secondary.opacity(0.11))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            // Middle: fill color swatches (+ opacity slider when filled)
            VStack(spacing: 12) {
                HStack(spacing: 11) {
                    Button {
                        activeViewModel.setSelectionFillColor(hex: nil)
                        showingLassoFillColorPopover = false
                    } label: {
                        Circle()
                            .fill(Color.clear)
                            .frame(width: 30, height: 30)
                            .overlay(
                                Image(systemName: "nosign")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(.secondary)
                            )
                            .overlay(
                                Circle()
                                    .strokeBorder(
                                        !isFilled ? Color.markAccent : Color.primary.opacity(0.18),
                                        lineWidth: !isFilled ? 2 : 1
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("无填充")

                    ForEach(swatches, id: \.self) { hex in
                        let isSelected = activeViewModel.selectedFillColorHex?.caseInsensitiveCompare(hex) == .orderedSame
                        Button {
                            activeViewModel.setSelectionFillColor(hex: hex)
                            showingLassoFillColorPopover = false
                        } label: {
                            Circle()
                                .fill(Color.markSample(hex))
                                .frame(width: 30, height: 30)
                                .overlay(
                                    Circle()
                                        .strokeBorder(
                                            isSelected ? Color.markAccent : Color.primary.opacity(0.14),
                                            lineWidth: isSelected ? 2.2 : 1
                                        )
                                )
                                .shadow(color: .black.opacity(0.10), radius: 2, y: 1)
                        }
                        .buttonStyle(.plain)
                    }
                }

                if isFilled {
                    HStack(spacing: 10) {
                        Text("填充不透明度")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                        Slider(
                            value: Binding(
                                get: { activeViewModel.selectedFillOpacity },
                                set: { activeViewModel.setSelectionFillOpacity($0, recordUndo: false) }
                            ),
                            in: 0.05...1.0,
                            step: 0.02,
                            onEditingChanged: { editing in
                                if editing {
                                    activeViewModel.beginSelectionFillOpacityEdit()
                                }
                            }
                        )
                        .tint(Color.markAccent)
                        Text("\(Int((activeViewModel.selectedFillOpacity * 100).rounded()))%")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 42, alignment: .trailing)
                    }
                }
            }

            Divider()

            // Bottom: custom fill color picker + eyedropper
            HStack(spacing: 10) {
                ColorPicker(
                    "自定义填充颜色",
                    selection: Binding(
                        get: { Color(hex: activeViewModel.selectedFillColorHex ?? "#0A5CFF") },
                        set: { activeViewModel.setSelectionFillColor(hex: $0.hexString) }
                    ),
                    supportsOpacity: false
                )
                .font(.subheadline)

                Button {
                    beginEyedropper(
                        for: .lassoFillColor,
                        initialHex: activeViewModel.selectedFillColorHex ?? activeViewModel.settings.colorHex(for: activeViewModel.settings.selectedTool)
                    )
                } label: {
                    Image(systemName: "eyedropper")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.markAccent)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Color.secondary.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("吸取填充颜色")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        }
        .frame(minWidth: 270, idealWidth: 316, maxWidth: 336)
        .modifier(CompactPopoverAdaptation())
    }

    @ViewBuilder private var selectionBar: some View {
        if let actions = activeViewModel.selection?.regionActions {
            HStack(spacing: 1) {
                ForEach(Array(actions.enumerated()), id: \.element) { _, action in
                    Button {
                        switch action {
                        case .copy: activeViewModel.copyInk()
                        case .paste: activeViewModel.pasteInk()
                        case .screenshot: activeViewModel.screenshotSelection()
                        }
                    } label: {
                        Text(LocalizedStringKey(action.rawValue))
                    }
                    .accessibilityLabel(Text(LocalizedStringKey(action.rawValue)))
                }
            }
            .buttonStyle(SelectionActionStyle(width: 52))
            .foregroundStyle(.primary)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .frame(height: 44)
            .liquidGlass(cornerRadius: 999, interactive: true)
        } else if singleText {
            HStack(spacing: 1) {
                Button { activeViewModel.selectionCanvas?.editSelectedText() } label: {
                    Image(systemName: "pencil").font(.system(size: 21, weight: .regular)).frame(width: 40, height: 38)
                }.accessibilityLabel("编辑文本")
                Button { showingLassoColorPopover.toggle() } label: {
                    Image(systemName: "paintpalette").frame(width: 40, height: 38)
                }.popover(isPresented: $showingLassoColorPopover, arrowEdge: selectionPopoverArrowEdge) {
                    HStack(spacing: 10) {
                        ForEach(["#1C1C1E", "#0A5CFF", "#FF3B30", "#15803D", "#AF52DE"], id: \.self) { hex in
                            Button {
                                showingLassoColorPopover = false
                                activeViewModel.recolorSelection(hex: hex)
                            } label: { Circle().fill(Color.markSample(hex)).frame(width: 30, height: 30) }
                        }
                    }.padding()
                }.accessibilityLabel("文字颜色")
                Button { activeViewModel.duplicateSelection() } label: { MarkActionIcon(kind: .duplicate, size: 27).frame(width: 40, height: 38) }.accessibilityLabel("复制")
                Button { activeViewModel.copyInk(cut: true) } label: { MarkActionIcon(kind: .cut, size: 27).frame(width: 40, height: 38) }.accessibilityLabel("剪切")
                Button { activeViewModel.copyInk() } label: { MarkActionIcon(kind: .copy, size: 27).frame(width: 40, height: 38) }.accessibilityLabel("拷贝")
                Button { activeViewModel.screenshotSelection() } label: { MarkActionIcon(kind: .screenshot, size: 27).frame(width: 40, height: 38) }.accessibilityLabel("截图")
                Button { activeViewModel.reorderSelection(.up) } label: { MarkActionIcon(kind: .moveUp, size: 27).frame(width: 40, height: 38) }.accessibilityLabel("上移一层")
                Button { activeViewModel.reorderSelection(.down) } label: { MarkActionIcon(kind: .moveDown, size: 27).frame(width: 40, height: 38) }.accessibilityLabel("下移一层")
                Button { activeViewModel.deleteSelection() } label: {
                    Image(systemName: "trash").font(.system(size: 18, weight: .regular)).foregroundStyle(.red).frame(width: 40, height: 38)
                }.accessibilityLabel("删除")
                Menu {
                    Button { activeViewModel.selectionCanvas?.editSelectedText() } label: {
                        Label("编辑文本", systemImage: "pencil")
                    }
                    Button { showingLassoColorPopover = true } label: {
                        Label("文字颜色", systemImage: "paintpalette")
                    }
                    Divider()
                    Button { activeViewModel.duplicateSelection() } label: {
                        Label { Text("复制") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.duplicate, size: 17)) }
                    }
                    Button { activeViewModel.copyInk(cut: true) } label: {
                        Label { Text("剪切") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.cut, size: 17)) }
                    }
                    Button { activeViewModel.copyInk() } label: {
                        Label { Text("拷贝") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.copy, size: 17)) }
                    }
                    Button { activeViewModel.pasteInk() } label: {
                        Label { Text("粘贴") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.paste, size: 17)) }
                    }
                    Button { activeViewModel.screenshotSelection() } label: {
                        Label { Text("截图") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.screenshot, size: 17)) }
                    }
                    Divider()
                    Button { activeViewModel.reorderSelection(.up) } label: {
                        Label { Text("上移一层") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.moveUp, size: 17)) }
                    }
                    Button { activeViewModel.reorderSelection(.down) } label: {
                        Label { Text("下移一层") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.moveDown, size: 17)) }
                    }
                    layerTargets
                    Divider()
                    Button { activeViewModel.groupSelection(true) } label: {
                        Label { Text("组合") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.group, size: 17)) }
                    }
                    Button { activeViewModel.groupSelection(false) } label: {
                        Label { Text("取消组合") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.ungroup, size: 17)) }
                    }
                    Divider()
                    Button(role: .destructive) { activeViewModel.deleteSelection() } label: {
                        Label("删除", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 18, weight: .regular)).frame(width: 40, height: 38)
                }
                .contentShape(Capsule())
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
                .accessibilityLabel("更多")
            }
            .buttonStyle(SelectionIconStyle())
            .foregroundStyle(.primary)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .frame(height: 44)
            .liquidGlass(cornerRadius: 999, interactive: true)
        } else if imageSelected {
            let selectedImage = activeViewModel.selectedImageAnnotation
            let isCropped = selectedImage?.hasActiveCrop == true
            HStack(spacing: 1) {
                Button {
                    if let target = selectedImage {
                        croppingImage = target
                    }
                } label: {
                    Image(systemName: "crop")
                        .foregroundStyle(.primary)
                        .frame(width: 40, height: 38)
                }.accessibilityLabel("裁剪")
                Button { activeViewModel.duplicateSelection() } label: { MarkActionIcon(kind: .duplicate, size: 27).frame(width: 40, height: 38) }.accessibilityLabel("复制")
                Button { activeViewModel.copyInk(cut: true) } label: { MarkActionIcon(kind: .cut, size: 27).frame(width: 40, height: 38) }.accessibilityLabel("剪切")
                Button { activeViewModel.copyInk() } label: { MarkActionIcon(kind: .copy, size: 27).frame(width: 40, height: 38) }.accessibilityLabel("拷贝")
                Button { activeViewModel.screenshotSelection() } label: { MarkActionIcon(kind: .screenshot, size: 27).frame(width: 40, height: 38) }.accessibilityLabel("截图")
                Button { activeViewModel.reorderSelection(.up) } label: { MarkActionIcon(kind: .moveUp, size: 27).frame(width: 40, height: 38) }.accessibilityLabel("上移一层")
                Button { activeViewModel.reorderSelection(.down) } label: { MarkActionIcon(kind: .moveDown, size: 27).frame(width: 40, height: 38) }.accessibilityLabel("下移一层")
                Button { activeViewModel.deleteSelection() } label: {
                    Image(systemName: "trash").font(.system(size: 18, weight: .regular)).foregroundStyle(.red).frame(width: 40, height: 38)
                }.accessibilityLabel("删除")
                Menu {
                    Button {
                        if let target = selectedImage { croppingImage = target }
                    } label: {
                        Label("裁剪", systemImage: "crop")
                    }
                    Button {
                        activeViewModel.convertSelectedImageToInk()
                    } label: {
                        Label("转墨水字迹", systemImage: "scribble.variable")
                    }
                    .disabled(activeViewModel.isConvertingImageToInk)
                    if isCropped {
                        Button { activeViewModel.resetSelectedImageCrop() } label: {
                            Label("还原原图", systemImage: "arrow.uturn.backward")
                        }
                    }
                    Divider()
                    Button { activeViewModel.editSelectedImage(.fit) } label: {
                        Label("适合页面", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                    Button { activeViewModel.editSelectedImage(.flipX) } label: {
                        Label("水平翻转", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                    }
                    Button { activeViewModel.editSelectedImage(.flipY) } label: {
                        Label("垂直翻转", systemImage: "arrow.up.and.down.righttriangle.up.righttriangle.down")
                    }
                    Divider()
                    Button { activeViewModel.duplicateSelection() } label: {
                        Label { Text("复制") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.duplicate, size: 17)) }
                    }
                    Button { activeViewModel.copyInk(cut: true) } label: {
                        Label { Text("剪切") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.cut, size: 17)) }
                    }
                    Button { activeViewModel.copyInk() } label: {
                        Label { Text("拷贝") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.copy, size: 17)) }
                    }
                    Button { activeViewModel.pasteInk() } label: {
                        Label { Text("粘贴") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.paste, size: 17)) }
                    }
                    Button { activeViewModel.screenshotSelection() } label: {
                        Label { Text("截图") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.screenshot, size: 17)) }
                    }
                    Divider()
                    Button { activeViewModel.reorderSelection(.up) } label: {
                        Label { Text("上移一层") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.moveUp, size: 17)) }
                    }
                    Button { activeViewModel.reorderSelection(.down) } label: {
                        Label { Text("下移一层") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.moveDown, size: 17)) }
                    }
                    layerTargets
                    Divider()
                    Button { activeViewModel.groupSelection(true) } label: {
                        Label { Text("组合") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.group, size: 17)) }
                    }
                    Button { activeViewModel.groupSelection(false) } label: {
                        Label { Text("取消组合") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.ungroup, size: 17)) }
                    }
                    Divider()
                    Button(role: .destructive) { activeViewModel.deleteSelection() } label: {
                        Label("删除", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 18, weight: .regular)).frame(width: 40, height: 38)
                }
                .contentShape(Capsule())
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
                .accessibilityLabel("更多")
            }
            .buttonStyle(SelectionIconStyle())
            .foregroundStyle(.primary)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .frame(height: 44)
            .liquidGlass(cornerRadius: 999, interactive: true)
        } else if singleShape {
            HStack(spacing: 1) {
                Button { showingLassoColorPopover.toggle() } label: {
                    Image(systemName: "paintpalette").frame(width: 40, height: 38)
                }
                .accessibilityLabel("样式")
                .popover(isPresented: $showingLassoColorPopover, arrowEdge: selectionPopoverArrowEdge) {
                    lassoStylePopoverContent
                }
                if activeViewModel.selectedHasFillableStroke {
                    Button { showingLassoFillColorPopover.toggle() } label: {
                        ShapeFillColorIconView(fillHex: activeViewModel.selectedFillColorHex, size: 22)
                            .frame(width: 40, height: 38)
                    }
                    .accessibilityLabel("填充颜色")
                    .popover(isPresented: $showingLassoFillColorPopover, arrowEdge: selectionPopoverArrowEdge) {
                        lassoFillColorPopoverContent
                    }
                }
                Button { activeViewModel.duplicateSelection() } label: { MarkActionIcon(kind: .duplicate, size: 27).frame(width: 40, height: 38) }.accessibilityLabel("复制")
                Button { activeViewModel.copyInk(cut: true) } label: { MarkActionIcon(kind: .cut, size: 27).frame(width: 40, height: 38) }.accessibilityLabel("剪切")
                Button { activeViewModel.copyInk() } label: { MarkActionIcon(kind: .copy, size: 27).frame(width: 40, height: 38) }.accessibilityLabel("拷贝")
                Button { activeViewModel.screenshotSelection() } label: { MarkActionIcon(kind: .screenshot, size: 27).frame(width: 40, height: 38) }.accessibilityLabel("截图")
                Button { activeViewModel.reorderSelection(.up) } label: { MarkActionIcon(kind: .moveUp, size: 27).frame(width: 40, height: 38) }.accessibilityLabel("上移一层")
                Button { activeViewModel.reorderSelection(.down) } label: { MarkActionIcon(kind: .moveDown, size: 27).frame(width: 40, height: 38) }.accessibilityLabel("下移一层")
                Button { activeViewModel.deleteSelection() } label: {
                    Image(systemName: "trash").font(.system(size: 18, weight: .regular)).foregroundStyle(.red).frame(width: 40, height: 38)
                }.accessibilityLabel("删除")
                Menu {
                    Button { showingLassoColorPopover = true } label: {
                        Label("样式", systemImage: "paintpalette")
                    }
                    if activeViewModel.selectedHasFillableStroke {
                        Button { showingLassoFillColorPopover = true } label: {
                            Label {
                                Text("填充颜色")
                            } icon: {
                                Image(uiImage: ShapeFillColorIconView.templateUIImage(size: 17))
                            }
                        }
                    }
                    Button {
                        pendingLinkBounds = activeViewModel.selection?.bounds
                        showingLinkPicker = true
                    } label: {
                        Label("添加跳转链接…", systemImage: "link")
                    }
                    Divider()
                    Button { activeViewModel.duplicateSelection() } label: {
                        Label { Text("复制") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.duplicate, size: 17)) }
                    }
                    Button { activeViewModel.copyInk(cut: true) } label: {
                        Label { Text("剪切") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.cut, size: 17)) }
                    }
                    Button { activeViewModel.copyInk() } label: {
                        Label { Text("拷贝") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.copy, size: 17)) }
                    }
                    Button { activeViewModel.pasteInk() } label: {
                        Label { Text("粘贴") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.paste, size: 17)) }
                    }
                    Button { activeViewModel.screenshotSelection() } label: {
                        Label { Text("截图") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.screenshot, size: 17)) }
                    }
                    Divider()
                    Button { activeViewModel.reorderSelection(.up) } label: {
                        Label { Text("上移一层") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.moveUp, size: 17)) }
                    }
                    Button { activeViewModel.reorderSelection(.down) } label: {
                        Label { Text("下移一层") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.moveDown, size: 17)) }
                    }
                    layerTargets
                    Divider()
                    Button { activeViewModel.scaleSelection(factor: 1.18) } label: {
                        Label("放大", systemImage: "plus.magnifyingglass")
                    }
                    Button { activeViewModel.scaleSelection(factor: 0.85) } label: {
                        Label("缩小", systemImage: "minus.magnifyingglass")
                    }
                    Divider()
                    Button(role: .destructive) { activeViewModel.deleteSelection() } label: {
                        Label("删除", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 18, weight: .regular)).frame(width: 40, height: 38)
                }
                .contentShape(Capsule())
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
                .accessibilityLabel("更多")
            }
            .buttonStyle(SelectionIconStyle())
            .foregroundStyle(.primary)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .frame(height: 44)
            .liquidGlass(cornerRadius: 999, interactive: true)
        } else { lassoBar }
    }

    private var lassoBar: some View {
        HStack(spacing: 1) {
            Button { showingLassoColorPopover.toggle() } label: {
                Image(systemName: "paintpalette").frame(width: 40, height: 38)
            }
            .accessibilityLabel("样式")
            .popover(isPresented: $showingLassoColorPopover, arrowEdge: selectionPopoverArrowEdge) {
                lassoStylePopoverContent
            }
            if activeViewModel.selectedHasFillableStroke {
                Button { showingLassoFillColorPopover.toggle() } label: {
                    ShapeFillColorIconView(fillHex: activeViewModel.selectedFillColorHex, size: 22)
                        .frame(width: 40, height: 38)
                }
                .accessibilityLabel("填充颜色")
                .popover(isPresented: $showingLassoFillColorPopover, arrowEdge: selectionPopoverArrowEdge) {
                    lassoFillColorPopoverContent
                }
            }
            Button { activeViewModel.duplicateSelection() } label: {
                MarkActionIcon(kind: .duplicate, size: 27).frame(width: 40, height: 38)
            }.accessibilityLabel("复制")
            Button { activeViewModel.copyInk(cut: true) } label: {
                MarkActionIcon(kind: .cut, size: 27).frame(width: 40, height: 38)
            }.accessibilityLabel("剪切")
            Button { activeViewModel.copyInk() } label: {
                MarkActionIcon(kind: .copy, size: 27).frame(width: 40, height: 38)
            }.accessibilityLabel("拷贝")
            Button { activeViewModel.screenshotSelection() } label: {
                MarkActionIcon(kind: .screenshot, size: 27).frame(width: 40, height: 38)
            }.accessibilityLabel("截图")
            if activeViewModel.selection?.strokeIDs.isEmpty == false {
                Button { activeViewModel.isSelectionToolbarVisible = false; convertWriting() } label: {
                    ConvertToTextIconView(size: 22)
                        .frame(width: 40, height: 38)
                }
                .accessibilityLabel("转换")
            }
            Button { activeViewModel.deleteSelection() } label: {
                Image(systemName: "trash").font(.system(size: 18, weight: .regular)).foregroundStyle(.red).frame(width: 40, height: 38)
            }.accessibilityLabel("删除")
            Menu {
                Button { showingLassoColorPopover = true } label: {
                    Label("样式", systemImage: "paintpalette")
                }
                if activeViewModel.selectedHasFillableStroke {
                    Button { showingLassoFillColorPopover = true } label: {
                        Label {
                            Text("填充颜色")
                        } icon: {
                            Image(uiImage: ShapeFillColorIconView.templateUIImage(size: 17))
                        }
                    }
                }
                if activeViewModel.selection?.strokeIDs.isEmpty == false {
                    Button { activeViewModel.isSelectionToolbarVisible = false; convertWriting() } label: {
                        Label {
                            Text("转换")
                        } icon: {
                            Image(uiImage: ConvertToTextIconView.templateUIImage(size: 17))
                        }
                    }
                }
                Button {
                    pendingLinkBounds = activeViewModel.selection?.bounds
                    showingLinkPicker = true
                } label: {
                    Label("添加跳转链接…", systemImage: "link")
                }
                Divider()
                Button { activeViewModel.duplicateSelection() } label: {
                    Label { Text("复制") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.duplicate, size: 17)) }
                }
                Button { activeViewModel.copyInk(cut: true) } label: {
                    Label { Text("剪切") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.cut, size: 17)) }
                }
                Button { activeViewModel.copyInk() } label: {
                    Label { Text("拷贝") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.copy, size: 17)) }
                }
                Button { activeViewModel.pasteInk() } label: {
                    Label { Text("粘贴") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.paste, size: 17)) }
                }
                Button { activeViewModel.screenshotSelection() } label: {
                    Label { Text("截图") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.screenshot, size: 17)) }
                }
                Divider()
                Button { activeViewModel.reorderSelection(.up) } label: {
                    Label { Text("上移一层") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.moveUp, size: 17)) }
                }
                Button { activeViewModel.reorderSelection(.down) } label: {
                    Label { Text("下移一层") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.moveDown, size: 17)) }
                }
                layerTargets
                if activeViewModel.selectedAlignableCount >= 2 {
                    Menu {
                        Section("对齐") {
                            ForEach([EditorViewModel.MultiObjectAlignment.left, .centerX, .right, .top, .centerY, .bottom]) { mode in
                                Button {
                                    activeViewModel.alignSelectedObjects(mode)
                                } label: {
                                    Label(LocalizedStringKey(mode.title), systemImage: mode.systemImage)
                                }
                            }
                        }
                        if activeViewModel.selectedAlignableCount >= 3 {
                            Section("等距分布") {
                                Button {
                                    activeViewModel.alignSelectedObjects(.distributeH)
                                } label: {
                                    Label(LocalizedStringKey(EditorViewModel.MultiObjectAlignment.distributeH.title),
                                          systemImage: EditorViewModel.MultiObjectAlignment.distributeH.systemImage)
                                }
                                Button {
                                    activeViewModel.alignSelectedObjects(.distributeV)
                                } label: {
                                    Label(LocalizedStringKey(EditorViewModel.MultiObjectAlignment.distributeV.title),
                                          systemImage: EditorViewModel.MultiObjectAlignment.distributeV.systemImage)
                                }
                            }
                        }
                    } label: {
                        Label("对齐与分布", systemImage: "align.horizontal.left")
                    }
                }
                Divider()
                Button { activeViewModel.scaleSelection(factor: 1.18) } label: {
                    Label("放大", systemImage: "plus.magnifyingglass")
                }
                Button { activeViewModel.scaleSelection(factor: 0.85) } label: {
                    Label("缩小", systemImage: "minus.magnifyingglass")
                }
                Divider()
                Button { activeViewModel.groupSelection(true) } label: {
                    Label { Text("组合") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.group, size: 17)) }
                }
                Button { activeViewModel.groupSelection(false) } label: {
                    Label { Text("取消组合") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.ungroup, size: 17)) }
                }
                Divider()
                Button(role: .destructive) { activeViewModel.deleteSelection() } label: {
                    Label("删除", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 18, weight: .regular)).frame(width: 40, height: 38)
            }
            .contentShape(Capsule())
            .contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
            .accessibilityLabel("更多")
        }
        .buttonStyle(SelectionIconStyle())
        .foregroundStyle(.primary)
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .frame(height: 44)
        .liquidGlass(cornerRadius: 999, interactive: true)
    }

    private struct SelectionHoverLabel<Content: View>: View {
        let content: Content
        let isPressed: Bool
        @State private var isHovered = false

        var body: some View {
            content
                .contentShape(Capsule())
                .contentShape(.hoverEffect, Capsule())
                .background {
                    // Single-layer Liquid Glass bar: press & Apple Pencil hover feedback use a subtle capsule tint
                    // (never nested `.glassEffect`, avoiding double glass stacking & iOS 26 delete portal blobs).
                    Capsule()
                        .fill(isPressed ? Color.primary.opacity(0.14) : (isHovered ? Color.primary.opacity(0.09) : Color.clear))
                        .allowsHitTesting(false)
                }
                .hoverEffect(.highlight)
                .onHover { hovering in
                    isHovered = hovering
                }
                .scaleEffect(isPressed ? 1.05 : (isHovered ? 1.04 : 1.0))
                .animation(.easeOut(duration: 0.14), value: isPressed)
                .animation(.easeOut(duration: 0.14), value: isHovered)
        }
    }

    private struct NavMenuHoverModifier: ViewModifier {
        @State private var isHovered = false

        func body(content: Content) -> some View {
            content
                .contentShape(Capsule())
                .contentShape(.hoverEffect, Capsule())
                .background {
                    Capsule()
                        .fill(isHovered ? Color.primary.opacity(0.09) : Color.clear)
                        .allowsHitTesting(false)
                }
                .hoverEffect(.highlight)
                .onHover { hovering in
                    isHovered = hovering
                }
                .scaleEffect(isHovered ? 1.04 : 1.0)
                .animation(.easeOut(duration: 0.14), value: isHovered)
        }
    }

    private struct NavExportHoverLabel<Content: View>: View {
        let content: Content
        let isPressed: Bool
        @State private var isHovered = false

        var body: some View {
            content
                .overlay {
                    Capsule()
                        .fill(Color.white.opacity(isPressed ? 0.18 : (isHovered ? 0.12 : 0)))
                        .allowsHitTesting(false)
                }
                .contentShape(Capsule())
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.lift)
                .onHover { hovering in
                    isHovered = hovering
                }
                .scaleEffect(isPressed ? 0.96 : (isHovered ? 1.04 : 1.0))
                .animation(.easeOut(duration: 0.14), value: isPressed)
                .animation(.easeOut(duration: 0.14), value: isHovered)
        }
    }

    private struct NavExportButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            NavExportHoverLabel(content: configuration.label, isPressed: configuration.isPressed)
        }
    }

    private struct SelectionIconStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            SelectionHoverLabel(
                content: configuration.label.font(.system(size: 18, weight: .regular)),
                isPressed: configuration.isPressed
            )
        }
    }

    private struct SelectionActionStyle: ButtonStyle {
        var width: CGFloat = 50
        func makeBody(configuration: Configuration) -> some View {
            SelectionHoverLabel(
                content: configuration.label.font(.system(size: 15)).frame(width: width, height: 38),
                isPressed: configuration.isPressed
            )
        }
    }

    // MARK: - Right Sidebar (Pages / Bookmarks / Outline / Layers + Search)

    private func openOverviewResult() {
        let model = activeViewModel
        guard let result = model.pendingOverview else { return }
        guard result.session == model.pageSession else { model.pendingOverview = nil; return }
        let rects = result.hits.filter { $0.page == result.page }.flatMap(\.rects)
        if rects.isEmpty {
            showingThumbnails = false
            model.pendingOverview = nil
            model.clearSearchHighlights()
            model.goToPage(result.page)
        } else {
            showingThumbnails = true
            sidebarTab = 0
            sidebarSearchQuery = result.keyword
            sidebarSearchHits = result.hits
            sidebarSearched = true
            model.pendingOverview = nil
            model.showSearchHit(.init(page: result.page, snippet: result.keyword, source: "页面搜索", rects: rects))
            if !result.complete {
                runInlineSidebarSearch(keepingHighlight: true)
            }
        }
    }

    private var inlineSidebarFilteredHits: [EditorViewModel.SearchHit] {
        if activeViewModel.item.isWhiteboard || sidebarSearchScope == 0 { return sidebarSearchHits }
        if sidebarSearchScope == 1 { return sidebarSearchHits.filter { $0.page == activeViewModel.currentPage } }
        let bookmarked = Set(activeViewModel.ink.bookmarks.map(\.page))
        return sidebarSearchHits.filter { bookmarked.contains($0.page) }
    }

    private func selectSidebarSearchHit(_ hit: EditorViewModel.SearchHit) {
        sidebarSearchFocused = false
        selectedSidebarHitID = hit.id
        sidebarHitResolveTask?.cancel()
        activeViewModel.showSearchHit(hit)
        guard hit.rects.isEmpty else { return }
        let model = activeViewModel
        let keyword = sidebarSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        let hitID = hit.id
        sidebarHitResolveTask = Task { @MainActor in
            let resolved = await model.resolveSearchHitRects(hit, keyword: keyword)
            guard !Task.isCancelled, !resolved.rects.isEmpty else { return }
            if let idx = sidebarSearchHits.firstIndex(where: { $0.id == hitID }) {
                sidebarSearchHits[idx] = resolved
            }
            if selectedSidebarHitID == hitID {
                model.showSearchHit(resolved)
            }
        }
    }

    private func triggerInitialSearchIfNeeded() {
        guard !didTriggerInitialSearch,
              let rawQuery = initialSearchQuery?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawQuery.isEmpty,
              !primaryViewModel.isLoadingInk else { return }
        didTriggerInitialSearch = true
        showingTranscriptSidebar = false
        showingSearch = false
        sidebarTab = 0
        suppressNextSidebarSearchOnChange = true
        sidebarSearchQuery = rawQuery
        withAnimation(.spring(response: 0.36, dampingFraction: 0.86, blendDuration: 0.12)) {
            showingThumbnails = true
        }
        let targetPage = initialPage
        if !initialSearchHits.isEmpty {
            // Directly reuse Home search results without re-running a slow full-document search.
            let reused = initialSearchHits
                .sorted { $0.pageIndex < $1.pageIndex }
                .map { hit in
                    EditorViewModel.SearchHit(
                        page: hit.pageIndex,
                        snippet: hit.snippet,
                        source: L10n(hit.kind.rawValue),
                        rects: []
                    )
                }
            sidebarSearchTask?.cancel()
            sidebarSearchHits = reused
            sidebarSearched = true
            sidebarSearchingOCR = false
            let firstHit: EditorViewModel.SearchHit? = {
                if let targetPage, let match = reused.first(where: { $0.page == targetPage }) {
                    return match
                }
                return reused.first
            }()
            if let firstHit {
                selectedSidebarHitID = firstHit.id
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    selectSidebarSearchHit(firstHit)
                }
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            runInlineSidebarSearch(
                keepingHighlight: false,
                autoFocusFirstHit: true,
                preferredPage: targetPage
            )
        }
    }

    private func runInlineSidebarSearch(
        keepingHighlight: Bool = false,
        autoFocusFirstHit: Bool = false,
        preferredPage: Int? = nil
    ) {
        let keyword = sidebarSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        sidebarSearchTask?.cancel()
        sidebarHitResolveTask?.cancel()
        if !keepingHighlight {
            activeViewModel.clearSearchHighlights()
            selectedSidebarHitID = nil
        }
        sidebarSearchHits = []
        sidebarSearched = false
        sidebarSearchingOCR = false
        guard !keyword.isEmpty else { return }
        // If user types while on 大纲 / 图层 / 页签, automatically return to 总页面 (tab 0) to display search results inline!
        if sidebarTab != 0 {
            withAnimation(.easeOut(duration: 0.18)) {
                sidebarTab = 0
            }
        }
        let model = activeViewModel
        let generation = model.searchGeneration
        let page = model.currentPage
        let request = model.trace.add("search", keyword, page)
        var didAutoFocus = false
        func focusFirstHitIfNeeded(from hits: [EditorViewModel.SearchHit], allowWithoutRects: Bool) {
            guard autoFocusFirstHit, !didAutoFocus, !hits.isEmpty else { return }
            let sorted = hits.sorted { $0.page < $1.page }
            let chosen: EditorViewModel.SearchHit? = {
                if let preferredPage,
                   let match = sorted.first(where: { $0.page == preferredPage && !$0.rects.isEmpty }) {
                    return match
                }
                if let match = sorted.first(where: { !$0.rects.isEmpty }) {
                    return match
                }
                guard allowWithoutRects else { return nil }
                if let preferredPage,
                   let match = sorted.first(where: { $0.page == preferredPage }) {
                    return match
                }
                return sorted.first
            }()
            if let chosen {
                didAutoFocus = true
                selectedSidebarHitID = chosen.id
                model.showSearchHit(chosen)
            }
        }
        sidebarSearchHits = model.searchText(keyword)
        sidebarSearched = true
        sidebarSearchingOCR = true
        focusFirstHitIfNeeded(from: sidebarSearchHits, allowWithoutRects: false)
        sidebarSearchTask = Task { @MainActor in
            defer {
                let stopped = Task.isCancelled || generation != model.searchGeneration
                let outcome = stopped ? "cancelled" : "hits=\(sidebarSearchHits.count)"
                model.trace.add("searchResult", "#\(request) \(outcome)", page,
                                bounds: stopped ? [] : sidebarSearchHits.prefix(50).flatMap { $0.rects })
                if !Task.isCancelled { sidebarSearchingOCR = false }
            }
            if !autoFocusFirstHit {
                try? await Task.sleep(nanoseconds: 240_000_000)
            }
            guard !Task.isCancelled else { return }
            let started = CACurrentMediaTime()
            defer {
                InkDiagnostics.shared.record("search ms=\(Int((CACurrentMediaTime()-started)*1000)) cancelled=\(Task.isCancelled)")
            }
            await SearchView.collectMatches(model, keyword: keyword, generation: generation) { added in
                sidebarSearchHits += added
                focusFirstHitIfNeeded(from: sidebarSearchHits, allowWithoutRects: false)
            }
            if !Task.isCancelled {
                focusFirstHitIfNeeded(from: sidebarSearchHits, allowWithoutRects: true)
                if autoFocusFirstHit, !didAutoFocus, let preferredPage, !model.item.isWhiteboard {
                    model.goToPage(preferredPage)
                }
            }
        }
    }

    private func thumbnailSidebar(width: CGFloat = 268) -> some View {
        let trimmedQuery = sidebarSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let isInlineSearching = !trimmedQuery.isEmpty
        return VStack(spacing: 0) {
            Color.clear.frame(height: windowStatusBarTopInset)
            HStack(spacing: 8) {
                if !activeViewModel.item.isWhiteboard {
                    Button { overview = true } label: {
                        Image(systemName:"arrow.up.left.and.arrow.down.right").frame(width:34,height:40)
                    }.accessibilityLabel("全屏预览页面")
                    .fullScreenCover(isPresented:$overview,onDismiss:openOverviewResult) {
                        PageOverview(model:activeViewModel, jump:{ result in
                            activeViewModel.pendingOverview = result
                            overview = false
                        }, actions:{ page, pageID, marked, onDeleted in
                            AnyView(Group { pageManagerMenuItems(for: page, pageID: pageID, isBookmarked: marked, onDeletedPages: onDeleted) })
                        })
                    }
                }
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField("搜索", text: $sidebarSearchQuery)
                        .font(.subheadline)
                        .textFieldStyle(.plain)
                        .focused($sidebarSearchFocused)
                        .submitLabel(.search)
                        .onChange(of: sidebarSearchQuery) { newVal in
                            if suppressNextSidebarSearchOnChange {
                                suppressNextSidebarSearchOnChange = false
                                return
                            }
                            if !newVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && sidebarTab != 0 {
                                withAnimation(.easeOut(duration: 0.18)) {
                                    sidebarTab = 0
                                }
                            }
                            runInlineSidebarSearch()
                        }
                    if !sidebarSearchQuery.isEmpty {
                        Button {
                            sidebarSearchQuery = ""
                            sidebarSearchTask?.cancel()
                            sidebarHitResolveTask?.cancel()
                            sidebarSearchHits = []
                            selectedSidebarHitID = nil
                            sidebarSearched = false
                            sidebarSearchingOCR = false
                            activeViewModel.clearSearchHighlights()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空搜索")
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .liquidGlass(cornerRadius: 999, interactive: false)

                Button {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                        sidebarSearchFocused = false
                        showingThumbnails = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .frame(width: 30, height: 30)
                        .liquidGlass(cornerRadius: 999, interactive: false)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)

            Picker("", selection: $sidebarTab) {
                Text("页面").tag(0)
                Text("页签").tag(1)
                Text("大纲").tag(2)
                Text("图层").tag(3)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .onChange(of: sidebarTab) { newTab in
                // Leaving 总页面 clears active search filter cleanly so the selected tab shows its full list
                if newTab != 0 && !sidebarSearchQuery.isEmpty {
                    sidebarSearchFocused = false
                }
            }

            Divider()

            if sidebarTab == 0 {
                if isInlineSearching {
                    inlineSidebarSearchResults
                } else {
                    sidebarPagesTab
                }
            } else if sidebarTab == 1 {
                bookmarkList
            } else if sidebarTab == 2 {
                outlineList
            } else {
                LayersPanel(viewModel: activeViewModel)
            }
        }
        .frame(width: width)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .overlay(alignment: .bottom) {
            if let toast = sidebarDeletedToast {
                PageDeletedToastView(count: toast.count)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: sidebarDeletedToast?.id)
    }

    private func showSidebarDeletedToast(count: Int) {
        let token = UUID()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            sidebarDeletedToast = (token, count)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            guard sidebarDeletedToast?.id == token else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                sidebarDeletedToast = nil
            }
        }
    }

    private func showEditorDeletedToast(count: Int) {
        let token = UUID()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            editorDeletedToast = (token, count)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            guard editorDeletedToast?.id == token else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                editorDeletedToast = nil
            }
        }
    }

    private var inlineSidebarSearchResults: some View {
        let visible = inlineSidebarFilteredHits
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                if !activeViewModel.item.isWhiteboard {
                    Menu {
                        Button("所有页面") { sidebarSearchScope = 0 }
                        Button("当前页面") { sidebarSearchScope = 1 }
                        Button("书签页面") { sidebarSearchScope = 2 }
                    } label: {
                        HStack(spacing: 4) {
                            Text(LocalizedStringKey(sidebarSearchScope == 0 ? "所有页面" : (sidebarSearchScope == 1 ? "当前页面" : "书签页面")))
                                .lineLimit(1)
                            Image(systemName: "chevron.down").font(.caption2)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.markAccent)
                    }
                    .onChange(of: sidebarSearchScope) { _ in
                        selectedSidebarHitID = nil
                        activeViewModel.clearSearchHighlights()
                    }
                }
                Spacer()
                if !activeViewModel.searchHighlights.isEmpty {
                    Button("清除高亮") {
                        selectedSidebarHitID = nil
                        activeViewModel.clearSearchHighlights()
                    }
                        .font(.caption)
                        .foregroundStyle(Color.markAccent)
                }
                if sidebarSearchingOCR {
                    ProgressView().controlSize(.small).frame(width: 15, height: 15)
                }
                Text("\(visible.count) 结果")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            if sidebarSearched && visible.isEmpty && !sidebarSearchingOCR {
                VStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.title3)
                        .foregroundStyle(.tertiary)
                    Text("没有找到相关内容")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                ScrollView {
                    LazyVStack(spacing: 14) {
                        ForEach(visible) { hit in
                            let isSelected = (selectedSidebarHitID == hit.id)
                                || (selectedSidebarHitID == nil && !hit.rects.isEmpty && activeViewModel.searchHighlights[hit.page] == hit.rects)
                            Button {
                                selectSidebarSearchHit(hit)
                            } label: {
                                VStack(spacing: 3) {
                                    SearchPreview(viewModel: activeViewModel, hit: hit, isSelected: isSelected)
                                    if activeViewModel.item.isWhiteboard {
                                        Text("白板 · \(hit.source)")
                                            .font(.caption.weight(isSelected ? .semibold : .medium))
                                            .foregroundStyle(isSelected ? Color.markAccent : Color.primary)
                                    } else {
                                        Text("第 \(hit.page + 1) 页 · \(hit.source)")
                                            .font(.caption.weight(isSelected ? .semibold : .medium))
                                            .foregroundStyle(isSelected ? Color.markAccent : Color.primary)
                                    }
                                    Text(hit.snippet)
                                        .lineLimit(1)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 12)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 8)
                }
                .scrollDismissesKeyboard(.immediately)
            }
        }
    }

    private func scrollSidebarToCurrentPage(_ proxy: ScrollViewProxy, animated: Bool) {
        guard !activeViewModel.item.isWhiteboard, activeViewModel.pageCount > 0 else { return }
        let page = min(max(0, activeViewModel.currentPage), activeViewModel.pageCount - 1)
        let isLastPage = page >= activeViewModel.pageCount - 1
        let isFirstPage = page == 0
        let targetID: AnyHashable = isLastPage ? AnyHashable("sidebarPagesBottomAnchor") : AnyHashable(activeViewModel.pageID(for: page))
        let anchor: UnitPoint = isLastPage ? .bottom : (isFirstPage ? .top : .center)
        if animated {
            withAnimation(.easeInOut(duration: 0.28)) {
                proxy.scrollTo(targetID, anchor: anchor)
            }
        } else {
            proxy.scrollTo(targetID, anchor: anchor)
        }
    }

    private var sidebarPagesTab: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
                    if activeViewModel.item.isWhiteboard {
                        VStack(spacing: 8) {
                            PagePreview(model: activeViewModel, page: 0, maxDimension: 720).frame(width: 180)
                            Text("无限白板（可向任意方向自由拖动扩展）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button {
                                activeViewModel.resetZoom()
                            } label: {
                                Label("重置为 100% 比例", systemImage: "1.magnifyingglass")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.horizontal, 14)
                    } else {
                        let entries = (0..<activeViewModel.pageCount).map { PageListEntry(page: $0, id: activeViewModel.pageID(for: $0)) }
                        ForEach(entries) { entry in
                            let page = entry.page
                            let isBookmarked = activeViewModel.ink.bookmarks.contains(where: { $0.page == page })
                            VStack(spacing: 4) {
                                ZStack(alignment: .topTrailing) {
                                    Button { activeViewModel.goToPage(page) } label: {
                                        PagePreview(model: activeViewModel, page: page, maxDimension: 520)
                                            .frame(width: 168)
                                            .clipShape(RoundedRectangle(cornerRadius: 6))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 6)
                                                    .stroke(page == activeViewModel.currentPage ? Color.markAccent : Color.secondary.opacity(0.3),
                                                            lineWidth: page == activeViewModel.currentPage ? 2.4 : 1)
                                            )
                                    }
                                    .buttonStyle(.plain)

                                    // Notability-style per-page Page Manager menu (UUID-bound to prevent stale UIMenu index!)
                                    Menu {
                                        pageManagerMenuItems(for: page, pageID: entry.id, isBookmarked: isBookmarked) { deleted in
                                            showSidebarDeletedToast(count: deleted)
                                        }
                                    } label: {
                                        Image(systemName: "ellipsis")
                                            .font(.system(size: 11, weight: .bold))
                                            .foregroundStyle(.primary)
                                            .frame(width: 26, height: 26)
                                            .background(.ultraThinMaterial, in: Circle())
                                            .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                                    }
                                    .id("\(entry.id.uuidString)-\(page)-\(activeViewModel.pageSession.uuidString)")
                                    .padding(6)
                                }

                                HStack(spacing: 4) {
                                    if isBookmarked {
                                        Image(systemName: "bookmark.fill")
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                    }
                                    Text("\(page + 1)")
                                    let pTags = activeViewModel.ink.tags(for: page)
                                    if let firstTag = pTags.first {
                                        let tagTint = tagColors.color(for: firstTag)
                                        Text("#\(firstTag)\(pTags.count > 1 ? " +\(pTags.count - 1)" : "")")
                                            .font(.system(size: 9, weight: .medium))
                                            .foregroundStyle(tagTint)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(tagTint.opacity(0.16), in: Capsule())
                                            .lineLimit(1)
                                    }
                                }
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(page == activeViewModel.currentPage
                                                 ? Color.markAccent
                                                 : Color.secondary)
                            }
                            .id(AnyHashable(entry.id))
                            .modifier(PageDragItemModifier(model: activeViewModel, page: page, chosen: [],
                                                           coordinateSpaceName: "sidebarPageReorder"))
                        }
                        Button { activeViewModel.addBlankPageAfterCurrent() } label: {
                            Label("添加页", systemImage: "plus")
                                .font(.caption)
                        }
                        .padding(.bottom, 16)
                        .id(AnyHashable("sidebarPagesBottomAnchor"))
                    }
                }
                .coordinateSpace(name: "sidebarPageReorder")
                .onPreferenceChange(PageTileFrameKey.self) { sidebarTileFrames = $0 }
                .overlay {
                    PageInsertionIndicator(frames: sidebarTileFrames, isGrid: false)
                }
                .onDrop(of: [PageDragContext.typeIdentifier],
                        delegate: PageContainerDropReceiver(model: activeViewModel, frames: sidebarTileFrames, isGrid: false))
                .animation(.spring(response: 0.32, dampingFraction: 0.86), value: activeViewModel.pageIDs)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity)
            }
            .onAppear {
                DispatchQueue.main.async {
                    scrollSidebarToCurrentPage(proxy, animated: false)
                }
            }
            .onChange(of: activeViewModel.currentPage) { _ in
                scrollSidebarToCurrentPage(proxy, animated: true)
            }
            .onChange(of: activeViewModel.pageCount) { _ in
                DispatchQueue.main.async {
                    scrollSidebarToCurrentPage(proxy, animated: true)
                }
            }
        }
    }

    @ViewBuilder
    private func pageManagerMenuItems(
        for page: Int,
        pageID: UUID,
        isBookmarked: Bool,
        onDeletedPages: ((Int) -> Void)? = nil
    ) -> some View {
        Button {
            templatePickerSingleDefault = true
            templatePickerPage = page
        } label: {
            Label("更改此页纸张模板…", systemImage: "square.grid.3x3")
        }
        Button {
            tagEditorPage = page
        } label: {
            Label("管理此页标签 (#)…", systemImage: "number")
        }
        Divider()
        Button { activeViewModel.insertBlankPage(afterID: pageID) } label: {
            Label("在后面添加空白页", systemImage: "doc.badge.plus")
        }
        Button { activeViewModel.duplicatePage(withID: pageID) } label: {
            Label { Text("复制此页") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.duplicate, size: 18)) }
        }
        if page > 0 {
            Button { activeViewModel.movePage(withID: pageID, offset: -1) } label: {
                Label("上移一页", systemImage: "arrow.up")
            }
        }
        if page + 1 < activeViewModel.pageCount {
            Button { activeViewModel.movePage(withID: pageID, offset: 1) } label: {
                Label("下移一页", systemImage: "arrow.down")
            }
        }
        Button { activeViewModel.toggleBookmark(pageID: pageID) } label: {
            Label(LocalizedStringKey(isBookmarked ? "移除书签" : "添加书签"), systemImage: isBookmarked ? "bookmark.slash" : "bookmark")
        }
        Button {
            exportInitialPages = [page]
            showingExportOptions = true
        } label: {
            Label { Text("导出此页") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.exportPage, size: 18)) }
        }
        Divider()
        Button(role: .destructive) { activeViewModel.clearPage(withID: pageID) } label: {
            Label("清空此页批注", systemImage: "xmark.circle")
        }
        if activeViewModel.pageCount > 1 {
            Button(role: .destructive) {
                let before = activeViewModel.pageCount
                activeViewModel.deletePage(withID: pageID)
                let deleted = max(0, before - activeViewModel.pageCount)
                if deleted > 0 { onDeletedPages?(deleted) }
            } label: {
                Label("删除第 \(page + 1) 页", systemImage: "trash")
            }
        }
    }

    private var bookmarkList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if activeViewModel.ink.bookmarks.isEmpty {
                    Text("还没有页签。在右上角页面菜单里可为当前页添加页签。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(activeViewModel.ink.bookmarks) { bookmark in
                    HStack {
                        Button { activeViewModel.goToPage(bookmark.page) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "bookmark.fill")
                                    .foregroundStyle(Color(hex: bookmark.colorHex))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bookmark.title).foregroundStyle(.primary)
                                    Text("第 \(bookmark.page + 1) 页")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                        }
                        .buttonStyle(.plain)
                        Button(role: .destructive) {
                            activeViewModel.deleteBookmark(bookmark)
                        } label: {
                            Image(systemName: "trash").font(.caption).foregroundStyle(.red)
                        }
                    }
                }
            }
            .padding(16)
        }
    }

    private var outlineList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if activeViewModel.ink.outline.isEmpty {
                    Text("还没有大纲。在页面菜单里添加大纲条目。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(activeViewModel.ink.outline) { entry in
                    HStack {
                        Button { activeViewModel.goToPage(entry.page) } label: {
                            HStack(spacing: 8) {
                                Text(entry.title)
                                    .foregroundStyle(.primary)
                                    .padding(.leading, CGFloat(entry.level) * 16)
                                Spacer()
                                Text("\(entry.page + 1)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        Button(role: .destructive) {
                            activeViewModel.deleteOutlineItem(entry)
                        } label: {
                            Image(systemName: "trash").font(.caption).foregroundStyle(.red)
                        }
                    }
                }
                if !activeViewModel.item.isWhiteboard {
                    Button { showingAddOutline = true } label: {
                        Label("在本页添加大纲", systemImage: "plus")
                            .font(.caption)
                    }
                }
            }
            .padding(16)
        }
    }

    // MARK: - Notability-Style Left-Edge Note Switcher Sidebar & Drag-to-Split

    private enum SwitcherDropZone: Equatable {
        case left, right, top, bottom

        var title: String {
            switch self {
            case .left: return "松手在左侧双开"
            case .right: return "松手在右侧双开"
            case .top: return "松手在上方双开"
            case .bottom: return "松手在下方双开"
            }
        }

        var icon: String {
            switch self {
            case .left: return "rectangle.lefthalf.inset.filled"
            case .right: return "rectangle.righthalf.inset.filled"
            case .top: return "rectangle.tophalf.inset.filled"
            case .bottom: return "rectangle.bottomhalf.inset.filled"
            }
        }
    }

    private func switcherFolderTint(_ path: String) -> Color {
        let _ = appTheme.themeHex
        if path == "未分类" || path.isEmpty { return .secondary }
        if let customHex = store.folderColorHex(for: path), !customHex.isEmpty {
            return Color(hex: customHex)
        }
        if !switcherColorfulFolders {
            return Color.markAccent
        }
        let palette: [Color] = [.teal, .blue, .purple, .orange, .pink, .green, .indigo, .brown]
        return palette[path.utf8.reduce(0) { ($0 * 31 + Int($1)) % palette.count }]
    }

    private var switcherTopLevelFolders: [String] {
        var seen: [String] = []
        for folder in store.folders where folder != "未分类" && !folder.isEmpty {
            let top = folder.components(separatedBy: "/").first ?? folder
            if !seen.contains(top) { seen.append(top) }
        }
        return seen
    }

    private func switcherSubfolders(of top: String) -> [String] {
        var seen = Set<String>()
        return store.folders.compactMap { path in
            guard path.hasPrefix(top + "/"),
                  let child = path.dropFirst(top.count + 1).split(separator: "/").first else { return nil }
            let full = top + "/" + child
            return seen.insert(full).inserted ? full : nil
        }
    }

    private var switcherFolderTree: [String] {
        func branch(_ path: String) -> [String] {
            [path] + (switcherExpandedFolders.contains(path) ? switcherSubfolders(of: path).flatMap(branch) : [])
        }
        return switcherTopLevelFolders.flatMap(branch)
    }

    private func switcherDisplayFolder(_ path: String) -> String {
        (path == "未分类" || path.isEmpty) ? L10n("未归档") : path
    }

    private func openSplit(_ candidate: LibraryItem, zone: SwitcherDropZone) {
        let effectiveZone: SwitcherDropZone = {
            if !canHorizontalSplit && (zone == .left || zone == .right) {
                return zone == .left ? .top : .bottom
            }
            return zone
        }()
        let vertical = (effectiveZone == .top || effectiveZone == .bottom)
        let rev = (effectiveZone == .left || effectiveZone == .top)
        splitVertical = vertical
        reversed = rev
        ratio = 0.5
        onOpenSplit(candidate)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        closeNoteSwitcher()
    }

    private func closeNoteSwitcher() {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            showingSwitcherFolderDrawer = false
            showingNoteSwitcher = false
            switcherDragOffset = 0
            isDraggingSwitcher = false
            switcherDraggedNote = nil
        }
    }

    private func computeDropZone(for point: CGPoint, in size: CGSize, sidebarWidth: CGFloat) -> SwitcherDropZone? {
        guard point.x > min(sidebarWidth * 0.55, size.width * 0.35) else { return nil }
        let allowHoriz = size.width >= minHorizontalSplitTotal
        let relY = point.y / max(1, size.height)
        if !allowHoriz {
            // Ultra-narrow window: disable horizontal split, only top / bottom drop zones
            return relY < 0.5 ? .top : .bottom
        }
        // Dragging to top/bottom auto-switches to vertical split; left/right auto-switches to horizontal split
        if relY < 0.24 { return .top }
        if relY > 0.74 { return .bottom }
        let relX = point.x / max(1, size.width)
        return relX < 0.48 ? .left : .right
    }

    private var switcherFolders: [String] {
        var seen: [String] = []
        for f in store.folders where f != "未分类" && !f.isEmpty {
            if !seen.contains(f) { seen.append(f) }
        }
        for item in store.items where item.folder != "未分类" && !item.folder.isEmpty {
            if !seen.contains(item.folder) { seen.append(item.folder) }
        }
        return seen
    }

    private var switcherFilteredNotes: [LibraryItem] {
        let q = switcherSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let starredSet = Set(switcherStarredRaw.components(separatedBy: ",").filter { !$0.isEmpty })
        let recentIDs = switcherRecentRaw.components(separatedBy: ",").filter { !$0.isEmpty }
        let base = store.items.filter { item in
            let matchesQuery = q.isEmpty
                || item.title.localizedCaseInsensitiveContains(q)
                || item.folder.localizedCaseInsensitiveContains(q)
            guard matchesQuery else { return false }
            if let folder = switcherSelectedFolder {
                // When browsing a folder without search, show ONLY direct notes in that folder;
                // child subfolders are displayed as Notability-style cards directly above the notes!
                if q.isEmpty {
                    return item.folder == folder
                }
                return item.folder == folder || item.folder.hasPrefix(folder + "/")
            }
            switch switcherTab {
            case "__starred__":
                return starredSet.contains(item.id.uuidString)
            case "__unfiled__":
                return item.folder == "未分类" || item.folder.isEmpty
            default:
                return true
            }
        }
        if switcherSelectedFolder == nil && switcherTab == "__recent__" && !recentIDs.isEmpty {
            let byID = Dictionary(base.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { first, _ in first })
            let ordered = recentIDs.compactMap { byID[$0] }
            if !ordered.isEmpty { return ordered }
        }
        return base.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    private var switcherGroupedByFolder: [(folder: String, notes: [LibraryItem])] {
        let items = switcherFilteredNotes
        var buckets: [String: [LibraryItem]] = [:]
        for item in items {
            let key = item.folder.isEmpty ? "未分类" : item.folder
            buckets[key, default: []].append(item)
        }
        var orderedKeys: [String] = []
        for f in switcherFolders where buckets[f] != nil {
            orderedKeys.append(f)
        }
        for k in buckets.keys.sorted() where !orderedKeys.contains(k) && k != "未分类" {
            orderedKeys.append(k)
        }
        if buckets["未分类"] != nil {
            orderedKeys.append("未分类")
        }
        return orderedKeys.compactMap { key in
            guard let list = buckets[key], !list.isEmpty else { return nil }
            return (folder: key, notes: list)
        }
    }

    @ViewBuilder
    private var quickEmptyNotebookOverlay: some View {
        let visible = activeViewModel.shouldShowQuickTemplateStrip
            && !showingNoteSwitcher
            && activeViewModel.selection == nil
            && !activeViewModel.showTextEditor
        let activeTemplate = activeViewModel.ink.documentPaperStyle.template
        let stripRow = HStack(spacing: 4) {
            quickStripButton(title: "白板", icon: "rectangle.dashed", active: false) {
                _ = activeViewModel.convertQuickNoteToWhiteboard()
            }
            Divider()
                .frame(height: 16)
                .padding(.horizontal, 4)
            quickStripButton(title: "空白", icon: "doc", active: activeTemplate == .none) {
                activeViewModel.setTemplate(.none)
            }
            quickStripButton(title: "横线", icon: "doc.plaintext", active: activeTemplate == .lined) {
                activeViewModel.setTemplate(.lined)
            }
            quickStripButton(title: "网格", icon: "grid", active: activeTemplate == .grid) {
                activeViewModel.setTemplate(.grid)
            }
            quickStripButton(title: "点阵", icon: "circle.grid.3x3", active: activeTemplate == .dotted) {
                activeViewModel.setTemplate(.dotted)
            }

            Divider()
                .frame(height: 16)
                .padding(.horizontal, 6)

            quickStripButton(title: "导入", icon: "square.and.arrow.down", active: false) {
                showingInNoteImporter = true
            }
            quickStripButton(title: "扫描", icon: "doc.viewfinder", active: false) {
                showingInNoteScanner = true
            }
            quickStripButton(title: "模板", icon: "rectangle.grid.2x2", active: false) {
                templatePickerSingleDefault = false
                templatePickerPage = activeViewModel.currentPage
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)

        // Wrap in GeometryReader so this strip NEVER stretches the root ZStack wider than narrow Split View windows!
        GeometryReader { stripGeo in
            let maxStripW = max(180, stripGeo.size.width - 24)
            VStack {
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) {
                    stripRow
                    ScrollView(.horizontal, showsIndicators: false) {
                        stripRow
                    }
                    .frame(maxWidth: maxStripW)
                }
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .stroke(Color.primary.opacity(0.08), lineWidth: 0.6)
                )
                .shadow(color: .black.opacity(0.06), radius: 10, y: 3)
                .padding(.horizontal, 12)
                .padding(.bottom, max(20, switcherSafeBottom + 10))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea(.keyboard)
        .opacity(visible ? 1 : 0)
        .scaleEffect(visible ? 1 : 0.97)
        .allowsHitTesting(visible)
        .animation(.easeOut(duration: 0.65), value: visible)
    }

    private func quickStripButton(title: LocalizedStringKey, icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 13.5, weight: active ? .semibold : .medium))
                Text(title)
                    .font(.system(size: 13.5, weight: active ? .semibold : .medium))
            }
            .foregroundStyle(active ? Color.markAccent : Color.primary.opacity(0.72))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill(active ? Color.markAccent.opacity(0.13) : Color.clear)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var switcherOverlay: some View {
        GeometryReader { (fullGeo: GeometryProxy) in
            noteSwitcherLayer(in: fullGeo)
        }
        .ignoresSafeArea()
        .coordinateSpace(name: "editorSwitcher")
    }

    @ViewBuilder
    private func noteSwitcherLayer(in fullGeo: GeometryProxy) -> some View {
        let size = fullGeo.size
        let sidebarWidth: CGFloat = SidebarLayoutMetrics.drawerWidth(for: size.width)
        let rawProgress: CGFloat = {
            if showingNoteSwitcher {
                return max(0, min(1, 1 + switcherDragOffset / sidebarWidth))
            } else {
                return max(0, min(1, switcherDragOffset / sidebarWidth))
            }
        }()
        let isInteractive = showingNoteSwitcher || isDraggingSwitcher
        let isDraggingCard = switcherDraggedNote != nil
        let activeZone = isDraggingCard ? computeDropZone(for: switcherDragPoint, in: size, sidebarWidth: sidebarWidth) : nil

        let canEdgeSwipeSwitcher = !noSwitcher && !showingNoteSwitcher && !focused

        ZStack(alignment: .leading) {
            // 1. Left-edge interactive swipe-to-open grabber (works on notebooks & whiteboards,
            //    regardless of status bar visibility or windowing mode)
            if canEdgeSwipeSwitcher {
                Color.black.opacity(0.001)
                    .frame(width: 34, height: max(120, size.height - 68))
                    .contentShape(Rectangle())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 8, coordinateSpace: .named("editorSwitcher"))
                            .onChanged { value in
                                guard value.translation.width > 0,
                                      abs(value.translation.width) > abs(value.translation.height) * 1.10 else { return }
                                noteSwitcherSplitMode = false
                                isDraggingSwitcher = true
                                switcherDragOffset = min(sidebarWidth, max(0, value.translation.width))
                            }
                            .onEnded { value in
                                let shouldOpen = value.translation.width > sidebarWidth * 0.22
                                    || value.predictedEndTranslation.width > sidebarWidth * 0.38
                                withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                                    if shouldOpen { showingNoteSwitcher = true }
                                    switcherDragOffset = 0
                                    isDraggingSwitcher = false
                                }
                            }
                    )
            }

            // 2. Persistent dimmed scrim spanning the entire physical screen height (y = 0 to maxY, zero white top strip)
            Color.black
                .opacity((isDraggingCard ? 0.08 : 0.18) * Double(rawProgress))
                .frame(width: size.width, height: size.height)
                .allowsHitTesting(isInteractive)
                .onTapGesture {
                    closeNoteSwitcher()
                }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel("关闭笔记切换器")

            if let zone = activeZone {
                switcherDropZoneOverlay(zone: zone, in: size)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            // 3. Lazily mounted, then persistent Left Slide-In Note Switcher spanning full physical screen height
            if switcherMounted || showingNoteSwitcher || isDraggingSwitcher || switcherDragOffset > 0.5 {
            noteSwitcherSidebar(width: sidebarWidth, chrome: fullGeo)
                .frame(width: sidebarWidth, height: size.height)
                .opacity(rawProgress <= 0.001 ? 0 : (isDraggingCard && activeZone != nil ? 0.22 : 1.0))
                .offset(x: -sidebarWidth * (1 - rawProgress))
                .shadow(color: .black.opacity(0.18 * Double(rawProgress)), radius: 22, x: 6, y: 0)
                .allowsHitTesting(isInteractive)
                .accessibilityHidden(!showingNoteSwitcher)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 16, coordinateSpace: .named("editorSwitcher"))
                        .onChanged { value in
                            guard showingNoteSwitcher,
                                  switcherDraggedNote == nil,
                                  value.translation.width < -10,
                                  abs(value.translation.width) > abs(value.translation.height) * 1.35 else { return }
                            isDraggingSwitcher = true
                            switcherDragOffset = max(-sidebarWidth, min(0, value.translation.width))
                        }
                        .onEnded { value in
                            guard isDraggingSwitcher, switcherDraggedNote == nil else { return }
                            let shouldClose = -value.translation.width > sidebarWidth * 0.25
                                || -value.predictedEndTranslation.width > sidebarWidth * 0.40
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                                if shouldClose { showingNoteSwitcher = false }
                                switcherDragOffset = 0
                                isDraggingSwitcher = false
                            }
                        }
                )
                .appLocaleScope()
            }

            // 4. Floating dragged note card preview following finger
            if let dragged = switcherDraggedNote {
                HStack(spacing: 10) {
                    SwitcherNoteThumb(item: dragged, store: store)
                        .frame(width: 48, height: 38)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(dragged.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(LocalizedStringKey(activeZone?.title ?? "向右拖到画布释放以双开"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(activeZone != nil ? Color.markAccent : .secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: 230, alignment: .leading)
                .liquidGlass(cornerRadius: 16, interactive: false, opacity: 0.88)
                .shadow(color: .black.opacity(0.22), radius: 16, y: 8)
                .position(switcherDragPoint)
                .allowsHitTesting(false)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .leading)
        .animation(isDraggingSwitcher ? nil : .spring(response: 0.34, dampingFraction: 0.86), value: showingNoteSwitcher)
        .animation(.easeOut(duration: 0.16), value: activeZone)
        .onAppear {
            isFullScreenWindowState = fullGeo.isFullScreenWindow
            let fType = activeViewModel.item.isWhiteboard ? "whiteboard" : (activeViewModel.item.isNotebook ? "notebook" : "pdf")
            InkDiagnostics.shared.updateEnvironment(
                screen: activeViewModel.item.isWhiteboard ? "editor_whiteboard" : "editor_note",
                fileType: fType,
                operationState: secondarySession != nil ? "split_view" : "editing"
            )
            InkDiagnostics.shared.recordAction(
                "editor_appear",
                detail: "fileType=\(fType) pages=\(activeViewModel.pageCount)",
                flushImmediately: true
            )
        }
        .onDisappear {
            InkDiagnostics.shared.recordAction("editor_disappear")
            InkDiagnostics.shared.updateEnvironment(screen: "library", fileType: "none", operationState: "browsing")
        }
        .onChange(of: activeViewModel.settings.selectedTool) { newTool in
            InkDiagnostics.shared.recordAction("switch_tool", detail: newTool.rawValue)
        }
        .onChange(of: showingNoteSwitcher) { open in
            if open {
                switcherMounted = true
                InkDiagnostics.shared.recordAction("open_note_switcher", detail: noteSwitcherSplitMode ? "split" : "switch")
            }
        }
        .onChange(of: isDraggingSwitcher) { dragging in
            if dragging { switcherMounted = true }
        }
        .onChange(of: fullGeo.size) { _ in
            isFullScreenWindowState = fullGeo.isFullScreenWindow
        }
        .onChange(of: hideStatusBar) { _ in
            isFullScreenWindowState = fullGeo.isFullScreenWindow
        }
    }

    @ViewBuilder
    private func switcherDropZoneOverlay(zone: SwitcherDropZone, in size: CGSize) -> some View {
        let inset: CGFloat = 14
        let rect: CGRect = {
            switch zone {
            case .left:
                return CGRect(x: inset, y: inset, width: size.width * 0.5 - inset * 1.5, height: size.height - inset * 2)
            case .right:
                return CGRect(x: size.width * 0.5 + inset * 0.5, y: inset, width: size.width * 0.5 - inset * 1.5, height: size.height - inset * 2)
            case .top:
                return CGRect(x: inset, y: inset, width: size.width - inset * 2, height: size.height * 0.45 - inset * 1.5)
            case .bottom:
                return CGRect(x: inset, y: size.height * 0.55 + inset * 0.5, width: size.width - inset * 2, height: size.height * 0.45 - inset * 1.5)
            }
        }()
        RoundedRectangle(cornerRadius: 24, style: .continuous)
            .fill(Color.markAccent.opacity(0.16))
            .overlay {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(Color.markAccent, style: StrokeStyle(lineWidth: 2.5, dash: [8, 5]))
            }
            .overlay {
                VStack(spacing: 8) {
                    Image(systemName: zone.icon)
                        .font(.system(size: 32, weight: .semibold))
                    Text(LocalizedStringKey(zone.title))
                        .font(.headline)
                }
                .foregroundStyle(Color.markAccent)
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .frame(width: max(60, rect.width), height: max(60, rect.height))
            .position(x: rect.midX, y: rect.midY)
    }

    private func noteSwitcherSidebar(width: CGFloat, chrome: GeometryProxy) -> some View {
        let effectiveTop: CGFloat = hideStatusBar ? 0 : max(switcherSafeTop, CGFloat(toolbarTopInset), 24)
        let bottomInset = switcherSafeBottom
        let topPad: CGFloat = hideStatusBar ? 14 : (effectiveTop + 6)
        let leadingPad: CGFloat = switcherWindowControlsLeading > 0
            ? max(14, switcherWindowControlsLeading + 8)
            : 14
        let nestedDrawerWidth = min(width * 0.88, max(240, width - 36))
        let activeHeaderTitle: String = {
            if let folder = switcherSelectedFolder {
                return folder.components(separatedBy: "/").last ?? folder
            }
            switch switcherTab {
            case "__recent__": return L10n("最近")
            case "__starred__": return L10n("收藏")
            case "__unfiled__": return L10n("未归档")
            default: return L10n("所有笔记")
            }
        }()
        let tabItems: [(id: String, title: String)] = [
            ("__all__", "所有笔记"),
            ("__recent__", "最近"),
            ("__starred__", "收藏"),
            ("__unfiled__", "未归档")
        ]

        return ZStack(alignment: .leading) {
            VStack(alignment: .leading, spacing: 0) {
                // Header: top-left folder-drawer toggle + close button (clears iPadOS 26 traffic lights)
                HStack(spacing: 10) {
                    Button {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                            showingSwitcherFolderDrawer.toggle()
                        }
                    } label: {
                        Image(systemName: "sidebar.left")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(showingSwitcherFolderDrawer ? Color.markAccent : Color.primary)
                            .frame(width: 34, height: 34)
                            .background(Color(uiColor: .systemBackground).opacity(0.80), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("展开文件夹侧栏")

                    VStack(alignment: .leading, spacing: 1) {
                        Text(activeHeaderTitle)
                            .font(.title3.weight(.bold))
                            .lineLimit(1)
                        Text(LocalizedStringKey(noteSwitcherSplitMode ? "轻点直接双开 · 向右拖出任选方向" : "轻点切换 · 向右拖出双开"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        closeNoteSwitcher()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 30, height: 30)
                            .background(Color(uiColor: .systemBackground).opacity(0.75), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭笔记切换器")
                }
                .padding(.leading, leadingPad)
                .padding(.trailing, 14)
                .padding(.top, topPad)
                .padding(.bottom, 10)

                // Search bar
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    TextField("搜索笔记或文件夹", text: $switcherSearchText)
                        .font(.subheadline)
                        .textFieldStyle(.plain)
                    if !switcherSearchText.isEmpty {
                        Button { switcherSearchText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(uiColor: .tertiarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.secondary.opacity(0.16), lineWidth: 1)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)

                // When inside a folder, show a clean parent-back bar (if nested); otherwise show the 4 category tabs.
                if let selectedFolder = switcherSelectedFolder {
                    let parentPath: String? = {
                        let comps = selectedFolder.components(separatedBy: "/")
                        guard comps.count > 1 else { return nil }
                        return comps.dropLast().joined(separator: "/")
                    }()
                    HStack(spacing: 8) {
                        Button {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                if let parentPath {
                                    switcherSelectedFolder = parentPath
                                } else {
                                    switcherSelectedFolder = nil
                                    switcherTab = "__all__"
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.left")
                                    .font(.caption.weight(.semibold))
                                Text(parentPath?.components(separatedBy: "/").last ?? L10n("所有笔记"))
                                    .font(.subheadline.weight(.medium))
                            }
                            .foregroundStyle(Color.markAccent)
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)
                } else {
                    // Fixed 4 category tabs: 所有笔记 / 最近 / 收藏 / 未归档 (no folder pills)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 18) {
                            ForEach(tabItems, id: \.id) { tab in
                                let isActive = switcherSelectedFolder == nil && switcherTab == tab.id
                                Button {
                                    switcherSelectedFolder = nil
                                    switcherTab = tab.id
                                } label: {
                                    Text(LocalizedStringKey(tab.title))
                                        .font(.subheadline.weight(isActive ? .semibold : .medium))
                                        .foregroundStyle(isActive ? Color.primary : Color.secondary)
                                        .frame(minHeight: 36)
                                        .overlay(alignment: .bottom) {
                                            if isActive {
                                                Capsule()
                                                    .fill(Color.markAccent)
                                                    .frame(height: 2.5)
                                            }
                                        }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 14)
                    }
                    .padding(.bottom, 6)
                }

                Divider().opacity(0.5)

                // Scrollable content: direct child subfolder cards (Notability-style) + direct notes in the selected folder/tab
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        let q = switcherSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
                        let childFolders: [String] = (q.isEmpty && switcherSelectedFolder != nil)
                            ? switcherSubfolders(of: switcherSelectedFolder!)
                            : []
                        if !childFolders.isEmpty {
                            VStack(spacing: 8) {
                                ForEach(childFolders, id: \.self) { subPath in
                                    let subName = subPath.components(separatedBy: "/").last ?? subPath
                                    let subCount = store.count(in: subPath)
                                    let subTint = switcherFolderTint(subPath)
                                    Button {
                                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                            switcherSelectedFolder = subPath
                                        }
                                    } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: "folder.fill")
                                                .font(.system(size: 16, weight: .semibold))
                                                .foregroundStyle(subTint)
                                                .frame(width: 22)
                                            Text(subName)
                                                .font(.system(size: 16, weight: .semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Spacer()
                                            Text("\(subCount)")
                                                .font(.subheadline.weight(.medium).monospacedDigit())
                                                .foregroundStyle(.secondary)
                                            Image(systemName: "chevron.right")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.tertiary)
                                        }
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 12)
                                        .background(
                                            Color(uiColor: .systemBackground).opacity(colorScheme == .dark ? 0.52 : 0.88),
                                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        )
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08), lineWidth: 0.8)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 4)
                            .padding(.bottom, 4)
                        }

                        let items = switcherFilteredNotes
                        if items.isEmpty && childFolders.isEmpty {
                            Text("此分类下暂无笔记")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 32)
                        } else {
                            ForEach(items) { note in
                                switcherNoteRow(note, sidebarWidth: width, chrome: chrome)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 10)
                    .padding(.bottom, max(16, bottomInset + 10))
                }
                .scrollDisabled(switcherDraggedNote != nil)
            }

            // Dimmed scrim inside noteSwitcherSidebar when nested folder drawer is open
            Color.black
                .opacity(showingSwitcherFolderDrawer ? 0.24 : 0)
                .allowsHitTesting(showingSwitcherFolderDrawer)
                .onTapGesture {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                        showingSwitcherFolderDrawer = false
                    }
                }

            // Nested Folder Sidebar Drawer (mirrors Home Library sidebar from "笔记" downward, without "首页")
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Button {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                            showingSwitcherFolderDrawer = false
                        }
                    } label: {
                        Image(systemName: "sidebar.left")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color.markAccent)
                            .frame(width: 34, height: 34)
                            .background(Color(uiColor: .systemBackground).opacity(0.80), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("收起文件夹侧栏")

                    Text("Markable")
                        .font(.headline)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.leading, leadingPad)
                .padding(.trailing, 14)
                .padding(.top, topPad)
                .padding(.bottom, 12)

                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        // Starts directly from "笔记" (no "首页" row)
                        switcherSidebarFolderRow(
                            title: "笔记",
                            path: nil,
                            color: .secondary,
                            indent: 0,
                            count: store.items.count,
                            expandable: false
                        )

                        HStack {
                            Text("文件夹")
                                .font(.subheadline.bold())
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 14)
                        .padding(.bottom, 4)

                        ForEach(switcherFolderTree, id: \.self) { path in
                            let parts = path.split(separator: "/")
                            switcherSidebarFolderRow(
                                title: String(parts.last ?? ""),
                                path: path,
                                color: switcherFolderTint(path),
                                indent: CGFloat(min(5, parts.count - 1)) * 22,
                                count: store.count(in: path),
                                expandable: !switcherSubfolders(of: path).isEmpty
                            )
                            .transition(.asymmetric(
                                insertion: .opacity.combined(with: .offset(y: -12)).combined(with: .scale(scale: 0.96, anchor: .top)),
                                removal: .opacity.combined(with: .offset(y: -12)).combined(with: .scale(scale: 0.96, anchor: .top))
                            ))
                        }
                    }
                    .animation(.spring(response: 0.34, dampingFraction: 0.84), value: switcherExpandedFolders)
                    .padding(.horizontal, 10)
                    .padding(.bottom, max(24, bottomInset + 16))
                }
            }
            .frame(width: nestedDrawerWidth)
            .frame(maxHeight: .infinity)
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .overlay(alignment: .trailing) {
                Rectangle()
                    .fill(Color.primary.opacity(0.10))
                    .frame(width: 0.5)
            }
            .shadow(color: .black.opacity(showingSwitcherFolderDrawer ? 0.20 : 0), radius: 18, x: 4, y: 0)
            .offset(x: showingSwitcherFolderDrawer ? 0 : -nestedDrawerWidth)
            .allowsHitTesting(showingSwitcherFolderDrawer)
            .accessibilityHidden(!showingSwitcherFolderDrawer)
        }
        .clipped()
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: showingSwitcherFolderDrawer)
        .background {
            ZStack {
                Color(uiColor: .secondarySystemGroupedBackground)
                Circle()
                    .fill(Color.teal.opacity(0.09))
                    .frame(width: 260, height: 260)
                    .blur(radius: 64)
                    .offset(x: -90, y: 360)
            }
            .clipped()
        }
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(Color.primary.opacity(0.10))
                .frame(width: 0.5)
        }
    }

    private func switcherSidebarFolderRow(title: String, path: String?, color: Color,
                                          indent: CGFloat, count: Int,
                                          expandable: Bool) -> some View {
        let selected = (path == nil && switcherSelectedFolder == nil) || (path != nil && switcherSelectedFolder == path)
        let isColorful = switcherColorfulFolders && path != nil
        let isColorfulSelected = isColorful && selected
        return HStack(spacing: 10) {
            Image(systemName: path == nil ? "tray.full.fill" : "folder.fill")
                .font(.system(size: 14))
                .foregroundStyle(isColorfulSelected ? .white : color)
                .frame(width: 18)
            if path == nil {
                Text(LocalizedStringKey(title))
                    .font(.body.weight((selected || isColorful) ? .semibold : .regular))
                    .foregroundStyle(isColorfulSelected ? .white : .primary)
                    .lineLimit(1)
            } else {
                Text(verbatim: title)
                    .font(.body.weight((selected || isColorful) ? .semibold : .regular))
                    .foregroundStyle(isColorfulSelected ? .white : .primary)
                    .lineLimit(1)
            }
            Spacer()
            if count > 0 {
                Text("\(count)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(isColorfulSelected ? Color.white.opacity(0.88) : .secondary)
            }
            if expandable, let path {
                let isExpanded = switcherExpandedFolders.contains(path)
                Button {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                        if isExpanded {
                            switcherExpandedFolders.remove(path)
                        } else {
                            switcherExpandedFolders.insert(path)
                        }
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isColorfulSelected ? Color.white.opacity(0.88) : .secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(.spring(response: 0.30, dampingFraction: 0.82), value: isExpanded)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .frame(minHeight: 44)
        .background {
            if isColorfulSelected {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(color.opacity(colorScheme == .dark ? 0.85 : 0.92))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                    }
            } else if isColorful {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(color.opacity(colorScheme == .dark ? 0.24 : 0.16))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(color.opacity(colorScheme == .dark ? 0.38 : 0.28), lineWidth: 1)
                    }
            } else if selected {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(uiColor: .systemBackground).opacity(0.82))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    }
            }
        }
        .padding(.leading, indent)
        .padding(.vertical, isColorful ? 2 : 0)
        .contentShape(Rectangle())
        .onTapGesture {
            if let path {
                switcherSelectedFolder = path
            } else {
                switcherSelectedFolder = nil
                switcherTab = "__all__"
            }
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                showingSwitcherFolderDrawer = false
            }
        }
    }

    private func switcherFilterPill(title: LocalizedStringKey, icon: String, tint: Color, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption2)
                    .foregroundStyle(active ? .white : tint)
                Text(title)
                    .font(.caption.weight(active ? .semibold : .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(active ? Color.markAccent : Color(uiColor: .tertiarySystemBackground), in: Capsule())
            .foregroundStyle(active ? .white : .primary)
        }
        .buttonStyle(.plain)
    }

    private func switcherNoteRow(_ note: LibraryItem, sidebarWidth: CGFloat, chrome: GeometryProxy) -> some View {
        let isPrimary = note.id == primaryViewModel.item.id
        let isSecondary = secondarySession?.viewModel.item.id == note.id
        let folderLabel = switcherDisplayFolder(note.folder).components(separatedBy: "/").last ?? L10n("未归档")
        let folderTint = switcherFolderTint(note.folder)
        return SwitcherNoteRow(
            note: note,
            store: store,
            isPrimary: isPrimary,
            isSecondary: isSecondary,
            folderLabel: folderLabel,
            folderTint: folderTint,
            isBeingDragged: switcherDraggedNote?.id == note.id,
            onTap: {
                if noteSwitcherSplitMode {
                    openSplit(note, zone: (splitVertical || !canHorizontalSplit) ? .bottom : .right)
                } else {
                    if !isPrimary {
                        if isSplit { onCloseSplit() }
                        onSwitch(note)
                    }
                    closeNoteSwitcher()
                }
            },
            onDragStart: { startPoint in
                switcherDragPoint = startPoint
                switcherDraggedNote = note
            },
            onDragMove: { point in
                if switcherDraggedNote?.id == note.id {
                    switcherDragPoint = point
                }
            },
            onDragEnd: { endPoint in
                guard switcherDraggedNote?.id == note.id else { return }
                let dropZone = endPoint.flatMap { computeDropZone(for: $0, in: chrome.size, sidebarWidth: sidebarWidth) }
                switcherDraggedNote = nil
                if let dropZone {
                    openSplit(note, zone: dropZone)
                }
            },
            menuContent: {
                switcherRowMenuItems(note, isPrimary: isPrimary, isSecondary: isSecondary)
            }
        )
    }

    @ViewBuilder
    private func switcherRowMenuItems(_ note: LibraryItem, isPrimary: Bool, isSecondary: Bool) -> some View {
        if canHorizontalSplit {
            Button {
                openSplit(note, zone: .right)
            } label: {
                Label("在右侧双开", systemImage: "rectangle.righthalf.inset.filled")
            }
            Button {
                openSplit(note, zone: .left)
            } label: {
                Label("在左侧双开", systemImage: "rectangle.lefthalf.inset.filled")
            }
        }
        Button {
            openSplit(note, zone: .bottom)
        } label: {
            Label("在下方双开", systemImage: "rectangle.bottomhalf.inset.filled")
        }
        Button {
            openSplit(note, zone: .top)
        } label: {
            Label("在上方双开", systemImage: "rectangle.tophalf.inset.filled")
        }
        if !isPrimary {
            Divider()
            Button {
                if isSplit { onCloseSplit() }
                onSwitch(note)
                closeNoteSwitcher()
            } label: {
                Label("切换为当前笔记", systemImage: "arrow.right.doc.on.clipboard")
            }
        }
        if isSplit && (isPrimary || isSecondary) {
            Divider()
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    reversed.toggle()
                    ratio = 1 - ratio
                }
            } label: {
                Label("交换两侧笔记", systemImage: splitVertical ? "arrow.up.arrow.down" : "arrow.left.arrow.right")
            }
            if canHorizontalSplit {
                Button {
                    withAnimation(.easeInOut(duration: 0.20)) {
                        splitVertical.toggle()
                        ratio = 0.5
                    }
                } label: {
                    Label(LocalizedStringKey(splitVertical ? "切换为左右分屏" : "切换为上下分屏"),
                          systemImage: splitVertical ? "rectangle.split.2x1" : "rectangle.split.1x2")
                }
            }
            Button(role: .destructive) {
                if isPrimary { onClosePrimary() } else { onCloseSplit() }
                closeNoteSwitcher()
            } label: {
                Label("关闭此分屏", systemImage: "xmark.circle")
            }
        }
    }


    /// Computes popover `arrowEdge` that opens AWAY from the selected object's center unless squeezed.
    private func awayPopoverEdge(
        barMidY: CGFloat,
        targetMidY: CGFloat,
        containerHeight: CGFloat,
        barHeight: CGFloat = 44,
        neededPopHeight: CGFloat = 200
    ) -> Edge {
        let aboveSpace = max(0, barMidY - barHeight * 0.5 - windowStatusBarTopInset - 8)
        let belowSpace = max(0, containerHeight - (barMidY + barHeight * 0.5) - 16)
        if barMidY <= targetMidY {
            // Action bar is ABOVE the selected object -> open UPWARD (.bottom arrow) unless truly squeezed.
            if aboveSpace < neededPopHeight && belowSpace > aboveSpace + 40 {
                return .top
            }
            return .bottom
        } else {
            // Action bar is BELOW the selected object -> open DOWNWARD (.top arrow) unless truly squeezed.
            if belowSpace < neededPopHeight && aboveSpace > belowSpace + 40 {
                return .bottom
            }
            return .top
        }
    }

    // MARK: - Notability-Style Interactive Eyedropper Flow

    private func beginEyedropper(for target: EyedropperTarget, initialHex: String) {
        let hadSelBar = activeViewModel.isSelectionToolbarVisible
        let savedMarkup = activeViewModel.selectedPDFMarkup
        // Suspend all open popovers cleanly and hide chrome for an unobstructed "清屏" view.
        palettePopoverSlot = nil
        showingPalette = false
        showingLassoColorPopover = false
        showingLassoFillColorPopover = false
        showingPDFMarkupColors = false

        let initialCenter = EyedropperSnapshot.defaultGlobalCenter()
        withAnimation(.easeOut(duration: 0.16)) {
            eyedropperSession = EyedropperSession(
                target: target,
                initialHex: initialHex,
                sampledHex: initialHex,
                globalLocation: initialCenter,
                snapshot: nil,
                hadSelectionBar: hadSelBar,
                savedPDFMarkup: savedMarkup
            )
        }

        // Wait until popover dismiss + toolbar fade complete, then capture the clean canvas.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
            guard var current = eyedropperSession else { return }
            let snap = EyedropperSnapshot.captureKeyWindow()
            let center = snap.map { CGPoint(x: $0.bounds.midX, y: $0.bounds.midY) } ?? initialCenter
            current.snapshot = snap
            current.globalLocation = center
            if let snap {
                current.sampledHex = snap.hex(atGlobalPoint: center) ?? current.initialHex
            }
            withAnimation(.spring(response: 0.24, dampingFraction: 0.88)) {
                eyedropperSession = current
            }
        }
    }

    private func finishEyedropper(apply: Bool) {
        guard let session = eyedropperSession else { return }
        if apply {
            applyEyedropperColor(session.sampledHex, target: session.target)
        }
        withAnimation(.easeOut(duration: 0.18)) {
            eyedropperSession = nil
        }

        if session.hadSelectionBar && activeViewModel.selection != nil {
            activeViewModel.isSelectionToolbarVisible = true
        }
        if let savedMarkup = session.savedPDFMarkup, activeViewModel.selectedPDFMarkup == nil {
            activeViewModel.selectedPDFMarkup = savedMarkup
        }

        // Restore the exact original open popover(s) smoothly once toolbar/action anchors reappear.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            switch session.target {
            case let .toolColor(editingSlot, wasShowingPalette):
                if let editingSlot {
                    palettePopoverSlot = editingSlot
                } else if wasShowingPalette {
                    showingPalette = true
                } else {
                    palettePopoverSlot = -1
                }
            case .lassoStrokeColor:
                if activeViewModel.selection != nil {
                    activeViewModel.isSelectionToolbarVisible = true
                    showingLassoColorPopover = true
                }
            case .lassoFillColor:
                if activeViewModel.selection != nil {
                    activeViewModel.isSelectionToolbarVisible = true
                    showingLassoFillColorPopover = true
                }
            case .pdfMarkupColor:
                if activeViewModel.selectedPDFMarkup != nil {
                    showingPDFMarkupColors = true
                }
            }
        }
    }

    private func applyEyedropperColor(_ hex: String, target: EyedropperTarget) {
        let normalized = hex.uppercased()
        switch target {
        case let .toolColor(editingSlot, _):
            let currentTool = activeViewModel.settings.selectedTool
            if let slot = editingSlot {
                activeViewModel.settings.replaceSwatch(at: slot, with: normalized, for: currentTool)
            } else {
                activeViewModel.settings.addSwatch(normalized, for: currentTool)
            }
            var recent = activeViewModel.settings.recentColors
            recent.removeAll { $0.uppercased() == normalized }
            recent.insert(normalized, at: 0)
            activeViewModel.settings.recentColors = Array(recent.prefix(12))
        case .lassoStrokeColor:
            activeViewModel.recolorSelection(hex: normalized)
        case .lassoFillColor:
            activeViewModel.setSelectionFillColor(hex: normalized)
        case .pdfMarkupColor:
            activeViewModel.recolorSelectedPDFMarkup(colorHex: normalized)
        }
    }

}

/// Coordinates high-FPS (120Hz) split-view divider dragging across SwiftUI, PDFKit, and Metal views
/// so heavy re-tiling, ink bitmap rebuilds, and main-thread GPU sync stalls pause while dragging
/// and refit crisply once when the finger lifts.
final class SplitResizeCoordinator {
    static let shared = SplitResizeCoordinator()
    static let didBeginNotification = Notification.Name("InkPageSplitDividerResizeDidBegin")
    static let didEndNotification = Notification.Name("InkPageSplitDividerResizeDidEnd")

    private(set) var isResizing = false
    private var deferredEndWork: DispatchWorkItem?

    func beginResize() {
        deferredEndWork?.cancel()
        deferredEndWork = nil
        guard !isResizing else { return }
        isResizing = true
        NotificationCenter.default.post(name: Self.didBeginNotification, object: nil)
    }

    func endResize(afterDelay delay: TimeInterval = 0) {
        deferredEndWork?.cancel()
        deferredEndWork = nil
        guard isResizing else { return }
        if delay <= 0 {
            isResizing = false
            NotificationCenter.default.post(name: Self.didEndNotification, object: nil)
        } else {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isResizing else { return }
                self.isResizing = false
                NotificationCenter.default.post(name: Self.didEndNotification, object: nil)
            }
            deferredEndWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }
}

/// Dedicated child container isolating live divider drag state (`liveRatio`) from `EditorView`
/// and `EditorWorkspaceView` so dragging runs at 120fps without triggering top-level SwiftUI
/// re-evaluations, `updateUIView`, or per-frame `UserDefaults` writes.
private struct SplitCanvasContainer<PrimaryPane: View, SecondaryPane: View>: View {
    let secondarySessionID: UUID
    @Binding var ratio: CGFloat
    @Binding var reversed: Bool
    @Binding var splitVertical: Bool
    let minHorizontalSplitTotal: CGFloat
    let minHorizontalSplitPane: CGFloat
    let minVerticalSplitPane: CGFloat
    let splitCloseEdgeThreshold: CGFloat
    let onClosePrimary: () -> Void
    let onCloseSplit: () -> Void
    let primaryPane: PrimaryPane
    let secondaryPane: SecondaryPane

    @State private var liveRatio: CGFloat? = nil
    @State private var dragOrigin: CGFloat? = nil
    @State private var isDraggingDivider = false
    @State private var isClosingSplitViaDrag = false
    @State private var didDragSwapButton = false
    @GestureState private var dividerGestureActive = false

    private func finishDividerDrag(
        initial: CGFloat,
        delta: CGFloat,
        predictedDelta: CGFloat,
        length: CGFloat,
        minPane: CGFloat,
        closeEdge: CGFloat
    ) {
        let proposedPx = max(0, min(length, (initial + delta / length) * length))
        let predictedPx = (initial + predictedDelta / length) * length
        dragOrigin = nil
        isDraggingDivider = false

        let closeFirst = proposedPx < closeEdge || (proposedPx < minPane && predictedPx < closeEdge * 0.4)
        let closeSecond = (length - proposedPx) < closeEdge || ((length - proposedPx) < minPane && (length - predictedPx) < closeEdge * 0.4)

        if closeFirst || closeSecond {
            isClosingSplitViaDrag = true
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.90)) {
                liveRatio = closeFirst ? 0 : 1
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) {
                let closingLeading = closeFirst
                isClosingSplitViaDrag = false
                liveRatio = nil
                if closingLeading == reversed {
                    onCloseSplit()
                } else {
                    onClosePrimary()
                }
                ratio = 0.5
                SplitResizeCoordinator.shared.endResize()
            }
        } else if proposedPx < minPane {
            let target = minPane / length
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.spring(response: 0.36, dampingFraction: 0.78)) {
                liveRatio = target
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) {
                guard !isDraggingDivider && !isClosingSplitViaDrag else { return }
                ratio = target
                liveRatio = nil
                SplitResizeCoordinator.shared.endResize()
            }
        } else if (length - proposedPx) < minPane {
            let target = (length - minPane) / length
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.spring(response: 0.36, dampingFraction: 0.78)) {
                liveRatio = target
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) {
                guard !isDraggingDivider && !isClosingSplitViaDrag else { return }
                ratio = target
                liveRatio = nil
                SplitResizeCoordinator.shared.endResize()
            }
        } else {
            let finalRatio = max(0, min(1, proposedPx / length))
            ratio = finalRatio
            liveRatio = nil
            SplitResizeCoordinator.shared.endResize()
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width, h = proxy.size.height
            let allowHoriz = w >= minHorizontalSplitTotal
            let vertical = splitVertical || !allowHoriz
            let length = max(1, vertical ? h : w)
            let minPane = min(length * 0.42, vertical ? minVerticalSplitPane : minHorizontalSplitPane)
            let closeEdge = min(minPane * 0.65, splitCloseEdgeThreshold)
            let activeRatio = max(0, min(1, liveRatio ?? ratio))
            let cut = length * activeRatio
            let firstSize = cut
            let secondSize = length - cut
            let shrinkingFirst = firstSize < minPane
            let shrinkingSecond = secondSize < minPane
            let closeReady = (shrinkingFirst && firstSize < closeEdge) || (shrinkingSecond && secondSize < closeEdge)

            let dividerDrag = DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .updating($dividerGestureActive) { _, state, _ in
                    state = true
                }
                .onChanged { value in
                    guard !isClosingSplitViaDrag else { return }
                    let initial = dragOrigin ?? (liveRatio ?? ratio)
                    if dragOrigin == nil {
                        dragOrigin = initial
                        isDraggingDivider = true
                        SplitResizeCoordinator.shared.beginResize()
                    }
                    let delta = vertical ? value.translation.height : value.translation.width
                    liveRatio = max(0, min(1, initial + delta / length))
                }
                .onEnded { value in
                    guard !isClosingSplitViaDrag else { return }
                    let initial = dragOrigin ?? (liveRatio ?? ratio)
                    let delta = vertical ? value.translation.height : value.translation.width
                    let predictedDelta = vertical ? value.predictedEndTranslation.height : value.predictedEndTranslation.width
                    finishDividerDrag(
                        initial: initial,
                        delta: delta,
                        predictedDelta: predictedDelta,
                        length: length,
                        minPane: minPane,
                        closeEdge: closeEdge
                    )
                }

            ZStack(alignment: .topLeading) {
                ForEach([false, true], id: \.self) { second in
                    let leading = second == reversed
                    let size = max(0, leading ? cut : length - cut)
                    let t: CGFloat = size >= minPane ? 1.0 : max(0, min(1, size / max(1, minPane)))
                    let paneOpacity: Double = size >= minPane ? 1.0 : (0.08 + 0.92 * pow(Double(t), 1.35))
                    let paneScale: CGFloat = size >= minPane ? 1.0 : (0.955 + 0.045 * t)

                    Group {
                        if second {
                            secondaryPane
                        } else {
                            primaryPane
                        }
                    }
                    .frame(width: vertical ? w : size, height: vertical ? size : h)
                    .clipped()
                    .opacity(paneOpacity)
                    .scaleEffect(paneScale)
                    .offset(x: vertical || leading ? 0 : cut, y: vertical && !leading ? cut : 0)
                }

                // Divider line + Notability-style accent pill handle
                ZStack {
                    Rectangle()
                        .fill(closeReady ? Color.red.opacity(0.45) : Color.secondary.opacity(0.36))
                        .frame(width: vertical ? w : 2, height: vertical ? 2 : h)
                    Capsule()
                        .fill(closeReady ? Color.red : Color.markAccent)
                        .frame(width: vertical ? 54 : 5, height: vertical ? 5 : 54)
                        .opacity(isDraggingDivider ? 1.0 : 0.0)
                }
                .frame(width: vertical ? w : 28, height: vertical ? 28 : h)
                .contentShape(Rectangle())
                .gesture(dividerDrag)
                .position(x: vertical ? w / 2 : cut, y: vertical ? cut : h / 2)

                // Center Swap button: dragging adjusts divider ratio without ever triggering swap; only a clean tap (<6pt) swaps panes.
                Image(systemName: vertical ? "arrow.up.arrow.down" : "arrow.left.arrow.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(closeReady ? Color.white : Color.primary)
                    .frame(width: 38, height: 38)
                    .background(closeReady ? AnyShapeStyle(Color.red) : AnyShapeStyle(.regularMaterial), in: Circle())
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
                    .shadow(color: .black.opacity(0.14), radius: 5, y: 2)
                    .contentShape(Circle())
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .global)
                            .updating($dividerGestureActive) { _, state, _ in
                                state = true
                            }
                            .onChanged { value in
                                guard !isClosingSplitViaDrag else { return }
                                if !didDragSwapButton && hypot(value.translation.width, value.translation.height) >= 6 {
                                    didDragSwapButton = true
                                }
                                guard didDragSwapButton else { return }
                                let initial = dragOrigin ?? (liveRatio ?? ratio)
                                if dragOrigin == nil {
                                    dragOrigin = initial
                                    isDraggingDivider = true
                                    SplitResizeCoordinator.shared.beginResize()
                                }
                                let delta = vertical ? value.translation.height : value.translation.width
                                liveRatio = max(0, min(1, initial + delta / length))
                            }
                            .onEnded { value in
                                guard !isClosingSplitViaDrag else {
                                    didDragSwapButton = false
                                    return
                                }
                                if didDragSwapButton {
                                    didDragSwapButton = false
                                    let initial = dragOrigin ?? (liveRatio ?? ratio)
                                    let delta = vertical ? value.translation.height : value.translation.width
                                    let predictedDelta = vertical ? value.predictedEndTranslation.height : value.predictedEndTranslation.width
                                    finishDividerDrag(
                                        initial: initial,
                                        delta: delta,
                                        predictedDelta: predictedDelta,
                                        length: length,
                                        minPane: minPane,
                                        closeEdge: closeEdge
                                    )
                                } else {
                                    dragOrigin = nil
                                    isDraggingDivider = false
                                    liveRatio = nil
                                    SplitResizeCoordinator.shared.endResize()
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        reversed.toggle()
                                        ratio = 1 - ratio
                                    }
                                }
                            }
                    )
                    .accessibilityLabel("交换两侧笔记（仅单击生效，拖拽调节分屏比例）")
                    .position(x: vertical ? w / 2 : cut, y: vertical ? cut : h / 2)
            }
            .onChange(of: allowHoriz) { canH in
                if !canH && !splitVertical {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                        splitVertical = true
                        ratio = 0.5
                        liveRatio = nil
                    }
                }
            }
            .onChange(of: secondarySessionID) { _ in
                dragOrigin = nil
                isDraggingDivider = false
                isClosingSplitViaDrag = false
                didDragSwapButton = false
                liveRatio = nil
                SplitResizeCoordinator.shared.endResize()
            }
            .onChange(of: dividerGestureActive) { active in
                if !active {
                    DispatchQueue.main.async {
                        if isDraggingDivider && !isClosingSplitViaDrag {
                            let committed = liveRatio ?? ratio
                            dragOrigin = nil
                            isDraggingDivider = false
                            didDragSwapButton = false
                            ratio = max(0, min(1, committed))
                            liveRatio = nil
                            SplitResizeCoordinator.shared.endResize()
                        }
                    }
                }
            }
            .onDisappear {
                SplitResizeCoordinator.shared.endResize()
            }
        }
    }
}

private struct SwitcherNoteRow<MenuContent: View>: View {
    let note: LibraryItem
    let store: DocumentStore
    let isPrimary: Bool
    let isSecondary: Bool
    let folderLabel: String
    let folderTint: Color
    let isBeingDragged: Bool
    let onTap: () -> Void
    let onDragStart: (CGPoint) -> Void
    let onDragMove: (CGPoint) -> Void
    let onDragEnd: (CGPoint?) -> Void
    @ViewBuilder let menuContent: () -> MenuContent

    @State private var rowCenter: CGPoint = .zero
    @State private var longPressClaimed = false
    @State private var swipeClaimed = false
    @GestureState private var longPressEngaged = false

    private var isCurrent: Bool { isPrimary || isSecondary }

    var body: some View {
        let longPressDrag = LongPressGesture(minimumDuration: 0.22)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named("editorSwitcher")))
            .updating($longPressEngaged) { value, state, _ in
                if case .second(true, _) = value {
                    state = true
                }
            }
            .onChanged { value in
                switch value {
                case .first:
                    break
                case .second(true, nil):
                    if !longPressClaimed && !swipeClaimed {
                        longPressClaimed = true
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        onDragStart(rowCenter)
                    }
                case .second(true, let drag?):
                    if !longPressClaimed && !swipeClaimed {
                        longPressClaimed = true
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        onDragStart(drag.location)
                    }
                    if longPressClaimed {
                        onDragMove(drag.location)
                    }
                case .second(false, _):
                    break
                }
            }
            .onEnded { value in
                guard longPressClaimed else { return }
                longPressClaimed = false
                if case .second(true, let drag?) = value {
                    onDragEnd(drag.location)
                } else {
                    onDragEnd(nil)
                }
            }

        let quickSwipeDrag = DragGesture(minimumDistance: 14, coordinateSpace: .named("editorSwitcher"))
            .onChanged { value in
                guard !longPressClaimed else { return }
                if !swipeClaimed {
                    guard value.translation.width > 16,
                          abs(value.translation.width) > abs(value.translation.height) * 1.35 else { return }
                    swipeClaimed = true
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onDragStart(value.location)
                }
                if swipeClaimed {
                    onDragMove(value.location)
                }
            }
            .onEnded { value in
                guard swipeClaimed else { return }
                swipeClaimed = false
                onDragEnd(value.location)
            }

        return HStack(spacing: 12) {
            SwitcherNoteThumb(item: note, store: store)
                .frame(width: 76, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .shadow(color: .black.opacity(0.09), radius: 5, y: 2)
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(isCurrent ? Color.markAccent : Color.primary.opacity(0.08),
                                      lineWidth: isCurrent ? 1.5 : 0.6)
                )

            VStack(alignment: .leading, spacing: 5) {
                Text(note.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    if isPrimary {
                        Text("主屏")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.markAccent.opacity(0.16), in: Capsule())
                            .foregroundStyle(Color.markAccent)
                    } else if isSecondary {
                        Text("副屏")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.blue.opacity(0.16), in: Capsule())
                            .foregroundStyle(.blue)
                    } else {
                        Text(folderLabel)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(folderTint.opacity(0.12), in: Capsule())
                            .foregroundStyle(folderTint)
                            .lineLimit(1)
                    }
                    Text(note.modifiedAt.formatted(.dateTime.month().day().locale(AppLanguageManager.shared.resolvedLocale)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)

            Menu {
                menuContent()
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("更多分屏选项")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isCurrent ? Color(uiColor: .systemBackground).opacity(0.92) : Color(uiColor: .systemBackground).opacity(0.55))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isCurrent ? Color.markAccent.opacity(0.45) : Color.primary.opacity(0.06), lineWidth: 1)
        )
        .background(
            GeometryReader { geo in
                let frame = geo.frame(in: .named("editorSwitcher"))
                Color.clear
                    .onAppear {
                        rowCenter = CGPoint(x: frame.midX, y: frame.midY)
                    }
                    .onChange(of: frame) { newFrame in
                        rowCenter = CGPoint(x: newFrame.midX, y: newFrame.midY)
                    }
            }
        )
        .opacity(isBeingDragged ? 0.35 : 1.0)
        .scaleEffect(isBeingDragged ? 0.98 : 1.0)
        .animation(.easeOut(duration: 0.14), value: isBeingDragged)
        .contentShape(Rectangle())
        .onTapGesture {
            onTap()
        }
        .simultaneousGesture(longPressDrag)
        .simultaneousGesture(quickSwipeDrag)
        .onChange(of: longPressEngaged) { engaged in
            if !engaged {
                DispatchQueue.main.async {
                    if longPressClaimed {
                        longPressClaimed = false
                        onDragEnd(nil)
                    }
                }
            }
        }
    }
}

private struct SwitcherNoteThumb: View {
    let item: LibraryItem
    let store: DocumentStore
    @State private var image: UIImage?
    private static let queue = DispatchQueue(label: "InkPage.switcherThumbs", qos: .userInitiated)

    var body: some View {
        let key = "sw-\(item.id)-\(item.modifiedAt.timeIntervalSince1970)"
        let displayed = image ?? store.cachedThumbnailIfAvailable(for: item)
        Color(uiColor: .tertiarySystemGroupedBackground)
            .overlay {
                if let displayed {
                    PaperPreview(source: displayed)
                        .scaledToFill()
                } else {
                    Image(systemName: item.isWhiteboard ? "rectangle.dashed" : (item.isNotebook ? "note.text" : "doc.richtext"))
                        .font(.callout)
                        .foregroundStyle(Color.markAccent.opacity(0.75))
                }
            }
            .clipped()
            .task(id: key) {
                if let cached = store.cachedThumbnailIfAvailable(for: item) {
                    if image !== cached { image = cached }
                    return
                }
                let capturedStore = store
                let capturedItem = item
                let rendered: UIImage? = await withCheckedContinuation { cont in
                    Self.queue.async {
                        cont.resume(returning: autoreleasepool { capturedStore.thumbnail(for: capturedItem) })
                    }
                }
                if let rendered, !Task.isCancelled {
                    image = rendered
                }
            }
    }
}

// MARK: - Notability-Style Wave Icon & Brush Settings Popover

struct NotabilityWaveShapeView: View {
    let style: StrokeLineStyle
    var color: Color = .primary

    var body: some View {
        Canvas { context, size in
            let midY = size.height / 2
            let leftX: CGFloat = 5
            let rightX: CGFloat = size.width - 5
            let span = max(10, rightX - leftX)

            if style == .variable {
                // Thick-to-thin calligraphic ribbon sine wave matching Notability's fountain pen icon
                var upper: [CGPoint] = []
                var lower: [CGPoint] = []
                let steps = 32
                for i in 0...steps {
                    let t = CGFloat(i) / CGFloat(steps)
                    let x = leftX + span * t
                    let angle = t * 2 * .pi
                    let y = midY - sin(angle) * (size.height * 0.24)
                    let dy = -cos(angle) * (size.height * 0.24) * (2 * .pi / span)
                    let nx = -dy
                    let ny: CGFloat = 1
                    let nLen = max(0.001, hypot(nx, ny))
                    // Swell thick on the downward middle stroke, taper at ends
                    let taper = sin(t * .pi)
                    let halfThickness = 0.7 + 2.3 * taper * (0.45 + 0.55 * max(0, -cos(angle)))
                    upper.append(CGPoint(x: x + (nx / nLen) * halfThickness,
                                         y: y + (ny / nLen) * halfThickness))
                    lower.append(CGPoint(x: x - (nx / nLen) * halfThickness,
                                         y: y - (ny / nLen) * halfThickness))
                }
                var ribbon = Path()
                if let first = upper.first {
                    ribbon.move(to: first)
                    for pt in upper.dropFirst() { ribbon.addLine(to: pt) }
                    for pt in lower.reversed() { ribbon.addLine(to: pt) }
                    ribbon.closeSubpath()
                }
                context.fill(ribbon, with: .color(color))
            } else {
                var wave = Path()
                let steps = 32
                for i in 0...steps {
                    let t = CGFloat(i) / CGFloat(steps)
                    let x = leftX + span * t
                    let y = midY - sin(t * 2 * .pi) * (size.height * 0.23)
                    if i == 0 { wave.move(to: CGPoint(x: x, y: y)) }
                    else { wave.addLine(to: CGPoint(x: x, y: y)) }
                }
                let strokeStyle: StrokeStyle
                switch style {
                case .uniform, .variable:
                    strokeStyle = StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round)
                case .dashed:
                    strokeStyle = StrokeStyle(lineWidth: 1.9, lineCap: .round, dash: [4.5, 3.5])
                case .dotted:
                    strokeStyle = StrokeStyle(lineWidth: 2.1, lineCap: .round, dash: [0.1, 4.0])
                }
                context.stroke(wave, with: .color(color), style: strokeStyle)
            }
        }
    }
}

/// Notability-inspired brush settings popover:
/// Top card section "样式" (4 visual wave style pills) + Bottom section "笔画稳定" (slider + level + wave badge),

struct NotabilityBrushPopover: View {
    @ObservedObject var viewModel: EditorViewModel
    @Environment(\.colorScheme) private var colorScheme


    private let tealAccent = Color.markAccent
    private var tool: ToolKind { viewModel.settings.selectedTool }
    private var currentStyle: StrokeLineStyle { viewModel.settings.lineStyle(for: tool) }

    private var stabilizationLabel: String {
        let s = viewModel.settings.stabilization(for: tool)
        if s < 0.05 { return "关" }
        if s < 0.35 { return "低" }
        if s < 0.68 { return "中" }
        return "高"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 1) 样式 (Stroke Style — 4 Notability wave cards) + One-tap Reset Default
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("样式")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Button {
                        viewModel.settings.resetDefaults(for: tool)
                    } label: {
                        Label("恢复默认", systemImage: "arrow.counterclockwise")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(tealAccent)
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 10) {
                    ForEach(ToolSettings.availableStyles(for: tool)) { style in
                        let selected = currentStyle == style
                        Button {
                            viewModel.settings.setLineStyle(style, for: tool)
                        } label: {
                            NotabilityWaveShapeView(
                                style: style,
                                color: selected ? Color.markAccent : .primary.opacity(0.82)
                            )
                            .frame(maxWidth: .infinity)
                            .frame(height: 36)
                            .background(
                                Capsule()
                                    .fill(selected
                                          ? tealAccent.opacity(0.13)
                                          : Color.secondary.opacity(0.11))
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(selected ? tealAccent.opacity(0.75) : Color.clear,
                                                  lineWidth: 1.5)
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(LocalizedStringKey(style.title)))
                    }
                }
            }

            Divider()

            // 2) FlowBezier dedicated brush parameter cards for Aero Pen & InkFeather,
            // or standard 笔画稳定 slider for other tools.
            if tool == .aeroPen {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        HStack(spacing: 6) {
                            MarkTool(tool: .aeroPen, hex: viewModel.settings.colorHex(for: .aeroPen),
                                     lineStyle: viewModel.settings.lineStyle(for: .aeroPen))
                                .frame(width: 18, height: 18)
                            Text("钢笔手感")
                                .font(.subheadline.weight(.semibold))
                        }
                        Spacer()
                        Text(String(format: "%.2f mm", viewModel.settings.width(for: .aeroPen) / 2.83465))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    compactSlider(title: "笔画稳定", value: Binding(
                        get: { viewModel.settings.aeroStability },
                        set: { viewModel.settings.aeroStability = $0 }
                    ))
                    compactSlider(title: "压力灵敏度", value: Binding(
                        get: { viewModel.settings.aeroFlex },
                        set: { viewModel.settings.aeroFlex = $0 }
                    ))
                    compactSlider(title: "笔尖锐度", value: Binding(
                        get: { viewModel.settings.aeroTaper },
                        set: { viewModel.settings.aeroTaper = $0 }
                    ))
                    compactSlider(title: "笔尖平坦度", value: Binding(
                        get: { viewModel.settings.aeroChisel },
                        set: { viewModel.settings.aeroChisel = $0 }
                    ), range: 0...0.70)
                    compactSlider(title: "自适应平滑", value: Binding(
                        get: { viewModel.settings.aeroAutoSmooth },
                        set: { viewModel.settings.aeroAutoSmooth = $0 }
                    ))
                }
            } else if tool == .calligraphyBrush {
                calligraphySettingsCard
            } else if tool == .pencil {
                pencilSettingsCard
            } else {
                // 2) 笔画稳定 (Stabilization slider + level text + wave circle badge)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("笔画稳定")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(LocalizedStringKey(stabilizationLabel))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 12) {
                        Slider(
                            value: Binding(
                                get: { viewModel.settings.stabilization(for: tool) },
                                set: { viewModel.settings.setStabilization($0, for: tool) }
                            ),
                            in: 0...1
                        )
                        .tint(tealAccent)

                        ZStack {
                            Circle()
                                .fill(Color.secondary.opacity(0.12))
                                .frame(width: 32, height: 32)
                            Image(systemName: "scribble.variable")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            // 3) Highlighter stacking & blend mode controls
            if tool == .highlighter {
                Divider()
                Toggle(isOn: Binding(
                    get: { viewModel.settings.highlighterStacking },
                    set: { viewModel.settings.highlighterStacking = $0 }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("荧光笔叠加")
                            .font(.subheadline.weight(.semibold))
                        Text("开启后重复涂抹会自然叠加加深")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(tealAccent)

                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("荧光笔混合模式")
                                .font(.subheadline.weight(.semibold))
                            Text("自动：浅色正片叠底、深色滤色")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    Picker("荧光笔混合模式", selection: Binding(
                        get: { viewModel.settings.highlighterBlendMode },
                        set: { viewModel.settings.highlighterBlendMode = $0 }
                    )) {
                        ForEach(HighlighterBlendMode.allCases) { mode in
                            Text(LocalizedStringKey(mode.title)).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                }
            }

            // 4) Expandable advanced fountain-pen parameters
            if tool == .fountainPen {
                Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        compactSlider(title: "压力灵敏度", value: Binding(
                            get: { viewModel.settings.pressureSensitivity },
                            set: { viewModel.settings.pressureSensitivity = $0 }
                        ))
                        compactSlider(title: "笔尖锐度", value: Binding(
                            get: { viewModel.settings.tipSharpness },
                            set: { viewModel.settings.tipSharpness = $0 }
                        ))
                        Toggle("跟随 Apple Pencil 角度", isOn: Binding(
                            get: { viewModel.settings.followsPencil },
                            set: { viewModel.settings.followsPencil = $0 }
                        ))
                        Toggle("书写速度变细", isOn: Binding(
                            get: { viewModel.settings.velocityThinning },
                            set: { viewModel.settings.velocityThinning = $0 }
                        ))
                        .font(.caption)
                    }
                    .padding(.top, 8)
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    private var calligraphySettingsCard: some View {
        let inkHex = viewModel.settings.colorHex(for: .calligraphyBrush)
        let inkColor = Color.markSample(inkHex)
        let baseW = viewModel.settings.width(for: .calligraphyBrush)
        let flex = viewModel.settings.calligraphyFlex
        let taper = viewModel.settings.calligraphyTaper
        let chisel = viewModel.settings.calligraphyChisel
        let entry = viewModel.settings.calligraphyEntry
        let stability = viewModel.settings.calligraphyStability
        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                HStack(spacing: 6) {
                    MarkTool(tool: .calligraphyBrush, hex: inkHex,
                             lineStyle: viewModel.settings.lineStyle(for: .calligraphyBrush))
                        .frame(width: 18, height: 18)
                    Text("书法笔手感")
                        .font(.subheadline.weight(.semibold))
                }
                Spacer()
                Text(String(format: "%.2f mm", baseW / 2.83465))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            // Live 4-stroke calligraphy preview (横 · 竖 · 撇 · 捺) using exact wolf-hair brush math,
            // with high-contrast paper backing in light & dark mode and zero hover mutation.
            let cardBgAndGrid: (bg: Color, grid: Color, border: Color) = {
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
                let uiInk = UIColor(hex: inkHex)
                if !uiInk.getRed(&r, green: &g, blue: &b, alpha: &a) {
                    var w: CGFloat = 0
                    if uiInk.getWhite(&w, alpha: &a) { r = w; g = w; b = w }
                }
                let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
                if colorScheme == .dark {
                    return (Color(white: 0.14).opacity(0.92), Color.white.opacity(0.16), Color.white.opacity(0.14))
                } else if lum > 0.76 {
                    // Use a crisp charcoal surface when near-white/bright-yellow ink is selected in light mode.
                    return (Color(red: 0.14, green: 0.16, blue: 0.20), Color.white.opacity(0.16), Color.black.opacity(0.14))
                } else {
                    return (Color.white.opacity(0.96), Color.black.opacity(0.12), Color.black.opacity(0.10))
                }
            }()
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(cardBgAndGrid.bg)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(cardBgAndGrid.border, lineWidth: 0.75)
                    )
                Canvas { ctx, size in
                    struct CalBasicStroke {
                        let pts: [(Double, Double, Double)] // normalized (x, y, pressure) inside its cell
                        let hasDunEntry: Bool
                        let hasSharpExit: Bool
                    }
                    let strokes: [CalBasicStroke] = [
                        // 1) 横 — oblique 切锋顿笔 entry, lean slightly rising waist, crisp return press
                        CalBasicStroke(
                            pts: [(0.10, 0.56, 0.72), (0.36, 0.52, 0.36), (0.68, 0.46, 0.42), (0.90, 0.44, 0.74)],
                            hasDunEntry: true,
                            hasSharpExit: false
                        ),
                        // 2) 竖 — crisp 45° 切锋顿笔 head, strong vertical bone, sharp 悬针出锋 needle tip
                        CalBasicStroke(
                            pts: [(0.48, 0.10, 0.78), (0.50, 0.34, 0.46), (0.50, 0.66, 0.44), (0.49, 0.92, 0.06)],
                            hasDunEntry: true,
                            hasSharpExit: true
                        ),
                        // 3) 撇 — oblique entry, graceful leftward curve, razor-sharp 出锋 tail
                        CalBasicStroke(
                            pts: [(0.74, 0.12, 0.68), (0.62, 0.38, 0.44), (0.42, 0.68, 0.28), (0.14, 0.91, 0.05)],
                            hasDunEntry: true,
                            hasSharpExit: true
                        ),
                        // 4) 捺 — light 露锋 entry, progressive heavy 按笔 捺脚 swell, sharp rightward 出锋
                        CalBasicStroke(
                            pts: [(0.16, 0.14, 0.18), (0.36, 0.42, 0.44), (0.58, 0.72, 0.86), (0.76, 0.82, 0.68), (0.93, 0.81, 0.06)],
                            hasDunEntry: false,
                            hasSharpExit: true
                        ),
                    ]

                    let padX: CGFloat = 14
                    let padY: CGFloat = 10
                    let gap: CGFloat = 8
                    let cellW = (size.width - padX * 2 - gap * 3) / 4.0
                    let cellH = size.height - padY * 2
                    let previewBase = min(7.6, max(3.6, baseW * 1.25))
                    let nibAngle = 45.0 * Double.pi / 180.0
                    let smoothPressureBlend = BrushMath.clamp(stability * 0.22, 0, 0.22)

                    let gridColor = cardBgAndGrid.grid
                    for idx in 0..<4 {
                        let cellX = padX + CGFloat(idx) * (cellW + gap)
                        let rect = CGRect(x: cellX, y: padY, width: cellW, height: cellH)
                        ctx.stroke(Path(roundedRect: rect, cornerRadius: 5), with: .color(gridColor), lineWidth: 0.6)

                        let gs = strokes[idx]
                        var sampled: [(CGPoint, Double)] = []
                        let segs = gs.pts.count - 1
                        let sub = 12
                        for seg in 0..<segs {
                            let p0 = gs.pts[max(0, seg - 1)]
                            let p1 = gs.pts[seg]
                            let p2 = gs.pts[seg + 1]
                            let p3 = gs.pts[min(segs, seg + 2)]
                            for k in 0..<(seg == segs - 1 ? sub + 1 : sub) {
                                let t = Double(k) / Double(sub)
                                let t2 = t * t, t3 = t2 * t
                                let x = 0.5 * ((2 * p1.0) + (-p0.0 + p2.0) * t + (2 * p0.0 - 5 * p1.0 + 4 * p2.0 - p3.0) * t2 + (-p0.0 + 3 * p1.0 - 3 * p2.0 + p3.0) * t3)
                                let y = 0.5 * ((2 * p1.1) + (-p0.1 + p2.1) * t + (2 * p0.1 - 5 * p1.1 + 4 * p2.1 - p3.1) * t2 + (-p0.1 + 3 * p1.1 - 3 * p2.1 + p3.1) * t3)
                                let rawPr = p1.2 + (p2.2 - p1.2) * t
                                let pr = BrushMath.lerp(rawPr, 0.45, smoothPressureBlend)
                                sampled.append((CGPoint(x: cellX + CGFloat(x) * cellW, y: padY + CGFloat(y) * cellH), pr))
                            }
                        }
                        let count = sampled.count
                        guard count >= 2 else { continue }
                        var spineNodes: [BakedInkNode] = []
                        spineNodes.reserveCapacity(count)
                        for i in 0..<count {
                            let tAll = Double(i) / Double(count - 1)
                            let rawP = sampled[i].1
                            let effP = (tAll < 0.22 && gs.hasDunEntry)
                                ? BrushMath.lerp(rawP, max(rawP, 0.36), (1.0 - BrushMath.smoothstep(0.0, 0.78, tAll / 0.22)) * (0.35 + 0.65 * entry))
                                : rawP
                            let u = BrushMath.clamp((effP - 0.025) / 0.84, 0, 1)
                            let shaped = 0.36 * pow(u, 0.78) + 0.64 * pow(u, 1.48)
                            let gain = BrushMath.lerp(BrushMath.lerp(0.72, 0.22, flex), BrushMath.lerp(1.16, 1.88, flex), shaped)
                            let segPrev = sampled[max(0, i - 1)].0
                            let segNext = sampled[min(count - 1, i + 1)].0
                            let segDir = atan2(Double(segNext.y - segPrev.y), Double(segNext.x - segPrev.x))
                            let clampedChisel = min(chisel, 0.60)
                            let flat = FlowBezier.chiselFactor(direction: segDir, nibAngle: nibAngle, chisel: clampedChisel)
                            var w = previewBase * gain * flat
                            if tAll < 0.22 {
                                let te = tAll / 0.22
                                if gs.hasDunEntry {
                                    let crown = sin(min(1.0, te * 2.5) * Double.pi * 0.5) * (1.0 - BrushMath.smoothstep(0.28, 1.0, te))
                                    w *= 1.0 + 0.36 * entry * crown
                                } else {
                                    w *= max(0.45, 1.0 - 0.36 * entry * (1.0 - BrushMath.smoothstep(0.0, 0.70, te)))
                                }
                            }
                            if gs.hasSharpExit && tAll > 0.66 {
                                let tip = (tAll - 0.66) / 0.34
                                w *= max(0.035, 1.0 - 0.965 * taper * pow(tip, 0.95))
                            }
                            let pt = sampled[i].0
                            spineNodes.append(BakedInkNode(x: Double(pt.x), y: Double(pt.y), w: max(0.35, w)))
                        }
                        let cgPath = InkStream.ribbonPath(from: spineNodes)
                        ctx.fill(Path(cgPath), with: .color(inkColor))
                    }
                }
            }
            .frame(height: 82)

            VStack(alignment: .leading, spacing: 10) {
                compactSlider(title: "提按弹性", value: Binding(
                    get: { viewModel.settings.calligraphyFlex },
                    set: { viewModel.settings.calligraphyFlex = $0 }
                ))
                compactSlider(title: "出锋锋利度", value: Binding(
                    get: { viewModel.settings.calligraphyTaper },
                    set: { viewModel.settings.calligraphyTaper = $0 }
                ))
                compactSlider(title: "切锋角度感", value: Binding(
                    get: { viewModel.settings.calligraphyChisel },
                    set: { viewModel.settings.calligraphyChisel = $0 }
                ), range: 0...1.0)
                compactSlider(title: "起笔顿锋", value: Binding(
                    get: { viewModel.settings.calligraphyEntry },
                    set: { viewModel.settings.calligraphyEntry = $0 }
                ))
                compactSlider(title: "笔画稳定", value: Binding(
                    get: { viewModel.settings.calligraphyStability },
                    set: { viewModel.settings.calligraphyStability = $0 }
                ))
            }
        }
    }

    private var pencilSettingsCard: some View {
        let hasPressure = viewModel.settings.lineStyle(for: .pencil) == .variable
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack(spacing: 6) {
                    MarkTool(tool: .pencil, hex: viewModel.settings.colorHex(for: .pencil),
                             lineStyle: viewModel.settings.lineStyle(for: .pencil))
                        .frame(width: 18, height: 18)
                    Text("铅笔手感")
                        .font(.subheadline.weight(.semibold))
                }
                Spacer()
                Text(verbatim: "\(L10n(viewModel.settings.activePencilPreset?.rawValue ?? "自定义")) · \(String(format: "%.2f pt", viewModel.settings.width(for: .pencil)))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.secondary.opacity(0.10))
                StrokeRenderer.graphiteLivePreview(
                    width: CGFloat(viewModel.settings.width(for: .pencil)),
                    color: Color.markSample(viewModel.settings.colorHex(for: .pencil)),
                    density: viewModel.settings.pencilOpacity,
                    pressureSensitivity: viewModel.settings.pencilPressureSensitivity,
                    variablePressure: hasPressure,
                    tiltShading: viewModel.settings.tiltShading
                )
                if hasPressure || viewModel.settings.tiltShading {
                    VStack {
                        Spacer()
                        HStack {
                            Text(LocalizedStringKey(hasPressure ? (viewModel.settings.tiltShading ? "轻压 · 笔尖" : "轻压") : "笔尖"))
                            Spacer()
                            Text(LocalizedStringKey(hasPressure ? (viewModel.settings.tiltShading ? "重压 · 侧锋阴影" : "重压") : "侧锋阴影"))
                        }
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 4)
                    }
                }
            }
            .frame(height: 60)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("石墨预设")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Text(LocalizedStringKey(viewModel.settings.activePencilPreset?.subtitle ?? "自定义"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    ForEach(PencilGradePreset.allCases) { preset in
                        let isSelected = viewModel.settings.activePencilPreset == preset
                        Button {
                            viewModel.settings.applyPencilPreset(preset)
                        } label: {
                            Text(LocalizedStringKey(preset.rawValue))
                                .font(.caption.weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? tealAccent : .primary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule()
                                        .fill(isSelected ? tealAccent.opacity(0.14) : Color.secondary.opacity(0.11))
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(isSelected ? tealAccent.opacity(0.75) : Color.clear, lineWidth: 1.5)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                compactSlider(title: "浓度", value: Binding(
                    get: { viewModel.settings.pencilOpacity },
                    set: { viewModel.settings.pencilOpacity = $0 }
                ), range: 0.20...1.0)

                compactSlider(title: "压力灵敏度", value: Binding(
                    get: { viewModel.settings.pencilPressureSensitivity },
                    set: { viewModel.settings.pencilPressureSensitivity = $0 }
                ))

                compactSlider(title: "笔画稳定", value: Binding(
                    get: { viewModel.settings.stabilization(for: .pencil) },
                    set: { viewModel.settings.setStabilization($0, for: .pencil) }
                ))

                Toggle("铅笔倾斜阴影", isOn: Binding(
                    get: { viewModel.settings.tiltShading },
                    set: { viewModel.settings.tiltShading = $0 }
                ))
                .font(.caption)
                .tint(tealAccent)
            }
        }
    }

    private func compactSlider(title: LocalizedStringKey, value: Binding<Double>,
                               range: ClosedRange<Double> = 0...1) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text("\(Int(round(value.wrappedValue * 100)))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
                .tint(tealAccent)
        }
    }
}

// MARK: - Full Preferences & Toolbar Ordering/Hiding Sheet

private struct BoxDefaults: View {
    @Binding var settings:ToolSettings
    let paper:Bool?
    @AppStorage("box.speechRate") private var speechRate = 0.5
    @AppStorage("box.draw") private var draw = false
    @AppStorage("box.noSpell") private var noSpell = false
    @AppStorage("box.face") private var face = ""
    @AppStorage("box.pattern") private var pattern = "空白"
    @AppStorage("box.fill") private var fill = ""
    @AppStorage("box.spacing") private var spacing = 22.0
    var body: some View {
        Form {
            if paper != true {
            Section("键入") {
                Stepper("字号 \(Int(settings.width(for:.text)))",value:Binding(get:{ settings.width(for:.text) },set:{ settings.setWidth($0,for:.text) }),in:10...48)
                ColorPicker("文字颜色",selection:Binding(get:{ Color(hex:settings.colorHex(for:.text)) },set:{ settings.setColorHex($0.hexString,for:.text) }),supportsOpacity:false)
                HStack { Text("朗读速度"); Slider(value:$speechRate,in:0.1...0.9,step:0.05) }
                Preference("自动识别链接和电话","box.noDetect",true)
                Preference("轻按任意位置输入","box.noTap",true)
                Toggle("用 Apple Pencil 拖画文本框",isOn:$draw)
                Toggle("拼写检查",isOn:Binding(get:{ !noSpell },set:{ noSpell = !$0 }))
                Picker("默认字体",selection:$face) {
                    Text("系统字体").tag("")
                    ForEach(["Georgia","HelveticaNeue","CourierNewPSMT","PingFangSC-Regular"],id:\.self) { Text($0).tag($0) }
                }
            }
            }
            if paper != false {
            Section("文本框底纸") {
                BoxPaperPreview(paper: BoxPaper(color: fill, pattern: pattern, spacing: spacing))
                ColorPicker("自定义底色",selection:Binding(get:{ Color(hex:fill.isEmpty ? "#FFFFFF" : fill) },set:{ fill = $0.hexString }),supportsOpacity:false)
                Picker("纸张",selection:$pattern) {
                    ForEach(["空白","横线","方格","点阵"],id:\.self) { Text(LocalizedStringKey($0)).tag($0) }
                }
                Picker("底色",selection:$fill) {
                    if !["","#FFFFFF","#FFF4BD","#DBEDFF"].contains(fill) { Text("自定义").tag(fill) }
                    Text("透明").tag("")
                    Text("白色").tag("#FFFFFF")
                    Text("浅黄").tag("#FFF4BD")
                    Text("浅蓝").tag("#DBEDFF")
                }
                Stepper("间距 \(Int(spacing)) pt",value:$spacing,in:8...60,step:1)
            }
            }
        }.navigationTitle(LocalizedStringKey(paper == true ? "文本框纸" : "键入"))
    }
}

// This card is settings-only; the transparency grid and outline are never saved or exported.
private struct BoxPaperPreview: View {
    let paper: BoxPaper
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var isTransparent: Bool { (paper.color ?? "").isEmpty }
    private var fillDescription: String {
        switch (paper.color ?? "").uppercased() {
        case "": return "透明"
        case "#FFFFFF": return "白色"
        case "#FFF4BD": return "浅黄"
        case "#DBEDFF": return "浅蓝"
        default: return "自定义底色"
        }
    }

    var body: some View {
        let frame = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text("纸张预览").font(.subheadline.weight(.medium))
                    Spacer(minLength: 0)
                    Text(verbatim: "\(L10n(paper.pattern)) · \(L10n(fillDescription))").font(.subheadline).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("纸张预览").font(.subheadline.weight(.medium))
                    Text(verbatim: "\(L10n(paper.pattern)) · \(L10n(fillDescription))").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Canvas { context, size in
                if isTransparent {
                    let tile = 8
                    let columns = Int(ceil(size.width / CGFloat(tile)))
                    let rows = Int(ceil(size.height / CGFloat(tile)))
                    var checkerboard = Path()
                    for row in 0..<rows {
                        for column in stride(from: row % 2, to: columns, by: 2) {
                            checkerboard.addRect(CGRect(x: CGFloat(column * tile), y: CGFloat(row * tile),
                                                        width: CGFloat(tile), height: CGFloat(tile)))
                        }
                    }
                    context.fill(checkerboard, with: .color(.primary.opacity(0.08)))
                }
                context.withCGContext { paper.draw(CGRect(origin: .zero, size: size), in: $0) }
            }
            .frame(height: 120)
            .background(isTransparent ? Color(uiColor: .tertiarySystemFill) : Color.clear)
            .clipShape(frame)
            .overlay {
                frame.strokeBorder(.primary.opacity(contrast == .increased ? 0.56 : (colorScheme == .dark ? 0.36 : 0.31)),
                                   lineWidth: contrast == .increased ? 1.5 : 1)
            }
            .accessibilityHidden(true)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

struct EditorSettingsSheet: View {
    @EnvironmentObject private var library: DocumentStore
    @EnvironmentObject private var cloudSync: CloudSyncService
    @EnvironmentObject private var subscription: SubscriptionManager
    @ObservedObject private var appTheme = AppTheme.shared
    @ObservedObject private var appLanguage = AppLanguageManager.shared
    @State private var themeHexDraft: String = AppTheme.shared.themeHex.replacingOccurrences(of: "#", with: "")
    @State private var themeHexError: String? = nil
    @AppStorage("autoExtendPages") private var autoExtendPages = true
    @AppStorage("pullExtendPages") private var pullExtendPages = true
    @AppStorage("appearanceMode") private var appearanceMode = 0
    @AppStorage("nightPaper") private var nightPaper = true
    @AppStorage(NightPaper.grayKey) private var nightPaperGray = NightPaper.defaultGray
    @AppStorage("colorfulFolders") private var colorfulFolders = false
    @AppStorage("keepAwake") private var keepAwake = false
    @AppStorage("hideStatusBar") private var hideStatusBar = false
    @AppStorage("narrowMargins") private var narrowMargins = false
    @Binding var settings: ToolSettings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var sizeClass
    private enum Pane: String, CaseIterable {
        case editor = "笔记编辑器", appearance = "外观", toolbar = "工具栏",
             backup = "备份设置", subscription = "管理订阅",
             deleted = "最近删除", about = "关于应用"
        var icon: String {
            switch self {
            case .editor: return "square.and.pencil"
            case .appearance: return "paintpalette"
            case .toolbar: return "slider.horizontal.3"
            case .backup: return "icloud"
            case .subscription: return "crown"
            case .deleted: return "trash"
            case .about: return "info.circle"
            }
        }
    }
    @AppStorage("singlePage") private var singlePage = false
    @AppStorage("swipeUndo") private var swipeUndo = false
    @AppStorage("sharpMedia") private var sharpMedia = false
    @AppStorage("alignObjects") private var alignObjects = true
    @AppStorage("snapToGrid") private var snapToGrid = false
    @AppStorage("audioTapToListen") private var audioTapToListen = true
    @State private var pane = Pane.editor
    @State private var narrowDetail: Pane?
    @State private var detailNavigationPath = NavigationPath()
    @State private var paneResetToken = UUID()
    @State private var backupExportPayload: ExportActivityPayload?
    @State private var showingBackupRestoreImporter = false
    @State private var backupAlertTitle: String?
    @State private var backupAlertMessage: String?
    @State private var exportingAppDiagnostics = false
    @State private var diagCounts: (crashes: Int, hitches: Int, metrics: Int, actions: Int, peakMemoryMB: Double) = (0, 0, 0, 0, 0)

    var body: some View {
        Group {
            if #available(iOS 18.0, *) {
                panel.presentationSizing(.page)
            } else {
                panel
            }
        }
        .appLocaleScope()
        .sheet(item: $backupExportPayload) { payload in
            ActivityView(
                items: payload.urls,
                cleanup: payload.temporary ? payload.urls.first : nil,
                sourceTag: "BackupSettings"
            )
        }
        .fileImporter(
            isPresented: $showingBackupRestoreImporter,
            allowedContentTypes: [.markableDocument, .notabilityNTB, .zip],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                var totalNotes = 0
                var totalAudios = 0
                for url in urls {
                    let r = library.importMarkOrBackupArchive(from: url)
                    totalNotes += r.notes
                    totalAudios += r.audios
                }
                backupAlertTitle = L10n("恢复导入完成")
                if totalNotes > 0 {
                    let audioPart = totalAudios > 0 ? L10nFormat("（含 %d 份笔记录音）", totalAudios) : ""
                    backupAlertMessage = L10nFormat("已成功恢复导入 %d 份笔记/白板%@。", totalNotes, audioPart)
                } else {
                    backupAlertMessage = L10n("未在所选文件中发现可导入的 .mark、.ntb 或备份数据。")
                }
            case .failure(let error):
                backupAlertTitle = L10n("导入失败")
                backupAlertMessage = error.localizedDescription
            }
        }
        .alert(backupAlertTitle ?? L10n("提示"), isPresented: Binding(
            get: { backupAlertMessage != nil },
            set: { if !$0 { backupAlertMessage = nil; backupAlertTitle = nil } }
        )) {
            Button("好", role: .cancel) {
                backupAlertMessage = nil
                backupAlertTitle = nil
            }
        } message: {
            Text(backupAlertMessage ?? "")
        }
        .onChange(of: pane) { _ in
            detailNavigationPath = NavigationPath()
            paneResetToken = UUID()
        }
    }

    @ViewBuilder
    private var themeColorSettingsSection: some View {
        let _ = appTheme.themeHex
        Section {
            VStack(alignment: .leading, spacing: 14) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 7), spacing: 10) {
                    ForEach(AppTheme.presets) { preset in
                        let isSelected = appTheme.themeHex.caseInsensitiveCompare(preset.hex) == .orderedSame
                        Button {
                            appTheme.apply(hex: preset.hex)
                            themeHexDraft = preset.hex.replacingOccurrences(of: "#", with: "")
                            themeHexError = nil
                        } label: {
                            VStack(spacing: 4) {
                                ZStack {
                                    Circle()
                                        .fill(Color(hex: preset.hex))
                                        .frame(width: 32, height: 32)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(Color.white, lineWidth: isSelected ? 2.5 : 0)
                                        )
                                        .overlay(
                                            Circle()
                                                .stroke(isSelected ? Color(hex: preset.hex) : Color.primary.opacity(0.15),
                                                        lineWidth: isSelected ? 2 : 0.8)
                                                .padding(isSelected ? -3 : 0)
                                        )
                                    if isSelected {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 12, weight: .bold))
                                            .foregroundStyle(.white)
                                    }
                                }
                                Text(LocalizedStringKey(preset.name))
                                    .font(.system(size: 10, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 4)

                Divider()

                ColorPicker(selection: Binding(
                    get: { Color(hex: appTheme.themeHex) },
                    set: { newColor in
                        let hex = newColor.hexString
                        appTheme.apply(hex: hex)
                        themeHexDraft = hex.replacingOccurrences(of: "#", with: "")
                        themeHexError = nil
                    }
                ), supportsOpacity: false) {
                    HStack(spacing: 8) {
                        Image(systemName: "eyedropper")
                            .foregroundStyle(Color.markAccent)
                        Text("自定义调色盘")
                    }
                }

                HStack(spacing: 8) {
                    Text("#")
                        .font(.subheadline.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                    TextField("0F57AD", text: $themeHexDraft)
                        .font(.subheadline.monospaced())
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.characters)
                        .onSubmit { applyThemeHexDraft() }
                    Button("应用") { applyThemeHexDraft() }
                        .buttonStyle(.borderedProminent)
                        .tint(Color.markButton)

                    if appTheme.themeHex.caseInsensitiveCompare(AppTheme.defaultHex) != .orderedSame {
                        Button("默认") {
                            appTheme.resetDefault()
                            themeHexDraft = AppTheme.defaultHex.replacingOccurrences(of: "#", with: "")
                            themeHexError = nil
                        }
                        .buttonStyle(.bordered)
                    }
                }

                if let themeHexError {
                    Text(themeHexError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .padding(.vertical, 4)
        } header: { Text("主题颜色") } footer: {
            Text("切换后实时作用于首页「新建」、App 徽标、工具栏图标强调色（如 T、套索、胶带、手型）、导出按钮、文件夹与 iCloud 等开关样式。")
        }
    }

    private func applyThemeHexDraft() {
        if let valid = AppTheme.normalizedHex(themeHexDraft) {
            appTheme.apply(hex: valid)
            themeHexDraft = valid.replacingOccurrences(of: "#", with: "")
            themeHexError = nil
        } else {
            themeHexError = L10n("请输入 6 位十六进制色值（如 0F57AD）")
        }
    }

    private static func systemResolvedLanguageName() -> String {
        switch AppLanguageManager.systemPreferredLanguageCode() {
        case "zh-Hant": return "繁體中文"
        case "en": return "English"
        default: return "简体中文"
        }
    }

    @ViewBuilder
    private var languageSettingsSection: some View {
        Section {
            Picker("语言", selection: $appLanguage.selectedLanguage) {
                Text(verbatim: "\(L10n("跟随系统"))（\(Self.systemResolvedLanguageName())）")
                    .tag(AppLanguage.system)
                Text(verbatim: AppLanguage.zhHans.nativeDisplayName)
                    .tag(AppLanguage.zhHans)
                Text(verbatim: AppLanguage.zhHant.nativeDisplayName)
                    .tag(AppLanguage.zhHant)
                Text(verbatim: AppLanguage.en.nativeDisplayName)
                    .tag(AppLanguage.en)
            }
            .pickerStyle(.menu)
            .tint(Color.markAccent)
        } header: {
            Text("语言")
        } footer: {
            Text("支持简体中文、繁體中文与 English，切换后立即生效。")
        }
    }

    @ViewBuilder
    private var appearanceSettingsPane: some View {
        Section {
            Picker("外观", selection: $appearanceMode) {
                Text("跟随系统").tag(0)
                Text("浅色").tag(1)
                Text("深色").tag(2)
            }
            .pickerStyle(.segmented)
            .onChange(of: appearanceMode) { mode in
                InkPageApp.applyAppearance(mode)
            }
            Toggle("深色模式下使用深色纸张", isOn: $nightPaper)
            if nightPaper {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("深色纸张灰度")
                        Spacer()
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color(white: nightPaperGray))
                            .frame(width: 24, height: 16)
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.8)
                            )
                        if nightPaperGray <= 0.005 {
                            Text("纯黑")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 40, alignment: .trailing)
                        } else {
                            Text(verbatim: "\(Int((nightPaperGray / NightPaper.maxGray * 100).rounded()))%")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 40, alignment: .trailing)
                        }
                    }
                    Slider(value: $nightPaperGray, in: 0.0...NightPaper.maxGray, step: 0.01)
                        .accessibilityLabel(Text("深色纸张灰度"))
                }
                .padding(.vertical, 2)
            }
            Toggle("隐藏状态栏", isOn: $hideStatusBar)
        } header: { Text("显示") } footer: {
            Text("采用统一智能反色，平滑反转纸面、PDF、笔迹与色板明暗并保留色相；拖动灰度条可在纯黑与柔和深灰之间自由调节。切回浅色或导出时恢复原色。")
        }
        languageSettingsSection
        themeColorSettingsSection
        Section {
            Toggle("彩色文件夹", isOn: $colorfulFolders)
        } header: { Text("书架与文件夹") } footer: {
            Text("关闭时文件夹小图标跟随主题颜色；开启后按各文件夹独立主题色卡片高亮显示。")
        }
        Section {
            Toggle("保持 iPad 活跃", isOn: $keepAwake)
        } footer: {
            Text("使用 Markable 时保持屏幕常亮，切到后台后恢复系统自动锁定。")
        }
        Section("液态玻璃") {
            LabeledContent("导航栏与工具栏不透明度", value: "\(Int(settings.glassOpacity * 100))%")
            Slider(value: $settings.glassOpacity, in: 0.10...0.90).accessibilityLabel("不透明度")
        }
    }

    private var panel: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 700
            let menuColumn: some View = ScrollView {
                VStack(spacing: 6) {
                    ForEach(Pane.allCases, id: \.self) { entry in
                        Button {
                            pane = entry
                            detailNavigationPath = NavigationPath()
                            if wide {
                                paneResetToken = UUID()
                            } else {
                                withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) { narrowDetail = entry }
                            }
                        } label: {
                            HStack(spacing: 14) {
                                Image(systemName: entry.icon)
                                    .font(.system(size: 18, weight: .medium))
                                    .frame(width: 26)
                                Text(LocalizedStringKey(entry.rawValue))
                                    .font(.system(size: 18))
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 4)
                                if !wide {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .fontWeight(pane == entry ? .bold : .regular)
                            .padding(.horizontal, wide ? 12 : 14)
                            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                            .background(Color.primary.opacity(pane == entry ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 10))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(LocalizedStringKey(entry.rawValue)))
                        .accessibilityAddTraits(pane == entry ? .isSelected : [])
                    }
                }.padding(.horizontal, wide ? 16 : 12).padding(.top, wide ? 24 : 56)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    Button {
                        pane = .subscription
                        detailNavigationPath = NavigationPath()
                        if wide {
                            paneResetToken = UUID()
                        } else {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) { narrowDetail = .subscription }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            PlusBadgeView(height: 18)
                            Text(LocalizedStringKey(subscription.isPlusActive ? "Plus 已激活" : "升级 Plus"))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                    Divider()
                    Text(version).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }.padding(wide ? 16 : 12).background(Color(uiColor: .systemGroupedBackground))
            }
            .frame(width: wide ? min(320, geometry.size.width * 0.34) : geometry.size.width)
            .overlay(alignment: .topTrailing) {
                if !wide {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("关闭设置")
                    .padding(.top, 10)
                    .padding(.trailing, 12)
                }
            }

            let detailBlock: some View = Group {
                if wide || narrowDetail != nil {
                NavigationStack(path: $detailNavigationPath) {
                Form {
                    switch pane {
                    case .editor:
                        Section("文档默认设置") {
                            NavigationLink("默认标题") { TitlePreferences() }
                            NavigationLink("模板") { TemplateManagerSettingsView() }
                            NavigationLink("文本框纸") { BoxDefaults(settings:$settings,paper:true) }
                            Picker("默认笔记视图",selection:$singlePage) {
                                Text("无缝").tag(false)
                                Text("单页").tag(true)
                            }
                            Picker("页边距", selection: $narrowMargins) {
                                Text("宽边距").tag(false)
                                Text("窄边距").tag(true)
                            }
                            .pickerStyle(.menu)
                        }
                        Section("更多选项") {
                            NavigationLink("键入") { BoxDefaults(settings:$settings,paper:false) }
                            NavigationLink("手写和绘画") { WritingPreferences(settings:$settings) }
                            NavigationLink("手势") {
                                Form {
                                    Preference("长按放大","holdZoom")
                                    Preference("双指缩放","noPinch",true)
                                    Picker("撤销与重做",selection:Binding(get:{ settings.twoFingerUndoEnabled ? (swipeUndo ? 2 : 1) : 0 },set:{ settings.twoFingerUndoEnabled = $0 != 0; swipeUndo = $0 == 2 })) {
                                        Text("双指与三指轻点").tag(1)
                                        Text("三指左右滑动").tag(2)
                                        Text("无").tag(0)
                                    }
                                    Preference("从左边缘轻扫切换笔记","noSwitcher",true)
                                    Preference("四指轻点切换专注模式","noFocus",true)
                                }.navigationTitle("手势")
                            }
                            Picker("媒体对象边角", selection: $sharpMedia) {
                                Text("圆角").tag(false)
                                Text("直角").tag(true)
                            }
                            .pickerStyle(.menu)
                            Toggle("智能对齐参考线", isOn: $alignObjects)
                            Toggle("吸附到纸张网格/横线", isOn: $snapToGrid)
                            Toggle("点笔迹跳转录音", isOn: $audioTapToListen)
                        }
                        Section("页面") {
                            Toggle("末页书写时自动添加下一页",isOn:$autoExtendPages)
                            Toggle("滑动添加页面",isOn:$pullExtendPages)
                        }
                    case .appearance:
                        appearanceSettingsPane
                    case .backup:
                        BackupSettingsPane(
                            backupExportPayload: $backupExportPayload,
                            showingRestoreImporter: $showingBackupRestoreImporter,
                            backupAlertTitle: $backupAlertTitle,
                            backupAlertMessage: $backupAlertMessage
                        )
                    case .subscription:
                        SubscriptionManagementPane()
                    case .deleted:
                        if library.recentlyDeleted.isEmpty {
                            Text("没有最近删除的笔记").foregroundStyle(.secondary)
                        }
                        ForEach(library.recentlyDeleted) { item in
                            DeletedNoteRow(library:library,item:item)
                        }
                    case .about:
                        Section("Markable") {
                            Text(version)
                            LabeledContent("会员计划", value: subscription.planDisplayName)
                        }
                        Section {
                            LabeledContent("崩溃 / 异常退出记录") { Text("\(diagCounts.crashes) 条") }
                            LabeledContent("卡顿 / 掉帧记录") { Text("\(diagCounts.hitches) 条") }
                            LabeledContent("性能采样 / 内存峰值") { Text("\(diagCounts.metrics) 条 · \(String(format: "%.1f", diagCounts.peakMemoryMB)) MB") }
                            LabeledContent("本次会话操作轨迹") { Text("\(diagCounts.actions) 条") }

                            Button {
                                guard !exportingAppDiagnostics else { return }
                                exportingAppDiagnostics = true
                                InkDiagnostics.shared.recordAction("export_app_diagnostics")
                                Task {
                                    defer { exportingAppDiagnostics = false }
                                    do {
                                        let url = try await InkDiagnostics.shared.exportAppDiagnosticsArchive()
                                        diagCounts = InkDiagnostics.shared.summaryCounts()
                                        backupExportPayload = ExportActivityPayload(urls: [url], temporary: true)
                                    } catch {
                                        backupAlertTitle = L10n("导出诊断数据失败")
                                        backupAlertMessage = error.localizedDescription
                                    }
                                }
                            } label: {
                                HStack {
                                    Label("导出诊断数据", systemImage: "waveform.path.ecg.rectangle")
                                    Spacer()
                                    if exportingAppDiagnostics {
                                        ProgressView()
                                    }
                                }
                            }
                            .disabled(exportingAppDiagnostics)

                            if diagCounts.crashes > 0 || diagCounts.hitches > 0 || diagCounts.metrics > 0 {
                                Button(role: .destructive) {
                                    InkDiagnostics.shared.clearPersistentRecords()
                                    diagCounts = InkDiagnostics.shared.summaryCounts()
                                } label: {
                                    Label("清空已保存的诊断记录", systemImage: "trash")
                                }
                            }
                        } header: {
                            Text("诊断数据")
                        } footer: {
                            Text("导出 ZIP 包含 manifest.json、crash/、performance/、events/（含崩溃堆栈、主线程卡顿、加载耗时、内存峰值及最近 800 条操作轨迹），不含笔记正文、笔迹或 PDF 原文件。")
                        }
                        .onAppear {
                            diagCounts = InkDiagnostics.shared.summaryCounts()
                        }
                    case .toolbar:
                        toolbarRows
                    }
                }
                .environment(\.editMode, .constant(pane == .toolbar ? .active : .inactive))
                .environment(\.defaultMinListRowHeight, 48)
                .scrollContentBackground(.hidden)
                .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(LocalizedStringKey(pane.rawValue))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !wide && narrowDetail != nil {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) { narrowDetail = nil }
                        } label: {
                            HStack(spacing: 2) {
                                Image(systemName: "chevron.left")
                                Text("设置")
                            }
                        }
                        .accessibilityLabel("返回设置菜单")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("关闭设置")
                }
            }
                }
                .id(wide ? "\(pane.rawValue)-\(paneResetToken.uuidString)" : "narrow-detail-stack")
                .transition(.move(edge: .trailing))
                .zIndex(1)
                }
            }

            Group {
                if wide {
                    HStack(spacing: 20) {
                        menuColumn
                        detailBlock
                    }
                } else {
                    ZStack {
                        if narrowDetail == nil {
                            menuColumn
                                .frame(width: geometry.size.width, height: geometry.size.height)
                                .transition(.move(edge: .leading))
                                .zIndex(0)
                        }
                        detailBlock
                            .frame(width: geometry.size.width, height: geometry.size.height)
                    }
                    .clipped()
                    .animation(.spring(response: 0.34, dampingFraction: 0.88), value: narrowDetail)
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
        }
        .tint(AppTheme.accentColor(for: appTheme.themeHex, isDark: colorScheme == .dark))
    }

    private var version: String {
        let info = Bundle.main.infoDictionary
        let name = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        return L10nFormat("版本 %@ · Build %@", name, build)
    }

    private var toolbarRows: some View {
                Section {
                    ForEach(settings.normalizedToolbarOrder, id: \.self) { kind in
                        let isVisible = !settings.hiddenTools.contains(kind)
                        let visibleCount = settings.visibleOrderedTools.count
                        HStack(spacing: 12) {
                            MarkTool(tool:kind).frame(width:24,height:24).opacity(isVisible ? 1 : 0.45)
                                .foregroundStyle(isVisible ? Color.markAccent : .secondary)
                            Text(LocalizedStringKey(kind.title))
                                .foregroundStyle(isVisible ? .primary : .secondary)
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { isVisible },
                                set: { show in
                                    var next = settings
                                    if show { next.hiddenTools.remove(kind) }
                                    else if visibleCount > 1 {
                                        next.hiddenTools.insert(kind)
                                        if next.selectedTool == kind, let first = next.visibleOrderedTools.first { next.selectedTool = first }
                                    }
                                    settings = next }
                            ))
                            .labelsHidden()
                            .disabled(isVisible && visibleCount <= 1)
                        }
                        .deleteDisabled(true)
                    }
                    .onMove { source, destination in
                        var order = settings.normalizedToolbarOrder
                        order.move(fromOffsets: source, toOffset: destination)
                        settings.toolbarOrder = order
                    }

                    Button("恢复默认工具顺序与显示") {
                        settings.toolbarOrder = ToolKind.allCases
                        settings.hiddenTools = []
                    }
                    .deleteDisabled(true)
                    .moveDisabled(true)
                } header: {
                    Text("工具栏工具排序与隐藏")
                } footer: {
                    Text("按住右侧拖拽手柄 ≡ 即可快速调整工具顺序，或通过开关隐藏不常用工具（至少保留 1 个显示工具）。")
                }
    }


}

// MARK: - Share Sheet

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    var cleanup: URL? = nil
    var sourceTag: String = "Share"

    final class Coordinator {
        static let logger = Logger(
            subsystem: Bundle.main.bundleIdentifier ?? "com.lou.inkpage",
            category: "ActivityShare"
        )
        let sourceTag: String
        let createdAt = Date()
        var didPresent = false
        var completionFired = false
        var cleanupScheduled = false

        init(sourceTag: String) {
            self.sourceTag = sourceTag
        }

        func scheduleCleanupIfAppropriate(
            url: URL,
            completed: Bool,
            activityType: UIActivity.ActivityType?,
            error: Error?
        ) {
            guard !cleanupScheduled else { return }
            let elapsed = Date().timeIntervalSince(createdAt)
            if let error {
                Self.logger.error("[\(self.sourceTag, privacy: .public)] Share failed (error=\(error.localizedDescription, privacy: .public)); preserving temp file \(url.lastPathComponent, privacy: .public)")
                return
            }
            if !completed && activityType == nil && elapsed < 0.8 {
                Self.logger.error("[\(self.sourceTag, privacy: .public)] Abnormal early dismiss detected (didPresent=\(self.didPresent), elapsed=\(elapsed, format: .fixed(precision: 2))s); preserving temp file \(url.lastPathComponent, privacy: .public)")
                return
            }
            cleanupScheduled = true
            // Defer deletion slightly after completion so iOS share extensions (Files / AirDrop / iCloud)
            // finish asynchronous file reads cleanly.
            let delaySeconds: TimeInterval = completed ? 15.0 : 2.0
            Self.logger.info("[\(self.sourceTag, privacy: .public)] Scheduling temp cleanup for \(url.lastPathComponent, privacy: .public) in \(Int(delaySeconds))s (completed=\(completed))")
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delaySeconds) { [sourceTag] in
                do {
                    if FileManager.default.fileExists(atPath: url.path) {
                        try FileManager.default.removeItem(at: url)
                        Self.logger.info("[\(sourceTag, privacy: .public)] Cleaned temp file \(url.lastPathComponent, privacy: .public) at \(ISO8601DateFormatter().string(from: Date()), privacy: .public)")
                    }
                } catch {
                    Self.logger.error("[\(sourceTag, privacy: .public)] Failed to clean temp file \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(sourceTag: sourceTag)
    }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let coordinator = context.coordinator
        let fileDescriptions = items.compactMap { ($0 as? URL)?.lastPathComponent }.joined(separator: ", ")
        Coordinator.logger.info("[\(sourceTag, privacy: .public)] Creating UIActivityViewController (items=\(items.count), files=\(fileDescriptions, privacy: .public)) at \(ISO8601DateFormatter().string(from: coordinator.createdAt), privacy: .public)")

        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        configurePopoverIfNeeded(controller)
        DispatchQueue.main.async { [weak controller] in
            guard let controller, !coordinator.didPresent else { return }
            if controller.viewIfLoaded?.window != nil || controller.presentingViewController != nil {
                coordinator.didPresent = true
                Coordinator.logger.info("[\(coordinator.sourceTag, privacy: .public)] UIActivityViewController presented at \(ISO8601DateFormatter().string(from: Date()), privacy: .public)")
            }
        }

        controller.completionWithItemsHandler = { activityType, completed, _, error in
            coordinator.completionFired = true
            let elapsed = Date().timeIntervalSince(coordinator.createdAt)
            let activityName = activityType?.rawValue ?? "none"
            let errorDesc = error?.localizedDescription ?? "none"
            Coordinator.logger.info("[\(coordinator.sourceTag, privacy: .public)] completionWithItemsHandler: completed=\(completed), activityType=\(activityName, privacy: .public), error=\(errorDesc, privacy: .public), elapsed=\(elapsed, format: .fixed(precision: 2))s")
            if let cleanup {
                coordinator.scheduleCleanupIfAppropriate(
                    url: cleanup,
                    completed: completed,
                    activityType: activityType,
                    error: error
                )
            }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {
        configurePopoverIfNeeded(controller)
        if controller.viewIfLoaded?.window != nil && !context.coordinator.didPresent {
            context.coordinator.didPresent = true
            Coordinator.logger.info("[\(sourceTag, privacy: .public)] UIActivityViewController visible in window at \(ISO8601DateFormatter().string(from: Date()), privacy: .public)")
        }
    }

    static func dismantleUIViewController(_ controller: UIActivityViewController, coordinator: Coordinator) {
        let elapsed = Date().timeIntervalSince(coordinator.createdAt)
        Coordinator.logger.info("[\(coordinator.sourceTag, privacy: .public)] Dismantling UIActivityViewController (completionFired=\(coordinator.completionFired), didPresent=\(coordinator.didPresent), elapsed=\(elapsed, format: .fixed(precision: 2))s)")
    }

    private func configurePopoverIfNeeded(_ controller: UIActivityViewController) {
        guard let popover = controller.popoverPresentationController else { return }
        if popover.sourceView == nil && popover.barButtonItem == nil {
            let anchorView = controller.presentingViewController?.view ?? controller.view
            popover.sourceView = anchorView
            if let bounds = anchorView?.bounds {
                popover.sourceRect = CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1)
            }
            popover.permittedArrowDirections = []
        }
    }
}

struct ExportActivityPayload: Identifiable {
    let id = UUID()
    let urls: [URL]
    var temporary = false
}

// MARK: - Audio Notes

// AudioNotesView moved to AudioNotesViews.swift (upgraded with bookmarks, EQ noise reduction & offline Speech transcript).

// MARK: - Search (PDF text + TextBoxes + Handwriting OCR with region focus)

struct SearchPageImage: View {
    let image: UIImage?
    let area: CGRect
    let rects: [CGRect]
    var selected = false
    var body: some View {
        let scale = min(208 / max(1, area.width), 288 / max(1, area.height))
        ZStack(alignment: .topLeading) {
            Color.white
            if let image {
                PaperPreview(source:image)
                ForEach(rects.indices, id: \.self) { index in
                    let rect = rects[index]
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.red.opacity(0.22))
                        .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color.red, lineWidth: 1))
                        .frame(width: max(5, rect.width * scale), height: max(4, rect.height * scale))
                        .offset(x: (rect.minX-area.minX)*scale, y: (rect.minY-area.minY)*scale)
                }
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .frame(width: area.width * scale, height: area.height * scale)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6)
            .strokeBorder(selected ? Color.markAccent : Color.gray.opacity(0.36), lineWidth: selected ? 2.5 : 1))
        .shadow(color: .black.opacity(0.10), radius: 2, y: 1)
        .frame(maxWidth: .infinity).padding(.vertical, 6)
    }

    #if targetEnvironment(simulator)
    @MainActor func snapshot() -> UIImage? {
        let renderer = ImageRenderer(content: self.frame(width: 268).padding(8).background(Color.white))
        renderer.scale = 2
        return renderer.uiImage
    }
    #endif
}

private struct SearchPreview: View {
    let viewModel: EditorViewModel
    let hit: EditorViewModel.SearchHit
    var isSelected: Bool? = nil
    @State private var image: UIImage?
    private var region: CGRect {
        guard viewModel.item.isWhiteboard else { return CGRect(origin: .zero, size: viewModel.pageSize(hit.page)) }
        guard let focus = hit.rects.first else { return viewModel.whiteboardViewportRect }
        let width = max(280, focus.width * 1.55, focus.height * 2.4)
        return CGRect(x: focus.midX - width/2, y: focus.midY - width/3, width: width, height: width*2/3)
    }

    var body: some View {
        let area = region
        let selected = isSelected ?? (!hit.rects.isEmpty && viewModel.searchHighlights[hit.page] == hit.rects)
        SearchPageImage(image: image, area: area, rects: hit.rects,
                        selected: selected)
        .task(id: hit.id) {
            guard !Task.isCancelled, !area.isEmpty else { return }
            let preview = await viewModel.searchPreview(page: hit.page, region: area)
            if !Task.isCancelled { image = preview }
            #if targetEnvironment(simulator)
            if !Task.isCancelled, preview != nil, CommandLine.arguments.contains("-InkPageSearchPreview") {
                viewModel.showSearchHit(hit)
                EditorWorkspaceView.signalPreview("search")
            }
            #endif
        }
    }
}

struct SearchView: View {
    @ObservedObject var viewModel: EditorViewModel
    @Binding var showing: Bool
    @State private var query = ""
    @State private var hits: [EditorViewModel.SearchHit] = []
    @State private var selectedHitID: UUID? = nil
    @FocusState private var searchFocused: Bool
    @State private var searchingOCR = false
    @State private var searched = false

    @State private var scope = 0

    init(viewModel:EditorViewModel, showing:Binding<Bool>) {
        self.viewModel = viewModel
        _showing = showing
        if let result = viewModel.pendingOverview {
            _query = State(initialValue:result.keyword)
            _hits = State(initialValue:result.hits)
            _searched = State(initialValue:true)
        }
    }

    private var results: [EditorViewModel.SearchHit] {
        if viewModel.item.isWhiteboard || scope == 0 { return hits }
        if scope == 1 { return hits.filter { $0.page == viewModel.currentPage } }
        let bookmarked = Set(viewModel.ink.bookmarks.map(\.page))
        return hits.filter { bookmarked.contains($0.page) }
    }

    private func close() {
        searchFocused = false
        searchTask?.cancel()
        viewModel.clearSearchHighlights()
        showing = false
    }

    var body: some View {
        let visible = results
        VStack(spacing: 0) {
            HStack {
                Text("搜索").font(.headline)
                Spacer()
                if !viewModel.searchHighlights.isEmpty {
                    Button("清除高亮") { viewModel.clearSearchHighlights() }.font(.subheadline)
                }
                Button(action: close) {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }.accessibilityLabel("关闭搜索")
            }
            .padding(.leading, 16)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                TextField("搜索笔记", text: $query)
                    .focused($searchFocused)
                    .onChange(of: query) { _ in runSearch() }
                    .submitLabel(.search)
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 32,height: 40)
                    }.accessibilityLabel("清空搜索")
                }
            }
            .padding(.horizontal, 12).frame(height: 44)
            .background(Color(uiColor: .systemBackground), in: Capsule())
            .padding(.horizontal, 12)
            HStack(spacing: 6) {
                if !viewModel.item.isWhiteboard {
                    Menu {
                        Button("所有页面") { scope = 0 }
                        Button("当前页面") { scope = 1 }
                        Button("书签页面") { scope = 2 }
                    } label: {
                        HStack(spacing: 4) {
                            Text(LocalizedStringKey(scope == 0 ? "所有页面" : (scope == 1 ? "当前页面" : "书签页面"))).lineLimit(1)
                            Image(systemName: "chevron.down").font(.caption2)
                        }.font(.subheadline.weight(.semibold)).fixedSize()
                    }.fixedSize().onChange(of: scope) { _ in viewModel.clearSearchHighlights() }
                }
                Spacer()
                if searchingOCR { ProgressView().controlSize(.small).frame(width: 16,height: 16) }
                Text("\(visible.count) 结果").font(.caption).foregroundStyle(.secondary)
            }.frame(height: 40).padding(.horizontal, 12)

            if searched && visible.isEmpty && !searchingOCR {
                Text("没有找到相关内容").foregroundStyle(.secondary).padding()
            }
            ScrollView {
                LazyVStack(spacing: 16) {
                    ForEach(visible) { hit in
                        let isSelected = (selectedHitID == hit.id)
                            || (selectedHitID == nil && !hit.rects.isEmpty && viewModel.searchHighlights[hit.page] == hit.rects)
                        Button {
                            searchFocused = false
                            selectedHitID = hit.id
                            viewModel.showSearchHit(hit)
                        } label: {
                            VStack(spacing: 2) {
                                SearchPreview(viewModel: viewModel, hit: hit, isSelected: isSelected)
                                if viewModel.item.isWhiteboard {
                                    Text("白板 · \(hit.source)")
                                        .font(.caption.weight(isSelected ? .semibold : .medium))
                                        .foregroundStyle(isSelected ? Color.markAccent : Color.primary)
                                } else {
                                    Text("第 \(hit.page + 1) 页 · \(hit.source)")
                                        .font(.caption.weight(isSelected ? .semibold : .medium))
                                        .foregroundStyle(isSelected ? Color.markAccent : Color.primary)
                                }
                                Text(hit.snippet).lineLimit(1).font(.caption2).foregroundStyle(.secondary)
                            }.padding(.horizontal, 12).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }.scrollDismissesKeyboard(.immediately)
        }
        .background(Color(uiColor: .secondarySystemBackground))
        .onAppear {
            if let result = viewModel.pendingOverview {
                viewModel.pendingOverview = nil
                if !result.complete { runSearch(keepingHighlight:true) }
                return
            }
            #if targetEnvironment(simulator)
            if CommandLine.arguments.contains("-InkPageSearchPreview") {
                query = "Markable"
                return
            }
            #endif
            searchFocused = true
        }
        .onDisappear {
            searchTask?.cancel()
            viewModel.clearSearchHighlights()
        }
    }
    @State private var searchTask: Task<Void, Never>?
    private func runSearch(keepingHighlight:Bool = false) {
        let keyword = query.trimmingCharacters(in: .whitespaces)
        searchTask?.cancel()
        if !keepingHighlight { viewModel.clearSearchHighlights() }
        hits = []
        searched = false
        searchingOCR = false
        guard !keyword.isEmpty else { return }
        let generation = viewModel.searchGeneration
        let page = viewModel.currentPage
        let request = viewModel.trace.add("search", keyword, page)
        hits = viewModel.searchText(keyword)
        searched = true
        searchingOCR = true
        searchTask = Task { @MainActor in
            defer {
                let stopped = Task.isCancelled || generation != viewModel.searchGeneration
                let outcome = stopped ? "cancelled" : "hits=\(hits.count)"
                viewModel.trace.add("searchResult", "#\(request) \(outcome)", page,
                                    bounds: stopped ? [] : hits.prefix(50).flatMap { $0.rects })
                if !Task.isCancelled { searchingOCR = false }
            }
            try? await Task.sleep(nanoseconds: 240_000_000)
            guard !Task.isCancelled else { return }
            let started = CACurrentMediaTime()
            defer {
                InkDiagnostics.shared.record("search ms=\(Int((CACurrentMediaTime()-started)*1000)) cancelled=\(Task.isCancelled)")
            }
            await Self.collectMatches(viewModel,keyword:keyword,generation:generation) { hits += $0 }
        }
    }

    @MainActor static func collectMatches(_ viewModel:EditorViewModel, keyword:String, generation:Int,
                                          receive:([EditorViewModel.SearchHit])->Void) async {
        let pdf = await viewModel.pdfMatches(keyword)
        guard !Task.isCancelled, generation == viewModel.searchGeneration else { return }
        // Keep one PDF thumbnail per matching page with all locations marked.
        receive(pdf)
        let mlKitHits = await viewModel.searchHandwritingMLKit(keyword)
        guard !Task.isCancelled, generation == viewModel.searchGeneration else { return }
        receive(mlKitHits)
        if !mlKitHits.isEmpty { return }
        for page in 0..<viewModel.pageCount {
            guard !Task.isCancelled, generation == viewModel.searchGeneration else { return }
            if let rows = viewModel.visionPages[page] {
                receive(rows.filter { $0.snippet.localizedCaseInsensitiveContains(keyword) })
                continue
            }
            if viewModel.ink.strokes(for: page).isEmpty && viewModel.ink.images(for: page).isEmpty { continue }
            var ocrHits: [EditorViewModel.SearchHit] = []
            guard let (image, worldRect) = await viewModel.renderRegionForOCR(page: page), let cgImage = image.cgImage else { continue }
            guard !Task.isCancelled, generation == viewModel.searchGeneration else { return }
            let observations = await Self.recognizeObservations(in: cgImage)
            guard !Task.isCancelled, generation == viewModel.searchGeneration else { return }
            for observation in observations {
                let box = observation.boundingBox
                let rect = CGRect(
                    x: worldRect.minX + box.minX * worldRect.width,
                    y: worldRect.minY + (1 - box.maxY) * worldRect.height,
                    width: box.width * worldRect.width,
                    height: box.height * worldRect.height
                )
                ocrHits.append(EditorViewModel.SearchHit(
                    page: page, snippet: observation.text,
                    source: L10n("手写识别"), rects: [rect]))
            }
            viewModel.visionPages[page] = ocrHits
            receive(ocrHits.filter { $0.snippet.localizedCaseInsensitiveContains(keyword) })
        }
    }

    struct OCRObservation {
        var text: String
        var boundingBox: CGRect
    }

    static func recognizeObservations(in cgImage: CGImage) async -> [OCRObservation] {
        await withCheckedContinuation { continuation in
            var resumed = false
            let lock = NSLock()
            func finish(_ text: [OCRObservation]) {
                lock.lock()
                let shouldResume = !resumed
                resumed = true
                lock.unlock()
                if shouldResume { continuation.resume(returning: text) }
            }
            let request = VNRecognizeTextRequest { request, _ in
                let observations = request.results as? [VNRecognizedTextObservation] ?? []
                finish(observations.compactMap { observation in
                    guard let candidate = observation.topCandidates(1).first else {
                        return nil
                    }
                    return OCRObservation(text: candidate.string,
                                          boundingBox: observation.boundingBox)
                })
            }
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = false
            request.minimumTextHeight = 0.01
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            DispatchQueue.global(qos: .userInitiated).async {
                do { try handler.perform([request]) } catch { finish([]) }
            }
        }
    }
}

// MARK: - Layers Panel (Freenotes-style)

private final class LayerFrameTracker {
    var frames: [UUID: CGRect] = [:]
}

struct LayersPanel: View {
    @ObservedObject var viewModel: EditorViewModel
    @State private var renamingLayer: InkLayer?
    @State private var renameText = ""
    @State private var deletingLayer: InkLayer?
    @State private var clearingPageLayer: InkLayer?
    @State private var clearingAllLayer: InkLayer?
    @State private var isSelecting = false
    @State private var selectedLayerIDs: Set<UUID> = []
    @State private var confirmingBatchDelete = false
    @State private var rowFrames: [UUID: CGRect] = [:]
    @State private var draggingLayerID: UUID?
    @State private var draggingLayerOffsetY: CGFloat = 0

    private var reversedLayers: [InkLayer] {
        Array(viewModel.ink.layers.reversed())
    }

    private var canMergeSelected: Bool {
        selectedLayerIDs.count >= 2
    }

    private var canDeleteSelected: Bool {
        !selectedLayerIDs.isEmpty && selectedLayerIDs.count < viewModel.ink.layers.count
    }

    var body: some View {
        let ordered = reversedLayers
        let orderedIDs = ordered.map(\.id)
        return VStack(spacing: 0) {
            headerBar
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            Divider()
            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: 10) {
                    ForEach(ordered) { layer in
                        let isDragging = draggingLayerID == layer.id
                        layerRow(layer)
                            .background(
                                GeometryReader { geo in
                                    Color.clear.preference(
                                        key: LayerRowBoundsKey.self,
                                        value: [layer.id: geo.frame(in: .named("layersPanelContent"))]
                                    )
                                }
                            )
                            .scaleEffect(isDragging ? 1.025 : 1.0)
                            .shadow(color: .black.opacity(isDragging ? 0.18 : 0), radius: isDragging ? 10 : 0, y: isDragging ? 4 : 0)
                            .offset(y: isDragging ? draggingLayerOffsetY : 0)
                            .zIndex(isDragging ? 20 : 0)
                            .animation(.spring(response: 0.24, dampingFraction: 0.86), value: isDragging)
                    }
                }
                .padding(.horizontal, isSelecting ? 8 : 12)
                .padding(.vertical, 10)
                .coordinateSpace(name: "layersPanelContent")
                .onPreferenceChange(LayerRowBoundsKey.self) { next in
                    rowFrames = next
                }
                .background {
                    LayerPanelGestureHost(
                        enabled: isSelecting,
                        orderedIDs: orderedIDs,
                        frames: rowFrames,
                        selection: $selectedLayerIDs,
                        onReorderBegan: { id in
                            draggingLayerID = id
                            draggingLayerOffsetY = 0
                        },
                        onReorderChanged: { id, visualMidY, deltaY in
                            draggingLayerOffsetY = deltaY
                            guard let currentIdx = orderedIDs.firstIndex(of: id) else { return false }
                            if currentIdx > 0 {
                                let prevID = orderedIDs[currentIdx - 1]
                                if let prevFrame = rowFrames[prevID], visualMidY < prevFrame.midY {
                                    withAnimation(.spring(response: 0.22, dampingFraction: 0.86)) {
                                        draggingLayerOffsetY = 0
                                        viewModel.moveLayers(
                                            fromReversedOffsets: IndexSet(integer: currentIdx),
                                            toReversedOffset: currentIdx - 1
                                        )
                                    }
                                    UISelectionFeedbackGenerator().selectionChanged()
                                    return true
                                }
                            }
                            if currentIdx + 1 < orderedIDs.count {
                                let nextID = orderedIDs[currentIdx + 1]
                                if let nextFrame = rowFrames[nextID], visualMidY > nextFrame.midY {
                                    withAnimation(.spring(response: 0.22, dampingFraction: 0.86)) {
                                        draggingLayerOffsetY = 0
                                        viewModel.moveLayers(
                                            fromReversedOffsets: IndexSet(integer: currentIdx),
                                            toReversedOffset: currentIdx + 2
                                        )
                                    }
                                    UISelectionFeedbackGenerator().selectionChanged()
                                    return true
                                }
                            }
                            return false
                        },
                        onReorderEnded: {
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                                draggingLayerID = nil
                                draggingLayerOffsetY = 0
                            }
                        }
                    )
                    .allowsHitTesting(false)
                }
            }
            Divider()
            Text(LocalizedStringKey(isSelecting ? "点击或在左侧勾选栏上下滑动快速多选，点击右上角合并，拖拽右侧三条杠排序。" : "仅当前选中且未锁定的图层可编辑。长按或点右上角选择按钮可拖拽排序与合并。"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(12)
        }
        .onChange(of: isSelecting) { selecting in
            if !selecting {
                draggingLayerID = nil
                draggingLayerOffsetY = 0
            }
        }
        .alert("重命名图层", isPresented: Binding(
            get: { renamingLayer != nil },
            set: { if !$0 { renamingLayer = nil } }
        )) {
            TextField("图层名称", text: $renameText)
            Button("取消", role: .cancel) { renamingLayer = nil }
            Button("保存") {
                if var layer = renamingLayer,
                   !renameText.trimmingCharacters(in: .whitespaces).isEmpty {
                    layer.name = renameText
                    viewModel.updateLayer(layer)
                }
                renamingLayer = nil
            }
        }
        .confirmationDialog("删除图层及其全部内容？", isPresented: Binding(
            get: { deletingLayer != nil },
            set: { if !$0 { deletingLayer = nil } }
        ), titleVisibility: .visible) {
            Button("删除图层", role: .destructive) {
                if let deletingLayer { viewModel.deleteLayer(deletingLayer) }
                deletingLayer = nil
            }
            Button("取消", role: .cancel) { deletingLayer = nil }
        }
        .confirmationDialog(
            "清除「\(clearingPageLayer?.name ?? "")」的本页内容？",
            isPresented: Binding(
                get: { clearingPageLayer != nil },
                set: { if !$0 { clearingPageLayer = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("清除本页", role: .destructive) {
                if let layer = clearingPageLayer { viewModel.clearLayerOnCurrentPage(layer) }
                clearingPageLayer = nil
            }
            Button("取消", role: .cancel) { clearingPageLayer = nil }
        }
        .confirmationDialog(
            "清除「\(clearingAllLayer?.name ?? "")」的全部页面内容？",
            isPresented: Binding(
                get: { clearingAllLayer != nil },
                set: { if !$0 { clearingAllLayer = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("清除全部页面", role: .destructive) {
                if let layer = clearingAllLayer { viewModel.clearLayerOnAllPages(layer) }
                clearingAllLayer = nil
            }
            Button("取消", role: .cancel) { clearingAllLayer = nil }
        }
        .confirmationDialog(
            "删除已选中的 \(selectedLayerIDs.count) 个图层及其全部内容？",
            isPresented: $confirmingBatchDelete,
            titleVisibility: .visible
        ) {
            Button("删除选中图层", role: .destructive) {
                viewModel.deleteLayers(selectedLayerIDs)
                selectedLayerIDs.removeAll()
                isSelecting = false
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func toggleSelection(for layerID: UUID) {
        if selectedLayerIDs.contains(layerID) {
            selectedLayerIDs.remove(layerID)
        } else {
            selectedLayerIDs.insert(layerID)
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private var headerBar: some View {
        ZStack {
            Text("图层")
                .font(.headline)
            HStack(spacing: 8) {
                if isSelecting {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isSelecting = false
                            selectedLayerIDs.removeAll()
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 15, weight: .regular))
                            .foregroundStyle(.primary)
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(Color.secondary.opacity(0.10)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("返回")
                }
                Spacer()
                if isSelecting {
                    Button {
                        viewModel.mergeLayers(selectedLayerIDs)
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selectedLayerIDs.removeAll()
                            isSelecting = false
                        }
                    } label: {
                        MarkActionIcon(kind: .mergeLayers, size: 17)
                            .foregroundStyle(canMergeSelected ? Color.primary : Color.secondary.opacity(0.45))
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(Color.secondary.opacity(0.10)))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canMergeSelected)
                    .accessibilityLabel("合并选中图层")

                    Button {
                        confirmingBatchDelete = true
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 15, weight: .regular))
                            .foregroundStyle(canDeleteSelected ? Color.red : Color.secondary.opacity(0.45))
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(Color.secondary.opacity(0.10)))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canDeleteSelected)
                    .accessibilityLabel("删除选中图层")
                } else {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selectedLayerIDs.removeAll()
                            isSelecting = true
                        }
                    } label: {
                        Image(systemName: "pencil.line")
                            .font(.system(size: 15, weight: .regular))
                            .foregroundStyle(.primary)
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(Color.secondary.opacity(0.10)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("选择图层")

                    Button {
                        viewModel.addLayer()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 16, weight: .regular))
                            .foregroundStyle(.primary)
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(Color.secondary.opacity(0.10)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("新建图层")
                }
            }
        }
    }

    @ViewBuilder
    private func layerThumbnail(for layer: InkLayer) -> some View {
        LayerThumbnailView(viewModel: viewModel, page: viewModel.currentPage, layer: layer)
            .opacity(layer.visible ? max(0.25, layer.opacity) : 0.30)
    }

    private func layerRow(_ layer: InkLayer) -> some View {
        let active = !isSelecting && viewModel.ink.activeLayer.id == layer.id
        let isPicked = selectedLayerIDs.contains(layer.id)
        let primaryFG: Color = active ? .white : .primary
        let secondaryFG: Color = active ? Color.white.opacity(0.85) : .secondary

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: isSelecting ? 8 : 10) {
                if isSelecting {
                    Button {
                        toggleSelection(for: layer.id)
                    } label: {
                        Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 20, weight: .regular))
                            .foregroundStyle(isPicked ? Color.markAccent : Color.primary)
                            .frame(width: 30, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(LocalizedStringKey(isPicked ? "取消选择图层" : "选择图层")))
                }

                layerThumbnail(for: layer)
                    .frame(width: isSelecting ? 44 : 54, height: isSelecting ? 34 : 42)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(active ? Color.white.opacity(0.35) : Color.primary.opacity(0.14), lineWidth: 0.8)
                    )
                    .shadow(color: .black.opacity(0.07), radius: 2, y: 1)

                Text(layer.name)
                    .font((isSelecting ? Font.subheadline : Font.body).weight(active ? .medium : .regular))
                    .foregroundStyle(primaryFG)
                    .lineLimit(1)
                    .layoutPriority(1)

                Spacer(minLength: 4)

                HStack(spacing: 2) {
                    if !isSelecting {
                        Button {
                            var copy = layer
                            copy.locked.toggle()
                            viewModel.updateLayer(copy)
                        } label: {
                            Image(systemName: layer.locked ? "lock.fill" : "lock.open")
                                .font(.system(size: 14, weight: .regular))
                                .foregroundStyle(active ? (layer.locked ? Color.yellow : Color.white.opacity(0.85)) : (layer.locked ? Color.orange : Color.secondary))
                                .frame(width: 26, height: 28)
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        var copy = layer
                        copy.visible.toggle()
                        viewModel.updateLayer(copy)
                    } label: {
                        Image(systemName: layer.visible ? "eye" : "eye.slash")
                            .font(.system(size: 15, weight: .regular))
                            .foregroundStyle(layer.visible ? primaryFG : secondaryFG)
                            .frame(width: 26, height: 28)
                    }
                    .buttonStyle(.plain)

                    if !isSelecting {
                        Menu {
                        Button {
                            renamingLayer = layer
                            renameText = layer.name
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }
                        Button {
                            viewModel.duplicateLayer(layer)
                        } label: {
                            Label { Text("复制") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.duplicate, size: 18)) }
                        }
                        Button { viewModel.moveLayer(layer, up: true) } label: {
                            Label { Text("上移一层") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.moveUp, size: 18)) }
                        }
                        .disabled(viewModel.ink.layers.last?.id == layer.id)
                        Button { viewModel.moveLayer(layer, up: false) } label: {
                            Label { Text("下移一层") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.moveDown, size: 18)) }
                        }
                        .disabled(viewModel.ink.layers.first?.id == layer.id)
                        Divider()
                        Button(role: .destructive) {
                            clearingPageLayer = layer
                        } label: {
                            Label { Text("清除本页") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.clearPage, size: 18)) }
                        }
                        Button(role: .destructive) {
                            clearingAllLayer = layer
                        } label: {
                            Label { Text("清除全部页面") } icon: { Image(uiImage: MarkActionIcon.templateUIImage(.clearAllPages, size: 18)) }
                        }
                        if viewModel.ink.layers.count > 1 {
                            Button(role: .destructive) {
                                deletingLayer = layer
                            } label: {
                                Label("删除图层", systemImage: "trash")
                            }
                        }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 15, weight: .regular))
                                .foregroundStyle(primaryFG)
                                .frame(width: 26, height: 28)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 32, height: 34)
                            .contentShape(Rectangle())
                            .accessibilityLabel("拖拽排序")
                    }
                }
            }
            if active {
                HStack(spacing: 8) {
                    Text("不透明度")
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.88))
                    Slider(value: Binding(
                        get: { layer.opacity },
                        set: { value in
                            var copy = layer
                            copy.opacity = value
                            viewModel.updateLayer(copy)
                        }
                    ), in: 0.1...1)
                    .tint(.white)
                    Text("\(Int(layer.opacity * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.white.opacity(0.88))
                        .frame(width: 40, alignment: .trailing)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(active ? Color.markAccent : Color.secondary.opacity(0.06))
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if isSelecting {
                toggleSelection(for: layer.id)
            } else {
                viewModel.selectLayer(layer)
            }
        }
    }
}

private struct LayerRowBoundsKey: PreferenceKey {
    static var defaultValue: [UUID: CGRect] { [:] }
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// Pure local UIKit gesture host for LayersPanel:
/// - Left checkbox column vertical slide -> batch multi-select (blocks ScrollView scrolling via `require(toFail:)`)
/// - Right 3-bar handle vertical drag -> pure local in-panel layer reorder (NEVER creates a UIDragInteraction / system Split View!)
/// - Single tap anywhere on circle/row -> passes through cleanly to SwiftUI Button/onTapGesture.
private struct LayerPanelGestureHost: UIViewRepresentable {
    let enabled: Bool
    let orderedIDs: [UUID]
    let frames: [UUID: CGRect]
    let selection: Binding<Set<UUID>>
    let onReorderBegan: (UUID) -> Void
    let onReorderChanged: (UUID, CGFloat, CGFloat) -> Bool
    let onReorderEnded: () -> Void

    func makeUIView(context: Context) -> LayerPanelGestureView { LayerPanelGestureView() }

    func updateUIView(_ view: LayerPanelGestureView, context: Context) {
        view.isActiveMode = enabled
        view.orderedIDs = orderedIDs
        view.frames = frames
        view.readSelection = { selection.wrappedValue }
        view.writeSelection = { selection.wrappedValue = $0 }
        view.onReorderBegan = onReorderBegan
        view.onReorderChanged = onReorderChanged
        view.onReorderEnded = onReorderEnded
        if !enabled { view.cancelActiveGesture() }
    }

    static func dismantleUIView(_ view: LayerPanelGestureView, coordinator: ()) {
        view.detach()
    }
}

private final class LayerPanelGestureView: UIView, UIGestureRecognizerDelegate {
    private enum Mode { case none, sweepSelect, reorder }

    var isActiveMode = false
    var orderedIDs: [UUID] = []
    var frames: [UUID: CGRect] = [:]
    var readSelection: (() -> Set<UUID>)?
    var writeSelection: ((Set<UUID>) -> Void)?
    var onReorderBegan: ((UUID) -> Void)?
    var onReorderChanged: ((UUID, CGFloat, CGFloat) -> Bool)?
    var onReorderEnded: (() -> Void)?

    private weak var scroll: UIScrollView?
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan))
    private var mode: Mode = .none

    // Sweep-select state
    private var sweepAnchorIdx = 0
    private var sweepLastIdx: Int?
    private var sweepBaseSelection: Set<UUID> = []
    private var sweepTargetSelect = true

    // Local reorder state
    private var reorderID: UUID?
    private var reorderAnchorY: CGFloat = 0
    private var reorderRowInitialMidY: CGFloat = 0

    private var edgeScrollLink: CADisplayLink?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        detach()
        guard window != nil else { return }
        var parent = superview
        while let v = parent {
            if let s = v as? UIScrollView {
                scroll = s
                pan.maximumNumberOfTouches = 1
                pan.delegate = self
                s.addGestureRecognizer(pan)
                s.panGestureRecognizer.require(toFail: pan)
                break
            }
            parent = v.superview
        }
    }

    func detach() {
        cancelActiveGesture()
        scroll?.removeGestureRecognizer(pan)
        scroll = nil
    }

    func cancelActiveGesture() {
        stopEdgeScroll()
        if mode == .reorder { onReorderEnded?() }
        mode = .none
        reorderID = nil
        sweepLastIdx = nil
    }

    private func hitRow(at point: CGPoint) -> (index: Int, id: UUID, rect: CGRect)? {
        for (idx, id) in orderedIDs.enumerated() {
            if let rect = frames[id], rect.insetBy(dx: -4, dy: -5).contains(point) {
                return (idx, id, rect)
            }
        }
        return nil
    }

    private func nearestRowIndex(atY y: CGFloat) -> Int? {
        var bestIdx: Int?
        var bestDist = CGFloat.greatestFiniteMagnitude
        for (idx, id) in orderedIDs.enumerated() {
            guard let rect = frames[id] else { continue }
            if y >= rect.minY - 5 && y <= rect.maxY + 5 { return idx }
            let d = abs(rect.midY - y)
            if d < bestDist {
                bestDist = d
                bestIdx = idx
            }
        }
        return bestIdx
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pan else { return super.gestureRecognizerShouldBegin(gestureRecognizer) }
        guard isActiveMode, !orderedIDs.isEmpty else { return false }
        let delta = pan.translation(in: self)
        let current = pan.location(in: self)
        let origin = CGPoint(x: current.x - delta.x, y: current.y - delta.y)
        guard let hit = hitRow(at: origin) else { return false }

        // Left checkbox column -> claim for vertical sweep multi-selection (never scrolls list)
        if origin.x - hit.rect.minX <= 54 {
            mode = .sweepSelect
            sweepAnchorIdx = hit.index
            return true
        }
        // Right 3-bar handle -> claim for pure local layer reorder (never triggers Split View)
        if hit.rect.maxX - origin.x <= 48 {
            mode = .reorder
            reorderID = hit.id
            reorderAnchorY = origin.y
            reorderRowInitialMidY = hit.rect.midY
            return true
        }
        return false
    }

    @objc private func handlePan() {
        switch mode {
        case .sweepSelect:
            handleSweepPan()
        case .reorder:
            handleReorderPan()
        case .none:
            break
        }
    }

    private func handleSweepPan() {
        switch pan.state {
        case .began:
            let base = readSelection?() ?? []
            sweepBaseSelection = base
            if orderedIDs.indices.contains(sweepAnchorIdx) {
                sweepTargetSelect = !base.contains(orderedIDs[sweepAnchorIdx])
            }
            sweepLastIdx = nil
            startEdgeScroll()
            applySweep(atY: pan.location(in: self).y)
        case .changed:
            applySweep(atY: pan.location(in: self).y)
        case .ended:
            applySweep(atY: pan.location(in: self).y)
            stopEdgeScroll()
            mode = .none
            sweepLastIdx = nil
        default:
            writeSelection?(sweepBaseSelection)
            stopEdgeScroll()
            mode = .none
            sweepLastIdx = nil
        }
    }

    private func applySweep(atY y: CGFloat) {
        guard let hitIdx = nearestRowIndex(atY: y), hitIdx != sweepLastIdx else { return }
        sweepLastIdx = hitIdx
        let lo = min(sweepAnchorIdx, hitIdx)
        let hi = max(sweepAnchorIdx, hitIdx)
        var next = sweepBaseSelection
        for i in lo...hi where orderedIDs.indices.contains(i) {
            if sweepTargetSelect {
                next.insert(orderedIDs[i])
            } else {
                next.remove(orderedIDs[i])
            }
        }
        writeSelection?(next)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func handleReorderPan() {
        guard let id = reorderID else { cancelActiveGesture(); return }
        switch pan.state {
        case .began:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            onReorderBegan?(id)
            startEdgeScroll()
            updateReorderPosition()
        case .changed:
            updateReorderPosition()
        default:
            stopEdgeScroll()
            onReorderEnded?()
            mode = .none
            reorderID = nil
        }
    }

    private func updateReorderPosition() {
        guard let id = reorderID else { return }
        let curY = pan.location(in: self).y
        let deltaY = curY - reorderAnchorY
        let currentFrameMidY = frames[id]?.midY ?? reorderRowInitialMidY
        let visualMidY = currentFrameMidY + deltaY
        let swapped = onReorderChanged?(id, visualMidY, deltaY) ?? false
        if swapped {
            reorderAnchorY = curY
            if let updatedRect = frames[id] {
                reorderRowInitialMidY = updatedRect.midY
            }
        }
    }

    private func startEdgeScroll() {
        guard edgeScrollLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(edgeScrollTick))
        link.add(to: .main, forMode: .common)
        edgeScrollLink = link
    }

    private func stopEdgeScroll() {
        edgeScrollLink?.invalidate()
        edgeScrollLink = nil
    }

    @objc private func edgeScrollTick() {
        guard let scroll, let link = edgeScrollLink, mode != .none else { return }
        let yInScroll = pan.location(in: scroll).y - scroll.bounds.minY
        let edgeZone: CGFloat = 42
        var speed: CGFloat = 0
        if yInScroll < edgeZone {
            speed = -min(1, max(0, (edgeZone - yInScroll) / edgeZone))
        } else if yInScroll > scroll.bounds.height - edgeZone {
            speed = min(1, max(0, (yInScroll - (scroll.bounds.height - edgeZone)) / edgeZone))
        }
        guard abs(speed) > 0.01 else { return }
        let dt = CGFloat(min(0.05, max(0.004, link.targetTimestamp - link.timestamp)))
        let lower = -scroll.adjustedContentInset.top
        let upper = max(lower, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
        let nextY = min(upper, max(lower, scroll.contentOffset.y + speed * 420 * dt))
        guard abs(nextY - scroll.contentOffset.y) > 0.2 else { return }
        scroll.contentOffset.y = nextY
        if mode == .sweepSelect {
            applySweep(atY: pan.location(in: self).y)
        } else if mode == .reorder {
            updateReorderPosition()
        }
    }
}

private struct LayerThumbnailView: View {
    @ObservedObject var viewModel: EditorViewModel
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(NightPaper.enabledKey) private var nightPaperEnabled = true
    @AppStorage(NightPaper.grayKey) private var nightPaperGray = NightPaper.defaultGray
    let page: Int
    let layer: InkLayer
    @State private var rendered: (key: String, image: UIImage)?

    var body: some View {
        let _ = nightPaperGray
        let useNight = (colorScheme == .dark) && nightPaperEnabled
        let viewport = viewModel.currentVisibleRect(for: page)
        let vpSig = viewModel.layerViewportSignature(for: viewport)
        let key = "\(viewModel.pageID(for: page).uuidString)-\(layer.id.uuidString)-\(viewModel.previewRevision(for: page))-\(vpSig)"
        let exact = (rendered?.key == key ? rendered?.image : nil)
            ?? viewModel.cachedLayerThumbnail(page: page, layerID: layer.id, viewportRect: viewport)
        let displayImage = exact
            ?? rendered?.image
            ?? viewModel.latestLayerThumbnail(page: page, layerID: layer.id)
        return ZStack {
            useNight ? NightPaper.backgroundColor : Color.white
            if let displayImage {
                Image(uiImage: useNight ? NightPaper.image(displayImage) : displayImage)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            }
        }
        .task(id: key) {
            if let exact {
                if rendered?.key != key { rendered = (key, exact) }
                return
            }
            await Task.yield()
            guard !Task.isCancelled,
                  let next = await viewModel.renderLayerThumbnail(page: page, layerID: layer.id, viewportRect: viewport),
                  !Task.isCancelled else { return }
            rendered = (key, next)
        }
    }
}

// MARK: - Color Palette Panel

struct PalettePanel: View {
    @ObservedObject var viewModel: EditorViewModel
    var editingSlotIndex: Int? = nil
    var onStartEyedropper: (() -> Void)? = nil
    @State private var pendingHex: String?
    @State private var hexText = ""

    private let palette: [String] = [
        "#1C1C1E", "#48484A", "#8E8E93", "#C7C7CC", "#F2F2F7", "#FFFFFF",
        "#FF3B30", "#FF6482", "#FF9500", "#FFCC00", "#FFD60A", "#A2845E",
        "#34C759", "#30D158", "#00C7BE", "#64D2FF", "#0A84FF", "#0A5CFF",
        "#5E5CE6", "#BF5AF2", "#FF375F", "#AC8E68", "#7D4A21", "#0F5132"
    ]
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 6)

    private var tool: ToolKind { viewModel.settings.selectedTool }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        if editingSlotIndex != nil {
                            Text("编辑 \(L10n(tool.title)) 颜色")
                                .font(.headline)
                        } else {
                            Text("\(L10n(tool.title)) 调色盘")
                                .font(.headline)
                        }
                        Text("各工具色板独立保存，可拖拽工具栏圆点排序")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Circle()
                        .fill(Color.markSample(viewModel.settings.colorHex(for: tool)))
                        .frame(width: 26, height: 26)
                        .overlay(Circle().stroke(Color.secondary.opacity(0.3)))
                    Text(viewModel.settings.colorHex(for: tool).uppercased())
                        .font(.subheadline.monospaced())
                        .foregroundStyle(.secondary)
                }

                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(palette, id: \.self) { hex in
                        colorDot(hex, size: 36)
                    }
                }

                if !viewModel.settings.recentColors.isEmpty {
                    Text("最近使用")
                        .font(.subheadline.weight(.semibold))
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(viewModel.settings.recentColors.prefix(8), id: \.self) { hex in
                                colorDot(hex, size: 30)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                Divider()

                HStack(spacing: 10) {
                    ColorPicker("自定义颜色", selection: Binding(
                        get: { Color(hex: viewModel.settings.colorHex(for: tool)) },
                        set: { color in
                            let hex = color.hexString
                            pendingHex = hex
                            if let slot = editingSlotIndex {
                                viewModel.settings.replaceSwatch(at: slot, with: hex, for: tool)
                            } else {
                                viewModel.settings.setColorHex(hex, for: tool)
                            }
                        }
                    ), supportsOpacity: false)
                    .font(.subheadline)

                    if let onStartEyedropper {
                        Button {
                            onStartEyedropper()
                        } label: {
                            Label("吸取", systemImage: "eyedropper")
                                .font(.subheadline.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(Color.secondary.opacity(0.14)))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.markAccent)
                        .accessibilityLabel("吸取屏幕颜色")
                    }
                }
                HStack(spacing: 10) {
                    Text("#")
                        .foregroundStyle(.secondary)
                    TextField("RRGGBB", text: $hexText)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.characters)
                    Button("应用") {
                        let cleaned = hexText
                            .trimmingCharacters(in: .whitespaces)
                            .replacingOccurrences(of: "#", with: "")
                        if cleaned.count == 6,
                           cleaned.allSatisfy({ $0.isHexDigit }) {
                            pick("#" + cleaned.uppercased())
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(16)
        }
        .onDisappear {
            if let pendingHex { pick(pendingHex) }
        }
    }

    private func colorDot(_ hex: String, size: CGFloat) -> some View {
        let selected = viewModel.settings.colorHex(for: tool).uppercased() == hex
        return Button { pick(hex) } label: {
            Circle()
                .fill(Color.markSample(hex))
                .frame(width: size, height: size)
                .overlay(
                    Circle().stroke(
                        selected ? Color.markAccent : Color.secondary.opacity(0.25),
                        lineWidth: selected ? 3 : 1))
        }
        .accessibilityLabel("颜色 \(hex)")
    }

    private func pick(_ hex: String) {
        pendingHex = nil
        if let slot = editingSlotIndex {
            viewModel.settings.replaceSwatch(at: slot, with: hex, for: tool)
        } else {
            viewModel.settings.addSwatch(hex, for: tool)
        }
        var recent = viewModel.settings.recentColors
        recent.removeAll { $0.uppercased() == hex.uppercased() }
        recent.insert(hex.uppercased(), at: 0)
        viewModel.settings.recentColors = Array(recent.prefix(12))
    }
}

private struct PageDeletedToastView: View {
    let count: Int
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "trash.fill")
                .font(.caption.weight(.semibold))
            Text(L10nFormat("已删除 %d 页", count))
                .font(.subheadline.weight(.semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.red, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: Color.red.opacity(0.28), radius: 10, y: 4)
        .allowsHitTesting(false)
    }
}

private struct PageOverview: View {
    @ObservedObject var model: EditorViewModel
    let jump: (EditorViewModel.OverviewJump)->Void
    let actions: (Int, UUID, Bool, @escaping (Int) -> Void) -> AnyView
    @Environment(\.dismiss) private var dismiss
    @State private var markedOnly = false
    @State private var selecting = false
    @State private var chosen = Set<Int>()
    @State private var query = ""
    @State private var contentHits:[EditorViewModel.SearchHit] = []
    @State private var searchedTerm = ""
    @State private var matches = Set<Int>()
    @State private var busy = false
    @State private var gridTileFrames: [Int: CGRect] = [:]
    @State private var deletedToast: (id: UUID, count: Int)? = nil

    private func showDeletedToast(count: Int) {
        guard count > 0 else { return }
        let token = UUID()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            deletedToast = (token, count)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            guard deletedToast?.id == token else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                deletedToast = nil
            }
        }
    }

    private var pages: [Int] {
        let bookmarks = Set(model.ink.bookmarks.map(\.page))
        return (0..<model.pageCount).filter { page in
            (!markedOnly || bookmarks.contains(page)) && (query.isEmpty || matches.contains(page))
        }
    }

    var body: some View {
        VStack(spacing:12) {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName:"arrow.down.right.and.arrow.up.left").frame(width:44,height:44)
                }.accessibilityLabel("返回侧栏").liquidGlass(cornerRadius:22)
                Spacer()
                Button(LocalizedStringKey(selecting ? "完成" : "选择")) {
                    selecting.toggle()
                    chosen.removeAll()
                }.padding(.horizontal,16).frame(height:44).liquidGlass(cornerRadius:22)
            }.overlay {
                if selecting {
                    Text("已选 \(chosen.count) 页").font(.headline)
                } else {
                    Text("页面").font(.headline)
                }
            }
            HStack {
                Menu {
                    Button("所有页面") { markedOnly = false }
                    Button("书签页面") { markedOnly = true }
                } label: {
                    HStack { Text(LocalizedStringKey(markedOnly ? "书签页面" : "所有页面")); Image(systemName:"chevron.down") }
                }.font(.headline)
                Spacer()
                if busy { ProgressView() }
                HStack {
                    Image(systemName:"magnifyingglass")
                    TextField("搜索页码或内容",text:$query)
                    if !query.isEmpty { Button { query = "" } label: { Image(systemName:"xmark.circle.fill") } }
                }.foregroundStyle(.secondary).padding(12).frame(maxWidth:280)
                    .background(Color(uiColor:.systemBackground),in:Capsule())
            }
            ScrollViewReader { proxy in
                ScrollView {
                    let entries = pages.map { PageListEntry(page: $0, id: model.pageID(for: $0)) }
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:170),spacing:22)],spacing:22) {
                        ForEach(entries) { entry in
                            let page = entry.page
                            tile(page, pageID: entry.id)
                                .sweepItem(page,enabled:selecting)
                                .modifier(PageDragItemModifier(model: model, page: page, chosen: chosen,
                                                               coordinateSpaceName: "gridPageReorder"))
                        }
                    }
                    .coordinateSpace(name: "gridPageReorder")
                    .onPreferenceChange(PageTileFrameKey.self) { gridTileFrames = $0 }
                    .overlay {
                        PageInsertionIndicator(frames: gridTileFrames, isGrid: true)
                    }
                    .onDrop(of: [PageDragContext.typeIdentifier],
                            delegate: PageContainerDropReceiver(model: model, frames: gridTileFrames, isGrid: true) { moved in
                                chosen = selecting ? moved : []
                            })
                    .animation(.spring(response: 0.32, dampingFraction: 0.86), value: model.pageIDs)
                    .padding(.horizontal,20).padding(.vertical,4)
                    .sweepSelection(pages,selection:$chosen,enabled:selecting)
                    if pages.isEmpty && !busy { Text("没有匹配页面").foregroundStyle(.secondary) }
                }.onAppear { proxy.scrollTo(model.pageID(for: model.currentPage), anchor: .center) }
            }
            if selecting {
                HStack(spacing:28) {
                    Button("全选") { chosen.formUnion(pages) }
                    Button("取消全选") { chosen.removeAll() }
                    Button("添加书签") {
                        for p in chosen.sorted() where !model.ink.bookmarks.contains(where:{$0.page == p}) {
                            model.toggleBookmark(page:p)
                        }
                    }.disabled(chosen.isEmpty)
                    Button(role: .destructive) {
                        let validSorted = chosen.filter { $0 >= 0 && $0 < model.pageCount }.sorted(by: >)
                        guard !validSorted.isEmpty, model.pageCount > 1 else { return }
                        let maxDeletable = model.pageCount - 1
                        let targets = Array(validSorted.prefix(maxDeletable))
                        let before = model.pageCount
                        for idx in targets {
                            model.deletePage(at: idx)
                        }
                        let deleted = max(0, before - model.pageCount)
                        chosen.removeAll()
                        if deleted > 0 {
                            showDeletedToast(count: deleted)
                        }
                    } label: {
                        Text("删除")
                            .foregroundStyle(.red)
                    }
                    .disabled(chosen.isEmpty || model.pageCount <= 1)
                }.padding(12)
            }
        }.padding(.horizontal,16).padding(.top,8)
        .background(Color(uiColor:.systemGroupedBackground)).tint(.primary)
        .overlay(alignment: .bottom) {
            if let toast = deletedToast {
                PageDeletedToastView(count: toast.count)
                    .padding(.bottom, selecting ? 62 : 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: deletedToast?.id)
        .task(id:model.pageSession.uuidString + query) {
            let term = query.trimmingCharacters(in:.whitespacesAndNewlines)
            contentHits = []
            searchedTerm = term
            busy = !term.isEmpty
            matches = Set((0..<model.pageCount).filter { String($0+1) == term })
            guard !term.isEmpty else { matches = Set(0..<model.pageCount); return }
            try? await Task.sleep(nanoseconds:250_000_000)
            guard !Task.isCancelled else { return }
            let generation = model.searchGeneration
            contentHits = model.searchText(term)
            matches.formUnion(contentHits.map(\.page))
            await SearchView.collectMatches(model,keyword:term,generation:generation) { batch in
                guard !batch.isEmpty else { return }
                contentHits += batch
                matches.formUnion(batch.map(\.page))
            }
            guard !Task.isCancelled else { return }
            busy = false
        }
    }

    private func tile(_ page:Int, pageID: UUID) -> some View {
        let marked = model.ink.bookmarks.contains { $0.page == page }
        let selected = selecting ? chosen.contains(page) : model.currentPage == page
        return VStack(spacing:5) {
            Button {
                if selecting {
                    if !chosen.insert(page).inserted { chosen.remove(page) }
                } else {
                    guard searchedTerm == query.trimmingCharacters(in:.whitespacesAndNewlines) else { return }
                    jump(.init(page:page,keyword:searchedTerm,hits:contentHits,complete:!busy,session:model.pageSession))
                }
            } label: {
                PagePreview(model: model, page: page, maxDimension: 640)
                    .frame(maxWidth:.infinity).background(Color(uiColor:.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius:6))
                    .overlay(RoundedRectangle(cornerRadius:6).strokeBorder(selected ? Color.teal : Color.secondary.opacity(0.45),lineWidth:selected ? 3 : 1))
            }.buttonStyle(.plain)
            .overlay(alignment:.topTrailing) {
                Button { model.toggleBookmark(page:page) } label: {
                    Image(systemName:marked ? "bookmark.fill" : "bookmark").font(.title2).foregroundStyle(marked ? Color.markAccent : Color.primary).frame(width:36,height:36).background(.regularMaterial,in:Circle())
                }
            }
            .overlay(alignment:.bottomLeading) {
                if !selecting {
                    Menu { actions(page, pageID, marked) { deleted in showDeletedToast(count: deleted) } } label: {
                        Image(systemName:"ellipsis.circle").font(.title2).foregroundStyle(.black).background(.white,in:Circle()).frame(width:40,height:40)
                    }
                    .id("\(pageID.uuidString)-\(page)-\(model.pageSession.uuidString)")
                } else if selected {
                    Image(systemName:"checkmark.circle.fill").font(.title).foregroundStyle(.teal).padding(6).allowsHitTesting(false)
                }
            }
            Text(String(page+1)).font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct PageDrag: Codable {
    let session: UUID
    let pages: [Int]
}

private final class PageDragContext: ObservableObject {
    static let shared = PageDragContext()
    static let typeIdentifier = "com.lou.inkpage.page-order"
    var activeDrag: PageDrag?
    /// Canonical single insertion slot in `0...pageCount`.
    /// Observed ONLY by `PageInsertionIndicator` so individual page tiles never re-evaluate during drag!
    @Published var insertionSlot: Int?
    var lastValidSlot: Int?
}

private struct PageTileFrameKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// Container-level unified DropDelegate: computes nearest slot directly from container coordinates,
/// eliminating grid gutter dead zones, negative-padding overlap jitter, and spurious `.cancel` snap-backs.
private struct PageContainerDropReceiver: DropDelegate {
    let model: EditorViewModel
    let frames: [Int: CGRect]
    let isGrid: Bool
    var onMove: (Set<Int>) -> Void = { _ in }

    private func resolvedMove(for slot: Int) -> (sources: IndexSet, destination: Int)? {
        guard let drag = PageDragContext.shared.activeDrag,
              drag.session == model.pageSession,
              drag.pages.allSatisfy({ (0..<model.pageCount).contains($0) }),
              (0...model.pageCount).contains(slot) else { return nil }
        let sources = IndexSet(drag.pages)
        guard !sources.isEmpty else { return nil }
        let destination = slot - sources.count(in: 0..<slot)
        var order = (0..<model.pageCount).filter { !sources.contains($0) }
        order.insert(contentsOf: sources, at: destination)
        if order.elementsEqual(0..<model.pageCount) { return nil }
        return (sources, destination)
    }

    private func nearestTile(to point: CGPoint) -> (page: Int, rect: CGRect)? {
        var best: (page: Int, rect: CGRect, dist2: CGFloat)?
        for (page, rect) in frames {
            let cx = min(max(point.x, rect.minX), rect.maxX)
            let cy = min(max(point.y, rect.minY), rect.maxY)
            let dx = point.x - cx
            let dy = point.y - cy
            let d2 = dx * dx + dy * dy
            if let current = best {
                if d2 < current.dist2 {
                    best = (page, rect, d2)
                }
            } else {
                best = (page, rect, d2)
            }
        }
        return best.map { ($0.page, $0.rect) }
    }

    private func targetSlot(for info: DropInfo) -> Int? {
        guard let hit = nearestTile(to: info.location) else { return nil }
        let rawSlot: Int
        if isGrid {
            rawSlot = info.location.x < hit.rect.midX ? hit.page : hit.page + 1
        } else {
            rawSlot = info.location.y < hit.rect.midY ? hit.page : hit.page + 1
        }
        if resolvedMove(for: rawSlot) != nil { return rawSlot }
        if let drag = PageDragContext.shared.activeDrag, !drag.pages.contains(hit.page) {
            let flipped = rawSlot == hit.page ? hit.page + 1 : hit.page
            if resolvedMove(for: flipped) != nil { return flipped }
        }
        return nil
    }

    func validateDrop(info: DropInfo) -> Bool {
        PageDragContext.shared.activeDrag?.session == model.pageSession &&
            info.hasItemsConforming(to: [PageDragContext.typeIdentifier])
    }

    func dropEntered(info: DropInfo) {
        _ = dropUpdated(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard validateDrop(info: info) else { return DropProposal(operation: .cancel) }
        if let slot = targetSlot(for: info) {
            PageDragContext.shared.lastValidSlot = slot
            if PageDragContext.shared.insertionSlot != slot {
                PageDragContext.shared.insertionSlot = slot
            }
            return DropProposal(operation: .move)
        }
        // Keep returning `.move` while inside the container so UIKit doesn't prematurely cancel
        // a fast drop near a gutter or dragged-tile edge.
        if PageDragContext.shared.insertionSlot != nil {
            PageDragContext.shared.insertionSlot = nil
        }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        PageDragContext.shared.insertionSlot = nil
    }

    func performDrop(info: DropInfo) -> Bool {
        let slot = targetSlot(for: info) ?? PageDragContext.shared.lastValidSlot
        PageDragContext.shared.insertionSlot = nil
        PageDragContext.shared.lastValidSlot = nil
        defer { PageDragContext.shared.activeDrag = nil }
        guard let slot, let move = resolvedMove(for: slot) else { return false }
        guard model.movePages(move.sources, to: move.destination) else { return false }
        onMove(Set(move.destination..<(move.destination + move.sources.count)))
        return true
    }
}

private struct PageListEntry: Identifiable {
    let page: Int
    let id: UUID
}

private struct DragPageItem: Identifiable {
    let id: Int
}

/// Lightweight per-tile drag initiator + frame reporter.
/// Does NOT observe `PageDragContext` and attaches NO per-tile `.onDrop`, keeping drag hover 120fps smooth.
private struct PageDragItemModifier: ViewModifier {
    let model: EditorViewModel
    let page: Int
    let chosen: Set<Int>
    let coordinateSpaceName: String
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(NightPaper.enabledKey) private var nightPaperEnabled = true
    @AppStorage(NightPaper.grayKey) private var nightPaperGray = NightPaper.defaultGray

    func body(content: Content) -> some View {
        let _ = nightPaperGray
        let useNight = (colorScheme == .dark) && nightPaperEnabled
        let cardBG = useNight
            ? NightPaper.backgroundColor
            : (colorScheme == .dark ? Color(uiColor: .secondarySystemBackground) : Color.white)
        let group = chosen.contains(page) ? chosen.sorted() : [page]
        return content
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: PageTileFrameKey.self,
                        value: [page: proxy.frame(in: .named(coordinateSpaceName))]
                    )
                }
            }
            .contentShape(Rectangle())
            .onDrag {
                PageDragContext.shared.activeDrag = PageDrag(session: model.pageSession, pages: group)
                PageDragContext.shared.insertionSlot = nil
                PageDragContext.shared.lastValidSlot = nil
                let data = (try? JSONEncoder().encode(PageDrag(session: model.pageSession, pages: group))) ?? Data()
                return NSItemProvider(item: data as NSData, typeIdentifier: PageDragContext.typeIdentifier)
            } preview: {
                let ordered = [page] + group.filter { $0 != page }
                let deck = ordered.prefix(3).map { DragPageItem(id: $0) }
                StackedDragDeck(items: deck, totalCount: group.count, cardSize: CGSize(width: 124, height: 162)) { entry, isFront in
                    ZStack(alignment: .topLeading) {
                        Group {
                            if let cached = model.cachedPreview(entry.id, maxDimension: 260) {
                                Image(uiImage: useNight ? NightPaper.image(cached) : cached)
                                    .resizable()
                                    .scaledToFit()
                            } else {
                                cardBG
                            }
                        }
                        .frame(width: 124, height: 162)
                        .background(cardBG)
                        if group.count > 1 && isFront {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(.teal)
                                .background(colorScheme == .dark ? Color(uiColor: .systemBackground) : .white, in: Circle())
                                .padding(6)
                        }
                    }
                }
                .environment(\.colorScheme, colorScheme)
                .preferredColorScheme(colorScheme)
            }
    }
}

/// Single container-level overlay rendering the teal insertion indicator bar.
private struct PageInsertionIndicator: View {
    let frames: [Int: CGRect]
    let isGrid: Bool
    @ObservedObject private var dragContext = PageDragContext.shared

    var body: some View {
        if let slot = dragContext.insertionSlot, let bar = indicatorGeometry(for: slot) {
            Group {
                if isGrid {
                    VStack(spacing: 0) {
                        Circle().frame(width: 10, height: 10)
                        Capsule().frame(width: 2.5)
                    }
                    .frame(width: 10, height: bar.length)
                } else {
                    HStack(spacing: 0) {
                        Circle().frame(width: 10, height: 10)
                        Capsule().frame(height: 2.5)
                    }
                    .frame(width: bar.length, height: 10)
                }
            }
            .foregroundStyle(Color.teal)
            .position(bar.center)
            .allowsHitTesting(false)
        }
    }

    private func indicatorGeometry(for slot: Int) -> (center: CGPoint, length: CGFloat)? {
        if let after = frames[slot] {
            if isGrid {
                let x: CGFloat
                if let before = frames[slot - 1], abs(before.midY - after.midY) < after.height * 0.5 {
                    x = (before.maxX + after.minX) * 0.5
                } else {
                    x = after.minX - 11
                }
                return (CGPoint(x: x, y: after.midY), max(40, after.height))
            } else {
                let y = frames[slot - 1].map { ($0.maxY + after.minY) * 0.5 } ?? (after.minY - 7)
                return (CGPoint(x: after.midX, y: y), max(60, after.width))
            }
        } else if let before = frames[slot - 1] {
            if isGrid {
                return (CGPoint(x: before.maxX + 11, y: before.midY), max(40, before.height))
            } else {
                return (CGPoint(x: before.midX, y: before.maxY + 7), max(60, before.width))
            }
        }
        return nil
    }
}

private struct PagePreview: View {
    let model: EditorViewModel
    let page: Int
    var maxDimension: CGFloat = 520
    @State private var rendered: (key: String, image: UIImage)?
    var body: some View {
        let size = model.previewArea(page).size
        let key = "\(model.pageID(for: page).uuidString)-\(model.previewRevision(for: page))-\(Int(maxDimension.rounded()))"
        let exact = (rendered?.key == key ? rendered?.image : nil)
            ?? model.cachedPreview(page, maxDimension: maxDimension)
        let displayImage = exact
            ?? rendered?.image
            ?? model.latestAvailablePreview(page, maxDimension: maxDimension)
        return Color.secondary.opacity(0.08)
            .aspectRatio(max(1, size.width) / max(1, size.height), contentMode: .fit)
            .overlay {
                if let displayImage { PaperPreview(source: displayImage).scaledToFit() }
            }
            .task(id: key) {
                if let exact {
                    if rendered?.key != key { rendered = (key, exact) }
                    return
                }
                await Task.yield()
                guard !Task.isCancelled, let next = await model.searchPreview(page: page, maxDimension: maxDimension),
                      !Task.isCancelled else { return }
                rendered = (key, next)
            }
    }
}

// MARK: - Export Options (Centered Page Thumbnails + Synced Range Text & Manual Checkboxes)

struct ExportOptionsView: View {
    @ObservedObject var viewModel: EditorViewModel
    var initialPages: [Int]? = nil
    var onExport: ([URL]) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var selectedPages: Set<Int> = []
    @State private var rangeText: String = ""
    @State private var isEditingRangeText: Bool = false
    @FocusState private var rangeFieldFocused: Bool

    private enum ExportFormat: Int, CaseIterable, Identifiable {
        case pdf = 0
        case png = 1
        case mark = 2
        case ntb = 3
        var id: Int { rawValue }
        var title: String {
            switch self {
            case .pdf: return "PDF"
            case .png: return "PNG"
            case .mark: return "Markable (.mark)"
            case .ntb: return "Notability (.ntb)"
            }
        }
    }

    @State private var includeNotes = true
    @State private var includeTape = false
    @State private var includeBackground = true
    @State private var exportFormat: ExportFormat = .pdf
    @State private var includeAudio = false
    @State private var audioAsMP3 = true
    @State private var isExporting = false
    @State private var showExportProgressOverlay = false
    @State private var exportProgress: Double = 0.0
    @State private var exportStageText: String = L10n("正在准备导出...")
    @State private var exportSessionID = UUID()

    private let tealAccent = Color.markAccent
    private var audioCount: Int { viewModel.audioRecordingCount }
    @State private var picking = false
    @State private var original: Set<Int> = []
    @State private var initialized = false
    private var allPages: Set<Int> { Set(0..<viewModel.pageCount) }
    private var allSelected: Bool { selectedPages.count == viewModel.pageCount }

    var body: some View {
        NavigationStack {
            Group {
                if picking { pagePicker } else { options }
            }
            .navigationTitle(picking ? L10nFormat("已选 %d/%d", selectedPages.count, viewModel.pageCount) : L10n("导出为……"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        if picking { applySelection(original); picking = false } else { dismiss() }
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("取消")
                    .disabled(isExporting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        if picking { applySelection(selectedPages); picking = false } else { runExport() }
                    } label: {
                        if isExporting {
                            ProgressView()
                        } else {
                            Image(systemName: picking ? "checkmark" : "square.and.arrow.up")
                        }
                    }
                    .prominentGlassToolbarButton(tint: Color.markButton)
                    .accessibilityLabel(Text(LocalizedStringKey(picking ? "确认选页" : "导出")))
                    .disabled(isExporting || selectedPages.isEmpty)
                }
            }
        }
        .tint(tealAccent)
        .overlay {
            if showExportProgressOverlay {
                NotabilityExportProgressOverlay(
                    progress: exportProgress,
                    stageText: exportStageText,
                    accentColor: tealAccent
                )
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                .zIndex(50)
            }
        }
        .onAppear {
            guard !initialized else { return }
            initialized = true
            if let initialPages, !initialPages.isEmpty {
                let valid = Set(initialPages.filter { $0 >= 0 && $0 < viewModel.pageCount })
                applySelection(valid.isEmpty ? (viewModel.item.isWhiteboard ? [0] : allPages) : valid)
            } else {
                applySelection(viewModel.item.isWhiteboard ? [0] : allPages)
            }
        }
    }

    private var options: some View {
        Form {
            Section {
                Picker(selection: $exportFormat) {
                    ForEach(ExportFormat.allCases) { fmt in
                        Text(LocalizedStringKey(fmt.title)).tag(fmt)
                    }
                } label: { Label("格式", systemImage: "doc") }
            } header: {
                Text("文件格式")
            } footer: {
                if exportFormat == .mark {
                    Text("Markable 原生 .mark 格式：无损保存全部矢量笔迹、图层、文本框、图片、白板与原 PDF，重新导入后可继续编辑。")
                } else if exportFormat == .ntb {
                    Text("Notability 通用 .ntb 格式：保留矢量笔迹、形状、胶带、文本框、图片、PDF 底图、白板与同步录音，可在 Notability 与 Markable 之间互导编辑。")
                }
            }
            Section("更多选项") {
                if exportFormat != .mark {
                    Toggle(isOn: $includeBackground) { Label("包含背景文件", systemImage: "square.grid.3x3") }
                    Toggle(isOn: $includeNotes) { Label("包含手写与批注", systemImage: "pencil.tip") }
                    Toggle(isOn: $includeTape) {
                        Label {
                            Text("包含胶带")
                        } icon: {
                            TapeToolIcon(bodyColor: tealAccent, accentColor: tealAccent, isDark: false)
                                .frame(width: 22, height: 22)
                        }
                    }
                }
                if audioCount > 0 {
                    Toggle(isOn: $includeAudio) { Label("包含录音", systemImage: "mic") }
                    if includeAudio {
                        if exportFormat != .ntb {
                            Picker("录音格式", selection: $audioAsMP3) {
                                Text("MP3").tag(true)
                                Text("M4A").tag(false)
                            }
                        }
                        Text(LocalizedStringKey(exportFormat == .ntb
                             ? "同步录音将直接内嵌在 .ntb 文件中"
                             : (exportFormat == .mark
                                ? ".mark 文件与录音将一起打包为 ZIP 压缩包"
                                : "文档与录音将打包为 ZIP")))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if exportFormat != .mark && !viewModel.item.isWhiteboard && viewModel.pageCount > 1 {
                    Button {
                        original = selectedPages
                        picking = true
                    } label: {
                        HStack {
                            Label("页面范围", systemImage: "rectangle.stack")
                            Spacer()
                            if allSelected {
                                Text("全部").lineLimit(1)
                            } else {
                                Text(verbatim: rangeText).lineLimit(1)
                            }
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }.foregroundStyle(.primary)
                    }
                }
            }
        }
        .environment(\.defaultMinListRowHeight, 52)
        .disabled(isExporting)
        .onChange(of: exportFormat) { fmt in
            if fmt == .ntb {
                includeTape = true
                if audioCount > 0 { includeAudio = true }
            }
        }
    }

    private var pagePicker: some View {
        VStack(spacing: 0) {
            HStack {
                Text("页面").bold()
                TextField("1-3, 5", text: Binding(get: { rangeText }, set: {
                    rangeText = $0
                    selectedPages = Self.parsePageRange($0, maxPage: viewModel.pageCount)
                })).focused($rangeFieldFocused).keyboardType(.numbersAndPunctuation)
                Button { applySelection([]) } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }.accessibilityLabel("清空选择")
            }.padding().background(Color(.systemBackground))
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 3), spacing: 18) {
                        ForEach(0..<viewModel.pageCount, id: \.self) { page in
                            exportThumbnailCard(page: page)
                                .sweepItem(page)
                                .id(page)
                        }
                    }.padding()
                    .sweepSelection(Array(0..<viewModel.pageCount),selection:Binding(get:{ selectedPages },set:{ applySelection($0) }))
                }
                .scrollDismissesKeyboard(.interactively)
                .background(Color(.systemGroupedBackground))
                .onAppear {
                    let target = viewModel.currentPage
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                        withAnimation(.easeOut(duration: 0.20)) {
                            proxy.scrollTo(target, anchor: .center)
                        }
                    }
                }
            }
            HStack {
                Button(LocalizedStringKey(allSelected ? "取消全部选定" : "全部选定")) {
                    applySelection(allSelected ? [] : allPages)
                }.bold()
                Spacer()
                Button("当前页") { applySelection([viewModel.currentPage]) }
                Button("反选") { applySelection(allPages.subtracting(selectedPages)) }
            }.padding().background(Color(.systemBackground))
        }
    }

    private func isLikelyLargeExport(pages: [Int]) -> Bool {
        if exportFormat == .mark || exportFormat == .ntb {
            let strokeCount = viewModel.ink.pages.values.reduce(0) { $0 + $1.count }
            let imageCount = viewModel.ink.imagePages.values.reduce(0) { $0 + $1.count }
            let pdfBytes = (try? FileManager.default.attributesOfItem(
                atPath: viewModel.store.pdfURL(for: viewModel.item).path)[.size] as? NSNumber)?.int64Value ?? 0
            return viewModel.pageCount >= 8 || strokeCount >= 220 || imageCount >= 3 || pdfBytes >= 4_500_000 || (includeAudio && audioCount > 0)
        }
        if viewModel.item.isWhiteboard {
            let wb = viewModel.ink.content(for: 0)
            let world = DocumentStore.whiteboardWorldRect(ink: viewModel.ink, padding: 56)
            let area = world.width * world.height
            return exportFormat == .png
                ? (area >= 1_800_000 || wb.strokes.count >= 80 || !wb.images.isEmpty)
                : (area >= 6_000_000 || wb.strokes.count >= 250 || wb.images.count >= 3 || (includeAudio && audioCount > 0 && audioAsMP3))
        }
        let subsetStrokes = pages.reduce(0) { acc, p in
            let content = viewModel.ink.content(for: p)
            return acc + content.strokes.count + content.images.count * 20
        }
        if exportFormat == .png {
            return pages.count >= 2 || subsetStrokes >= 120
        }
        return pages.count >= 8 || subsetStrokes >= 240 || (includeAudio && audioCount > 0 && audioAsMP3)
    }

    private func runExport() {
        let pages = viewModel.item.isWhiteboard ? [0] : selectedPages.sorted()
        var options = DocumentStore.ExportOptions(pages: pages)
        options.includeNotes = includeNotes
        options.includeTape = includeTape
        options.includeBackground = includeBackground
        options.asPNG = exportFormat == .png
        options.asMark = exportFormat == .mark
        options.asNTB = exportFormat == .ntb
        options.includeAudio = includeAudio && audioCount > 0
        options.audioAsMP3 = audioAsMP3

        let itemSnapshot = viewModel.item
        let inkSnapshot = viewModel.ink
        let session = UUID()
        viewModel.trace.add("export", "pages=\(pages)", viewModel.currentPage)
        exportSessionID = session
        exportProgress = 0.04
        exportStageText = L10n("正在准备导出内容...")
        isExporting = true
        let largeImmediately = isLikelyLargeExport(pages: pages)
        if largeImmediately {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                showExportProgressOverlay = true
            }
        } else {
            showExportProgressOverlay = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                if isExporting && exportSessionID == session {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                        showExportProgressOverlay = true
                    }
                }
            }
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let urls = viewModel.exportInBackground(
                itemSnapshot: itemSnapshot,
                inkSnapshot: inkSnapshot,
                options: options
            ) { value, stage in
                DispatchQueue.main.async {
                    guard exportSessionID == session else { return }
                    withAnimation(.easeOut(duration: 0.20)) {
                        exportProgress = max(exportProgress, min(max(value, 0), 1))
                    }
                    exportStageText = stage
                }
            }
            DispatchQueue.main.async {
                guard exportSessionID == session else { return }
                viewModel.trace.add("export", urls.isEmpty ? "failed" : urls.map { $0.lastPathComponent }.joined(separator: ", "), viewModel.currentPage)
                InkDiagnostics.shared.record(urls.isEmpty ? "export failed" : "export ok")
                let finalize = {
                    isExporting = false
                    showExportProgressOverlay = false
                    if !urls.isEmpty {
                        onExport(urls)
                    }
                }
                if !urls.isEmpty && showExportProgressOverlay {
                    withAnimation(.easeOut(duration: 0.14)) {
                        exportProgress = 1.0
                    }
                    exportStageText = L10n("导出完成，即将调起分享...")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: finalize)
                } else {
                    finalize()
                }
            }
        }
    }

    private func exportThumbnailCard(page: Int) -> some View {
        let isSelected = selectedPages.contains(page)
        let isCurrent = page == viewModel.currentPage
        return Button {
            rangeFieldFocused = false
            var updated = selectedPages
            if isSelected {
                updated.remove(page)
            } else {
                updated.insert(page)
            }
            applySelection(updated)
        } label: {
            VStack(spacing: 6) {
                ZStack(alignment: .topLeading) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color(uiColor:.secondarySystemBackground))
                        PagePreview(model: viewModel, page: page, maxDimension: 480).padding(4)
                    }
                    .frame(maxWidth: .infinity).frame(height: 152)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(isSelected ? tealAccent : Color.secondary.opacity(0.25),
                                          lineWidth: isSelected ? 2.6 : 1)
                    )
                    .shadow(color: .black.opacity(isSelected ? 0.14 : 0.06), radius: 6, y: 2)

                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(isSelected ? tealAccent : Color.secondary.opacity(0.6))
                        .background(Circle().fill(Color.white).padding(2))
                        .padding(7)
                }

                HStack(spacing: 4) {
                    Text("第 \(page + 1) 页")
                        .font(.caption.monospacedDigit().weight(isSelected ? .semibold : .regular))
                    if isCurrent {
                        Text("当前")
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(tealAccent.opacity(0.15), in: Capsule())
                            .foregroundStyle(tealAccent)
                    }
                }
                .foregroundStyle(isSelected ? tealAccent : .secondary)
            }
        }
        .buttonStyle(.plain)
    }

    private func applySelection(_ pages: Set<Int>) {
        isEditingRangeText = false
        selectedPages = pages
        rangeText = Self.formatPageRange(pages)
    }

    /// Formats 0-based page set `[0, 1, 2, 4]` into 1-based string `"1-3, 5"`.
    static func formatPageRange(_ pages: Set<Int>) -> String {
        let sorted = pages.sorted().map { $0 + 1 }
        guard !sorted.isEmpty else { return "" }
        var parts: [String] = []
        var rangeStart = sorted[0]
        var prev = sorted[0]

        for p in sorted.dropFirst() {
            if p == prev + 1 {
                prev = p
            } else {
                parts.append(rangeStart == prev ? "\(rangeStart)" : "\(rangeStart)-\(prev)")
                rangeStart = p
                prev = p
            }
        }
        parts.append(rangeStart == prev ? "\(rangeStart)" : "\(rangeStart)-\(prev)")
        return parts.joined(separator: ", ")
    }

    /// Parses 1-based range string like `"1-3, 5, 8~10"` into 0-based `Set<Int>`.
    static func parsePageRange(_ text: String, maxPage: Int) -> Set<Int> {
        guard maxPage > 0 else { return [] }
        let normalized = text
            .replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: "、", with: ",")
            .replacingOccurrences(of: "；", with: ",")
            .replacingOccurrences(of: ";", with: ",")
            .replacingOccurrences(of: "~", with: "-")
            .replacingOccurrences(of: "～", with: "-")
            .replacingOccurrences(of: "—", with: "-")
            .replacingOccurrences(of: "–", with: "-")
            .replacingOccurrences(of: "..", with: "-")

        var result: Set<Int> = []
        for token in normalized.split(whereSeparator: { $0 == "," || $0.isWhitespace }) {
            let part = token.trimmingCharacters(in: .whitespaces)
            guard !part.isEmpty else { continue }
            let bounds = part.split(separator: "-", omittingEmptySubsequences: true)
            if bounds.count == 1, let single = Int(bounds[0]) {
                if (1...maxPage).contains(single) {
                    result.insert(single - 1)
                }
            } else if bounds.count >= 2,
                      let a = Int(bounds[0]),
                      let b = Int(bounds[1]) {
                let lo = max(1, min(a, b))
                let hi = min(maxPage, max(a, b))
                if lo <= hi {
                    for p in lo...hi { result.insert(p - 1) }
                }
            }
        }
        return result
    }
}

/// 大文件或批量导出时的 Notability 风格进度弹窗与线性进度条
struct NotabilityExportProgressOverlay: View {
    let progress: Double
    let stageText: String
    let accentColor: Color
    var title: String = "该文件体积较大，正在全力导出..."
    var subtitle: String = "正在高质量渲染笔迹、底图与媒体资源"
    @Environment(\.colorScheme) private var colorScheme

    private var clampedProgress: Double {
        min(max(progress, 0.02), 1.0)
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let cardBG = isDark ? Color(hex: "#1E2026") : Color(hex: "#FCFBFD")
        let border = Color.primary.opacity(isDark ? 0.14 : 0.08)

        ZStack {
            Color.black.opacity(isDark ? 0.46 : 0.24)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 11) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(accentColor.opacity(isDark ? 0.22 : 0.13))
                            .frame(width: 38, height: 38)
                        Image(systemName: "doc.richtext")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(accentColor)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(LocalizedStringKey(title))
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                            .foregroundStyle(.primary)
                        Text(LocalizedStringKey(subtitle))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }

                ProgressView(value: clampedProgress, total: 1.0)
                    .progressViewStyle(.linear)
                    .tint(accentColor)

                HStack(spacing: 8) {
                    Text(LocalizedStringKey(stageText))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Text("\(Int((clampedProgress * 100).rounded()))%")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(accentColor)
                }
            }
            .padding(20)
            .frame(maxWidth: 368)
            .background {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(cardBG)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(border, lineWidth: 0.9)
            }
            .shadow(color: .black.opacity(isDark ? 0.48 : 0.18), radius: 28, y: 14)
            .padding(.horizontal, 24)
        }
    }
}

private struct PDFTextSystemActionsModifier: ViewModifier {
    @Binding var lookupTerm: String?
    @Binding var webSearchPayload: SafariSearchPayload?
    @Binding var writingToolsPayload: PDFWritingToolsPayload?
    @Binding var learnTerm: String?
    @Binding var translateShareText: String?
    let activeViewModel: EditorViewModel
    let onWebSearch: (String) -> Void

    private var learnDialogTitle: String {
        let raw = (learnTerm ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return L10n("学习词条") }
        let clipped = raw.count > 24 ? String(raw.prefix(24)) + "…" : raw
        return L10nFormat("学习「%@」", clipped)
    }

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { lookupTerm != nil }, set: { if !$0 { lookupTerm = nil } })) {
                if let term = lookupTerm {
                    DictionaryLookupSheet(term: term)
                }
            }
            .sheet(item: $webSearchPayload) { payload in
                SafariSearchSheet(url: payload.url)
                    .ignoresSafeArea()
            }
            .sheet(item: $writingToolsPayload) { payload in
                WritingToolsSheet(
                    initialText: payload.text,
                    onInsertTextBox: { resultText in
                        activeViewModel.insertTextAnnotation(
                            resultText,
                            at: payload.anchorPoint,
                            page: payload.pageIndex
                        )
                    }
                )
                .appLocaleScope()
            }
            .confirmationDialog(
                learnDialogTitle,
                isPresented: Binding(get: { learnTerm != nil }, set: { if !$0 { learnTerm = nil } }),
                titleVisibility: .visible
            ) {
                if let term = learnTerm {
                    if UITextChecker.hasLearnedWord(term) {
                        Button("从系统词典移除") {
                            UITextChecker.unlearnWord(term)
                            learnTerm = nil
                        }
                    } else {
                        Button("添加到系统词典") {
                            UITextChecker.learnWord(term)
                            learnTerm = nil
                        }
                    }
                    Button("查询词典释义") {
                        learnTerm = nil
                        lookupTerm = term
                    }
                    Button("搜索网页") {
                        learnTerm = nil
                        onWebSearch(term)
                    }
                }
                Button("取消", role: .cancel) {
                    learnTerm = nil
                }
            }
            .modifier(NoteTranslation(text: $translateShareText))
    }
}

struct DictionaryLookupSheet: UIViewControllerRepresentable {
    let term: String
    func makeUIViewController(context: Context) -> UIReferenceLibraryViewController {
        UIReferenceLibraryViewController(term: term)
    }
    func updateUIViewController(_ uiViewController: UIReferenceLibraryViewController, context: Context) {}
}

private struct SafariSearchPayload: Identifiable {
    let id = UUID()
    let url: URL
}

private struct SafariSearchSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }
    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

private struct PDFWritingToolsPayload: Identifiable {
    let id = UUID()
    let text: String
    let pageIndex: Int
    let anchorPoint: CGPoint
}

private struct WritingToolsTextViewRepresentable: UIViewRepresentable {
    @Binding var text: String
    @Binding var textViewRef: UITextView?

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.delegate = context.coordinator
        tv.text = text
        tv.font = .preferredFont(forTextStyle: .body)
        tv.backgroundColor = .clear
        tv.isEditable = true
        tv.isSelectable = true
        if #available(iOS 18.0, *) {
            tv.writingToolsBehavior = .complete
        }
        tv.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
        DispatchQueue.main.async {
            textViewRef = tv
        }
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text && !uiView.isFirstResponder {
            uiView.text = text
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: WritingToolsTextViewRepresentable
        init(_ parent: WritingToolsTextViewRepresentable) {
            self.parent = parent
        }
        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text ?? ""
        }
    }
}

private struct WritingToolsSheet: View {
    let initialText: String
    var onInsertTextBox: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var textViewRef: UITextView?
    @State private var didAutoTrigger = false

    init(initialText: String, onInsertTextBox: @escaping (String) -> Void) {
        self.initialText = initialText
        self.onInsertTextBox = onInsertTextBox
        _text = State(initialValue: initialText)
    }

    private func invokeAppleWritingTools() {
        guard let tv = textViewRef else { return }
        tv.becomeFirstResponder()
        if tv.selectedRange.length == 0 {
            tv.selectAll(nil)
        }
        if #available(iOS 18.2, *) {
            tv.showWritingTools(tv)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                WritingToolsTextViewRepresentable(text: $text, textViewRef: $textViewRef)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(.horizontal, 16)

                HStack(spacing: 10) {
                    if #available(iOS 18.2, *), UIWritingToolsCoordinator.isWritingToolsAvailable {
                        Button {
                            invokeAppleWritingTools()
                        } label: {
                            Label("写作工具", systemImage: UIImage(systemName: "apple.writing.tools") != nil ? "apple.writing.tools" : "sparkles")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    Button {
                        UIPasteboard.general.string = text
                        dismiss()
                    } label: {
                        Label("拷贝", systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        onInsertTextBox(text)
                        dismiss()
                    } label: {
                        Label("插入文本框", systemImage: "text.badge.plus")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
            }
            .navigationTitle("写作工具")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .onAppear {
            guard !didAutoTrigger else { return }
            didAutoTrigger = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                invokeAppleWritingTools()
            }
        }
    }
}

private struct NoteTranslation: ViewModifier {
    @Binding var text:String?
    func body(content: Content) -> some View {
        let shown = Binding(get:{ text != nil },set:{ if !$0 { text = nil } })
        if #available(iOS 17.4, *) {
            content.translationPresentation(isPresented:shown,text:text ?? "")
        } else {
            content.alert("系统翻译需要 iPadOS 17.4 或更高版本",isPresented:shown) {
                Button("拷贝原文") { UIPasteboard.general.string = text }
                Button("取消",role:.cancel) {}
            }
        }
    }
}

private struct DeletedNoteRow: View {
    let library:DocumentStore
    let item:LibraryItem
    @State private var preview:UIImage?
    @State private var confirm = false
    @State private var deleting = false
    var body: some View {
        let thumbKey = "\(item.id)-\(item.modifiedAt.timeIntervalSince1970)"
        HStack(spacing: 12) {
            Color.white
                .frame(width: 74, height: 60)
                .overlay {
                    if let preview {
                        PaperPreview(source: preview).scaledToFill()
                    } else {
                        Image(systemName: "doc").foregroundStyle(.secondary)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .shadow(color: .black.opacity(0.08), radius: 4, y: 1)
            VStack(alignment:.leading,spacing:4) {
                Text(item.title).lineLimit(2)
                let folderLabel = (item.folder == "未分类" || item.folder.isEmpty) ? L10n("未归档") : item.folder
                Text(verbatim: folderLabel + " · " + (item.deletedAt ?? item.modifiedAt).formatted(.dateTime.year().month().day().hour().minute().locale(AppLanguageManager.shared.resolvedLocale)))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("恢复") { deleting = false; confirm = true }
            Button(role:.destructive) { deleting = true; confirm = true } label: { Label("永久删除",systemImage:"trash").labelStyle(.iconOnly).foregroundStyle(.red) }
        }.buttonStyle(.borderless)
        .task(id: thumbKey) {
            let store = library, note = item
            let rendered: UIImage? = await Task.detached(priority: .userInitiated) {
                autoreleasepool { store.thumbnail(for: note) }
            }.value
            if !Task.isCancelled { preview = rendered }
        }
        .alert(LocalizedStringKey(deleting ? "永久删除这份笔记？" : "恢复这份笔记？"),isPresented:$confirm) {
            if deleting { Button("永久删除",role:.destructive) { library.purgeDeleted(item) } }
            else { Button("恢复") { library.restoreDeleted(item) } }
            Button("取消",role:.cancel) {}
        } message: {
            if deleting {
                Text("\(item.title) 及所有历史版本将被永久删除，无法撤销。")
            } else {
                Text("\(item.title) 将回到笔记列表。")
            }
        }
    }
}

private struct Preference: View {
    let title:LocalizedStringKey
    let inverted:Bool
    @AppStorage private var value:Bool
    init(_ title:LocalizedStringKey,_ key:String,_ inverted:Bool = false) {
        self.title = title
        self.inverted = inverted
        _value = AppStorage(wrappedValue:false,key)
    }
    var body:some View {
        Toggle(title,isOn:Binding(get:{ value != inverted },set:{ value = $0 != inverted }))
    }
}

private struct WritingPreferences:View {
    @Binding var settings:ToolSettings
    @AppStorage("inchRuler") private var inches = false
    @AppStorage("englishInk") private var english = false
    var body:some View {
        Form {
            Section("识别") {
                Picker("手写语言",selection:$english) {
                    Text("简体中文").tag(false)
                    Text("英语").tag(true)
                }
                Preference("数学转换","noMath",true)
                Preference("停笔拉直","noStraight",true)
                Preference("长按封闭图形填充或取消填充","noFill",true)
                Toggle("图形检测",isOn:$settings.shapeSnapEnabled)
            }
            Section("书写") {
                Toggle("手掌防误触",isOn:$settings.palmRejection)
                Toggle("允许手指书写",isOn:$settings.fingerDrawing)
                Preference("擦除后切回上一工具","autoReturnPen")
                Picker("荧光笔混合模式", selection: $settings.highlighterBlendMode) {
                    ForEach(HighlighterBlendMode.allCases) { mode in
                        Text(LocalizedStringKey(mode.title)).tag(mode)
                    }
                }
            }
            Section("Apple Pencil") {
                Preference("触觉反馈","disablePencilHaptics",true)
                Preference("悬停预览","noHover",true)
                Picker("直线测量单位",selection:$inches) {
                    Text("厘米").tag(false)
                    Text("英寸").tag(true)
                }
            }
        }.navigationTitle("手写和绘画")
    }
}

enum EditorDefaults {
    static func template(board:Bool) -> PageTemplate {
        PageTemplate(rawValue:UserDefaults.standard.string(forKey:board ? "boardTemplate" : "noteTemplate") ?? "") ?? (board ? .dotted : .lined)
    }
    static func title(board:Bool) -> String {
        let d = UserDefaults.standard
        let defaultBase = board ? "新白板" : "笔记"
        let base = d.string(forKey:board ? "boardTitle" : "noteTitle")?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
        let name = (base.isEmpty || base == defaultBase) ? L10n(defaultBase) : base
        let now = Date()
        let activeLocale = AppLanguageManager.shared.resolvedLocale
        let dateFormatter = DateFormatter()
        dateFormatter.locale = activeLocale
        dateFormatter.dateStyle = .long
        dateFormatter.timeStyle = .none
        let timeFormatter = DateFormatter()
        timeFormatter.locale = activeLocale
        timeFormatter.dateStyle = .none
        timeFormatter.timeStyle = .short
        let parts = [(d.string(forKey:"titleDate") ?? "后置", dateFormatter.string(from: now)),
                     (d.string(forKey:"titleTime") ?? "无", timeFormatter.string(from: now))]
        func group(_ position:String) -> [String] { parts.filter { $0.0 == position }.map { $0.1 } }
        return (group("前置") + [name] + group("后置")).joined(separator:" ")
    }
}

private struct TitlePreferences:View {
    @AppStorage("noteTitle") private var note = "笔记"
    @AppStorage("boardTitle") private var board = "新白板"
    @AppStorage("titleDate") private var date = "后置"
    @AppStorage("titleTime") private var time = "无"
    var body:some View {
        Form {
            Section("默认笔记标题") { TextField("笔记",text:$note) }
            Section("默认白板标题") { TextField("新白板",text:$board) }
            Section {
                position("包括日期",$date)
                position("包括时间",$time)
            } footer: {
                Text("示例  \(EditorDefaults.title(board:false))\n示例  \(EditorDefaults.title(board:true))")
            }
        }.navigationTitle("默认标题")
    }
    private func position(_ label:LocalizedStringKey,_ selection:Binding<String>) -> some View {
        Picker(label,selection:selection) {
            ForEach(["无","前置","后置"],id:\.self) { Text(LocalizedStringKey($0)).tag($0) }
        }
    }
}

private struct TemplatePreferences:View {
    @AppStorage("noteTemplate") private var note = PageTemplate.lined
    @AppStorage("boardTemplate") private var board = PageTemplate.dotted
    var body:some View {
        Form {
            Picker("笔记",selection:$note) { ForEach(PageTemplate.allCases) { Text(LocalizedStringKey($0.title)).tag($0) } }
            Picker("白板",selection:$board) { ForEach(PageTemplate.allCases) { Text(LocalizedStringKey($0.title)).tag($0) } }
        }.navigationTitle("默认模板")
    }
}

/// `presentationCompactAdaptation` requires iOS 16.4; deployment target is 16.0.
private struct CompactPopoverAdaptation: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content.presentationCompactAdaptation(.popover)
        } else {
            content
        }
    }
}

private struct OpaqueSheetBackgroundModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content.presentationBackground(Color(uiColor: .systemGroupedBackground))
        } else {
            content
        }
    }
}

/// Eraser advanced settings popover (GoodNotes Scribble-to-Erase + Freenotes Pressure-Sensitive Eraser).
private struct EraserSettingsPopover: View {
    @Binding var settings: ToolSettings
    @AppStorage("autoReturnPen") private var autoReturnPen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "eraser.line.dashed")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.markAccent)
                Text("橡皮擦高级设置")
                    .font(.headline)
                Spacer()
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: $settings.scribbleToEraseEnabled) {
                    Label("涂抹擦除", systemImage: "scribble")
                        .font(.subheadline.weight(.medium))
                }
                .tint(Color.markAccent)
                Text("使用笔工具时，在笔迹上快速来回涂抹即可直接擦除，无需切换橡皮擦。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: $settings.pressureEraserEnabled) {
                    Label("压感橡皮", systemImage: "pencil.tip.crop.circle")
                        .font(.subheadline.weight(.medium))
                }
                .tint(Color.markAccent)
                Text("书写时用力按压笔尖微停可临时变为橡皮擦，抬笔自动恢复原笔；橡皮模式下亦随压感动态调节粗细。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if settings.pressureEraserEnabled {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("压感灵敏度")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Text("\(Int((settings.pressureEraserSensitivity * 100).rounded()))%")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(Color.markAccent)
                        }
                        Slider(value: $settings.pressureEraserSensitivity, in: 0...1, step: 0.05)
                            .tint(Color.markAccent)
                        HStack {
                            Text("低（防误触）")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("高（轻压触发）")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.secondary.opacity(0.09))
                    )
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }

            Divider()

            Toggle(isOn: $autoReturnPen) {
                Label("擦完自动切回画笔", systemImage: "arrow.uturn.left")
                    .font(.subheadline.weight(.medium))
            }
            .tint(Color.markAccent)
        }
        .padding(16)
        .frame(width: 310)
        .animation(.easeInOut(duration: 0.16), value: settings.pressureEraserEnabled)
        .appLocaleScope()
        .modifier(CompactPopoverAdaptation())
    }
}

/// Custom 1:1 (22×22pt) dynamic shape-fill icon: tilted rounded fill bucket with a live
/// color drop/swatch that reflects the selected shape's current fill color.
private struct ShapeFillColorIconView: View {
    let fillHex: String?
    var size: CGFloat = 17

    var body: some View {
        Canvas { ctx, size in
            let sx = size.width / 22.0
            let sy = size.height / 22.0
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * sx, y: y * sy)
            }

            // Tilted paint bucket body (rounded diamond silhouette)
            var bucket = Path()
            bucket.move(to: pt(9.2, 3.2))
            bucket.addLine(to: pt(15.6, 9.6))
            bucket.addQuadCurve(to: pt(15.6, 12.2), control: pt(16.7, 10.9))
            bucket.addLine(to: pt(10.8, 17.0))
            bucket.addQuadCurve(to: pt(8.2, 17.0), control: pt(9.5, 18.1))
            bucket.addLine(to: pt(3.4, 12.2))
            bucket.addQuadCurve(to: pt(3.4, 9.6), control: pt(2.3, 10.9))
            bucket.closeSubpath()

            if let fillHex, !fillHex.isEmpty {
                let swatch = Color.markSample(fillHex)
                // Liquid fill inside lower half of bucket
                var liquid = Path()
                liquid.move(to: pt(3.0, 10.8))
                liquid.addLine(to: pt(16.0, 10.8))
                liquid.addLine(to: pt(10.8, 17.0))
                liquid.addQuadCurve(to: pt(8.2, 17.0), control: pt(9.5, 18.1))
                liquid.closeSubpath()
                ctx.fill(liquid, with: .color(swatch.opacity(0.45)))

                // Falling live-colored paint droplet on the right
                var drop = Path()
                drop.move(to: pt(18.0, 12.2))
                drop.addCurve(to: pt(20.4, 16.5), control1: pt(19.4, 13.8), control2: pt(20.4, 15.1))
                drop.addArc(center: pt(18.0, 16.5), radius: 2.4 * sx, startAngle: .degrees(0), endAngle: .degrees(180), clockwise: false)
                drop.addCurve(to: pt(18.0, 12.2), control1: pt(15.6, 15.1), control2: pt(16.6, 13.8))
                drop.closeSubpath()
                ctx.fill(drop, with: .color(swatch))
                ctx.stroke(drop, with: .foreground, style: StrokeStyle(lineWidth: 1.0 * sx, lineJoin: .round))
            } else {
                // Hollow droplet outline when unfilled
                var drop = Path()
                drop.move(to: pt(18.0, 12.4))
                drop.addCurve(to: pt(20.2, 16.4), control1: pt(19.3, 13.9), control2: pt(20.2, 15.1))
                drop.addArc(center: pt(18.0, 16.4), radius: 2.2 * sx, startAngle: .degrees(0), endAngle: .degrees(180), clockwise: false)
                drop.addCurve(to: pt(18.0, 12.4), control1: pt(15.8, 15.1), control2: pt(16.7, 13.9))
                drop.closeSubpath()
                ctx.stroke(drop, with: .foreground, style: StrokeStyle(lineWidth: 1.35 * sx, lineJoin: .round))
            }

            // Bucket crisp outline + handle arc
            ctx.stroke(bucket, with: .foreground, style: StrokeStyle(lineWidth: 1.55 * sx, lineCap: .round, lineJoin: .round))
            var handle = Path()
            handle.move(to: pt(7.0, 2.2))
            handle.addLine(to: pt(11.4, 6.6))
            ctx.stroke(handle, with: .foreground, style: StrokeStyle(lineWidth: 1.55 * sx, lineCap: .round))

            // Color bar underline indicating active fill swatch at a glance
            let bar = Path(roundedRect: CGRect(x: 3.0 * sx, y: 19.2 * sy, width: 16.0 * sx, height: 2.2 * sy), cornerRadius: 1.1 * sx)
            if let fillHex, !fillHex.isEmpty {
                ctx.fill(bar, with: .color(Color.markSample(fillHex)))
            } else {
                ctx.stroke(bar, with: .foreground, style: StrokeStyle(lineWidth: 0.9 * sx, dash: [2.2 * sx, 1.8 * sx]))
            }
        }
        .frame(width: size, height: size)
    }

    /// Template UIImage matching `ShapeFillColorIconView` 1:1 for native SwiftUI/UIKit `Menu` labels.
    static func templateUIImage(size: CGFloat = 18) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = UIScreen.main.scale
        format.opaque = false
        let img = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format).image { render in
            let ctx = render.cgContext
            let sx = size / 22.0
            let sy = size / 22.0
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * sx, y: y * sy) }

            ctx.setStrokeColor(UIColor.black.cgColor)
            ctx.setFillColor(UIColor.black.cgColor)

            let bucket = UIBezierPath()
            bucket.move(to: pt(9.2, 3.2))
            bucket.addLine(to: pt(15.6, 9.6))
            bucket.addQuadCurve(to: pt(15.6, 12.2), controlPoint: pt(16.7, 10.9))
            bucket.addLine(to: pt(10.8, 17.0))
            bucket.addQuadCurve(to: pt(8.2, 17.0), controlPoint: pt(9.5, 18.1))
            bucket.addLine(to: pt(3.4, 12.2))
            bucket.addQuadCurve(to: pt(3.4, 9.6), controlPoint: pt(2.3, 10.9))
            bucket.close()
            bucket.lineWidth = 1.55 * sx
            bucket.lineCapStyle = .round
            bucket.lineJoinStyle = .round
            bucket.stroke()

            let handle = UIBezierPath()
            handle.move(to: pt(7.0, 2.2))
            handle.addLine(to: pt(11.4, 6.6))
            handle.lineWidth = 1.55 * sx
            handle.lineCapStyle = .round
            handle.stroke()

            let drop = UIBezierPath()
            drop.move(to: pt(18.0, 12.2))
            drop.addCurve(to: pt(20.3, 16.4), controlPoint1: pt(19.3, 13.8), controlPoint2: pt(20.3, 15.1))
            drop.addArc(withCenter: pt(18.0, 16.4), radius: 2.3 * sx, startAngle: 0, endAngle: .pi, clockwise: true)
            drop.addCurve(to: pt(18.0, 12.2), controlPoint1: pt(15.7, 15.1), controlPoint2: pt(16.7, 13.8))
            drop.close()
            drop.fill()

            let bar = UIBezierPath(roundedRect: CGRect(x: 3.0 * sx, y: 19.2 * sy, width: 16.0 * sx, height: 2.1 * sy), cornerRadius: 1.05 * sx)
            bar.fill()
        }
        return img.withRenderingMode(.alwaysTemplate)
    }
}

/// Custom 1:1 (22×22pt) SF-Symbol-proportioned vector icon: pressure-tapered cursive handwriting
/// (top-left) -> 90° curved arrow (top-right) -> bold SF Rounded "Aa" (bottom-right), avoiding iOS
/// Chinese localization of `textformat.abc` as "甲乙丙".
private struct ConvertToTextIconView: View {
    var size: CGFloat = 17
    /// Builds a filled variable-width calligraphic ribbon for the top-left cursive flourish
    /// (delicate tapered entry, expressive pressure swell on downstrokes, crisp tapered exit).
    private static func pressureFlourishCGPath(scaleX sx: CGFloat, scaleY sy: CGFloat) -> CGPath {
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * sx, y: y * sy) }
        func cubic(_ p0: CGPoint, _ c1: CGPoint, _ c2: CGPoint, _ p3: CGPoint, steps: Int) -> [CGPoint] {
            (0...steps).map { i in
                let t = CGFloat(i) / CGFloat(steps)
                let mt = 1 - t
                let x = mt*mt*mt*p0.x + 3*mt*mt*t*c1.x + 3*mt*t*t*c2.x + t*t*t*p3.x
                let y = mt*mt*mt*p0.y + 3*mt*mt*t*c1.y + 3*mt*t*t*c2.y + t*t*t*p3.y
                return CGPoint(x: x, y: y)
            }
        }
        // 4-segment cursive "h"-like flourish in 22×22pt space with expressive calligraphic pressure profile
        let seg1 = cubic(pt(1.4, 8.7), pt(4.6, 8.3), pt(7.6, 2.5), pt(5.6, 2.0), steps: 18) // light hairline up-stroke
        let seg2 = cubic(pt(5.6, 2.0), pt(3.2, 1.7), pt(2.9, 8.9), pt(5.9, 8.7), steps: 20) // rich pressure down-stroke!
        let seg3 = cubic(pt(5.9, 8.7), pt(7.6, 8.5), pt(8.1, 5.4), pt(9.3, 5.7), steps: 14) // light connecting up-arc
        let seg4 = cubic(pt(9.3, 5.7), pt(10.4, 6.0), pt(9.9, 8.4), pt(11.8, 7.5), steps: 14) // medium swell -> tapered exit

        var spine: [(p: CGPoint, r: CGFloat)] = []
        func appendSeg(_ pts: [CGPoint], rStart: CGFloat, rPeak: CGFloat, rEnd: CGFloat, dropFirst: Bool) {
            let n = max(1, pts.count - 1)
            for (idx, p) in pts.enumerated() {
                if dropFirst && idx == 0 { continue }
                let t = CGFloat(idx) / CGFloat(n)
                let bell = sin(t * .pi)
                let base = rStart + (rEnd - rStart) * t
                let r = (base + (rPeak - base) * bell) * sx
                spine.append((p, r))
            }
        }
        appendSeg(seg1, rStart: 0.42, rPeak: 0.72, rEnd: 0.56, dropFirst: false)
        appendSeg(seg2, rStart: 0.56, rPeak: 1.28, rEnd: 0.78, dropFirst: true)
        appendSeg(seg3, rStart: 0.78, rPeak: 0.58, rEnd: 0.62, dropFirst: true)
        appendSeg(seg4, rStart: 0.62, rPeak: 1.06, rEnd: 0.36, dropFirst: true)

        var left: [CGPoint] = []
        var right: [CGPoint] = []
        left.reserveCapacity(spine.count)
        right.reserveCapacity(spine.count)
        for i in 0..<spine.count {
            let pPrev = spine[max(0, i - 1)].p
            let pNext = spine[min(spine.count - 1, i + 1)].p
            let dx = pNext.x - pPrev.x, dy = pNext.y - pPrev.y
            let len = max(1e-4, hypot(dx, dy))
            let nx = -dy / len, ny = dx / len
            let r = spine[i].r
            left.append(CGPoint(x: spine[i].p.x + nx * r, y: spine[i].p.y + ny * r))
            right.append(CGPoint(x: spine[i].p.x - nx * r, y: spine[i].p.y - ny * r))
        }
        let path = CGMutablePath()
        guard let first = spine.first, let last = spine.last, !left.isEmpty else { return path }
        path.move(to: left[0])
        for p in left.dropFirst() { path.addLine(to: p) }
        // Tapered rounded end cap
        path.addQuadCurve(to: right[right.count - 1], control: last.p)
        for p in right.dropLast().reversed() { path.addLine(to: p) }
        path.addQuadCurve(to: left[0], control: first.p)
        path.closeSubpath()
        // Add round cap discs at both tips for crispness
        path.addEllipse(in: CGRect(x: first.p.x - first.r, y: first.p.y - first.r, width: first.r * 2, height: first.r * 2))
        path.addEllipse(in: CGRect(x: last.p.x - last.r, y: last.p.y - last.r, width: last.r * 2, height: last.r * 2))
        return path
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Canvas { ctx, size in
                let sx = size.width / 22.0
                let sy = size.height / 22.0
                func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                    CGPoint(x: x * sx, y: y * sy)
                }

                // Top-left pressure-tapered calligraphic handwriting flourish
                let flourish = Path(Self.pressureFlourishCGPath(scaleX: sx, scaleY: sy))
                ctx.fill(flourish, with: .foreground, style: FillStyle(eoFill: false))

                // Top-right 90° clockwise curved arrow pointing down into "Aa"
                var arrow = Path()
                arrow.move(to: pt(13.8, 3.6))
                arrow.addQuadCurve(to: pt(18.6, 8.5), control: pt(18.6, 3.6))
                arrow.move(to: pt(16.6, 6.7))
                arrow.addLine(to: pt(18.6, 8.8))
                arrow.addLine(to: pt(20.5, 6.7))
                ctx.stroke(
                    arrow,
                    with: .foreground,
                    style: StrokeStyle(lineWidth: 1.65 * sx, lineCap: .round, lineJoin: .round)
                )
            }

            Text(verbatim: "Aa")
                .font(.system(size: 13.0 * (size / 22.0), weight: .regular, design: .rounded))
                .tracking(-0.35)
                .offset(x: -0.3 * (size / 22.0), y: 1.0 * (size / 22.0))
        }
        .frame(width: size, height: size)
    }

    /// Template UIImage for native UIKit / SwiftUI `Menu` labels (adapts automatically to light & dark mode).
    static func templateUIImage(size: CGFloat = 20) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = UIScreen.main.scale
        format.opaque = false
        let img = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format).image { render in
            let ctx = render.cgContext
            let sx = size / 22.0
            let sy = size / 22.0
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * sx, y: y * sy) }

            ctx.setFillColor(UIColor.black.cgColor)
            ctx.addPath(pressureFlourishCGPath(scaleX: sx, scaleY: sy))
            ctx.fillPath(using: .winding)

            ctx.setStrokeColor(UIColor.black.cgColor)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            let arrow = UIBezierPath()
            arrow.move(to: pt(13.8, 3.6))
            arrow.addQuadCurve(to: pt(18.6, 8.5), controlPoint: pt(18.6, 3.6))
            arrow.move(to: pt(16.6, 6.7))
            arrow.addLine(to: pt(18.6, 8.8))
            arrow.addLine(to: pt(20.5, 6.7))
            arrow.lineWidth = 1.65 * sx
            arrow.lineCapStyle = .round
            arrow.lineJoinStyle = .round
            arrow.stroke()

            let baseFont = UIFont.systemFont(ofSize: 13.0 * sx, weight: .bold)
            let roundedFont = baseFont.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: 13.0 * sx) } ?? baseFont
            let attrs: [NSAttributedString.Key: Any] = [
                .font: roundedFont,
                .foregroundColor: UIColor.black,
                .kern: -0.45 * sx
            ]
            let text = NSString(string: "Aa")
            let tSize = text.size(withAttributes: attrs)
            text.draw(at: CGPoint(x: size - tSize.width - 0.4 * sx, y: size - tSize.height + 1.2 * sy), withAttributes: attrs)
        }
        return img.withRenderingMode(.alwaysTemplate)
    }
}

// MARK: - Notability-Style Interactive Eyedropper & Pixel Snapshot

private enum EyedropperTarget: Equatable {
    case toolColor(editingSlot: Int?, wasShowingPalette: Bool)
    case lassoStrokeColor(tool: ToolKind)
    case lassoFillColor
    case pdfMarkupColor(markupID: UUID)
}

private struct EyedropperSession {
    let target: EyedropperTarget
    let initialHex: String
    var sampledHex: String
    var globalLocation: CGPoint
    var snapshot: EyedropperSnapshot?
    let hadSelectionBar: Bool
    let savedPDFMarkup: SelectedPDFMarkupState?
}

private final class EyedropperSnapshot {
    let bounds: CGRect
    let scale: CGFloat
    let pixelWidth: Int
    let pixelHeight: Int
    let cgImage: CGImage
    private let rgbaBytes: [UInt8]

    private init(
        bounds: CGRect,
        scale: CGFloat,
        pixelWidth: Int,
        pixelHeight: Int,
        cgImage: CGImage,
        rgbaBytes: [UInt8]
    ) {
        self.bounds = bounds
        self.scale = scale
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.cgImage = cgImage
        self.rgbaBytes = rgbaBytes
    }

    static func keyWindow() -> UIWindow? {
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene,
                  ws.activationState == .foregroundActive || ws.activationState == .foregroundInactive else { continue }
            if let key = ws.windows.first(where: { $0.isKeyWindow }) { return key }
            if let first = ws.windows.first { return first }
        }
        return nil
    }

    static func defaultGlobalCenter() -> CGPoint {
        guard let b = keyWindow()?.bounds else { return CGPoint(x: 300, y: 400) }
        return CGPoint(x: b.midX, y: b.midY)
    }

    static func captureKeyWindow() -> EyedropperSnapshot? {
        guard let window = keyWindow(),
              window.bounds.width > 16, window.bounds.height > 16 else { return nil }
        let scale = min(2.0, max(1.0, window.screen.scale))
        let bounds = window.bounds
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        let rawImage = UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
            window.drawHierarchy(in: bounds, afterScreenUpdates: true)
        }
        guard let rawCG = rawImage.cgImage else { return nil }

        let pxW = max(1, Int((bounds.width * scale).rounded()))
        let pxH = max(1, Int((bounds.height * scale).rounded()))
        var bytes = [UInt8](repeating: 255, count: pxW * pxH * 4)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let drew = bytes.withUnsafeMutableBytes { buf -> CGImage? in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: pxW,
                      height: pxH,
                      bitsPerComponent: 8,
                      bytesPerRow: pxW * 4,
                      space: srgb,
                      bitmapInfo: bitmapInfo
                  ) else { return nil }
            ctx.draw(rawCG, in: CGRect(x: 0, y: 0, width: pxW, height: pxH))
            return ctx.makeImage()
        }
        guard let srgbCG = drew else { return nil }
        return EyedropperSnapshot(
            bounds: bounds,
            scale: scale,
            pixelWidth: pxW,
            pixelHeight: pxH,
            cgImage: srgbCG,
            rgbaBytes: bytes
        )
    }

    func hex(atGlobalPoint pt: CGPoint) -> String? {
        let px = max(0, min(pixelWidth - 1, Int(((pt.x - bounds.minX) * scale).rounded())))
        let py = max(0, min(pixelHeight - 1, Int(((pt.y - bounds.minY) * scale).rounded())))
        let offset = (py * pixelWidth + px) * 4
        guard offset + 3 < rgbaBytes.count else { return nil }
        var r = Int(rgbaBytes[offset])
        var g = Int(rgbaBytes[offset + 1])
        var b = Int(rgbaBytes[offset + 2])
        let a = Int(rgbaBytes[offset + 3])
        if a > 0 && a < 255 {
            r = min(255, (r * 255) / a)
            g = min(255, (g * 255) / a)
            b = min(255, (b * 255) / a)
        } else if a == 0 {
            return "#FFFFFF"
        }
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    func loupeCGImage(atGlobalPoint pt: CGPoint, loupeDiameterPt: CGFloat = 108, zoom: CGFloat = 5.0) -> CGImage? {
        let sampleSpanPx = max(16, Int((loupeDiameterPt / zoom * scale).rounded()))
        let half = sampleSpanPx / 2
        let centerPxX = Int(((pt.x - bounds.minX) * scale).rounded())
        let centerPxY = Int(((pt.y - bounds.minY) * scale).rounded())
        let cropMinX = CGFloat(centerPxX - half)
        let cropMaxY = CGFloat(centerPxY + (sampleSpanPx - half))

        let srgb = cgImage.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: sampleSpanPx,
            height: sampleSpanPx,
            bitsPerComponent: 8,
            bytesPerRow: sampleSpanPx * 4,
            space: srgb,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        ctx.setFillColor(UIColor.systemBackground.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: sampleSpanPx, height: sampleSpanPx))
        ctx.draw(
            cgImage,
            in: CGRect(
                x: -cropMinX,
                y: cropMaxY - CGFloat(pixelHeight),
                width: CGFloat(pixelWidth),
                height: CGFloat(pixelHeight)
            )
        )
        return ctx.makeImage()
    }
}

private struct NotabilityEyedropperOverlay: View {
    @Binding var session: EyedropperSession
    let topInset: CGFloat
    let onCancel: () -> Void
    let onConfirm: () -> Void

    private enum DragMode {
        case relative(startCrosshair: CGPoint)
        case direct
    }
    @State private var dragMode: DragMode? = nil

    var body: some View {
        GeometryReader { geo in
            let frame = geo.frame(in: .global)
            let safeW = max(1, geo.size.width)
            let safeH = max(1, geo.size.height)
            let localCrosshair = CGPoint(
                x: min(max(6, session.globalLocation.x - frame.minX), safeW - 6),
                y: min(max(6, session.globalLocation.y - frame.minY), safeH - 6)
            )
            // Keep the magnifying loupe centered directly on the sampled point (like native iPadOS / Notability)
            // with zero vertical flip discontinuity so dragging near the top bar NEVER teleports!
            let loupeSize: CGFloat = 116
            let loupePos = localCrosshair
            let sampledColor = Color(hex: session.sampledHex)

            ZStack(alignment: .top) {
                // Full-screen interactive drag/tap canvas: lifting finger NEVER exits; drag adjusts cleanly.
                Color.black.opacity(0.001)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .global)
                            .onChanged { value in
                                if dragMode == nil {
                                    let loupeGlobal = CGPoint(x: frame.minX + loupePos.x, y: frame.minY + loupePos.y)
                                    let dLoupe = hypot(value.startLocation.x - loupeGlobal.x, value.startLocation.y - loupeGlobal.y)
                                    if dLoupe <= 84 {
                                        // Grabbing anywhere on/near the loupe moves it smoothly 1:1 with zero initial jump,
                                        // allowing the user to hold the bottom rim without covering the center pixel box.
                                        dragMode = .relative(startCrosshair: session.globalLocation)
                                    } else {
                                        dragMode = .direct
                                    }
                                }
                                let nextGlobal: CGPoint
                                switch dragMode {
                                case let .relative(startCrosshair):
                                    nextGlobal = CGPoint(
                                        x: startCrosshair.x + value.translation.width,
                                        y: startCrosshair.y + value.translation.height
                                    )
                                case .direct, .none:
                                    nextGlobal = value.location
                                }
                                let clamped = CGPoint(
                                    x: min(max(frame.minX + 4, nextGlobal.x), frame.maxX - 4),
                                    y: min(max(frame.minY + 4, nextGlobal.y), frame.maxY - 4)
                                )
                                session.globalLocation = clamped
                                if let hex = session.snapshot?.hex(atGlobalPoint: clamped) {
                                    session.sampledHex = hex
                                }
                            }
                            .onEnded { _ in
                                dragMode = nil
                            }
                    )

                // Magnified draggable Notability-style loupe centered directly on the sampled pixel
                ZStack {
                    if let cgLoupe = session.snapshot?.loupeCGImage(atGlobalPoint: session.globalLocation, loupeDiameterPt: loupeSize, zoom: 5.0) {
                        Image(decorative: cgLoupe, scale: 1.0)
                            .resizable()
                            .interpolation(.none)
                            .frame(width: loupeSize, height: loupeSize)
                            .clipShape(Circle())
                    } else {
                        Circle()
                            .fill(sampledColor)
                            .frame(width: loupeSize, height: loupeSize)
                    }
                    // Pixel aiming square in the center of the loupe
                    RoundedRectangle(cornerRadius: 1.5)
                        .strokeBorder(Color.white, lineWidth: 1.5)
                        .overlay(
                            RoundedRectangle(cornerRadius: 1.5)
                                .strokeBorder(Color.black.opacity(0.65), lineWidth: 0.7)
                                .padding(-0.8)
                        )
                        .frame(width: 7, height: 7)
                    // Outer live-color indicator ring
                    Circle()
                        .strokeBorder(sampledColor, lineWidth: 8)
                        .overlay(
                            Circle().strokeBorder(Color.white.opacity(0.85), lineWidth: 1.2)
                        )
                        .overlay(
                            Circle().strokeBorder(Color.black.opacity(0.22), lineWidth: 0.8).padding(-0.8)
                        )
                }
                .frame(width: loupeSize, height: loupeSize)
                .shadow(color: .black.opacity(0.26), radius: 12, y: 5)
                .position(loupePos)
                .allowsHitTesting(false)

                // Clean floating Close / Live-Hex / Confirm capsule
                HStack(spacing: 12) {
                    Button {
                        onCancel()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "xmark")
                                .font(.system(size: 13, weight: .bold))
                            Text("关闭")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.secondary.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭吸取颜色")

                    HStack(spacing: 8) {
                        Circle()
                            .fill(sampledColor)
                            .frame(width: 24, height: 24)
                            .overlay(Circle().strokeBorder(Color.primary.opacity(0.22), lineWidth: 1))
                        Text(session.sampledHex.uppercased())
                            .font(.subheadline.monospaced().weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    .padding(.horizontal, 6)

                    Button {
                        onConfirm()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 13, weight: .bold))
                            Text("确定")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.markAccent))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("确定吸取颜色")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .liquidGlass(cornerRadius: 999, interactive: true)
                .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
                .padding(.top, max(12, topInset + 8))
            }
        }
        .ignoresSafeArea()
    }
}
