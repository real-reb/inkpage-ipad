import SwiftUI
import UIKit
import UniformTypeIdentifiers
import VisionKit

enum LibrarySortMode: String, CaseIterable, Identifiable {
    case modifiedDesc = "最近修改"
    case createdDesc = "创建时间"
    case titleAsc = "名称 A-Z"
    var id: String { rawValue }
}

private enum LibraryLift {
    case folder(String)
    case notes(Set<UUID>)
}

private struct FolderDragHandle: ViewModifier {
    let path:String?
    let title:String
    let color:Color
    let make:(LibraryLift)->NSItemProvider
    let types:[String]
    let receiver:(String)->FolderReceiver
    @Environment(\.colorScheme) private var colorScheme
    @ViewBuilder func body(content:Content) -> some View {
        if let path {
            let isDark = colorScheme == .dark
            content.onDrag { make(.folder(path)) } preview: {
                HStack(spacing: 10) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(color)
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isDark ? Color.white : Color(uiColor: .label))
                        .lineLimit(1)
                }
                .padding(.horizontal, 16)
                .frame(width: 220, height: 42, alignment: .leading)
                .background(
                    isDark ? Color(white: 0.16) : Color(uiColor: .systemBackground),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.08), lineWidth: 0.8)
                )
                .environment(\.colorScheme, colorScheme)
                .preferredColorScheme(colorScheme)
            }.onDrop(of:types,delegate:receiver(path))
        } else { content }
    }
}

private struct FolderHover: Equatable {
    let target:String
    let placement:DocumentStore.FolderPlacement
}

private struct FolderReceiver: DropDelegate {
    let path:String
    @Binding var lift:LibraryLift?
    @Binding var hover:FolderHover?
    let allowed:(DocumentStore.FolderPlacement) -> Bool
    let commit:(DocumentStore.FolderPlacement) -> Bool

    private func position(_ info:DropInfo) -> DocumentStore.FolderPlacement {
        guard case .folder? = lift else { return .inside }
        if info.location.y < 14 { return .before }
        return info.location.y > 32 ? .after : .inside
    }

    func dropEntered(info:DropInfo) { _ = dropUpdated(info:info) }
    func dropUpdated(info:DropInfo) -> DropProposal? {
        let mode = position(info)
        let valid = allowed(mode)
        let next = valid ? FolderHover(target:path,placement:mode) : nil
        if hover != next { hover = next }
        return DropProposal(operation:valid ? .move : .forbidden)
    }
    func dropExited(info:DropInfo) {
        if hover?.target == path { hover = nil }
    }
    func performDrop(info:DropInfo) -> Bool {
        hover = nil
        let mode = position(info)
        return allowed(mode) && commit(mode)
    }
}

private func libraryTint(_ path:String, customHex: String? = nil, colorful: Bool = false) -> Color {
    if let hex = customHex, !hex.isEmpty { return Color(hex: hex) }
    if path == "未分类" || path.isEmpty { return .secondary }
    if !colorful { return Color.markAccent }
    let palette:[Color] = [.teal,.blue,.purple,.orange,.pink,.green,.indigo,.brown]
    return palette[path.utf8.reduce(0) { ($0 * 31 + Int($1)) % palette.count }]
}

private struct FolderChip: View {
    let store: DocumentStore
    let path:String
    @AppStorage("colorfulFolders") private var colorfulFolders = false
    @ObservedObject private var appTheme = AppTheme.shared
    @ObservedObject private var appLanguage = AppLanguageManager.shared
    var body:some View {
        let _ = appTheme.themeHex
        let tint = libraryTint(path, customHex: store.folderColorHex(for: path), colorful: colorfulFolders)
        let name = path == "未分类" || path.isEmpty ? L10n("未归档") : String(path.split(separator:"/").last ?? "")
        Text(verbatim: name).font(.caption2.weight(.semibold)).lineLimit(1)
            .padding(.horizontal,8).padding(.vertical,3)
            .background(tint.opacity(0.16),in:Capsule())
            .overlay(Capsule().stroke(tint.opacity(0.65),lineWidth:0.8))
            .accessibilityLabel(L10nFormat("文件夹，%@", name))
    }
}

/// Markable library: subject sidebar with docked settings footer on the left,
/// direct view/sort/batch controls and custom Liquid Glass creation menu on the right.
struct LibraryView: View {
    @AppStorage("hideStatusBar") private var hideStatusBar = false
    @AppStorage("colorfulFolders") private var colorfulFolders = false
    @ObservedObject private var appTheme = AppTheme.shared
    @ObservedObject private var appLanguage = AppLanguageManager.shared
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var store: DocumentStore
    @ObservedObject private var searchIndex = GlobalSearchService.shared
    @State private var showingImporter = false
    @State private var pendingImportRequest: ImportRequest?
    @State private var pendingMarkdownURLs: [URL] = []
    @State private var pendingMarkdownBases: [String: URL] = [:]
    @State private var convertingMessage: String?
    @State private var showingSidebar = true
    @State private var layoutWidth: CGFloat = 1024
    @State private var windowControlsLeading: CGFloat = 0
    @State private var hasInitializedSidebarLayout = false
    @State private var drawerDragOffset: CGFloat = 0
    @State private var isDraggingDrawer = false
    @State private var showingPhotoImporter = false
    @State private var showingScanner = false
    @State private var showingSettings = false
    @State private var showingTips = false

    @State private var sortMode: LibrarySortMode = .modifiedDesc
    @State private var isHome = true
    @State private var isListMode = false
    private var home: Bool { isHome && selectedFolder == nil && selectedTag == nil && searchText.isEmpty }
    @State private var isSelecting = false
    @State private var selectedItemIDs: Set<UUID> = []
    @State private var confirmingBatchDelete = false

    @State private var libraryInfoTarget: LibraryItem?
    @State private var libraryHistoryTarget: LibraryItem?
    @State private var exportItem: LibraryItem?
    @State private var batchExportItems: [LibraryItem] = []
    @State private var showingBatchExportSheet = false
    @State private var isQuickExporting = false
    @State private var showQuickExportOverlay = false
    @State private var quickExportProgress: Double = 0.0
    @State private var quickExportStageText: String = L10n("正在准备导出...")
    @State private var quickExportTitle: String = "正在全力导出..."
    @State private var quickExportSessionID = UUID()
    @State private var creatingNotebook = false
    @State private var libraryExportPayload: ExportActivityPayload?
    @State private var renameTarget: LibraryItem?
    @State private var renameText = ""
    @State private var deleteTarget: LibraryItem?
    @State private var searchText = ""
    @State private var selectedFolder: String? // nil = 全部笔记
    @State private var selectedTag: String? = nil // non-nil = #标签 聚合视图
    @State private var expandedFolders: Set<String> = []
    @State private var showingNewFolder = false
    @State private var newFolderName = ""
    @State private var newFolderParent: String?
    @State private var lift: LibraryLift?
    @State private var hover: FolderHover?
    @State private var dragType = "com.lou.inkpage.library." + UUID().uuidString.lowercased()
    @State private var dropOnRoot = false
    @State private var renameFolderTarget: String?
    @State private var renameFolderText = ""
    @State private var deleteFolderTarget: String?
    @State private var colorFolderTarget: String?
    @ObservedObject private var privacyLock = PrivacyLockService.shared
    @ObservedObject private var tagColors = TagColorStore.shared

    private var isOverlaySidebar: Bool { layoutWidth < 800 }
    private var isCompactHeader: Bool { layoutWidth < 560 }
    private var isUltraNarrow: Bool { layoutWidth < 460 }
    private var contentHorizontalPadding: CGFloat { isCompactHeader ? 16 : 26 }

    private var activeInlineSidebarWidth: CGFloat {
        guard !isOverlaySidebar, showingSidebar else { return 0 }
        return SidebarLayoutMetrics.drawerWidth(for: layoutWidth)
    }

    private var gridAvailableWidth: CGFloat {
        max(280, layoutWidth - activeInlineSidebarWidth - contentHorizontalPadding * 2)
    }

    private var gridColumnCount: Int {
        // When sidebar is expanded on wide iPad, show 3 notes per row; otherwise adapt dynamically to window width.
        if !isOverlaySidebar && showingSidebar {
            return gridAvailableWidth >= 540 ? 3 : 2
        }
        let w = gridAvailableWidth
        if w < 500 { return 2 }
        if w < 1050 { return 3 }
        if w < 1420 { return 4 }
        return 5
    }

    private var gridColumnSpacing: CGFloat {
        gridAvailableWidth < 500 ? 16 : 26
    }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: gridColumnSpacing), count: gridColumnCount)
    }

    private func dismissOverlaySidebarIfNeeded() {
        guard isOverlaySidebar, showingSidebar else { return }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            showingSidebar = false
            drawerDragOffset = 0
            isDraggingDrawer = false
        }
    }
    @State private var quickItem: LibraryItem?
    @State private var quickInitialPage: Int? = nil
    @State private var quickSearchQuery: String? = nil
    @State private var quickSearchHits: [GlobalSearchService.SearchHit] = []
    @State private var openQuickItem = false
    @State private var wantsRecording = false

    private func openNew(_ item: LibraryItem?, record: Bool = false, page: Int? = nil, searchQuery: String? = nil, searchHits: [GlobalSearchService.SearchHit] = []) {
        guard let item else { return }
        InkDiagnostics.shared.recordAction(
            item.isWhiteboard ? "open_new_whiteboard" : "open_new_note",
            detail: "record=\(record)",
            flushImmediately: true
        )
        quickItem = item
        quickInitialPage = page
        quickSearchQuery = searchQuery
        quickSearchHits = searchHits
        wantsRecording = record
        openQuickItem = true
    }

    private func cleanupStaged(_ urls: [URL]) {
        for url in urls { try? FileManager.default.removeItem(at: url) }
        if let dir = urls.first?.deletingLastPathComponent(),
           (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.isEmpty == true {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func waitForImportIdle() async {
        while convertingMessage != nil {
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    private func convertOfficeFiles(_ urls: [URL]) {
        let staged = DocumentStore.stageIncomingURLs(urls)
        let folder = selectedFolder ?? "未分类"
        Task { @MainActor in
            await waitForImportIdle()
            var last: LibraryItem?
            for url in staged {
                convertingMessage = L10nFormat("正在转换 %@…", url.lastPathComponent)
                let converter = WebPDFConverter()
                if let data = await converter.pdf(fromOfficeFile: url, progress: { _ in }),
                   let item = store.importConvertedPDF(
                       data: data,
                       title: url.deletingPathExtension().lastPathComponent,
                       folder: folder) {
                    last = item
                } else {
                    store.errorMessage = L10nFormat("无法转换 %@，文件可能损坏或格式不受支持。", url.lastPathComponent)
                }
            }
            convertingMessage = nil
            cleanupStaged(staged)
            if let last { openNew(last) }
        }
    }

    private func convertMarkdownFiles(_ urls: [URL], bases: [String: URL], asPDF: Bool) {
        let folder = selectedFolder ?? "未分类"
        Task { @MainActor in
            await waitForImportIdle()
            var last: LibraryItem?
            for url in urls {
                convertingMessage = L10nFormat("正在导入 %@…", url.lastPathComponent)
                let scoped = url.startAccessingSecurityScopedResource()
                let text = (try? String(contentsOf: url, encoding: .utf8))
                    ?? (try? String(contentsOf: url, encoding: .utf16))
                if scoped { url.stopAccessingSecurityScopedResource() }
                guard let text else {
                    store.errorMessage = L10nFormat("无法读取 %@。", url.lastPathComponent)
                    continue
                }
                let title = url.deletingPathExtension().lastPathComponent
                if asPDF {
                    let base = bases[url.lastPathComponent] ?? url.deletingLastPathComponent()
                    let baseScoped = base.startAccessingSecurityScopedResource()
                    let html = MarkdownHTML.html(from: text, baseDirectory: base)
                    if baseScoped { base.stopAccessingSecurityScopedResource() }
                    let converter = WebPDFConverter()
                    if let data = await converter.pdf(
                        fromHTML: html, baseDirectory: base,
                        progress: { _ in }),
                       let item = store.importConvertedPDF(data: data, title: title, folder: folder) {
                        last = item
                    } else {
                        store.errorMessage = L10nFormat("Markdown 转 PDF 失败：%@", url.lastPathComponent)
                    }
                } else if let item = store.importRawMarkdown(text: text, title: title, folder: folder) {
                    last = item
                }
            }
            convertingMessage = nil
            cleanupStaged(urls)
            if let last { openNew(last) }
        }
    }

    private var globalSearchHits: [GlobalSearchService.SearchHit] {
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return searchIndex.search(query: searchText, in: store.items)
    }

    private var tagSummaries: [GlobalSearchService.TagSummary] {
        searchIndex.allTagSummaries(for: store.items)
    }

    private enum NotesTab: String, CaseIterable { case all = "所有笔记", recent = "最近", stars = "收藏", loose = "未归档" }
    @State private var tab = NotesTab.all
    @AppStorage("library.starred") private var starred = ""
    @AppStorage("library.recent") private var recent = ""
    private func remember(_ item: LibraryItem) {
        let key = item.id.uuidString
        let rest = recent.components(separatedBy: ",").filter { !$0.isEmpty && $0 != key }
        recent = ([key] + rest.prefix(19)).joined(separator: ",")
    }
    private var tabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 22) {
                ForEach(NotesTab.allCases, id: \.self) { option in
                    Button {
                        tab = option
                        selectedItemIDs.removeAll()
                    } label: {
                        Text(LocalizedStringKey(option.rawValue)).font(.headline)
                            .foregroundStyle(option == tab ? Color.primary : Color.secondary)
                            .frame(minHeight: 44)
                            .overlay(alignment: .bottom) {
                                if tab == option {
                                    Capsule()
                                        .fill(AppTheme.accentColor(for: appTheme.themeHex, isDark: colorScheme == .dark))
                                        .frame(height: 3)
                                }
                            }
                    }.buttonStyle(.plain).accessibilityAddTraits(tab == option ? .isSelected : [])
                }
            }.padding(.horizontal, contentHorizontalPadding)
        }.padding(.bottom, 12)
    }

    private var visibleItems: [LibraryItem] {
        let scope: NotesTab = selectedFolder == nil && !isHome ? tab : .all
        let favorites = Set(starred.components(separatedBy: ","))
        let history = recent.components(separatedBy: ",")
        let filtered = store.items.filter { item in
            if scope == .loose && item.folder != "未分类" && !item.folder.isEmpty { return false }
            if scope == .stars && !favorites.contains(item.id.uuidString) { return false }
            let inFolder = selectedFolder == nil
                || item.folder == selectedFolder
                || (!searchText.isEmpty && item.folder.hasPrefix((selectedFolder ?? "") + "/"))
            let matchesSearch = searchText.isEmpty
                || item.title.localizedCaseInsensitiveContains(searchText)
            return inFolder && matchesSearch
        }
        if scope == .recent {
            let byID = Dictionary(uniqueKeysWithValues: filtered.map { ($0.id.uuidString,$0) })
            return history.compactMap { byID[$0] }
        }
        switch sortMode {
        case .modifiedDesc:
            return filtered.sorted { $0.modifiedAt > $1.modifiedAt }
        case .createdDesc:
            return filtered.sorted { $0.createdAt > $1.createdAt }
        case .titleAsc:
            return filtered.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
    }

    private var topLevelFolders: [String] {
        var seen: [String] = []
        for folder in store.folders where folder != "未分类" && !folder.isEmpty {
            let top = folder.components(separatedBy: "/").first ?? folder
            if top == "未分类" {
                if !seen.contains(folder) { seen.append(folder) }
            } else if !seen.contains(top) { seen.append(top) }
        }
        return seen
    }

    private func subfolders(of top: String) -> [String] {
        var seen = Set<String>()
        return store.folders.compactMap { path in
            guard path.hasPrefix(top + "/"),
                  let child = path.dropFirst(top.count + 1).split(separator: "/").first else { return nil }
            let full = top + "/" + child
            return seen.insert(full).inserted ? full : nil
        }
    }

    private var tree: [String] {
        func branch(_ path: String) -> [String] {
            [path] + (expandedFolders.contains(path) ? subfolders(of: path).flatMap(branch) : [])
        }
        return topLevelFolders.flatMap(branch)
    }

    private var children: [String] {
        guard let selectedFolder, searchText.isEmpty else { return [] }
        return subfolders(of: selectedFolder)
    }

    private var libraryRootContainer: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 320)
            let topInset = geo.safeAreaInsets.top
            let bottomInset = geo.safeAreaInsets.bottom
            let fullHeight = geo.size.height + topInset + bottomInset
            let verticalBleedOffset = (bottomInset - topInset) * 0.5
            let overlayMode = width < 800
            let drawerWidth: CGFloat = SidebarLayoutMetrics.drawerWidth(for: width)

            let rawProgress: CGFloat = {
                guard overlayMode else { return showingSidebar ? 1 : 0 }
                if showingSidebar {
                    return max(0, min(1, 1 + drawerDragOffset / drawerWidth))
                } else {
                    return max(0, min(1, drawerDragOffset / drawerWidth))
                }
            }()
            let drawerOffsetX: CGFloat = -drawerWidth * (1 - rawProgress)
            let mainLeading: CGFloat = (!overlayMode && showingSidebar) ? drawerWidth : 0

            // Single persistent ZStack across wide & narrow modes so resizing across 800pt never
            // destroys/recreates mainContent or sidebar (zero flicker) and slide-in/out always animates smoothly.
            ZStack(alignment: .leading) {
                mainContent
                    .frame(width: max(200, width - mainLeading), height: geo.size.height)
                    .offset(x: mainLeading)

                // Left-edge swipe-to-open grabber in narrow mode when drawer is closed
                if overlayMode && !showingSidebar {
                    Color.clear
                        .frame(width: 24, height: max(120, geo.size.height - 76))
                        .contentShape(Rectangle())
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .highPriorityGesture(
                            DragGesture(minimumDistance: 10, coordinateSpace: .local)
                                .onChanged { value in
                                    guard value.translation.width > 0,
                                          abs(value.translation.width) > abs(value.translation.height) * 1.15 else { return }
                                    isDraggingDrawer = true
                                    drawerDragOffset = min(drawerWidth, max(0, value.translation.width))
                                }
                                .onEnded { value in
                                    let shouldOpen = value.translation.width > drawerWidth * 0.28
                                        || value.predictedEndTranslation.width > drawerWidth * 0.45
                                    withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                                        if shouldOpen { showingSidebar = true }
                                        drawerDragOffset = 0
                                        isDraggingDrawer = false
                                    }
                                }
                        )
                }

                // Persistent dimmed scrim backdrop spanning full screen height (including behind status bar & home indicator)
                Color.black
                    .opacity(overlayMode ? 0.28 * Double(rawProgress) : 0)
                    .frame(width: width, height: fullHeight)
                    .offset(y: verticalBleedOffset)
                    .allowsHitTesting(overlayMode && (showingSidebar || isDraggingDrawer))
                    .onTapGesture {
                        dismissOverlaySidebarIfNeeded()
                    }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel("关闭侧栏")

                // Persistent sidebar drawer spanning full screen height (covers status bar seamlessly in both wide & overlay modes)
                sidebar(topInset: topInset, bottomInset: bottomInset)
                    .frame(width: drawerWidth, height: fullHeight)
                    .opacity(rawProgress <= 0.001 ? 0 : 1)
                    .overlay(alignment: .trailing) {
                        Rectangle()
                            .fill(Color.primary.opacity(0.10))
                            .frame(width: 0.5)
                    }
                    .shadow(color: .black.opacity(overlayMode ? 0.18 * Double(rawProgress) : 0), radius: 22, x: 6, y: 0)
                    .offset(x: drawerOffsetX, y: verticalBleedOffset)
                    .allowsHitTesting(showingSidebar || isDraggingDrawer)
                    .accessibilityHidden(!showingSidebar)
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 14, coordinateSpace: .local)
                            .onChanged { value in
                                guard overlayMode, showingSidebar,
                                      value.translation.width < -6,
                                      abs(value.translation.width) > abs(value.translation.height) * 1.25 else { return }
                                isDraggingDrawer = true
                                drawerDragOffset = max(-drawerWidth, min(0, value.translation.width))
                            }
                            .onEnded { value in
                                guard isDraggingDrawer else { return }
                                let shouldClose = -value.translation.width > drawerWidth * 0.26
                                    || -value.predictedEndTranslation.width > drawerWidth * 0.42
                                withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                                    if shouldClose { showingSidebar = false }
                                    drawerDragOffset = 0
                                    isDraggingDrawer = false
                                }
                            }
                    )
            }
            .frame(width: width, height: geo.size.height, alignment: .leading)
            .frame(width: width, height: geo.size.height, alignment: .leading)
            .animation(isDraggingDrawer ? nil : .spring(response: 0.34, dampingFraction: 0.86), value: showingSidebar)
            .onAppear {
                layoutWidth = width
                windowControlsLeading = geo.windowControlsLeadingInset
                if !hasInitializedSidebarLayout {
                    hasInitializedSidebarLayout = true
                    if width < 800 {
                        showingSidebar = false
                    }
                }
            }
            .onChange(of: geo.size.width) { newWidth in
                let clamped = max(newWidth, 320)
                let wasOverlay = layoutWidth < 800
                let nowOverlay = clamped < 800
                layoutWidth = clamped
                windowControlsLeading = geo.windowControlsLeadingInset
                if wasOverlay != nowOverlay {
                    drawerDragOffset = 0
                    isDraggingDrawer = false
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                        showingSidebar = !nowOverlay
                    }
                }
            }
            .onChange(of: geo.windowControlsLeadingInset) { inset in
                withAnimation(.easeOut(duration: 0.20)) {
                    windowControlsLeading = inset
                }
            }
        }
        .background(Color(uiColor: .systemBackground))
        .navigationBarHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .toolbarBackground(.hidden, for: .navigationBar)
        .statusBarHidden(hideStatusBar)
    }

    var body: some View {
        NavigationStack {
            libraryRootContainer
            .onChange(of: store.pendingOpenItemID) { id in
                guard let id, let target = store.items.first(where: { $0.id == id }) else { return }
                let shouldRecord = store.pendingOpenAutoRecord
                store.pendingOpenItemID = nil
                store.pendingOpenAutoRecord = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    openNew(target, record: shouldRecord)
                }
            }
            #if targetEnvironment(simulator)
            .onAppear {
                if CommandLine.arguments.contains("-InkPageListCheck") {
                    let demo = store.demoItem()
                    store.addFolder("课程/电机学/实验")
                    store.move(demo, to: "课程/电机学")
                    expandedFolders = ["课程","课程/电机学"]
                    selectedFolder = "课程/电机学"
                    isHome = false
                    isListMode = true
                }
            }
            #endif
            .navigationDestination(isPresented: $openQuickItem) {
                if let quickItem {
                    EditorView(
                        item: quickItem,
                        store: store,
                        startRecording: wantsRecording,
                        initialPage: quickInitialPage,
                        initialSearchQuery: quickSearchQuery,
                        initialSearchHits: quickSearchHits
                    )
                    .onAppear { remember(quickItem) }
                }
            }
            .onAppear {
                searchIndex.refreshIndex(for: store.items, store: store, runBackgroundOCR: true)
            }
            .onChange(of: store.items.count) { _ in
                searchIndex.refreshIndex(for: store.items, store: store, runBackgroundOCR: true)
            }
            .fileImporter(isPresented: $showingImporter,
                          allowedContentTypes: [.pdf, .image, .markableDocument, .notabilityNTB]
                              + ["md", "markdown", "ppt", "pptx", "doc", "docx"]
                                  .compactMap { UTType(filenameExtension: $0) },
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    let markURLs = urls.filter { $0.pathExtension.lowercased() == "mark" }
                    let ntbURLs = urls.filter { $0.pathExtension.lowercased() == "ntb" }
                    let mdURLs = urls.filter { ["md", "markdown"].contains($0.pathExtension.lowercased()) }
                    let officeURLs = urls.filter {
                        ["ppt", "pptx", "doc", "docx"].contains($0.pathExtension.lowercased())
                    }
                    let imageExts: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "bmp", "tif", "tiff"]
                    let imageURLs = urls.filter { imageExts.contains($0.pathExtension.lowercased()) }
                    let pdfURLs = urls.filter {
                        let ext = $0.pathExtension.lowercased()
                        return !["mark", "ntb", "md", "markdown", "ppt", "pptx", "doc", "docx"].contains(ext)
                            && !imageExts.contains(ext)
                    }
                    if !officeURLs.isEmpty {
                        convertOfficeFiles(officeURLs)
                    }
                    if !mdURLs.isEmpty {
                        pendingMarkdownBases = Dictionary(
                            mdURLs.map { ($0.lastPathComponent, $0.deletingLastPathComponent()) },
                            uniquingKeysWith: { first, _ in first })
                        pendingMarkdownURLs = DocumentStore.stageIncomingURLs(mdURLs)
                    }
                    var lastImported: LibraryItem?
                    if !imageURLs.isEmpty {
                        var loadedImages: [UIImage] = []
                        for url in imageURLs {
                            let scoped = url.startAccessingSecurityScopedResource()
                            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                            if let data = try? Data(contentsOf: url), let img = UIImage(data: data) {
                                loadedImages.append(img)
                            }
                        }
                        if !loadedImages.isEmpty {
                            let titlePrefix = imageURLs.count == 1
                                ? imageURLs[0].deletingPathExtension().lastPathComponent
                                : "图片笔记"
                            if let imported = store.importScannedImages(
                                loadedImages,
                                titlePrefix: titlePrefix,
                                folder: selectedFolder ?? "未分类"
                            ) {
                                lastImported = imported
                            }
                        }
                    }
                    for url in markURLs {
                        if let imported = store.importMarkArchive(from: url, targetFolder: selectedFolder) {
                            lastImported = imported
                        }
                    }
                    for url in ntbURLs {
                        if let imported = store.importNTBArchive(from: url, targetFolder: selectedFolder) {
                            lastImported = imported
                        }
                    }
                    if !pdfURLs.isEmpty {
                        let staged = DocumentStore.stageIncomingURLs(pdfURLs)
                        if !staged.isEmpty {
                            pendingImportRequest = ImportRequest(
                                urls: staged,
                                currentNote: nil,
                                defaultFolder: selectedFolder ?? "未分类"
                            )
                        }
                    } else if let lastImported {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            openNew(lastImported)
                        }
                    }
                case .failure(let error):
                    store.errorMessage = L10nFormat("导入失败：%@", error.localizedDescription)
                }
            }
            .sheet(item: $exportItem) { item in
                ExportOptionsView(viewModel: EditorViewModel(item: item, store: store)) { urls in
                    exportItem = nil
                    if !urls.isEmpty { libraryExportPayload = ExportActivityPayload(urls: urls, temporary: true) }
                }
                .appLocaleScope()
            }
            .sheet(isPresented: $showingBatchExportSheet) {
                BatchExportOptionsView(items: batchExportItems, store: store) { urls in
                    showingBatchExportSheet = false
                    batchExportItems = []
                    if !urls.isEmpty {
                        selectedItemIDs.removeAll()
                        isSelecting = false
                        libraryExportPayload = ExportActivityPayload(urls: urls, temporary: true)
                    }
                }
                .appLocaleScope()
            }
            .sheet(isPresented: $creatingNotebook) {
                NoteTemplatePickerSheet(isWhiteboard: false, targetPageIndex: 0, totalPages: 1,
                    initialStyle: CustomTemplateStore.defaultPaperStyle(board: false), hasPageOverride: false,
                    creating: true, onApply: { style, _ in
                        openNew(store.createNotebook(template: style.template, folder: selectedFolder ?? "未分类", paper: style))
                    })
            }
            .sheet(item: $libraryExportPayload) { payload in
                ActivityView(items: payload.urls, cleanup: payload.urls.first)
            }
            .sheet(item: $pendingImportRequest) { req in
                ImportSheetView(store: store, request: req) { result in
                    switch result {
                    case .createdNew(let imported):
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            openNew(imported)
                        }
                    case .appendedToNote(let item, _, _):
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            openNew(item)
                        }
                    }
                }
            }
            .sheet(isPresented: $showingPhotoImporter) {
                PhotoLibraryPicker(
                    selectionLimit: 12,
                    onPick: { images in
                        let imported = store.importScannedImages(
                            images,
                            titlePrefix: "图片笔记",
                            folder: selectedFolder ?? "未分类"
                        )
                        if let imported {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                openNew(imported)
                            }
                        }
                    },
                    onError: { message in
                        store.errorMessage = message
                    }
                )
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showingScanner) {
                DocumentScannerView { images in
                    showingScanner = false
                    let imported = store.importScannedImages(
                        images, titlePrefix: "扫描", folder: selectedFolder ?? "未分类")
                    if let imported {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            openNew(imported)
                        }
                    }
                }
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showingSettings) {
                LibrarySettingsSheet()
            }
            .sheet(item: $libraryInfoTarget) { target in
                NoteDetails(item: target, store: store, history: false)
            }
            .sheet(item: $libraryHistoryTarget) { target in
                NoteDetails(item: target, store: store, history: true)
            }
            .sheet(isPresented: Binding(
                get: { colorFolderTarget != nil },
                set: { if !$0 { colorFolderTarget = nil } }
            )) {
                if let folderPath = colorFolderTarget {
                    FolderThemeColorSheet(
                        folderPath: folderPath,
                        currentHex: store.folderColorHex(for: folderPath),
                        defaultColor: libraryTint(folderPath, customHex: nil),
                        onApply: { hex in
                            store.setFolderColor(hex, for: folderPath)
                        }
                    )
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                }
            }
            .alert("重命名", isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            )) {
                TextField("名称", text: $renameText)
                Button("取消", role: .cancel) { renameTarget = nil }
                Button("保存") {
                    if let renameTarget,
                       !renameText.trimmingCharacters(in: .whitespaces).isEmpty {
                        store.rename(renameTarget, to: renameText)
                    }
                    renameTarget = nil
                }
            }
            .alert("新建文件夹", isPresented: $showingNewFolder) {
                TextField("文件夹名称，如 电机学", text: $newFolderName)
                Button("取消", role: .cancel) {
                    newFolderName = ""
                    newFolderParent = nil
                }
                Button("创建") {
                    let leaf = newFolderName
                        .replacingOccurrences(of: "/", with: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !leaf.isEmpty {
                        let fullPath = newFolderParent.map { "\($0)/\(leaf)" } ?? leaf
                        store.addFolder(fullPath)
                        if let parent = newFolderParent {
                            expandedFolders.insert(parent)
                        }
                        selectedFolder = fullPath
                        isHome = false
                    }
                    newFolderName = ""
                    newFolderParent = nil
                }
            } message: {
                Text("创建后可直接拖拽文件夹排序，拖到其他文件夹上自动归入子文件夹，拖到「文件夹」标题处可恢复为主文件夹。")
            }
            .alert("重命名文件夹", isPresented: Binding(
                get: { renameFolderTarget != nil },
                set: { if !$0 { renameFolderTarget = nil } }
            )) {
                TextField("文件夹名称", text: $renameFolderText)
                Button("取消", role: .cancel) { renameFolderTarget = nil }
                Button("保存") {
                    if let old = renameFolderTarget {
                        let leaf = renameFolderText
                            .replacingOccurrences(of: "/", with: " ")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !leaf.isEmpty {
                            let parts = old.components(separatedBy: "/")
                            let newPath = parts.count > 1
                                ? (parts.dropLast().joined(separator: "/") + "/" + leaf)
                                : leaf
                            store.renameFolder(from: old, to: newPath)
                            if selectedFolder == old { selectedFolder = newPath }
                        }
                    }
                    renameFolderTarget = nil
                }
            }
            .alert("提示", isPresented: Binding(
                get: { store.errorMessage != nil },
                set: { if !$0 { store.errorMessage = nil } }
            )) {
                Button("好", role: .cancel) { store.errorMessage = nil }
            } message: {
                Text(store.errorMessage ?? "")
            }
            .confirmationDialog("Markdown 导入方式",
                                isPresented: Binding(
                                    get: { !pendingMarkdownURLs.isEmpty },
                                    set: { if !$0 { pendingMarkdownURLs = [] } }),
                                titleVisibility: .visible) {
                Button("转 PDF 后导入（排版+公式渲染）") {
                    let urls = pendingMarkdownURLs; let bases = pendingMarkdownBases
                    pendingMarkdownURLs = []; pendingMarkdownBases = [:]
                    convertMarkdownFiles(urls, bases: bases, asPDF: true)
                }
                Button("原样导入（保留 Markdown 文本）") {
                    let urls = pendingMarkdownURLs; let bases = pendingMarkdownBases
                    pendingMarkdownURLs = []; pendingMarkdownBases = [:]
                    convertMarkdownFiles(urls, bases: bases, asPDF: false)
                }
                Button("取消", role: .cancel) {
                    cleanupStaged(pendingMarkdownURLs)
                    pendingMarkdownURLs = []; pendingMarkdownBases = [:]
                }
            } message: {
                Text("转 PDF 会渲染标题、表格、代码块与 LaTeX 公式；原样导入保留源码文本，可编辑。")
            }
            .overlay {
                if deleteTarget != nil || confirmingBatchDelete {
                    ZStack {
                        Color.black.opacity(0.32)
                            .ignoresSafeArea()
                            .onTapGesture {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    deleteTarget = nil
                                    confirmingBatchDelete = false
                                }
                            }
                        VStack(spacing: 14) {
                            Group {
                                if confirmingBatchDelete {
                                    Text("删除 \(max(1, selectedItemIDs.count)) 份笔记？")
                                } else {
                                    Text("删除「\(deleteTarget?.title ?? "")」？")
                                }
                            }
                            .font(.headline.weight(.semibold))
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.primary)

                            if confirmingBatchDelete {
                                Text("已选中的 \(max(1, selectedItemIDs.count)) 份笔记和批注将移入「最近删除」，可在设置中恢复。")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            } else {
                                Text("将此笔记和批注移入「最近删除」，可在设置中恢复。")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }

                            HStack(spacing: 10) {
                                Button {
                                    withAnimation(.easeOut(duration: 0.16)) {
                                        deleteTarget = nil
                                        confirmingBatchDelete = false
                                    }
                                } label: {
                                    Text("取消")
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 44)
                                        .background(Color.primary.opacity(0.09), in: Capsule())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    let count = confirmingBatchDelete ? max(1, selectedItemIDs.count) : 1
                                    InkDiagnostics.shared.recordAction("delete_note", detail: "count=\(count)")
                                    if confirmingBatchDelete {
                                        let targets = store.items.filter { selectedItemIDs.contains($0.id) }
                                        store.delete(targets)
                                        selectedItemIDs.removeAll()
                                        isSelecting = false
                                        confirmingBatchDelete = false
                                    } else if let target = deleteTarget {
                                        store.delete(target)
                                        deleteTarget = nil
                                    }
                                } label: {
                                    Group {
                                        if confirmingBatchDelete {
                                            Text("删除 \(max(1, selectedItemIDs.count)) 份笔记")
                                        } else {
                                            Text("删除")
                                        }
                                    }
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 44)
                                    .background(Color.red, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.top, 4)
                        }
                        .padding(.horizontal, 22)
                        .padding(.vertical, 22)
                        .frame(width: 332)
                        .systemLiquidGlassCard(cornerRadius: 28)
                        .shadow(color: .black.opacity(0.20), radius: 28, y: 12)
                        .transition(.scale(scale: 0.94).combined(with: .opacity))
                    }
                    .zIndex(100)
                } else if showQuickExportOverlay {
                    NotabilityExportProgressOverlay(
                        progress: quickExportProgress,
                        stageText: quickExportStageText,
                        accentColor: Color.markAccent,
                        title: quickExportTitle
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    .zIndex(95)
                } else if let convertingMessage {
                    ZStack {
                        Color.black.opacity(0.25).ignoresSafeArea()
                        VStack(spacing: 14) {
                            ProgressView()
                            Text(convertingMessage).font(.subheadline)
                        }
                        .padding(28)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                    }
                }
            }
        }
    }

    // MARK: - Sidebar (Subjects)

    private func sidebar(topInset: CGFloat, bottomInset: CGFloat) -> some View {
        let _ = appTheme.themeHex
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                MarkableLogoView()
                    .frame(width: 24, height: 26)
                    .accessibilityHidden(true)

                Text("Markable")
                    .font(.headline.weight(.bold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Spacer()

                Button {
                    newFolderParent = nil
                    newFolderName = ""
                    showingNewFolder = true
                } label: {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color.markAccent)
                        .frame(width: 34, height: 34)
                        .background(Color.markAccent.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("新建主题")
            }
            .padding(.leading, max(16, windowControlsLeading > 0 ? windowControlsLeading + 8 : 16))
            .padding(.trailing, 16)
            .padding(.top, topInset + 14)
            .padding(.bottom, 14)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索标题、PDF、手写、#标签、转写", text: $searchText)
                    .textFieldStyle(.plain)
                    .submitLabel(.search)
                    .onSubmit {
                        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            dismissOverlaySidebarIfNeeded()
                        }
                    }
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(uiColor: .tertiarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    Button {
                        isHome = true
                        selectedFolder = nil
                        selectedTag = nil
                        searchText = ""
                        isSelecting = false
                        selectedItemIDs.removeAll()
                        dismissOverlaySidebarIfNeeded()
                    } label: {
                        Label("首页", systemImage: "house")
                            .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                            .background(Color.primary.opacity(home ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 12))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    folderRow(title: "笔记", path: nil, color: .gray, indent: 0, count: store.items.count, expandable: false)
                    HStack {
                        Text("文件夹")
                            .font(.subheadline.bold())
                            .foregroundStyle(dropOnRoot ? Color.markAccent : .secondary)
                        Spacer()
                        if dropOnRoot, case .folder? = lift {
                            Text("松开设为顶层")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.markAccent)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(dropOnRoot ? Color.markAccent.opacity(0.14) : Color.clear)
                    )
                    .onDrop(of:[dragType], isTargeted:$dropOnRoot) { _ in
                        guard case let .folder(source)? = lift else { return false }
                        return place(source,target:nil,mode:.inside)
                    }
                    ForEach(tree, id: \.self) { path in
                        let parts = path.components(separatedBy: "/")
                        folderRow(title: parts.last ?? path, path: path,
                                  color: folderTint(path),
                                  indent: CGFloat(min(5,parts.count-1))*24, count: store.count(in: path),
                                  expandable: !subfolders(of: path).isEmpty)
                            .transition(.asymmetric(
                                insertion: .opacity.combined(with: .offset(y: -12)).combined(with: .scale(scale: 0.96, anchor: .top)),
                                removal: .opacity.combined(with: .offset(y: -12)).combined(with: .scale(scale: 0.96, anchor: .top))
                            ))
                    }

                    // Page #Tags Aggregation Section (Noteful style)
                    HStack {
                        Text("标签")
                            .font(.subheadline.bold())
                            .foregroundStyle(.secondary)
                        Spacer()
                        if searchIndex.isIndexingOCR {
                            ProgressView().controlSize(.mini)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 14)
                    .padding(.bottom, 4)

                    if tagSummaries.isEmpty {
                        Text("在笔记页面中添加 #标签 后将自动聚合在此")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                    } else {
                        ForEach(tagSummaries) { summary in
                            let isTagActive = (selectedTag == summary.tag)
                            let tagTint = tagColors.color(for: summary.tag)
                            Button {
                                isHome = false
                                selectedFolder = nil
                                selectedTag = summary.tag
                                searchText = ""
                                isSelecting = false
                                selectedItemIDs.removeAll()
                                dismissOverlaySidebarIfNeeded()
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "number")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(tagTint)
                                        .frame(width: 22)
                                    Text(summary.tag)
                                        .font(.subheadline.weight(isTagActive ? .semibold : .regular))
                                        .lineLimit(1)
                                    Spacer()
                                    Text("\(summary.pageCount)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 12)
                                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                                .background(
                                    tagTint.opacity(isTagActive ? 0.16 : 0),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .animation(.spring(response: 0.34, dampingFraction: 0.84), value: expandedFolders)
                .padding(.horizontal, 10)
                .padding(.bottom, 14)
            }

            Divider().opacity(0.45)

            // Dedicated Markable sidebar footer for Settings & Guide
            HStack(spacing: 8) {
                Button {
                    InkDiagnostics.shared.recordAction("open_settings", detail: "sidebar_footer")
                    showingSettings = true
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.markAccent)
                        Text("偏好设置")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .frame(height: 40)
                    .background(Color(uiColor: .systemBackground).opacity(0.65),
                                in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("全局设置")

                Button {
                    showingTips = true
                } label: {
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 40, height: 40)
                        .background(Color(uiColor: .systemBackground).opacity(0.65),
                                    in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("手势与使用技巧")
                .popover(isPresented: $showingTips) {
                    QuickTipsPopover()
                        .frame(width: min(340, max(280, layoutWidth - 32)))
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, max(14, bottomInset + 8))
        }
        .background {
            ZStack {
                Color(uiColor: .secondarySystemGroupedBackground)
                Circle()
                    .fill(Color.markAccent.opacity(0.08))
                    .frame(width: 300, height: 300)
                    .blur(radius: 70)
                    .offset(x: -110, y: 420)
            }
            .clipped()
        }
    }

    private func provider(_ value:LibraryLift) -> NSItemProvider {
        lift = value
        hover = nil
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier:dragType,visibility:.ownProcess) { finish in
            finish(Data([1]),nil)
            return nil
        }
        return provider
    }

    private func place(_ source:String,target:String?,mode:DocumentStore.FolderPlacement) -> Bool {
        guard let moved = store.placeFolder(source,target:target,placement:mode) else { return false }
        func remap(_ path:String) -> String {
            path == source || path.hasPrefix(source+"/") ? moved+String(path.dropFirst(source.count)) : path
        }
        selectedFolder = selectedFolder.map(remap)
        expandedFolders = Set(expandedFolders.map(remap))
        if mode == .inside, let target { expandedFolders.insert(target) }
        lift = nil
        hover = nil
        return true
    }

    private func file(_ ids:Set<UUID>, in path:String) -> Bool {
        guard !ids.isEmpty else { return false }
        store.fileNotes(ids,in:path)
        selectedItemIDs.subtract(ids)
        if selectedItemIDs.isEmpty { isSelecting = false }
        lift = nil
        hover = nil
        return true
    }

    private func receiver(_ path:String) -> FolderReceiver {
        FolderReceiver(path:path,lift:$lift,hover:$hover,allowed:{ mode in
            switch lift {
            case .folder(let source):
                return store.folderDestination(source,target:path,placement:mode) != nil
            case .notes: return true
            case nil: return false
            }
        },commit:{ mode in
            switch lift {
            case .folder(let source): return place(source,target:path,mode:mode)
            case .notes(let ids): return file(ids,in:path)
            case nil: return false
            }
        })
    }

    @ViewBuilder private func insertion(_ path:String) -> some View {
        if let hover, hover.placement != .inside {
            let above = hover.placement == .before
            let anchor = above ? hover.target : (tree.last { $0.hasPrefix(hover.target+"/") } ?? hover.target)
            if anchor == path {
                let depth = min(5,max(0,hover.target.split(separator:"/").count-1))
                HStack(spacing:0) {
                    Circle().frame(width:11,height:11)
                    Capsule().frame(height:2)
                }.foregroundStyle(Color.markAccent).padding(.leading,CGFloat(depth)*24+5)
                    .frame(maxHeight:.infinity,alignment:above ? .top : .bottom)
                    .offset(y:above ? -5 : 5).allowsHitTesting(false)
            }
        }
    }

    private func folderTint(_ path: String) -> Color {
        let _ = appTheme.themeHex
        return libraryTint(path, customHex: store.folderColorHex(for: path), colorful: colorfulFolders)
    }

    @ViewBuilder
    private func folderColorMenu(for path: String) -> some View {
        Button {
            colorFolderTarget = path
        } label: {
            Label("主题颜色", systemImage: "paintpalette")
        }
    }

    private func folderRow(title: String, path: String?, color: Color,
                           indent: CGFloat, count: Int,
                           expandable: Bool) -> some View {
        let selected = !home && selectedTag == nil && selectedFolder == path
        let isColorful = colorfulFolders && path != nil
        let isColorfulSelected = isColorful && selected
        return HStack(spacing: 10) {
            Image(systemName: path == nil ? "tray.full.fill" : "folder.fill")
                .font(.system(size: 14))
                .foregroundStyle(isColorfulSelected ? .white : color)
                .frame(width: 18)
            Group {
                if path == nil {
                    Text(LocalizedStringKey(title))
                } else {
                    Text(verbatim: title)
                }
            }
                .font(.body.weight((selected || isColorful) ? .semibold : .regular))
                .foregroundStyle(isColorfulSelected ? .white : .primary)
                .lineLimit(1)
            Spacer()
            if let path, privacyLock.isFolderProtected(path) {
                Image(systemName: privacyLock.isFolderCurrentlyLocked(path) ? "lock.fill" : "lock.open.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isColorfulSelected ? Color.white.opacity(0.92) : .secondary)
            }
            if count > 0 {
                Text("\(count)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(isColorfulSelected ? Color.white.opacity(0.88) : .secondary)
            }
            if expandable, let path {
                let isExpanded = expandedFolders.contains(path)
                Button {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                        if isExpanded {
                            expandedFolders.remove(path)
                        } else {
                            expandedFolders.insert(path)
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
        .frame(minHeight: 46)
        .background {
            if let path, hover == FolderHover(target:path,placement:.inside) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill((isColorful ? color : Color.markAccent).opacity(0.22))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(isColorful ? color : Color.markAccent, lineWidth: 1.6)
                    }
            } else if isColorfulSelected {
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
        .overlay { if let path { insertion(path) } }
        .modifier(FolderDragHandle(path:path,title:title,color:color,make:provider,types:[dragType],receiver:receiver))
        .onTapGesture {
            if let path, privacyLock.isFolderCurrentlyLocked(path) {
                Task { @MainActor in
                    let ok = await privacyLock.unlockFolder(path)
                    guard ok else { return }
                    isHome = false
                    selectedTag = nil
                    selectedFolder = path
                    InkDiagnostics.shared.recordAction("select_folder", detail: "folder_unlocked")
                    if expandable, !expandedFolders.contains(path) {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                            expandedFolders.insert(path)
                        }
                    }
                    dismissOverlaySidebarIfNeeded()
                }
                return
            }
            isHome = false
            selectedTag = nil
            selectedFolder = path
            InkDiagnostics.shared.recordAction("select_folder", detail: path == nil ? "all_notes" : "folder")
            if expandable, let path, !expandedFolders.contains(path) {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                    expandedFolders.insert(path)
                }
            }
            dismissOverlaySidebarIfNeeded()
        }
        .contextMenu {
            if let path {
                let parent = path.split(separator:"/").dropLast().joined(separator:"/")
                let siblings = parent.isEmpty ? topLevelFolders : subfolders(of:parent)
                if let i = siblings.firstIndex(of:path) {
                    if i > 0 { Button("上移") { store.reorderFolder(path,before:siblings[i-1]) } }
                    if i+1 < siblings.count { Button("下移") { store.reorderFolder(siblings[i+1],before:path) } }
                }
                Button {
                    newFolderParent = path
                    newFolderName = ""
                    showingNewFolder = true
                } label: {
                    Label("新建子文件夹", systemImage: "folder.badge.plus")
                }
                if path.contains("/") {
                    Button {
                        _ = place(path,target:nil,mode:.inside)
                    } label: {
                        Label("移出为主文件夹", systemImage: "arrow.up.left.square")
                    }
                }
                if let idx = topLevelFolders.firstIndex(of: path), idx > 0 {
                    Button {
                        store.reorderFolder(path, before: topLevelFolders[0])
                    } label: {
                        Label("置顶文件夹", systemImage: "arrow.up.to.line")
                    }
                }
                folderColorMenu(for: path)
                let folderExplicitLocked = privacyLock.lockedFolders.contains(path)
                Button {
                    if folderExplicitLocked {
                        Task { @MainActor in
                            let ok = await privacyLock.authenticate(reason: L10n("验证以取消文件夹锁定"))
                            if ok { privacyLock.setFolderLocked(false, path: path) }
                        }
                    } else {
                        privacyLock.setFolderLocked(true, path: path)
                        if selectedFolder == path || (selectedFolder?.hasPrefix(path + "/") == true) {
                            selectedFolder = nil
                            isHome = true
                        }
                    }
                } label: {
                    Label(
                        LocalizedStringKey(folderExplicitLocked ? "取消文件夹锁定" : "面容 ID 锁定文件夹"),
                        systemImage: folderExplicitLocked ? "lock.open" : privacyLock.biometrySystemImage
                    )
                }
                Button {
                    renameFolderTarget = path
                    renameFolderText = path.components(separatedBy: "/").last ?? path
                } label: {
                    Label("重命名", systemImage: "pencil")
                }
                Button(role: .destructive) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                        deleteFolderTarget = path
                    }
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
        }
        .popover(
            isPresented: Binding(
                get: { path != nil && deleteFolderTarget == path },
                set: { if !$0 && deleteFolderTarget == path { deleteFolderTarget = nil } }
            ),
            arrowEdge: .top
        ) {
            if let path {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Image(systemName: "trash.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.red)
                            .frame(width: 32, height: 32)
                            .background(Color.red.opacity(0.14), in: Circle())
                        Text("删除这个主题？")
                            .font(.headline)
                            .foregroundStyle(.primary)
                    }

                    Text("「\(title)」里面的笔记会移到未归档。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 10) {
                        Button {
                            deleteFolderTarget = nil
                        } label: {
                            Text("取消")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 16)
                                .frame(height: 36)
                                .liquidGlass(cornerRadius: 999, interactive: true)
                                .contentShape(Capsule())
                                .hoverEffect(.lift)
                        }
                        .buttonStyle(LiquidGlassCircleButtonStyle())

                        Spacer(minLength: 6)

                        Button {
                            InkDiagnostics.shared.recordAction("delete_folder")
                            store.deleteFolder(path)
                            if selectedFolder == path {
                                selectedFolder = nil
                            }
                            deleteFolderTarget = nil
                        } label: {
                            Text("删除主题")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .frame(height: 36)
                                .background(Color.red, in: Capsule())
                                .contentShape(Capsule())
                                .hoverEffect(.lift)
                        }
                        .buttonStyle(LiquidGlassCircleButtonStyle())
                    }
                }
                .padding(18)
                .frame(width: 288)
                .popoverCompactAdaptationIfAvailable()
            }
        }
    }

    // MARK: - Main Grid / List

    private var mainContent: some View {
        let _ = appTheme.themeHex
        let isSearching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let headerTitle = home ? "" : (isSearching ? L10n("搜索结果") : (selectedTag.map { "#\($0)" } ?? selectedFolder?.components(separatedBy: "/").last ?? L10n(tab.rawValue)))
        let isMainAtWindowLeading = isOverlaySidebar || !showingSidebar
        let leadingPad: CGFloat = isMainAtWindowLeading && windowControlsLeading > 0
            ? max(contentHorizontalPadding, windowControlsLeading + 8)
            : contentHorizontalPadding
        let inlineBatchBar = isSelecting && (layoutWidth - leadingPad) >= 560
        let availableHeaderWidth = layoutWidth - leadingPad
        let showInlineViewToggle = (!home || isSearching) && !isSelecting && availableHeaderWidth >= 340
        let showBatchShortcut = !isSelecting && !isSearching && !visibleItems.isEmpty && availableHeaderWidth >= 360
        return VStack(spacing: 0) {
            // Row 1: Original Markable top action bar (sidebar + direct view switcher on left; sort + select + settings(if sidebar closed) + themed New on right)
            HStack(alignment: .center, spacing: isCompactHeader ? 8 : 10) {
                HStack(spacing: 8) {
                    Button {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                            drawerDragOffset = 0
                            isDraggingDrawer = false
                            showingSidebar.toggle()
                            InkDiagnostics.shared.recordAction("toggle_sidebar", detail: showingSidebar ? "open" : "close")
                        }
                    } label: {
                        Image(systemName: "sidebar.left")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(showingSidebar ? Color.markAccent : Color.primary)
                            .frame(width: 40, height: 40)
                            .liquidGlass(cornerRadius: 999, interactive: true)
                            .contentShape(Circle())
                            .contentShape(.hoverEffect, Circle())
                            .hoverEffect(.lift)
                    }
                    .buttonStyle(LiquidGlassCircleButtonStyle())
                    .accessibilityLabel(Text(LocalizedStringKey(showingSidebar ? "收起侧栏" : "展开侧栏")))

                    if !showingSidebar {
                        Button {
                            InkDiagnostics.shared.recordAction("open_settings", detail: "header_sidebar_collapsed")
                            showingSettings = true
                        } label: {
                            Image(systemName: "gearshape")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 40, height: 40)
                                .liquidGlass(cornerRadius: 999, interactive: true)
                                .contentShape(Circle())
                                .contentShape(.hoverEffect, Circle())
                                .hoverEffect(.lift)
                        }
                        .buttonStyle(LiquidGlassCircleButtonStyle())
                        .accessibilityLabel("设置")
                    }

                    // Native Liquid Glass segmented tabs for 1-tap Grid / List switching
                    if showInlineViewToggle {
                        Picker("视图模式", selection: Binding(
                            get: { isListMode },
                            set: { next in
                                withAnimation(.easeOut(duration: 0.20)) {
                                    if !isSearching { isHome = false }
                                    isListMode = next
                                }
                                InkDiagnostics.shared.recordAction("toggle_view_mode", detail: next ? "list" : "grid")
                            }
                        )) {
                            Image(systemName: "square.grid.2x2")
                                .accessibilityLabel("网格视图")
                                .tag(false)
                            Image(systemName: "list.bullet")
                                .accessibilityLabel("列表视图")
                                .tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 86, height: 36)
                        .tint(Color.markAccent)
                    }
                }

                Spacer(minLength: 4)

                if inlineBatchBar {
                    batchSelectionBar
                } else if !isSelecting {
                    HStack(spacing: 8) {
                        if showBatchShortcut {
                            Button {
                                selectedItemIDs.removeAll()
                                isSelecting = true
                            } label: {
                                Image(systemName: "checkmark.circle")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .frame(width: 40, height: 40)
                                    .liquidGlass(cornerRadius: 999, interactive: true)
                                    .contentShape(Circle())
                                    .contentShape(.hoverEffect, Circle())
                                    .hoverEffect(.lift)
                            }
                            .buttonStyle(LiquidGlassCircleButtonStyle())
                            .accessibilityLabel("批量选择笔记")
                        }

                        Menu {
                            Section("排序方式") {
                                ForEach(LibrarySortMode.allCases) { mode in
                                    Button {
                                        sortMode = mode
                                    } label: {
                                        if sortMode == mode {
                                            Label(LocalizedStringKey(mode.rawValue), systemImage: "checkmark")
                                        } else {
                                            Text(LocalizedStringKey(mode.rawValue))
                                        }
                                    }
                                }
                            }
                            if !showInlineViewToggle || !showBatchShortcut || isMainAtWindowLeading {
                                Section("视图与管理") {
                                    if !showInlineViewToggle {
                                        Button {
                                            withAnimation(.easeOut(duration: 0.20)) {
                                                if !isSearching { isHome = false }
                                                isListMode.toggle()
                                            }
                                            InkDiagnostics.shared.recordAction("toggle_view_mode", detail: isListMode ? "list" : "grid")
                                        } label: {
                                            Label(LocalizedStringKey(isListMode ? "切换为网格预览" : "切换为紧凑列表"),
                                                  systemImage: isListMode ? "square.grid.2x2" : "list.bullet")
                                        }
                                    }
                                    if !showBatchShortcut && !visibleItems.isEmpty {
                                        Button {
                                            selectedItemIDs.removeAll()
                                            isSelecting = true
                                        } label: {
                                            Label("批量选择笔记", systemImage: "checkmark.circle")
                                        }
                                    }
                                    if isMainAtWindowLeading {
                                        Button {
                                            InkDiagnostics.shared.recordAction("open_settings", detail: "header_menu")
                                            showingSettings = true
                                        } label: {
                                            Label("偏好设置", systemImage: "gearshape")
                                        }
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.up.arrow.down")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 40, height: 40)
                                .liquidGlass(cornerRadius: 999, interactive: true)
                                .contentShape(Circle())
                        }
                        .contentShape(Circle())
                        .contentShape(.hoverEffect, Circle())
                        .hoverEffect(.lift)
                        .buttonStyle(LiquidGlassCircleButtonStyle())
                        .accessibilityLabel("排序与管理")
                    }

                    newMenu
                }
            }
            .padding(.leading, leadingPad)
            .padding(.trailing, contentHorizontalPadding)
            .padding(.top, isCompactHeader ? 12 : 16)
            .padding(.bottom, headerTitle.isEmpty ? (isCompactHeader ? 10 : 14) : 8)

            // Row 2: Dedicated Notability-style bold section title row (never collides with top buttons)
            if !headerTitle.isEmpty {
                HStack {
                    Text(headerTitle)
                        .font(.system(size: isCompactHeader ? 28 : 32, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                    Spacer()
                }
                .padding(.horizontal, contentHorizontalPadding)
                .padding(.bottom, 12)
            }

            // Narrow-screen dedicated batch selection bar (avoids squeezing header)
            if isSelecting && !inlineBatchBar {
                ScrollView(.horizontal, showsIndicators: false) {
                    batchSelectionBar
                        .padding(.horizontal, contentHorizontalPadding)
                }
                .padding(.bottom, 10)
            }

            // Inline search bar when searching in narrow/Slide Over overlay mode (sidebar closed)
            if isOverlaySidebar && !showingSidebar && !searchText.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("搜索标题、PDF、手写、#标签、转写", text: $searchText)
                        .textFieldStyle(.plain)
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, contentHorizontalPadding)
                .padding(.bottom, 10)
            }

            if !home && !isHome && selectedFolder == nil && selectedTag == nil && searchText.isEmpty { tabs }
            if let activeTag = selectedTag, searchText.isEmpty {
                taggedPagesContent(tag: activeTag)
            } else if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                globalSearchResultsContent
            } else if home {
                ScrollView {
                    VStack(alignment: .leading, spacing: isUltraNarrow ? 16 : 22) {
                        // Original Markable workspace greeting banner
                        HStack(alignment: .center, spacing: 14) {
                            MarkableLogoView()
                                .frame(width: isUltraNarrow ? 44 : 52, height: isUltraNarrow ? 48 : 56)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(Date.now.formatted(.dateTime.month().day().weekday(.wide).locale(appLanguage.resolvedLocale)))
                                    .font(isUltraNarrow ? .title3.bold() : .title2.bold())
                                Text("共 \(store.items.count) 篇笔记与白板")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.top, 4)

                        quickActions

                        HStack {
                            Text("最近编辑")
                                .font(.title3.bold())
                            Spacer()
                            if !store.items.isEmpty {
                                Button("查看全部") {
                                    isHome = false
                                    selectedFolder = nil
                                    selectedTag = nil
                                }
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color.markAccent)
                            }
                        }
                        .padding(.top, isUltraNarrow ? 8 : 12)
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: isUltraNarrow ? 14 : 20) {
                                ForEach(store.items.sorted { $0.modifiedAt > $1.modifiedAt }.prefix(20)) { item in
                                    noteLink(item) {
                                        DocumentCard(item: item, selectionState: nil, store: store)
                                            .frame(width: isUltraNarrow ? 164 : 202)
                                    }
                                }
                            }.padding(.vertical, 10)
                        }.frame(height: store.items.isEmpty ? 0 : (isUltraNarrow ? 236 : 272))
                        if store.items.isEmpty { Text("新建或导入第一篇笔记").foregroundStyle(.secondary) }
                    }
                    .padding(.horizontal, contentHorizontalPadding)
                    .padding(.top, isCompactHeader ? 14 : 22)
                    .padding(.bottom, isSelecting ? 92 : (isCompactHeader ? 14 : 22))
                }
            } else if visibleItems.isEmpty && children.isEmpty {
                emptyState
            } else if isListMode {
                listContent
            } else {
                gridContent
            }
        }
        .overlay(alignment: .bottom) {
            if isSelecting {
                bottomBatchExportBar
                    .padding(.horizontal, contentHorizontalPadding)
                    .padding(.bottom, 22)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.30, dampingFraction: 0.84), value: isSelecting)
    }

    /// Floating centered bottom Liquid Glass batch export pills (60% themed tint; collapses cleanly to icon-only on narrow screens).
    private var bottomBatchExportBar: some View {
        let availableMainW = max(200, layoutWidth - activeInlineSidebarWidth)
        let iconOnly = availableMainW < 390
        let disabled = selectedItemIDs.isEmpty || isQuickExporting
        return HStack(spacing: iconOnly ? 18 : 16) {
            Button {
                runLibraryQuickExport(items: selectedLibraryItems, clearSelectionOnFinish: true)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 16, weight: .semibold))
                    if !iconOnly {
                        Text("批量快速导出")
                            .font(.system(size: 15, weight: .semibold))
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, iconOnly ? 0 : 20)
                .frame(width: iconOnly ? 52 : nil, height: 48)
                .themedLiquidGlassCapsule(tint: Color.markAccent, opacity: 0.60)
                .contentShape(Capsule())
                .hoverEffect(.lift)
            }
            .buttonStyle(LiquidGlassCircleButtonStyle())
            .accessibilityLabel("批量快速导出")
            .help(L10n("批量快速导出"))
            .opacity(disabled ? 0.45 : 1.0)
            .disabled(disabled)

            Button {
                batchExportItems = selectedLibraryItems
                if !batchExportItems.isEmpty {
                    showingBatchExportSheet = true
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "square.and.arrow.up.on.square")
                        .font(.system(size: 16, weight: .semibold))
                    if !iconOnly {
                        Text("批量导出")
                            .font(.system(size: 15, weight: .semibold))
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, iconOnly ? 0 : 20)
                .frame(width: iconOnly ? 52 : nil, height: 48)
                .themedLiquidGlassCapsule(tint: Color.markAccent, opacity: 0.60)
                .contentShape(Capsule())
                .hoverEffect(.lift)
            }
            .buttonStyle(LiquidGlassCircleButtonStyle())
            .accessibilityLabel("批量导出")
            .help(L10n("批量导出"))
            .opacity(disabled ? 0.45 : 1.0)
            .disabled(disabled)
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    // MARK: - Cross-Notebook Global Search Results (Deduplicated Per-File Grid / List)

    private struct DeduplicatedSearchNote: Identifiable {
        let item: LibraryItem
        let firstHit: GlobalSearchService.SearchHit?
        let hits: [GlobalSearchService.SearchHit]
        let matchCount: Int
        var id: UUID { item.id }
    }

    private var deduplicatedSearchNotes: [DeduplicatedSearchNote] {
        let hits = globalSearchHits
        var groupedHits: [UUID: [GlobalSearchService.SearchHit]] = [:]
        for hit in hits {
            groupedHits[hit.item.id, default: []].append(hit)
        }
        var results: [DeduplicatedSearchNote] = []
        var seen = Set<UUID>()

        for item in visibleItems {
            guard seen.insert(item.id).inserted else { continue }
            let itemHits = groupedHits[item.id]?.sorted { $0.pageIndex < $1.pageIndex } ?? []
            results.append(DeduplicatedSearchNote(
                item: item,
                firstHit: itemHits.first,
                hits: itemHits,
                matchCount: itemHits.count
            ))
        }

        for hit in hits {
            guard seen.insert(hit.item.id).inserted else { continue }
            let itemHits = groupedHits[hit.item.id]?.sorted { $0.pageIndex < $1.pageIndex } ?? [hit]
            results.append(DeduplicatedSearchNote(
                item: hit.item,
                firstHit: itemHits.first,
                hits: itemHits,
                matchCount: itemHits.count
            ))
        }
        return results
    }

    private func searchMatchBadgeText(for entry: DeduplicatedSearchNote) -> String {
        guard let first = entry.firstHit else { return "" }
        let pageLabel = entry.item.isWhiteboard
            ? L10n("白板")
            : L10nFormat("第 %lld 页", Int64(first.pageIndex + 1))
        if entry.matchCount > 1 {
            return "\(pageLabel) · \(L10nFormat("%lld 处匹配", Int64(entry.matchCount)))"
        }
        return pageLabel
    }

    private var globalSearchResultsContent: some View {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = deduplicatedSearchNotes
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let ocrNote = searchIndex.ocrProgressText {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(ocrNote).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, contentHorizontalPadding)
                }

                if notes.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 38))
                            .foregroundStyle(.secondary)
                        Text("未在标题、PDF、手写、标签或转写中找到「\(searchText)」")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 60)
                } else if isListMode {
                    LazyVStack(spacing: 0) {
                        ForEach(notes) { entry in
                            let isLocked = privacyLock.isNoteCurrentlyLocked(entry.item)
                            Button {
                                if isLocked {
                                    Task { @MainActor in
                                        if await privacyLock.unlockNote(entry.item) {
                                            remember(entry.item)
                                            openNew(entry.item, page: entry.firstHit?.pageIndex, searchQuery: trimmed, searchHits: entry.hits)
                                        }
                                    }
                                } else {
                                    remember(entry.item)
                                    openNew(entry.item, page: entry.firstHit?.pageIndex, searchQuery: trimmed, searchHits: entry.hits)
                                }
                            } label: {
                                HStack(spacing: isUltraNarrow ? 14 : 18) {
                                    LibraryCover(item: entry.item, store: store)
                                        .frame(width: isUltraNarrow ? 84 : 118, height: isUltraNarrow ? 68 : 92)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        .shadow(color: .black.opacity(0.10), radius: 6, y: 2)
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(entry.item.title)
                                            .font(isUltraNarrow ? .system(size: 16, weight: .semibold) : .system(size: 18, weight: .semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                        HStack(spacing: 8) {
                                            FolderChip(store: store, path: entry.item.folder)
                                            if isLocked {
                                                Label("已锁定笔记", systemImage: "lock.fill")
                                                    .font(.caption2.weight(.semibold))
                                                    .padding(.horizontal, 8)
                                                    .padding(.vertical, 3)
                                                    .background(Color.secondary.opacity(0.14), in: Capsule())
                                                    .foregroundStyle(.secondary)
                                            } else if let first = entry.firstHit {
                                                Label(searchMatchBadgeText(for: entry), systemImage: first.kind.systemImage)
                                                    .font(.caption2.weight(.semibold))
                                                    .padding(.horizontal, 8)
                                                    .padding(.vertical, 3)
                                                    .background(Color.markAccent.opacity(0.14), in: Capsule())
                                                    .foregroundStyle(Color.markAccent)
                                                    .lineLimit(1)
                                            }
                                            if isUltraNarrow {
                                                Text(entry.item.modifiedAt.formatted(.dateTime.month().day()))
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        if !isLocked, let snippet = entry.firstHit?.snippet, !snippet.isEmpty {
                                            Text(snippet)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                    if !isUltraNarrow {
                                        Text(entry.item.modifiedAt.formatted(.dateTime.year().month().day()))
                                            .font(.system(size: 15))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.vertical, 11)
                                .frame(maxWidth: .infinity)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contextMenu { itemContextMenu(entry.item) }
                        }
                    }
                    .padding(.horizontal, contentHorizontalPadding)
                } else {
                    LazyVGrid(columns: columns, spacing: gridColumnSpacing) {
                        ForEach(notes) { entry in
                            let isLocked = privacyLock.isNoteCurrentlyLocked(entry.item)
                            Button {
                                if isLocked {
                                    Task { @MainActor in
                                        if await privacyLock.unlockNote(entry.item) {
                                            remember(entry.item)
                                            openNew(entry.item, page: entry.firstHit?.pageIndex, searchQuery: trimmed, searchHits: entry.hits)
                                        }
                                    }
                                } else {
                                    remember(entry.item)
                                    openNew(entry.item, page: entry.firstHit?.pageIndex, searchQuery: trimmed, searchHits: entry.hits)
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    DocumentCard(item: entry.item, selectionState: nil, store: store)
                                    if isLocked {
                                        Label("已锁定笔记", systemImage: "lock.fill")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(Color.secondary.opacity(0.14), in: Capsule())
                                            .foregroundStyle(.secondary)
                                    } else if let first = entry.firstHit {
                                        HStack(spacing: 5) {
                                            Image(systemName: first.kind.systemImage)
                                                .font(.caption2.weight(.semibold))
                                            Text(searchMatchBadgeText(for: entry))
                                                .font(.caption2.weight(.semibold))
                                                .lineLimit(1)
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Color.markAccent.opacity(0.13), in: Capsule())
                                        .foregroundStyle(Color.markAccent)

                                        if !first.snippet.isEmpty {
                                            Text(first.snippet)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .padding(.horizontal, 2)
                                        }
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .contextMenu { itemContextMenu(entry.item) }
                        }
                    }
                    .animation(.spring(response: 0.36, dampingFraction: 0.86), value: gridColumnCount)
                    .animation(.spring(response: 0.36, dampingFraction: 0.86), value: showingSidebar)
                    .padding(.horizontal, contentHorizontalPadding)
                }
            }
            .padding(.bottom, 32)
        }
    }

    // MARK: - Page #Tags Aggregation Hub (Noteful style)

    private func taggedPagesContent(tag: String) -> some View {
        let refs = searchIndex.pages(withTag: tag, in: store.items)
        return ScrollView {
            if refs.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "number")
                        .font(.system(size: 38))
                        .foregroundStyle(.secondary)
                    Text("标签 #\(tag) 下暂无页面")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 60)
            } else {
                LazyVGrid(columns: isUltraNarrow
                    ? [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
                    : [GridItem(.adaptive(minimum: 195, maximum: 250), spacing: 18)], spacing: isUltraNarrow ? 14 : 20) {
                    ForEach(refs) { ref in
                        let locked = privacyLock.isNoteCurrentlyLocked(ref.item)
                        let activeTagTint = tagColors.color(for: tag)
                        Button {
                            if locked {
                                Task { @MainActor in
                                    if await privacyLock.unlockNote(ref.item) {
                                        openNew(ref.item, page: ref.pageIndex)
                                    }
                                }
                            } else {
                                openNew(ref.item, page: ref.pageIndex)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                TaggedPagePreviewImage(item: ref.item, pageIndex: ref.pageIndex, store: store)
                                    .frame(maxWidth: .infinity)
                                    .blur(radius: locked ? 18 : 0)
                                    .overlay {
                                        if locked {
                                            ZStack {
                                                Color.black.opacity(0.18)
                                                Image(systemName: "lock.fill")
                                                    .font(.title3.weight(.semibold))
                                                    .foregroundStyle(.white)
                                                    .padding(12)
                                                    .background(.ultraThinMaterial, in: Circle())
                                            }
                                        }
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                                    )
                                    .shadow(color: .black.opacity(0.08), radius: 4, y: 2)

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(ref.item.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    HStack(spacing: 6) {
                                        if ref.item.isWhiteboard {
                                            Text("白板")
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.secondary)
                                        } else {
                                            Text("第 \(ref.pageIndex + 1) 页")
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Text(ref.tags.prefix(2).map { "#\($0)" }.joined(separator: " "))
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(activeTagTint)
                                            .lineLimit(1)
                                    }
                                }
                            }
                            .padding(10)
                            .background(Color(uiColor: .secondarySystemGroupedBackground),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, contentHorizontalPadding)
                .padding(.bottom, 30)
            }
        }
    }

    private var quickActions: some View {
        let folder = selectedFolder ?? "未分类"
        let cards: [(title: String, subtitle: String, icon: String, action: () -> Void)] = [
            ("新建笔记", "挑选纸张与封面", "doc.badge.plus", { creatingNotebook = true }),
            ("无限白板", "自由延伸画布", "rectangle.dashed", {
                openNew(store.createWhiteboard(template: EditorDefaults.template(board: true), folder: folder))
            }),
            ("导入文件", "PDF / .ntb / .mark", "square.and.arrow.down", { showingImporter = true }),
            ("录音笔记", "边记边同步转写", "mic.fill", {
                openNew(store.createNotebook(template: EditorDefaults.template(board: false), folder: folder), record: true)
            })
        ]
        let gridCols = Array(repeating: GridItem(.flexible(), spacing: 10), count: isUltraNarrow ? 2 : 4)
        return LazyVGrid(columns: gridCols, spacing: 10) {
            ForEach(Array(cards.enumerated()), id: \.offset) { _, card in
                Button(action: card.action) {
                    HStack(spacing: 10) {
                        Image(systemName: card.icon)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color.markAccent)
                            .frame(width: 34, height: 34)
                            .background(Color.markAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(LocalizedStringKey(card.title))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if !isUltraNarrow {
                                Text(LocalizedStringKey(card.subtitle))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color(uiColor: .secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
                .hoverEffect(.lift)
            }
        }
    }

    private var folderLinks: some View {
        ForEach(children, id: \.self) { path in
            let tint = folderTint(path)
            let isLockedFolder = privacyLock.isFolderCurrentlyLocked(path)
            Button {
                if isLockedFolder {
                    Task { @MainActor in
                        if await privacyLock.unlockFolder(path) {
                            selectedTag = nil
                            selectedFolder = path
                            expandedFolders.insert(path)
                        }
                    }
                } else {
                    selectedTag = nil
                    selectedFolder = path
                    expandedFolders.insert(path)
                }
            } label: {
                HStack {
                    Image(systemName: "folder.fill").foregroundStyle(tint)
                    Text(path.components(separatedBy: "/").last ?? path).font(.headline)
                    if privacyLock.isFolderProtected(path) {
                        Image(systemName: isLockedFolder ? "lock.fill" : "lock.open.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(String(store.count(in: path)))
                    Image(systemName: "chevron.right").font(.caption)
                }.padding(.horizontal, 16).frame(minHeight: 50).contentShape(Rectangle())
                .background(
                    colorfulFolders ? tint.opacity(colorScheme == .dark ? 0.22 : 0.14) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(colorfulFolders ? tint.opacity(0.35) : Color.secondary.opacity(0.25))
                )
            }.buttonStyle(.plain).padding(.vertical, 4)
            .background(hover?.target == path ? Color.markAccent.opacity(0.16) : Color.clear,in:RoundedRectangle(cornerRadius:12))
            .contextMenu {
                folderColorMenu(for: path)
            }
            .onDrop(of:[dragType],delegate:receiver(path))
        }
    }

    private var selectedLibraryItems: [LibraryItem] {
        let candidates = home ? Array(store.items.sorted { $0.modifiedAt > $1.modifiedAt }.prefix(20)) : visibleItems
        let ordered = candidates.filter { selectedItemIDs.contains($0.id) }
        if ordered.count == selectedItemIDs.count { return ordered }
        let orderedIDs = Set(ordered.map(\.id))
        return ordered + store.items.filter { selectedItemIDs.contains($0.id) && !orderedIDs.contains($0.id) }
    }

    private func runLibraryQuickExport(items: [LibraryItem], clearSelectionOnFinish: Bool = false) {
        guard !items.isEmpty, !isQuickExporting else { return }
        let session = UUID()
        quickExportSessionID = session
        isQuickExporting = true
        quickExportProgress = 0.04
        quickExportTitle = items.count > 1
            ? L10nFormat("正在批量导出 %d 份笔记...", items.count)
            : L10n("正在全力导出...")
        quickExportStageText = L10n("正在准备导出内容...")

        let showImmediately = items.count > 1 || items.contains { $0.isWhiteboard || $0.pageCount >= 6 }
        if showImmediately {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                showQuickExportOverlay = true
            }
        } else {
            showQuickExportOverlay = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                if isQuickExporting && quickExportSessionID == session {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                        showQuickExportOverlay = true
                    }
                }
            }
        }

        let storeRef = store
        DispatchQueue.global(qos: .userInitiated).async {
            let urls = Self.exportNotesBatch(items: items, store: storeRef, makeOptions: { item, pageCount in
                DocumentStore.ExportOptions(pages: Array(0..<max(1, pageCount)))
            }, progress: { frac, stage in
                DispatchQueue.main.async {
                    guard quickExportSessionID == session else { return }
                    withAnimation(.easeOut(duration: 0.18)) {
                        quickExportProgress = max(quickExportProgress, min(max(frac, 0), 1))
                    }
                    quickExportStageText = stage
                }
            })

            DispatchQueue.main.async {
                guard quickExportSessionID == session else { return }
                let finalize = {
                    isQuickExporting = false
                    showQuickExportOverlay = false
                    if !urls.isEmpty {
                        if clearSelectionOnFinish {
                            selectedItemIDs.removeAll()
                            isSelecting = false
                        }
                        libraryExportPayload = ExportActivityPayload(urls: urls, temporary: true)
                    } else {
                        store.errorMessage = L10n("导出失败，请稍后重试。")
                    }
                }
                if !urls.isEmpty && showQuickExportOverlay {
                    withAnimation(.easeOut(duration: 0.14)) {
                        quickExportProgress = 1.0
                    }
                    quickExportStageText = L10n("导出完成，即将调起分享...")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: finalize)
                } else {
                    finalize()
                }
            }
        }
    }

    static func exportNotesBatch(
        items: [LibraryItem],
        store: DocumentStore,
        makeOptions: (LibraryItem, Int) -> DocumentStore.ExportOptions,
        progress: @escaping (Double, String) -> Void
    ) -> [URL] {
        guard !items.isEmpty else { return [] }
        let total = items.count
        let fm = FileManager.default
        let batchDir = total > 1
            ? fm.temporaryDirectory.appendingPathComponent("InkPageBatch-\(UUID().uuidString)", isDirectory: true)
            : nil
        if let batchDir {
            try? fm.createDirectory(at: batchDir, withIntermediateDirectories: true)
        }
        var usedNames: Set<String> = []
        var collected: [URL] = []

        for (index, item) in items.enumerated() {
            let baseFrac = Double(index) / Double(total)
            let span = 1.0 / Double(total)
            if total > 1 {
                progress(baseFrac + span * 0.04, L10nFormat("(%d/%d) 正在准备「%@」...", index + 1, total, item.title))
            } else {
                progress(0.05, L10n("正在准备导出内容..."))
            }
            let ink = store.loadInk(for: item)
            let count = item.isWhiteboard ? 1 : (store.loadDocument(for: item)?.pageCount ?? item.pageCount)
            let opts = makeOptions(item, max(1, count))
            let urls = store.exportCustomURLs(item: item, ink: ink, options: opts) { subFrac, subStage in
                let overall = baseFrac + min(max(subFrac, 0), 1) * span
                if total > 1 {
                    progress(overall, L10nFormat("(%d/%d) %@ · %@", index + 1, total, item.title, subStage))
                } else {
                    progress(overall, subStage)
                }
            }
            if let batchDir {
                for url in urls {
                    let ext = url.pathExtension
                    let stem = url.deletingPathExtension().lastPathComponent
                    var candidate = url.lastPathComponent
                    var suffix = 2
                    while usedNames.contains(candidate.lowercased()) {
                        candidate = ext.isEmpty ? "\(stem) (\(suffix))" : "\(stem) (\(suffix)).\(ext)"
                        suffix += 1
                    }
                    usedNames.insert(candidate.lowercased())
                    let dst = batchDir.appendingPathComponent(candidate)
                    if (try? fm.copyItem(at: url, to: dst)) != nil {
                        collected.append(dst)
                    } else {
                        collected.append(url)
                    }
                }
            } else {
                collected.append(contentsOf: urls)
            }
        }
        return collected
    }

    private var batchSelectionBar: some View {
        let candidates = home ? Array(store.items.sorted { $0.modifiedAt > $1.modifiedAt }.prefix(20)) : visibleItems
        return HStack(spacing: 10) {
            Text("已选 \(selectedItemIDs.count) 项")
                .font(.subheadline.weight(.semibold))
            Button(LocalizedStringKey(selectedItemIDs.count == candidates.count ? "取消全选" : "全选")) {
                if selectedItemIDs.count == candidates.count {
                    selectedItemIDs.removeAll()
                } else {
                    selectedItemIDs = Set(candidates.map(\.id))
                }
            }
            .buttonStyle(.bordered)

            Menu {
                ForEach(["未分类"] + store.folders.filter { $0 != "未分类" }, id: \.self) { folder in
                    Button(folder == "未分类" ? L10n("移到未归档") : folder) {
                        let targets = store.items.filter { selectedItemIDs.contains($0.id) }
                        for item in targets { store.move(item, to: folder) }
                        selectedItemIDs.removeAll()
                        isSelecting = false
                    }
                }
            } label: {
                Label("移动", systemImage: "folder")
            }
            .buttonStyle(.bordered)
            .disabled(selectedItemIDs.isEmpty)

            Button(role: .destructive) {
                confirmingBatchDelete = true
            } label: {
                Label("删除", systemImage: "trash")
            }
            .buttonStyle(.bordered)
            .disabled(selectedItemIDs.isEmpty)

            Button("完成") {
                selectedItemIDs.removeAll()
                isSelecting = false
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.markAccent)
        }
    }

    private var gridContent: some View {
        ScrollView {
            VStack(spacing: 0) { folderLinks }.padding(.horizontal, contentHorizontalPadding)
            LazyVGrid(columns: columns, spacing: gridColumnSpacing) {
                ForEach(visibleItems) { item in
                    noteLink(item) { DocumentCard(item:item,selectionState:nil,store:store) }
                }
            }
            .animation(.spring(response: 0.36, dampingFraction: 0.86), value: gridColumnCount)
            .animation(.spring(response: 0.36, dampingFraction: 0.86), value: showingSidebar)
            .animation(.spring(response: 0.36, dampingFraction: 0.86), value: Int((layoutWidth / 16).rounded()))
            .padding(.horizontal, contentHorizontalPadding)
            .padding(.bottom, isSelecting ? 92 : 32)
            .sweepSelection(visibleItems.map(\.id),selection:$selectedItemIDs,enabled:isSelecting)
        }
    }

    @ViewBuilder private func noteLink<Label:View>(_ item: LibraryItem, @ViewBuilder label: () -> Label) -> some View {
        let ids:Set<UUID> = isSelecting && selectedItemIDs.contains(item.id) ? selectedItemIDs : [item.id]
        Group {
            if isSelecting {
                Button {
                    if !selectedItemIDs.insert(item.id).inserted { selectedItemIDs.remove(item.id) }
                } label: {
                    label().contentShape(Rectangle()).overlay(alignment:.topLeading) {
                        Image(systemName:selectedItemIDs.contains(item.id) ? "checkmark.circle.fill" : "circle")
                            .font(.title2).foregroundStyle(Color.markAccent).background(.white,in:Circle()).padding(6).allowsHitTesting(false)
                    }
                }.buttonStyle(.plain)
            } else if privacyLock.isNoteCurrentlyLocked(item) {
                Button {
                    Task { @MainActor in
                        if await privacyLock.unlockNote(item) {
                            InkDiagnostics.shared.recordAction("open_locked_note", detail: item.isWhiteboard ? "whiteboard" : "note", flushImmediately: true)
                            remember(item)
                            openNew(item)
                        }
                    }
                } label: { label() }
                    .buttonStyle(.plain).contextMenu { itemContextMenu(item) }
            } else {
                NavigationLink {
                    EditorView(item:item,store:store).onAppear {
                        InkDiagnostics.shared.recordAction("open_existing_note", detail: item.isWhiteboard ? "whiteboard" : "note", flushImmediately: true)
                        remember(item)
                    }
                } label: { label() }
                    .buttonStyle(.plain).contextMenu { itemContextMenu(item) }
            }
        }.sweepItem(item.id,enabled:isSelecting).onDrag { provider(.notes(ids)) } preview: {
            let isDark = colorScheme == .dark
            let cardBG = isDark ? Color(white: 0.14) : Color(uiColor: .systemBackground)
            let coverBG = isDark ? Color(white: 0.11) : Color(uiColor: .secondarySystemBackground)
            let ordered = [item] + visibleItems.filter { $0.id != item.id && ids.contains($0.id) }
            StackedDragDeck(items: Array(ordered.prefix(3)), totalCount: ids.count, cardSize: CGSize(width: 158, height: 192)) { entry, isFront in
                VStack(alignment: .leading, spacing: 0) {
                    ZStack(alignment: .topLeading) {
                        LibraryCover(item: entry, store: store)
                            .frame(width: 158, height: 136)
                            .clipped()
                        if ids.count > 1 && isFront {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 18))
                                .foregroundStyle(Color.markAccent)
                                .background(isDark ? Color(white: 0.16) : .white, in: Circle())
                                .padding(7)
                        }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.title)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(isDark ? Color.white : Color.primary)
                            .lineLimit(1)
                        Text(entry.modifiedAt.formatted(.dateTime.year().month().day()))
                            .font(.caption2)
                            .foregroundStyle(isDark ? Color.white.opacity(0.65) : Color.secondary)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(cardBG)
                }
                .background(coverBG)
            }
            .environment(\.colorScheme, colorScheme)
            .preferredColorScheme(colorScheme)
        }
    }

    private var listContent: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                folderLinks
                ForEach(visibleItems) { item in
                    noteLink(item) {
                        HStack(spacing: isUltraNarrow ? 14 : 18) {
                            LibraryCover(item: item, store: store)
                                .frame(width: isUltraNarrow ? 84 : 118, height: isUltraNarrow ? 68 : 92)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .shadow(color: .black.opacity(0.10), radius: 6, y: 2)
                            VStack(alignment:.leading,spacing:6) {
                                Text(item.title)
                                    .font(isUltraNarrow ? .system(size: 16, weight: .semibold) : .system(size: 18, weight: .semibold))
                                    .lineLimit(2)
                                HStack(spacing: 8) {
                                    FolderChip(store:store, path:item.folder)
                                    if isUltraNarrow {
                                        Text(item.modifiedAt.formatted(.dateTime.month().day()))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            Spacer(minLength: 4)
                            if !isUltraNarrow {
                                Text(item.modifiedAt.formatted(.dateTime.year().month().day()))
                                    .font(.system(size: 15)).foregroundStyle(.secondary)
                            }
                        }.padding(.vertical,11).frame(maxWidth:.infinity).contentShape(Rectangle())

                    }
                }
            }.padding(.horizontal, contentHorizontalPadding)
            .sweepSelection(visibleItems.map(\.id),selection:$selectedItemIDs,enabled:isSelecting,list:true)
        }
    }

    @ViewBuilder
    private func itemContextMenu(_ item: LibraryItem) -> some View {
        let key = item.id.uuidString
        let marked = starred.contains(key)
        Button {
            var ids = Set(starred.components(separatedBy: ",").filter { !$0.isEmpty })
            if marked { ids.remove(key) } else { ids.insert(key) }
            starred = ids.sorted().joined(separator: ",")
        } label: { Label(LocalizedStringKey(marked ? "取消收藏" : "收藏"), systemImage: marked ? "star.fill" : "star") }
        Button {
            renameTarget = item
            renameText = item.title
        } label: {
            Label("重命名", systemImage: "pencil")
        }
        Menu {
            ForEach(["未分类"] + store.folders.filter { $0 != "未分类" }, id: \.self) { folder in
                Button {
                    store.move(item, to: folder)
                } label: {
                    if item.folder == folder {
                        Label(folder == "未分类" ? L10n("未归档") : folder, systemImage: "checkmark")
                    } else {
                        Text(folder == "未分类" ? L10n("移到未归档") : folder)
                    }
                }
            }
        } label: {
            Label("移动到主题", systemImage: "folder")
        }
        let isNoteLocked = item.isLocked || privacyLock.lockedNoteIDs.contains(item.id)
        Button {
            if isNoteLocked {
                Task { @MainActor in
                    let ok = await privacyLock.authenticate(reason: L10nFormat("验证以取消锁定「%@」", item.title))
                    if ok { store.setLocked(false, for: item) }
                }
            } else {
                store.setLocked(true, for: item)
            }
        } label: {
            Label(
                LocalizedStringKey(isNoteLocked ? "取消面容 ID 锁定" : "面容 ID 上锁"),
                systemImage: isNoteLocked ? "lock.open" : privacyLock.biometrySystemImage
            )
        }
        Button {
            runLibraryQuickExport(items: [item])
        } label: {
            Label("快速导出", systemImage: "square.and.arrow.up")
        }
        Button { exportItem = item } label: {
            Label("导出为…", systemImage: "square.and.arrow.up.on.square")
        }
        Button {
            libraryInfoTarget = item
        } label: {
            Label("笔记信息", systemImage: "info.circle")
        }
        Button {
            libraryHistoryTarget = item
        } label: {
            Label("版本历史", systemImage: "clock.arrow.circlepath")
        }
        Button(role: .destructive) {
            deleteTarget = item
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    private var newMenu: some View {
        let _ = appTheme.themeHex
        let langCode = appLanguage.resolvedLanguageCode
        let iconOnly = (layoutWidth - (windowControlsLeading > 0 ? windowControlsLeading : 0)) < 270
        let targetWidth: CGFloat = iconOnly ? 38 : (isCompactHeader ? 88 : 100)
        let targetHeight: CGFloat = iconOnly ? 38 : (isCompactHeader ? 36 : 40)
        return LibraryNewButton(
            iconOnly: iconOnly,
            compact: isCompactHeader,
            themeHex: appTheme.themeHex,
            languageCode: langCode,
            onQuickCreateNotebook: {
                let defaultStyle = CustomTemplateStore.defaultPaperStyle(board: false)
                openNew(store.createNotebook(
                    template: defaultStyle.template,
                    folder: selectedFolder ?? "未分类",
                    paper: defaultStyle,
                    isQuickCreated: false
                ))
            },
            onCreateWhiteboard: {
                openNew(store.createWhiteboard(
                    template: EditorDefaults.template(board: true),
                    folder: selectedFolder ?? "未分类"
                ))
            },
            onCreateNotebookPicker: { creatingNotebook = true },
            onImportFile: { showingImporter = true },
            onImportPhoto: { showingPhotoImporter = true },
            onScanDocument: { showingScanner = true },
            onCreateFolder: {
                newFolderParent = nil
                newFolderName = ""
                showingNewFolder = true
            }
        )
        .frame(width: targetWidth, height: targetHeight)
        .modifier(LibraryNewButtonGlassModifier(themeHex: appTheme.themeHex, isDark: colorScheme == .dark))
        .contentShape(Capsule())
        .contentShape(.hoverEffect, Capsule())
        .hoverEffect(.lift)
        .id("new-btn-\(appTheme.themeHex)-\(langCode)-\(colorScheme == .dark ? 1 : 0)-\(iconOnly ? 1 : 0)-\(isCompactHeader ? 1 : 0)")
        .accessibilityLabel(Text("新建"))
    }

    private func creationMenuImage(for template: PageTemplate) -> String {
        switch template {
        case .none: return "CreationMenuBlank"
        case .lined, .cornell, .twoColumn, .ebbinghaus, .legalPad, .mixedLines, .tripleColumn, .checklist, .monthly, .staff: return "CreationMenuLined"
        case .grid, .cartesian, .logGraph: return "CreationMenuGrid"
        case .dotted: return "CreationMenuDotted"
        case .custom: return "CreationMenuDefault"
        }
    }

    private var emptyState: some View {
        let title: String = {
            if selectedTag != nil { return "暂无匹配内容" }
            if selectedFolder != nil { return "暂无笔记" }
            return "开始记录"
        }()
        let subtitle: String = {
            if selectedTag != nil { return "在笔记中添加此标签后将自动显示在这里" }
            if selectedFolder != nil { return "在此文件夹中新建笔记、白板，或导入文件" }
            return "新建笔记、白板，或导入文件开始使用"
        }()
        return VStack(spacing: 14) {
            Spacer(minLength: 0)
            Image(systemName: "scribble.variable")
                .font(.system(size: 48, weight: .medium))
                .foregroundStyle(Color.markAccent)
            Text(LocalizedStringKey(title))
                .font(.title2.weight(.semibold))
            Text(LocalizedStringKey(subtitle))
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Group {
                if isUltraNarrow {
                    VStack(spacing: 10) {
                        Button { showingImporter = true } label: {
                            Label("导入文件", systemImage: "doc.badge.plus").frame(maxWidth: 220)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color.markAccent)

                        Button {
                            _ = store.createNotebook(
                                template: EditorDefaults.template(board:false),
                                folder: selectedFolder ?? "未分类")
                        } label: {
                            Label("新建笔记", systemImage: "square.and.pencil").frame(maxWidth: 220)
                        }
                        .buttonStyle(.bordered)

                        Button {
                            _ = store.createWhiteboard(
                                template: EditorDefaults.template(board:true),
                                folder: selectedFolder ?? "未分类")
                        } label: {
                            Label("无限白板", systemImage: "rectangle.dashed").frame(maxWidth: 220)
                        }
                        .buttonStyle(.bordered)
                    }
                } else {
                    HStack(spacing: 12) {
                        Button { showingImporter = true } label: {
                            Label("导入文件", systemImage: "doc.badge.plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color.markAccent)

                        Button {
                            _ = store.createNotebook(
                                template: EditorDefaults.template(board:false),
                                folder: selectedFolder ?? "未分类")
                        } label: {
                            Label("新建笔记", systemImage: "square.and.pencil")
                        }
                        .buttonStyle(.bordered)

                        Button {
                            _ = store.createWhiteboard(
                                template: EditorDefaults.template(board:true),
                                folder: selectedFolder ?? "未分类")
                        } label: {
                            Label("无限白板", systemImage: "rectangle.dashed")
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .padding(.top, 6)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, isCompactHeader ? 64 : 96)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Strictly Uniform Document Card (Zero Overflow across PDF / PPT / Whiteboard)

private struct LibraryCover: View {
    let item: LibraryItem
    let store: DocumentStore
    @ObservedObject private var privacyLock = PrivacyLockService.shared
    @State private var image: UIImage?
    private static let queue = DispatchQueue(label: "InkPage.covers", qos: .userInitiated)

    var body: some View {
        let key = "\(item.id)-\(item.modifiedAt.timeIntervalSince1970)"
        let displayed = image ?? store.cachedThumbnailIfAvailable(for: item)
        let isLocked = privacyLock.isNoteCurrentlyLocked(item)
        Color(uiColor: .secondarySystemGroupedBackground).overlay {
            if let displayed {
                PaperPreview(source: displayed)
                    .scaledToFill()
                    .scaleEffect(isLocked ? 1.12 : 1.015)
                    .blur(radius: isLocked ? 20 : 0)
            } else {
                Image(systemName: "doc").foregroundStyle(.secondary)
            }
        }
        .overlay {
            if isLocked {
                ZStack {
                    Color(uiColor: .systemBackground).opacity(0.32)
                    VStack(spacing: 6) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 44, height: 44)
                            .background(.ultraThinMaterial, in: Circle())
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.8)
                            )
                            .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                    }
                }
            }
        }
        .clipped().task(id: key) {
            if let mem = store.cachedThumbnailIfAvailable(for: item) {
                if image !== mem { image = mem }
                return
            }
            let renderer = store, note = item
            // Tier-2 disk cache hit returns in <1ms without artificial delay or re-rendering.
            let diskHit: UIImage? = await withCheckedContinuation { continuation in
                Self.queue.async {
                    continuation.resume(returning: renderer.diskCachedThumbnail(for: note))
                }
            }
            if let diskHit {
                if !Task.isCancelled { image = diskHit }
                return
            }
            // Brief debounce only when a brand-new or modified note actually needs rendering.
            try? await Task.sleep(nanoseconds: 30_000_000)
            guard !Task.isCancelled else { return }
            let result: UIImage? = await withCheckedContinuation { continuation in
                Self.queue.async {
                    continuation.resume(returning: autoreleasepool { renderer.thumbnail(for: note) })
                }
            }
            if let result, !Task.isCancelled {
                image = result
            }
        }
    }
}

private struct DocumentCard: View {
    let item: LibraryItem
    /// `nil` = normal browse mode; `Bool` = selected state in batch selection mode.
    let selectionState: Bool?
    let store: DocumentStore
    @ObservedObject private var privacyLock = PrivacyLockService.shared

    private let tealAccent = Color.markAccent

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Fixed-ratio sizing base + .overlay + .clipped guarantees 100% identical
            // preview box dimensions for portrait A4, landscape slides, and whiteboards,
            // and completely prevents any image from overflowing the card boundary!
            Color(uiColor: .tertiarySystemFill)
                .aspectRatio(1.12, contentMode: .fit)
                .overlay {
                    LibraryCover(item: item, store: store)
                }
                .clipped()

            Divider()

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(item.title)
                        .font(.headline)
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                    if PrivacyLockService.shared.isNoteProtected(item) {
                        Image(systemName: PrivacyLockService.shared.isNoteCurrentlyLocked(item) ? "lock.fill" : "lock.open.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 6) {
                    Text(item.modifiedAt.formatted(.dateTime.year().month().day()))
                        .lineLimit(1)
                    Spacer(minLength:0)
                    FolderChip(store:store, path:item.folder).layoutPriority(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(selectionState == true ? tealAccent : Color.primary.opacity(0.10),
                              lineWidth: selectionState == true ? 2.5 : 0.8)
        )
        .overlay(alignment:.topLeading) {
            if let selectionState {
                Image(systemName:selectionState ? "checkmark.circle.fill" : "circle")
                    .font(.title2).foregroundStyle(Color.markAccent).background(.white,in:Circle()).padding(8)
            }
        }
        .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
    }
}

// MARK: - Custom Liquid Glass Creation Menu (100% Deterministic Apple Pencil Press-Drag-Select + Double-Tap Quick Create)

private final class CreationMenuOverlayView: UIView {
    struct RowItem {
        let title: String
        let icon: UIImage?
        let hasDividerAfter: Bool
        let action: () -> Void
    }

    private weak var anchorButton: UIView?
    private let items: [RowItem]
    private let onDismiss: () -> Void
    private let cardContainer = UIView()
    private let glassView: UIVisualEffectView
    private var rowViews: [UIView] = []
    private let selectionFeedback = UISelectionFeedbackGenerator()
    private(set) var highlightedIndex: Int? = nil

    init(anchorButton: UIView, items: [RowItem], onDismiss: @escaping () -> Void) {
        self.anchorButton = anchorButton
        self.items = items
        self.onDismiss = onDismiss
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            let effect = UIGlassEffect(style: .regular)
            effect.isInteractive = true
            self.glassView = UIVisualEffectView(effect: effect)
            self.glassView.cornerConfiguration = .corners(radius: 22)
        } else {
            self.glassView = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
            self.glassView.layer.cornerRadius = 22
            self.glassView.layer.cornerCurve = .continuous
            self.glassView.clipsToBounds = true
        }
        #else
        self.glassView = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
        self.glassView.layer.cornerRadius = 22
        self.glassView.layer.cornerCurve = .continuous
        self.glassView.clipsToBounds = true
        #endif
        super.init(frame: .zero)
        backgroundColor = .clear
        buildMenuCard()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func buildMenuCard() {
        cardContainer.backgroundColor = .clear
        let usesNativeGlass: Bool = {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) { return true }
            #endif
            return false
        }()
        if !usesNativeGlass {
            cardContainer.layer.shadowColor = UIColor.black.cgColor
            cardContainer.layer.shadowOpacity = 0.14
            cardContainer.layer.shadowRadius = 20
            cardContainer.layer.shadowOffset = CGSize(width: 0, height: 8)
            glassView.layer.borderWidth = 0.5
            glassView.layer.borderColor = UIColor.separator.withAlphaComponent(0.28).cgColor
        } else {
            // Native iOS 26 UIGlassEffect renders its own specular glass rim and depth;
            // adding a CALayer border creates an unwanted dark outline.
            cardContainer.layer.shadowOpacity = 0
            glassView.layer.borderWidth = 0
            glassView.layer.borderColor = nil
        }
        addSubview(cardContainer)

        glassView.translatesAutoresizingMaskIntoConstraints = false
        cardContainer.addSubview(glassView)
        NSLayoutConstraint.activate([
            glassView.leadingAnchor.constraint(equalTo: cardContainer.leadingAnchor),
            glassView.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor),
            glassView.topAnchor.constraint(equalTo: cardContainer.topAnchor),
            glassView.bottomAnchor.constraint(equalTo: cardContainer.bottomAnchor)
        ])

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        glassView.contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: glassView.contentView.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: glassView.contentView.trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: glassView.contentView.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: glassView.contentView.bottomAnchor, constant: -8)
        ])

        rowViews.removeAll()
        for (idx, item) in items.enumerated() {
            let row = UIControl()
            row.tag = idx
            row.layer.cornerRadius = 12
            row.layer.cornerCurve = .continuous
            row.translatesAutoresizingMaskIntoConstraints = false
            row.heightAnchor.constraint(equalToConstant: 44).isActive = true

            let iconView = UIImageView(image: item.icon)
            iconView.contentMode = .scaleAspectFit
            iconView.tintColor = .label
            iconView.translatesAutoresizingMaskIntoConstraints = false
            iconView.isUserInteractionEnabled = false

            let label = UILabel()
            label.text = item.title
            label.font = UIFont.systemFont(ofSize: 15.5, weight: .regular)
            label.textColor = .label
            label.translatesAutoresizingMaskIntoConstraints = false
            label.isUserInteractionEnabled = false

            row.addSubview(iconView)
            row.addSubview(label)
            NSLayoutConstraint.activate([
                iconView.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 12),
                iconView.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                iconView.widthAnchor.constraint(equalToConstant: 20),
                iconView.heightAnchor.constraint(equalToConstant: 20),
                label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 11),
                label.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -14),
                label.centerYAnchor.constraint(equalTo: row.centerYAnchor)
            ])

            row.addTarget(self, action: #selector(handleRowTap(_:)), for: .touchUpInside)
            row.addTarget(self, action: #selector(handleRowDown(_:)), for: [.touchDown, .touchDragEnter])
            row.addTarget(self, action: #selector(handleRowCancel(_:)), for: [.touchDragExit, .touchCancel])
            if #available(iOS 17.0, *) {
                row.hoverStyle = UIHoverStyle(effect: .highlight, shape: .rect(cornerRadius: 12))
            }
            let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleRowHover(_:)))
            row.addGestureRecognizer(hover)

            stack.addArrangedSubview(row)
            rowViews.append(row)

            if item.hasDividerAfter {
                let sepWrap = UIView()
                sepWrap.translatesAutoresizingMaskIntoConstraints = false
                sepWrap.heightAnchor.constraint(equalToConstant: 9).isActive = true
                let sep = UIView()
                sep.backgroundColor = UIColor.separator.withAlphaComponent(0.32)
                sep.translatesAutoresizingMaskIntoConstraints = false
                sepWrap.addSubview(sep)
                NSLayoutConstraint.activate([
                    sep.leadingAnchor.constraint(equalTo: sepWrap.leadingAnchor, constant: 10),
                    sep.trailingAnchor.constraint(equalTo: sepWrap.trailingAnchor, constant: -10),
                    sep.centerYAnchor.constraint(equalTo: sepWrap.centerYAnchor),
                    sep.heightAnchor.constraint(equalToConstant: 0.6)
                ])
                stack.addArrangedSubview(sepWrap)
            }
        }
    }

    func positionCard(in window: UIWindow) {
        frame = window.bounds
        let cardW: CGFloat = 232
        let dividerCount = items.filter { $0.hasDividerAfter }.count
        let cardH: CGFloat = CGFloat(items.count) * 46 + CGFloat(dividerCount) * 11 + 16
        let anchorRect = anchorButton.map { $0.convert($0.bounds, to: window) } ?? CGRect(x: window.bounds.maxX - 110, y: 60, width: 96, height: 40)
        let x = min(max(12, anchorRect.maxX - cardW), window.bounds.maxX - cardW - 12)
        let y = min(anchorRect.maxY + 8, window.bounds.maxY - cardH - 16)
        cardContainer.frame = CGRect(x: x, y: y, width: cardW, height: cardH)
        cardContainer.layoutIfNeeded()
    }

    func animateIn() {
        let savedFrame = cardContainer.frame
        cardContainer.layer.anchorPoint = CGPoint(x: 0.85, y: 0.0)
        cardContainer.frame = savedFrame
        cardContainer.alpha = 0
        cardContainer.transform = CGAffineTransform(scaleX: 0.88, y: 0.88)
        selectionFeedback.prepare()
        UIView.animate(withDuration: 0.24, delay: 0, usingSpringWithDamping: 0.84, initialSpringVelocity: 0.5, options: [.allowUserInteraction]) {
            self.cardContainer.alpha = 1
            self.cardContainer.transform = .identity
        }
    }

    func animateOut(completion: (() -> Void)? = nil) {
        UIView.animate(withDuration: 0.14, delay: 0, options: [.curveEaseIn, .beginFromCurrentState]) {
            self.cardContainer.alpha = 0
            self.cardContainer.transform = CGAffineTransform(scaleX: 0.92, y: 0.92)
        } completion: { _ in
            self.removeFromSuperview()
            completion?()
        }
    }

    func updateHighlight(forWindowPoint pt: CGPoint) {
        var matched: Int? = nil
        for (idx, row) in rowViews.enumerated() {
            let rect = row.convert(row.bounds, to: self).insetBy(dx: -4, dy: -2)
            if rect.contains(pt) {
                matched = idx
                break
            }
        }
        setHighlightedIndex(matched, haptic: true)
    }

    func setHighlightedIndex(_ index: Int?, haptic: Bool) {
        guard highlightedIndex != index else { return }
        highlightedIndex = index
        if haptic, index != nil {
            selectionFeedback.selectionChanged()
        }
        for (i, row) in rowViews.enumerated() {
            let active = (i == index)
            row.backgroundColor = active ? UIColor.label.withAlphaComponent(0.11) : .clear
        }
    }

    func triggerHighlightedItem() -> Bool {
        guard let idx = highlightedIndex, idx >= 0, idx < items.count else { return false }
        let action = items[idx].action
        onDismiss()
        DispatchQueue.main.async { action() }
        return true
    }

    @objc private func handleRowTap(_ sender: UIControl) {
        let idx = sender.tag
        guard idx >= 0, idx < items.count else { return }
        let action = items[idx].action
        onDismiss()
        DispatchQueue.main.async { action() }
    }

    @objc private func handleRowDown(_ sender: UIControl) {
        setHighlightedIndex(sender.tag, haptic: false)
    }

    @objc private func handleRowCancel(_ sender: UIControl) {
        if highlightedIndex == sender.tag {
            setHighlightedIndex(nil, haptic: false)
        }
    }

    @objc private func handleRowHover(_ recognizer: UIHoverGestureRecognizer) {
        guard let row = recognizer.view else { return }
        switch recognizer.state {
        case .began, .changed:
            setHighlightedIndex(row.tag, haptic: false)
        default:
            if highlightedIndex == row.tag {
                setHighlightedIndex(nil, haptic: false)
            }
        }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // Allow tapping directly on anchorButton again so fast double-tap quick-create always reaches it!
        if let anchorButton, anchorButton.window != nil {
            let btnRect = anchorButton.convert(anchorButton.bounds, to: self).insetBy(dx: -12, dy: -12)
            if btnRect.contains(point) {
                return nil
            }
        }
        return super.hitTest(point, with: event)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let pt = touches.first?.location(in: self) else { return }
        if !cardContainer.frame.contains(pt) {
            onDismiss()
        }
    }
}

private struct LibraryNewButtonGlassModifier: ViewModifier {
    let themeHex: String
    let isDark: Bool

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            let glassTint = isDark ? AppTheme.accentColor(for: themeHex, isDark: true) : Color(hex: themeHex)
            content
                .glassEffect(.regular.tint(glassTint).interactive(), in: Capsule())
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// Pure UIView-backed "+ 新建" trigger so UIButton.Configuration tracking never cancels fast double-taps,
/// while letting iPadOS 26's native SwiftUI `.glassEffect(.regular.tint(...).interactive(), in: Capsule())`
/// render the authentic Liquid Glass surface underneath.
private final class NewCreationUIButton: UIView {
    var onQuickCreateNotebook: (() -> Void)?
    var onCreateWhiteboard: (() -> Void)?
    var onCreateNotebookPicker: (() -> Void)?
    var onImportFile: (() -> Void)?
    var onImportPhoto: (() -> Void)?
    var onScanDocument: (() -> Void)?
    var onCreateFolder: (() -> Void)?

    private let stack = UIStackView()
    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private var lastIconOnly: Bool?
    private var lastCompact: Bool?
    private var lastThemeHex: String = ""

    private var activeMenuOverlay: CreationMenuOverlayView?
    private var menuOpenedByTapAt: CFTimeInterval = 0
    private var lastTapUpAt: CFTimeInterval = 0
    private var touchDownPoint: CGPoint = .zero
    private var wasMenuOpenOnTouchDown = false
    private var openedByHoldOrDrag = false
    private var didDragIntoMenu = false
    private var handledDoubleTapOnDown = false
    private var holdWorkItem: DispatchWorkItem?
    private let impactFeedback = UIImpactFeedbackGenerator(style: .light)

    private var usesNativeSwiftUIGlass: Bool {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) { return true }
        #endif
        return false
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = true
        isMultipleTouchEnabled = false

        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 5
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false

        iconView.contentMode = .scaleAspectFit
        iconView.tintColor = .white
        iconView.isUserInteractionEnabled = false

        titleLabel.text = L10n("新建")
        titleLabel.textColor = .white
        titleLabel.isUserInteractionEnabled = false

        stack.addArrangedSubview(iconView)
        stack.addArrangedSubview(titleLabel)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        if !usesNativeSwiftUIGlass {
            layer.shadowColor = UIColor.black.cgColor
            layer.shadowOpacity = 0.16
            layer.shadowRadius = 8
            layer.shadowOffset = CGSize(width: 0, height: 3)
        }
        if #available(iOS 17.0, *) {
            hoverStyle = UIHoverStyle(effect: .lift, shape: .capsule)
        }
        let hoverGesture = UIHoverGestureRecognizer(target: self, action: #selector(handleButtonHover(_:)))
        addGestureRecognizer(hoverGesture)
    }

    @objc private func handleButtonHover(_ recognizer: UIHoverGestureRecognizer) {
        switch recognizer.state {
        case .began, .changed:
            UIView.animate(withDuration: 0.14, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.transform = CGAffineTransform(scaleX: 1.04, y: 1.04)
            }
        default:
            UIView.animate(withDuration: 0.14, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.transform = .identity
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        holdWorkItem?.cancel()
        activeMenuOverlay?.removeFromSuperview()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height * 0.5
    }

    func configureStyle(iconOnly: Bool, compact: Bool, themeHex: String = "") {
        guard lastIconOnly != iconOnly || lastCompact != compact || lastThemeHex != themeHex else { return }
        lastIconOnly = iconOnly
        lastCompact = compact
        lastThemeHex = themeHex

        if usesNativeSwiftUIGlass {
            backgroundColor = .clear
            layer.shadowOpacity = 0
        } else {
            backgroundColor = themeHex.isEmpty ? AppTheme.buttonUIColor : UIColor(hex: themeHex)
        }
        let fgHex = themeHex.isEmpty ? AppTheme.currentHex : themeHex
        let fgColor = UIColor(AppTheme.contrastingTextColor(for: fgHex))
        iconView.tintColor = fgColor
        titleLabel.textColor = fgColor

        if iconOnly {
            titleLabel.isHidden = true
            iconView.image = UIImage(systemName: "plus", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .bold))
        } else {
            titleLabel.isHidden = false
            iconView.image = UIImage(systemName: "plus", withConfiguration: UIImage.SymbolConfiguration(pointSize: compact ? 13 : 15, weight: .semibold))
            titleLabel.font = compact
                ? UIFont.preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
                : UIFont.preferredFont(forTextStyle: .headline)
        }
    }

    func refreshLocalizedTitle() {
        titleLabel.text = L10n("新建")
    }

    private func makeRowItems() -> [CreationMenuOverlayView.RowItem] {
        let symCfg = UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)
        return [
            .init(title: L10n("无限白板"),
                  icon: UIImage(systemName: "rectangle.dashed", withConfiguration: symCfg),
                  hasDividerAfter: false) { [weak self] in self?.onCreateWhiteboard?() },
            .init(title: L10n("新建笔记（选纸张）"),
                  icon: UIImage(systemName: "doc.badge.plus", withConfiguration: symCfg),
                  hasDividerAfter: true) { [weak self] in self?.onCreateNotebookPicker?() },
            .init(title: L10n("导入文件"),
                  icon: UIImage(systemName: "square.and.arrow.down", withConfiguration: symCfg),
                  hasDividerAfter: false) { [weak self] in self?.onImportFile?() },
            .init(title: L10n("从相册导入图片"),
                  icon: UIImage(systemName: "photo.on.rectangle", withConfiguration: symCfg),
                  hasDividerAfter: false) { [weak self] in self?.onImportPhoto?() },
            .init(title: L10n("相机扫描文档"),
                  icon: UIImage(systemName: "doc.viewfinder", withConfiguration: symCfg),
                  hasDividerAfter: true) { [weak self] in self?.onScanDocument?() },
            .init(title: L10n("新建文件夹"),
                  icon: UIImage(systemName: "folder.badge.plus", withConfiguration: symCfg),
                  hasDividerAfter: false) { [weak self] in self?.onCreateFolder?() }
        ]
    }

    private func presentMenuOverlay(fromHold: Bool) {
        guard activeMenuOverlay == nil, let win = window else { return }
        let overlay = CreationMenuOverlayView(anchorButton: self, items: makeRowItems()) { [weak self] in
            self?.dismissMenuOverlay()
        }
        overlay.positionCard(in: win)
        win.addSubview(overlay)
        overlay.animateIn()
        activeMenuOverlay = overlay
        if fromHold {
            impactFeedback.impactOccurred()
        } else {
            menuOpenedByTapAt = CACurrentMediaTime()
        }
    }

    private func dismissMenuOverlay() {
        holdWorkItem?.cancel()
        holdWorkItem = nil
        guard let overlay = activeMenuOverlay else { return }
        activeMenuOverlay = nil
        overlay.animateOut()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, let win = window else { return }
        let now = CACurrentMediaTime()
        touchDownPoint = touch.location(in: win)
        wasMenuOpenOnTouchDown = (activeMenuOverlay != nil)
        openedByHoldOrDrag = false
        didDragIntoMenu = false
        handledDoubleTapOnDown = false
        holdWorkItem?.cancel()
        holdWorkItem = nil
        impactFeedback.prepare()

        // Fire quick-create immediately on rapid 2nd tap down so Apple Pencil's
        // fast double-tap is never dropped by micro-jitter or system gesture cancellation.
        let isRapidSecondDown = touch.tapCount >= 2
            || (wasMenuOpenOnTouchDown && (now - menuOpenedByTapAt) < 0.65)
            || (now - lastTapUpAt) < 0.55
        if isRapidSecondDown {
            handledDoubleTapOnDown = true
            dismissMenuOverlay()
            lastTapUpAt = 0
            menuOpenedByTapAt = 0
            UIView.animate(withDuration: 0.10) {
                self.transform = .identity
                self.alpha = 1.0
            }
            DispatchQueue.main.async { [weak self] in
                self?.onQuickCreateNotebook?()
            }
            return
        }

        UIView.animate(withDuration: 0.10) {
            self.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
            self.alpha = 0.88
        }

        if !wasMenuOpenOnTouchDown {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.openedByHoldOrDrag = true
                self.presentMenuOverlay(fromHold: true)
            }
            holdWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.24, execute: work)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !handledDoubleTapOnDown, let touch = touches.first, let win = window else { return }
        let pt = touch.location(in: win)
        let dy = pt.y - touchDownPoint.y
        let dist = hypot(pt.x - touchDownPoint.x, dy)

        if activeMenuOverlay == nil && dy > 16 {
            holdWorkItem?.cancel()
            holdWorkItem = nil
            openedByHoldOrDrag = true
            presentMenuOverlay(fromHold: true)
        }

        if let overlay = activeMenuOverlay {
            overlay.updateHighlight(forWindowPoint: pt)
            if overlay.highlightedIndex != nil || dist > 18 {
                didDragIntoMenu = true
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        holdWorkItem?.cancel()
        holdWorkItem = nil
        UIView.animate(withDuration: 0.14) {
            self.transform = .identity
            self.alpha = 1.0
        }
        if handledDoubleTapOnDown {
            handledDoubleTapOnDown = false
            return
        }

        let touch = touches.first
        if let touch, let win = window, let overlay = activeMenuOverlay {
            let pt = touch.location(in: win)
            overlay.updateHighlight(forWindowPoint: pt)
        }

        if openedByHoldOrDrag {
            if let overlay = activeMenuOverlay, overlay.triggerHighlightedItem() {
                return
            }
            if didDragIntoMenu {
                dismissMenuOverlay()
            }
            return
        }

        let now = CACurrentMediaTime()
        let isRapidDoubleTap = (touch?.tapCount ?? 1) >= 2
            || (wasMenuOpenOnTouchDown && (now - menuOpenedByTapAt) < 0.65)
            || (now - lastTapUpAt) < 0.48

        if wasMenuOpenOnTouchDown {
            if didDragIntoMenu {
                if let overlay = activeMenuOverlay, overlay.triggerHighlightedItem() {
                    return
                }
                dismissMenuOverlay()
                return
            }
            dismissMenuOverlay()
            if isRapidDoubleTap {
                lastTapUpAt = 0
                DispatchQueue.main.async { [weak self] in
                    self?.onQuickCreateNotebook?()
                }
            } else {
                lastTapUpAt = now
            }
        } else if isRapidDoubleTap {
            dismissMenuOverlay()
            lastTapUpAt = 0
            DispatchQueue.main.async { [weak self] in
                self?.onQuickCreateNotebook?()
            }
        } else {
            lastTapUpAt = now
            presentMenuOverlay(fromHold: false)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        holdWorkItem?.cancel()
        holdWorkItem = nil
        UIView.animate(withDuration: 0.12) {
            self.transform = .identity
            self.alpha = 1.0
        }
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let desc = fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: weight]
        ])
        return UIFont(descriptor: desc, size: pointSize)
    }
}

private struct LibraryNewButton: UIViewRepresentable {
    let iconOnly: Bool
    let compact: Bool
    let themeHex: String
    let languageCode: String
    let onQuickCreateNotebook: () -> Void
    let onCreateWhiteboard: () -> Void
    let onCreateNotebookPicker: () -> Void
    let onImportFile: () -> Void
    let onImportPhoto: () -> Void
    let onScanDocument: () -> Void
    let onCreateFolder: () -> Void

    func makeUIView(context: Context) -> NewCreationUIButton {
        let btn = NewCreationUIButton(frame: .zero)
        updateCallbacks(btn)
        btn.refreshLocalizedTitle()
        btn.configureStyle(iconOnly: iconOnly, compact: compact, themeHex: themeHex)
        return btn
    }

    func updateUIView(_ uiView: NewCreationUIButton, context: Context) {
        let _ = themeHex
        let _ = languageCode
        updateCallbacks(uiView)
        uiView.refreshLocalizedTitle()
        uiView.configureStyle(iconOnly: iconOnly, compact: compact, themeHex: themeHex)
    }

    private func updateCallbacks(_ btn: NewCreationUIButton) {
        btn.onQuickCreateNotebook = onQuickCreateNotebook
        btn.onCreateWhiteboard = onCreateWhiteboard
        btn.onCreateNotebookPicker = onCreateNotebookPicker
        btn.onImportFile = onImportFile
        btn.onImportPhoto = onImportPhoto
        btn.onScanDocument = onScanDocument
        btn.onCreateFolder = onCreateFolder
    }
}

// MARK: - Home Screen Global Settings & Quick Tips

private struct LibrarySettingsSheet: View {
    @State private var settings: ToolSettings = ToolSettings.loadFromDefaults()

    var body: some View {
        EditorSettingsSheet(settings: $settings)
            .onChange(of: settings) { $0.saveToDefaults() }
    }
}

private struct QuickTipsPopover: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("使用与手势指南")
                .font(.headline)
            tipRow(icon: "scribble.variable", title: "笔刷防抖与样式",
                   detail: "在笔记中点击笔刷栏右侧的波浪线按钮（或再次点按当前笔），即可调整样式与防抖。")
            tipRow(icon: "pencil.tip.crop.circle", title: "Apple Pencil 快捷橡皮",
                   detail: "双击切换橡皮；Pencil Pro 挤压按住擦除时，只要笔尖未离开屏幕就会一直保持橡皮状态。")
            tipRow(icon: "star", title: "收藏预设管理",
                   detail: "点击星号保存常用笔刷；长按已收藏的笔刷可取消收藏或替换参数。")
            tipRow(icon: "rectangle.dashed", title: "无限白板与搜索定位",
                   detail: "白板可向四周无限延展，点击放大镜可按手写或文本搜索并自动聚焦到对应区域。")
            tipRow(icon: "hand.tap", title: "双指撤销与三指重做",
                   detail: "在画布上双指轻点立即撤销，三指轻点立即重做（可在设置中开关）。")
            tipRow(icon: "waveform", title: "录音回放与倍速控制",
                   detail: "录音或回放时顶部自动悬浮控制条，支持进度拖动、±10 秒快进退与 0.7x–2x 倍速。")
            tipRow(icon: "scope", title: "演示激光笔与胶带记忆",
                   detail: "激光笔用于讲解指示不留墨迹；胶带支持单点揭示或一键全部揭示/遮盖。")
            tipRow(icon: "rectangle.split.2x1", title: "单导航栏双开（左右/上下）",
                   detail: "支持左右与上下分屏双开，点击或书写哪一侧即自动操作哪一侧。")
        }
        .padding(18)
    }

    private func tipRow(icon: String, title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.markAccent)
                .frame(width: 22)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Document Camera Scanner

struct DocumentScannerView: UIViewControllerRepresentable {
    var onFinish: ([UIImage]) -> Void

    func makeUIViewController(context: Context)
        -> VNDocumentCameraViewController {
        let controller = VNDocumentCameraViewController()
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(
        _ controller: VNDocumentCameraViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    final class Coordinator: NSObject,
        VNDocumentCameraViewControllerDelegate {
        let onFinish: ([UIImage]) -> Void
        init(onFinish: @escaping ([UIImage]) -> Void) {
            self.onFinish = onFinish
        }
        func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFinishWith scan: VNDocumentCameraScan) {
            let images = (0..<scan.pageCount).map { scan.imageOfPage(at: $0) }
            onFinish(images)
        }
        func documentCameraViewControllerDidCancel(
            _ controller: VNDocumentCameraViewController) {
            onFinish([])
        }
        func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFailWithError error: Error) {
            onFinish([])
        }
    }
}

private struct TaggedPagePreviewImage: View {
    let item: LibraryItem
    let pageIndex: Int
    let store: DocumentStore
    @State private var image: UIImage?

    var body: some View {
        Color(uiColor: .systemBackground)
            .aspectRatio(0.75, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    ProgressView()
                }
            }
            .clipped()
        .task(id: "\(item.id.uuidString)#\(pageIndex)#\(item.modifiedAt.timeIntervalSince1970)") {
            let capturedItem = item
            let capturedPage = pageIndex
            let capturedStore = store
            let rendered = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                let ink = capturedStore.loadInk(for: capturedItem)
                if capturedItem.isWhiteboard {
                    return capturedStore.renderWhiteboardThumbnail(ink: ink, maxWidth: 420)
                }
                return capturedStore.renderPageImage(item: capturedItem, ink: ink, page: capturedPage, scale: 0.75, includeBackground: true)
            }.value
            await MainActor.run {
                self.image = rendered
            }
        }
    }
}


/// Custom folder theme color picker supporting full system color wheel/palette and direct #RRGGBB hex code entry.
private struct FolderThemeColorSheet: View {
    let folderPath: String
    let currentHex: String?
    let defaultColor: Color
    let onApply: (String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var pickedColor: Color
    @State private var hexInput: String
    @State private var hexError = false

    init(folderPath: String, currentHex: String?, defaultColor: Color, onApply: @escaping (String?) -> Void) {
        self.folderPath = folderPath
        self.currentHex = currentHex
        self.defaultColor = defaultColor
        self.onApply = onApply
        let initialColor = currentHex.map { Color(hex: $0) } ?? defaultColor
        _pickedColor = State(initialValue: initialColor)
        let rawHex = (currentHex ?? initialColor.hexString)
            .replacingOccurrences(of: "#", with: "")
            .uppercased()
        _hexInput = State(initialValue: rawHex)
    }

    private var folderTitle: String {
        folderPath.components(separatedBy: "/").last ?? folderPath
    }

    private var normalizedHex: String? {
        let cleaned = hexInput
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .uppercased()
        guard cleaned.count == 6, cleaned.allSatisfy(\.isHexDigit) else { return nil }
        return "#" + cleaned
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Live folder preview (unselected + selected colorful pills)
                    HStack(spacing: 12) {
                        HStack(spacing: 8) {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(pickedColor)
                            Text(folderTitle)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            pickedColor.opacity(colorScheme == .dark ? 0.24 : 0.16),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(pickedColor.opacity(colorScheme == .dark ? 0.38 : 0.28), lineWidth: 1)
                        )

                        HStack(spacing: 8) {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(.white)
                            Text(folderTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            pickedColor.opacity(colorScheme == .dark ? 0.85 : 0.92),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                    }

                    // Full system ColorPicker (wheel / spectrum / RGB sliders / eyedropper)
                    HStack {
                        ColorPicker("自选调色盘", selection: $pickedColor, supportsOpacity: false)
                            .font(.body.weight(.medium))
                            .onChange(of: pickedColor) { newColor in
                                let hex = newColor.hexString
                                    .replacingOccurrences(of: "#", with: "")
                                    .uppercased()
                                if hexInput.uppercased() != hex {
                                    hexInput = hex
                                }
                                hexError = false
                            }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    // Direct Hex color code input
                    VStack(alignment: .leading, spacing: 8) {
                        Text("颜色代码（HEX）")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            HStack(spacing: 4) {
                                Text("#")
                                    .font(.body.monospaced().weight(.semibold))
                                    .foregroundStyle(.secondary)
                                TextField("RRGGBB", text: $hexInput)
                                    .font(.body.monospaced())
                                    .autocorrectionDisabled()
                                    .textInputAutocapitalization(.characters)
                                    .onChange(of: hexInput) { value in
                                        let cleaned = value
                                            .trimmingCharacters(in: .whitespacesAndNewlines)
                                            .replacingOccurrences(of: "#", with: "")
                                            .uppercased()
                                        if cleaned.count == 6, cleaned.allSatisfy(\.isHexDigit) {
                                            pickedColor = Color(hex: "#" + cleaned)
                                            hexError = false
                                        }
                                    }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(hexError ? Color.red : Color.secondary.opacity(0.22), lineWidth: 1)
                            )

                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(pickedColor)
                                .frame(width: 36, height: 36)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                                )
                        }
                        if hexError {
                            Text("请输入 6 位十六进制颜色代码，例如 3B82F6")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }

                    if currentHex != nil {
                        Button(role: .destructive) {
                            onApply(nil)
                            dismiss()
                        } label: {
                            Label("恢复默认颜色", systemImage: "arrow.counterclockwise")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(18)
            }
            .navigationTitle("文件夹主题颜色")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") {
                        if let valid = normalizedHex {
                            onApply(valid)
                            dismiss()
                        } else {
                            hexError = true
                        }
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}


/// Provides crisp spring press feedback and subtle highlight for standalone Liquid Glass buttons.
private struct LiquidGlassCircleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay {
                Capsule()
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.10 : 0))
                    .allowsHitTesting(false)
            }
            .scaleEffect(configuration.isPressed ? 0.92 : 1.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

private extension View {
    @ViewBuilder
    func popoverCompactAdaptationIfAvailable() -> some View {
        if #available(iOS 16.4, *) {
            self.presentationCompactAdaptation(.popover)
        } else {
            self
        }
    }
}

/// 首页多选批量导出设置弹窗（支持 PDF / PNG / .mark / .ntb 及实时进度条）
private struct BatchExportOptionsView: View {
    let items: [LibraryItem]
    let store: DocumentStore
    let onExport: ([URL]) -> Void
    @Environment(\.dismiss) private var dismiss

    private enum BatchFormat: Int, CaseIterable, Identifiable {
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

    @State private var format: BatchFormat = .pdf
    @State private var includeBackground = true
    @State private var includeNotes = true
    @State private var includeTape = false
    @State private var includeAudio = false
    @State private var audioAsMP3 = true
    @State private var isExporting = false
    @State private var showProgressOverlay = false
    @State private var progress: Double = 0.0
    @State private var stageText: String = L10n("正在准备导出...")
    @State private var sessionID = UUID()

    private var hasAnyAudio: Bool {
        items.contains { !store.audioRecordingFiles(for: $0).isEmpty }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Label("已选笔记", systemImage: "doc.on.doc")
                        Spacer()
                        Text(L10nFormat("%d 份", items.count))
                            .foregroundStyle(.secondary)
                    }
                    Picker(selection: $format) {
                        ForEach(BatchFormat.allCases) { fmt in
                            Text(LocalizedStringKey(fmt.title)).tag(fmt)
                        }
                    } label: {
                        Label("格式", systemImage: "doc")
                    }
                } header: {
                    Text("文件格式")
                } footer: {
                    if format == .mark {
                        Text("Markable 原生 .mark 格式：无损保存全部矢量笔迹、图层、文本框、图片、白板与原 PDF，重新导入后可继续编辑。")
                    } else if format == .ntb {
                        Text("Notability 通用 .ntb 格式：保留矢量笔迹、形状、胶带、文本框、图片、PDF 底图、白板与同步录音，可在 Notability 与 Markable 之间互导编辑。")
                    }
                }

                Section("更多选项") {
                    if format != .mark {
                        Toggle(isOn: $includeBackground) { Label("包含背景文件", systemImage: "square.grid.3x3") }
                        Toggle(isOn: $includeNotes) { Label("包含手写与批注", systemImage: "pencil.tip") }
                        Toggle(isOn: $includeTape) {
                            Label {
                                Text("包含胶带")
                            } icon: {
                                TapeToolIcon(bodyColor: Color.markAccent, accentColor: Color.markAccent, isDark: false)
                                    .frame(width: 22, height: 22)
                            }
                        }
                    }
                    if hasAnyAudio {
                        Toggle(isOn: $includeAudio) { Label("包含录音", systemImage: "mic") }
                        if includeAudio && format != .ntb {
                            Picker("录音格式", selection: $audioAsMP3) {
                                Text("MP3").tag(true)
                                Text("M4A").tag(false)
                            }
                        }
                    }
                }
            }
            .environment(\.defaultMinListRowHeight, 52)
            .disabled(isExporting)
            .onChange(of: format) { fmt in
                if fmt == .ntb {
                    includeTape = true
                    if hasAnyAudio { includeAudio = true }
                }
            }
            .navigationTitle(L10nFormat("批量导出 (%d)", items.count))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("取消")
                    .disabled(isExporting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        runBatchExport()
                    } label: {
                        if isExporting {
                            ProgressView()
                        } else {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                    .prominentGlassToolbarButton(tint: Color.markButton)
                    .accessibilityLabel("导出")
                    .disabled(isExporting || items.isEmpty)
                }
            }
        }
        .tint(Color.markAccent)
        .overlay {
            if showProgressOverlay {
                NotabilityExportProgressOverlay(
                    progress: progress,
                    stageText: stageText,
                    accentColor: Color.markAccent,
                    title: L10nFormat("正在批量导出 %d 份笔记...", items.count)
                )
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                .zIndex(50)
            }
        }
    }

    private func runBatchExport() {
        guard !items.isEmpty, !isExporting else { return }
        let session = UUID()
        sessionID = session
        isExporting = true
        progress = 0.04
        stageText = L10n("正在准备导出内容...")
        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
            showProgressOverlay = true
        }

        let fmt = format
        let incNotes = includeNotes
        let incTape = includeTape
        let incBG = includeBackground
        let incAudio = includeAudio
        let mp3 = audioAsMP3
        let itemsSnapshot = items
        let storeRef = store

        DispatchQueue.global(qos: .userInitiated).async {
            let urls = LibraryView.exportNotesBatch(items: itemsSnapshot, store: storeRef, makeOptions: { item, pageCount in
                var opts = DocumentStore.ExportOptions(pages: Array(0..<max(1, pageCount)))
                opts.includeNotes = incNotes
                opts.includeTape = incTape
                opts.includeBackground = incBG
                opts.asPNG = (fmt == .png)
                opts.asMark = (fmt == .mark)
                opts.asNTB = (fmt == .ntb)
                opts.includeAudio = incAudio && !storeRef.audioRecordingFiles(for: item).isEmpty
                opts.audioAsMP3 = mp3
                return opts
            }, progress: { frac, stage in
                DispatchQueue.main.async {
                    guard sessionID == session else { return }
                    withAnimation(.easeOut(duration: 0.18)) {
                        progress = max(progress, min(max(frac, 0), 1))
                    }
                    stageText = stage
                }
            })

            DispatchQueue.main.async {
                guard sessionID == session else { return }
                let finalize = {
                    isExporting = false
                    showProgressOverlay = false
                    if !urls.isEmpty {
                        onExport(urls)
                    } else {
                        store.errorMessage = L10n("导出失败，请稍后重试。")
                        dismiss()
                    }
                }
                if !urls.isEmpty {
                    withAnimation(.easeOut(duration: 0.14)) {
                        progress = 1.0
                    }
                    stageText = L10n("导出完成，即将调起分享...")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: finalize)
                } else {
                    finalize()
                }
            }
        }
    }
}
