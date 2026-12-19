import SwiftUI
import UniformTypeIdentifiers
import VisionKit

enum LibrarySortMode: String, CaseIterable, Identifiable {
    case modifiedDesc = "最近修改"
    case createdDesc = "创建时间"
    case titleAsc = "名称 A-Z"
    var id: String { rawValue }
}

/// Notability-style library: subject sidebar on the left, uniformly-sized note
/// cards on the right, working settings / tips / sort / batch actions, and
/// "新建" menu supporting Infinite Whiteboards, Notebooks, PDFs, Photos & Scans.
struct LibraryView: View {
    @EnvironmentObject private var store: DocumentStore
    @State private var showingImporter = false
    @State private var showingPhotoImporter = false
    @State private var showingScanner = false
    @State private var showingSettings = false
    @State private var showingTips = false

    @State private var sortMode: LibrarySortMode = .modifiedDesc
    @State private var isHome = true
    @State private var isListMode = false
    private var home: Bool { isHome && selectedFolder == nil && searchText.isEmpty && !isSelecting }
    @State private var isSelecting = false
    @State private var selectedItemIDs: Set<UUID> = []
    @State private var confirmingBatchDelete = false

    @State private var renameTarget: LibraryItem?
    @State private var renameText = ""
    @State private var deleteTarget: LibraryItem?
    @State private var searchText = ""
    @State private var selectedFolder: String? // nil = 全部笔记
    @State private var expandedFolders: Set<String> = []
    @State private var showingNewFolder = false
    @State private var newFolderName = ""
    @State private var newFolderParent: String?
    @State private var dropTargetFolder: String?
    @State private var dropOnRoot = false
    @State private var renameFolderTarget: String?
    @State private var renameFolderText = ""
    @State private var deleteFolderTarget: String?

    private let columns = [GridItem(.adaptive(minimum: 225, maximum: 280), spacing: 20)]
    private let folderColors: [Color] = [.teal, .blue, .purple, .orange,
                                         .pink, .green, .indigo, .brown]

    @State private var quickItem: LibraryItem?
    @State private var openQuickItem = false
    @State private var wantsRecording = false

    private func openNew(_ item: LibraryItem?, record: Bool = false) {
        guard let item else { return }
        quickItem = item
        wantsRecording = record
        openQuickItem = true
    }

    private var visibleItems: [LibraryItem] {
        let filtered = store.items.filter { item in
            let inFolder = selectedFolder == nil
                || item.folder == selectedFolder
                || (!searchText.isEmpty && item.folder.hasPrefix((selectedFolder ?? "") + "/"))
            let matchesSearch = searchText.isEmpty
                || item.title.localizedCaseInsensitiveContains(searchText)
            return inFolder && matchesSearch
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
        for folder in store.folders {
            let top = folder.components(separatedBy: "/").first ?? folder
            if !seen.contains(top) { seen.append(top) }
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
        guard let selectedFolder, searchText.isEmpty, !isSelecting else { return [] }
        return subfolders(of: selectedFolder)
    }

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
                sidebar
                    .frame(width: 310)
                Divider()
                mainContent
            }
            .background(Color(uiColor: .systemBackground))
            .navigationBarHidden(true)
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
                if let quickItem { EditorView(item: quickItem, store: store, startRecording: wantsRecording) }
            }
            .fileImporter(isPresented: $showingImporter,
                          allowedContentTypes: [.pdf],
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    for url in urls {
                        _ = store.importPDF(from: url,
                                            folder: selectedFolder ?? "未分类")
                    }
                case .failure(let error):
                    store.errorMessage = "导入失败：\(error.localizedDescription)"
                }
            }
            .sheet(isPresented: $showingPhotoImporter) {
                PhotoLibraryPicker(
                    selectionLimit: 12,
                    onPick: { images in
                        _ = store.importScannedImages(
                            images,
                            titlePrefix: "图片笔记",
                            folder: selectedFolder ?? "未分类"
                        )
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
                    _ = store.importScannedImages(
                        images, titlePrefix: "扫描", folder: selectedFolder ?? "未分类")
                }
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showingSettings) {
                LibrarySettingsSheet()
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
            .confirmationDialog("删除这份文档？批注会一起删除。", isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ), titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let deleteTarget { store.delete(deleteTarget) }
                    deleteTarget = nil
                }
                Button("取消", role: .cancel) { deleteTarget = nil }
            }
            .confirmationDialog("删除已勾选的 \(selectedItemIDs.count) 份笔记？此操作不可恢复。",
                                isPresented: $confirmingBatchDelete,
                                titleVisibility: .visible) {
                Button("删除 \(selectedItemIDs.count) 份笔记", role: .destructive) {
                    let targets = store.items.filter { selectedItemIDs.contains($0.id) }
                    for item in targets { store.delete(item) }
                    selectedItemIDs.removeAll()
                    isSelecting = false
                }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog("删除这个主题？里面的笔记会移到未分类。",
                                isPresented: Binding(
                                    get: { deleteFolderTarget != nil },
                                    set: { if !$0 { deleteFolderTarget = nil } }
                                ), titleVisibility: .visible) {
                Button("删除主题", role: .destructive) {
                    if let deleteFolderTarget {
                        store.deleteFolder(deleteFolderTarget)
                        if selectedFolder == deleteFolderTarget {
                            selectedFolder = nil
                        }
                    }
                    deleteFolderTarget = nil
                }
                Button("取消", role: .cancel) { deleteFolderTarget = nil }
            }
            .alert("提示", isPresented: Binding(
                get: { store.errorMessage != nil },
                set: { if !$0 { store.errorMessage = nil } }
            )) {
                Button("好", role: .cancel) { store.errorMessage = nil }
            } message: {
                Text(store.errorMessage ?? "")
            }
        }
    }

    // MARK: - Sidebar (Subjects)

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    showingSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.title3)
                        .foregroundStyle(.primary.opacity(0.75))
                        .frame(width: 36, height: 36)
                        .background(Color(uiColor: .systemBackground).opacity(0.65), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("全局设置")

                Text("Markable")
                    .font(.headline)

                Spacer()

                Button {
                    newFolderName = ""
                    showingNewFolder = true
                } label: {
                    Image(systemName: "folder.badge.plus")
                        .font(.title3)
                        .foregroundStyle(Color(red: 0, green: 0.42, blue: 0.46))
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("新建主题")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索笔记标题", text: $searchText)
                    .textFieldStyle(.plain)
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
                        searchText = ""
                        isSelecting = false
                        selectedItemIDs.removeAll()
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
                            .foregroundStyle(dropOnRoot ? Color(red: 0, green: 0.45, blue: 0.48) : .secondary)
                        Spacer()
                        if dropOnRoot {
                            Text("松开设为顶层")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color(red: 0, green: 0.45, blue: 0.48))
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(dropOnRoot ? Color(red: 0, green: 0.45, blue: 0.48).opacity(0.14) : Color.clear)
                    )
                    .dropDestination(for: String.self) { items, _ in
                        guard let raw = items.first, raw.hasPrefix("folder:") else { return false }
                        let dragged = String(raw.dropFirst("folder:".count))
                        if let moved = store.reparentFolder(dragged, into: nil) {
                            if selectedFolder == dragged { selectedFolder = moved }
                        }
                        return true
                    } isTargeted: { targeted in
                        dropOnRoot = targeted
                    }
                    ForEach(Array(tree.enumerated()), id: \.element) { i,path in
                        let parts = path.components(separatedBy: "/")
                        folderRow(title: parts.last ?? path, path: path,
                                  color: folderColors[i % folderColors.count],
                                  indent: CGFloat(min(5,parts.count-1))*24, count: store.count(in: path),
                                  expandable: !subfolders(of: path).isEmpty)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 24)
            }
            Spacer(minLength: 0)
        }
        .background {
            ZStack {
                Color(uiColor: .secondarySystemGroupedBackground)
                Circle()
                    .fill(Color.teal.opacity(0.14))
                    .frame(width: 340, height: 340)
                    .blur(radius: 70)
                    .offset(x: -120, y: 420)
                Circle()
                    .fill(Color.blue.opacity(0.11))
                    .frame(width: 300, height: 300)
                    .blur(radius: 70)
                    .offset(x: 140, y: 520)
            }
            .clipped()
        }
    }

    private func folderRow(title: String, path: String?, color: Color,
                           indent: CGFloat, count: Int,
                           expandable: Bool) -> some View {
        let selected = !home && selectedFolder == path
        return HStack(spacing: 10) {
            Image(systemName: path == nil ? "tray.full.fill" : "folder.fill")
                .font(.system(size: 14))
                .foregroundStyle(color)
                .frame(width: 18)
            Text(title)
                .font(.body.weight(selected ? .semibold : .regular))
                .lineLimit(1)
            Spacer()
            if count > 0 {
                Text("\(count)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if expandable, let path {
                Button {
                    if expandedFolders.contains(path) {
                        expandedFolders.remove(path)
                    } else {
                        expandedFolders.insert(path)
                    }
                } label: {
                    Image(systemName: expandedFolders.contains(path)
                          ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, 12 + indent)
        .padding(.trailing, 10)
        .frame(minHeight: 46)
        .background {
            if let path, dropTargetFolder == path {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(red: 0, green: 0.45, blue: 0.48).opacity(0.16))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color(red: 0, green: 0.45, blue: 0.48), lineWidth: 1.6)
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
        .contentShape(Rectangle())
        .draggable(path.map { "folder:\($0)" } ?? "")
        .dropDestination(for: String.self) { items, _ in
            guard let targetPath = path,
                  let raw = items.first, raw.hasPrefix("folder:") else { return false }
            let dragged = String(raw.dropFirst("folder:".count))
            guard dragged != targetPath else { return false }
            // Drop folder onto another folder -> auto-nest as subfolder!
            if let moved = store.reparentFolder(dragged, into: targetPath) {
                expandedFolders.insert(targetPath)
                if selectedFolder == dragged { selectedFolder = moved }
            }
            return true
        } isTargeted: { targeted in
            guard let path else { return }
            dropTargetFolder = targeted ? path : (dropTargetFolder == path ? nil : dropTargetFolder)
        }
        .onTapGesture {
            isHome = false
            selectedFolder = path
            if expandable, let path, !expandedFolders.contains(path) {
                expandedFolders.insert(path)
            }
        }
        .contextMenu {
            if let path {
                Button {
                    newFolderParent = path
                    newFolderName = ""
                    showingNewFolder = true
                } label: {
                    Label("新建子文件夹", systemImage: "folder.badge.plus")
                }
                if path.contains("/") {
                    Button {
                        if let moved = store.reparentFolder(path, into: nil) {
                            if selectedFolder == path { selectedFolder = moved }
                        }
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
                Button {
                    renameFolderTarget = path
                    renameFolderText = path.components(separatedBy: "/").last ?? path
                } label: {
                    Label("重命名", systemImage: "pencil")
                }
                Button(role: .destructive) {
                    deleteFolderTarget = path
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
        }
    }

    // MARK: - Main Grid / List

    private var mainContent: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                Text(home ? "" : selectedFolder?.components(separatedBy: "/").last ?? "全部笔记")
                    .font(.system(size: 32, weight: .bold))
                    .lineLimit(1)

                Spacer()

                if isSelecting {
                    batchSelectionBar
                } else {
                    // Functional Gesture & Feature Guide Button (was dead bell Image!)
                    Button {
                        showingTips = true
                    } label: {
                        Image(systemName: "sparkles")
                            .font(.system(size: 16, weight: .semibold))
                            .frame(width: 40, height: 40)
                            .liquidGlass(cornerRadius: 999, interactive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("手势与使用技巧")
                    .popover(isPresented: $showingTips) {
                        QuickTipsPopover()
                            .frame(width: 340)
                    }

                    // Functional Sort / Layout / Batch Select Menu (was dead ellipsis Image!)
                    Menu {
                        Section("排序方式") {
                            ForEach(LibrarySortMode.allCases) { mode in
                                Button {
                                    sortMode = mode
                                } label: {
                                    if sortMode == mode {
                                        Label(mode.rawValue, systemImage: "checkmark")
                                    } else {
                                        Text(mode.rawValue)
                                    }
                                }
                            }
                        }
                        Section("布局与管理") {
                            Button {
                                withAnimation(.easeOut(duration: 0.20)) {
                                    isHome = false
                                    isListMode.toggle()
                                }
                            } label: {
                                Label(isListMode ? "切换为网格预览" : "切换为紧凑列表",
                                      systemImage: isListMode ? "square.grid.2x2" : "list.bullet")
                            }
                            if !visibleItems.isEmpty {
                                Button {
                                    selectedItemIDs.removeAll()
                                    isSelecting = true
                                } label: {
                                    Label("批量选择笔记", systemImage: "checkmark.circle")
                                }
                            }
                            Button {
                                showingSettings = true
                            } label: {
                                Label("全局设置与工具栏排序", systemImage: "slider.horizontal.3")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 16, weight: .semibold))
                            .frame(width: 40, height: 40)
                            .liquidGlass(cornerRadius: 999, interactive: true)
                    }
                    .accessibilityLabel("排序与视图菜单")

                    newMenu
                }
            }
            .padding(.horizontal, 26)
            .padding(.top, 20)
            .padding(.bottom, 14)

            if home {
                ScrollView {
                    VStack(spacing: 20) {
                        Image(systemName: "pencil.and.outline").font(.system(size: 56)).foregroundStyle(.blue)
                        Text(Date.now.formatted(.dateTime.month().day().weekday(.wide))).font(.title2)
                        quickActions
                        Text("最近的笔记").font(.title3.bold()).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 20)
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 20) {
                                ForEach(store.items.sorted { $0.modifiedAt > $1.modifiedAt }.prefix(20)) { item in
                                    NavigationLink { EditorView(item: item, store: store) } label: {
                                        DocumentCard(item: item, selectionState: nil).frame(width: 202)
                                    }.buttonStyle(.plain).contextMenu { itemContextMenu(item) }
                                }
                            }.padding(.vertical, 12)
                        }.frame(height: store.items.isEmpty ? 0 : 272)
                        if store.items.isEmpty { Text("新建或导入第一篇笔记").foregroundStyle(.secondary) }
                    }.padding(26)
                }
            } else if visibleItems.isEmpty && children.isEmpty {
                emptyState
            } else if isListMode {
                listContent
            } else {
                gridContent
            }
        }
    }

    private var quickActions: some View {
        VStack(alignment: .leading, spacing: 12) {
            let folder = selectedFolder ?? "未分类"
            HStack(spacing: 10) {
                Button { openNew(store.createWhiteboard(template: .dotted, folder: folder)) } label: {
                    Label("白板", systemImage: "rectangle.dashed").frame(maxWidth: .infinity, minHeight: 34)
                }
                Button { openNew(store.createNotebook(template: .lined, folder: folder), record: true) } label: {
                    Label("录制", systemImage: "mic").frame(maxWidth: .infinity, minHeight: 34)
                }
                Button { showingImporter = true } label: { Label("导入", systemImage: "square.and.arrow.down").frame(maxWidth: .infinity, minHeight: 34) }
                Menu {
                    ForEach(PageTemplate.allCases) { template in
                        Button(template.title) { openNew(store.createNotebook(template: template, folder: folder)) }
                    }
                } label: { Label("模板", systemImage: "square.grid.2x2").frame(maxWidth: .infinity, minHeight: 34) }
            }
            .buttonStyle(.bordered)
            .font(.subheadline)
        }
    }

    private var folderLinks: some View {
        ForEach(Array(children.enumerated()), id: \.element) { i,path in
            Button {
                selectedFolder = path
                expandedFolders.insert(path)
            } label: {
                HStack {
                    Image(systemName: "folder.fill").foregroundStyle(folderColors[i % folderColors.count])
                    Text(path.components(separatedBy: "/").last ?? path).font(.headline)
                    Spacer()
                    Text(String(store.count(in: path)))
                    Image(systemName: "chevron.right").font(.caption)
                }.padding(.horizontal, 16).frame(minHeight: 50).contentShape(Rectangle())
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.25)))
            }.buttonStyle(.plain).padding(.vertical, 4)
        }
    }

    private var batchSelectionBar: some View {
        HStack(spacing: 10) {
            Text("已选 \(selectedItemIDs.count) 项")
                .font(.subheadline.weight(.semibold))
            Button(selectedItemIDs.count == visibleItems.count ? "取消全选" : "全选") {
                if selectedItemIDs.count == visibleItems.count {
                    selectedItemIDs.removeAll()
                } else {
                    selectedItemIDs = Set(visibleItems.map(\.id))
                }
            }
            .buttonStyle(.bordered)

            Menu {
                ForEach(store.folders, id: \.self) { folder in
                    Button(folder) {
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
            .tint(Color(red: 0, green: 0.45, blue: 0.48))
        }
    }

    private var gridContent: some View {
        ScrollView {
            VStack(spacing: 0) { folderLinks }.padding(.horizontal,26)
            LazyVGrid(columns: columns, spacing: 22) {
                ForEach(visibleItems) { item in
                    if isSelecting {
                        let checked = selectedItemIDs.contains(item.id)
                        Button {
                            if checked { selectedItemIDs.remove(item.id) }
                            else { selectedItemIDs.insert(item.id) }
                        } label: {
                            DocumentCard(
                                item: item,
                                selectionState: checked
                            )
                        }
                        .buttonStyle(.plain)
                    } else {
                        NavigationLink {
                            EditorView(item: item, store: store)
                        } label: {
                            DocumentCard(
                                item: item,
                                selectionState: nil
                            )
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            itemContextMenu(item)
                        }
                    }
                }
            }
            .padding(.horizontal, 26)
            .padding(.bottom, 32)
        }
    }

    private var listContent: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                folderLinks
                ForEach(visibleItems) { item in
                    NavigationLink { EditorView(item: item, store: store) } label: {
                        HStack(spacing: 16) {
                            LibraryCover(item: item).frame(width: 70,height: 70)
                                .clipShape(RoundedRectangle(cornerRadius: 9))
                                .shadow(color: .black.opacity(0.10), radius: 6,y: 2)
                            Text(item.title).font(.headline).lineLimit(2)
                            Spacer()
                            Text(item.modifiedAt.formatted(.dateTime.year().month().day()))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }.padding(.vertical,8).contentShape(Rectangle())
                        .overlay(alignment: .bottom) { Divider().padding(.leading,86) }
                    }.buttonStyle(.plain).contextMenu { itemContextMenu(item) }
                }
            }.padding(.horizontal,26)
        }
    }

    @ViewBuilder
    private func itemContextMenu(_ item: LibraryItem) -> some View {
        Button {
            renameTarget = item
            renameText = item.title
        } label: {
            Label("重命名", systemImage: "pencil")
        }
        Menu {
            ForEach(store.folders, id: \.self) { folder in
                Button {
                    store.move(item, to: folder)
                } label: {
                    if item.folder == folder {
                        Label(folder, systemImage: "checkmark")
                    } else {
                        Text(folder)
                    }
                }
            }
        } label: {
            Label("移动到主题", systemImage: "folder")
        }
        Button(role: .destructive) {
            deleteTarget = item
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    private var newMenu: some View {
        Menu {
            Button {
                openNew(store.createWhiteboard(template: .dotted,
                                               folder: selectedFolder ?? "未分类"))
            } label: {
                Label("无限白板", systemImage: "rectangle.dashed")
            }
            Menu {
                ForEach(PageTemplate.allCases) { template in
                    Button {
                        openNew(store.createNotebook(
                            template: template,
                            folder: selectedFolder ?? "未分类"))
                    } label: {
                        Label("\(template.title)笔记", systemImage: "note.text")
                    }
                }
            } label: {
                Label("新建笔记（选纸张）", systemImage: "doc.richtext")
            }
            Divider()
            Button { showingImporter = true } label: {
                Label("导入 PDF（支持多选）", systemImage: "square.and.arrow.down")
            }
            Button { showingPhotoImporter = true } label: {
                Label("从相册导入图片", systemImage: "photo.on.rectangle")
            }
            Button { showingScanner = true } label: {
                Label("相机扫描文档", systemImage: "doc.viewfinder")
            }
            Divider()
            Button {
                newFolderParent = nil
                newFolderName = ""
                showingNewFolder = true
            } label: {
                Label("新建文件夹", systemImage: "folder.badge.plus")
            }
        } label: {
            Label("新建", systemImage: "plus")
                .font(.headline)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(Color(red: 0, green: 0.45, blue: 0.48),
                            in: Capsule())
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.16), radius: 8, y: 3)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "scribble.variable")
                .font(.system(size: 52))
                .foregroundStyle(Color(red: 0, green: 0.45, blue: 0.48))
            Text("把 PDF 与无限白板变成顺滑的纸")
                .font(.title2.weight(.semibold))
            Text("导入 PDF、新建纸张笔记或无限大白板。\n钢笔防抖、荧光笔、形状、套索、录音同步全部本地运行。")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button { showingImporter = true } label: {
                    Label("导入 PDF", systemImage: "doc.badge.plus")
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0, green: 0.45, blue: 0.48))

                Button {
                    _ = store.createNotebook(
                        template: .lined,
                        folder: selectedFolder ?? "未分类")
                } label: {
                    Label("新建笔记", systemImage: "square.and.pencil")
                }
                .buttonStyle(.bordered)

                Button {
                    _ = store.createWhiteboard(
                        template: .dotted,
                        folder: selectedFolder ?? "未分类")
                } label: {
                    Label("无限白板", systemImage: "rectangle.dashed")
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 6)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Strictly Uniform Document Card (Zero Overflow across PDF / PPT / Whiteboard)

private struct LibraryCover: View {
    let item: LibraryItem
    @EnvironmentObject private var store: DocumentStore
    @State private var image: UIImage?
    private static let queue = DispatchQueue(label: "InkPage.covers", qos: .userInitiated)
    private static let cache: NSCache<NSString,UIImage> = {
        let c = NSCache<NSString,UIImage>()
        c.totalCostLimit = 32*1024*1024
        return c
    }()
    var body: some View {
        let key = "\(item.id)-\(item.modifiedAt.timeIntervalSince1970)"
        Color.white.overlay {
            if let image { Image(uiImage: image).resizable().scaledToFill() }
            else { Image(systemName: "doc").foregroundStyle(.secondary) }
        }.clipped().task(id: key) {
            image = Self.cache.object(forKey: key as NSString)
            guard image == nil else { return }
            try? await Task.sleep(nanoseconds: 45_000_000)
            guard !Task.isCancelled else { return }
            let renderer = store, note = item
            let result: UIImage? = await withCheckedContinuation { continuation in
                Self.queue.async {
                    continuation.resume(returning: autoreleasepool { renderer.thumbnail(for: note) })
                }
            }
            if let result, !Task.isCancelled {
                Self.cache.setObject(result, forKey: key as NSString, cost: Int(result.size.width*result.size.height*4))
                image = result
            }
        }
    }
}

private struct DocumentCard: View {
    let item: LibraryItem
    /// `nil` = normal browse mode; `Bool` = selected state in batch selection mode.
    let selectionState: Bool?

    private let tealAccent = Color(red: 0, green: 0.45, blue: 0.48)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Fixed-ratio sizing base + .overlay + .clipped guarantees 100% identical
            // preview box dimensions for portrait A4, landscape slides, and whiteboards,
            // and completely prevents any image from overflowing the card boundary!
            Color(uiColor: .tertiarySystemFill)
                .aspectRatio(1.24, contentMode: .fit)
                .overlay {
                    LibraryCover(item: item)
                }
                .clipped()

            Divider()

            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.headline)
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                HStack(spacing: 6) {
                    Text(item.modifiedAt.formatted(.dateTime.year().month().day()))
                    Text("·")
                    Text(item.folder.components(separatedBy: "/").last ?? item.folder)
                        .lineLimit(1)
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
                .strokeBorder(selectionState == true ? tealAccent : Color.black.opacity(0.05),
                              lineWidth: selectionState == true ? 2.5 : 0.8)
        )
        .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
    }
}

// MARK: - Home Screen Global Settings & Quick Tips

private struct LibrarySettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var settings: ToolSettings = ToolSettings.loadFromDefaults()

    var body: some View {
        NavigationStack {
            Form {
                Section("输入与 Apple Pencil 防误触") {
                    Toggle("Apple Pencil 手掌防误触", isOn: $settings.palmRejection)
                    Toggle("双指轻点撤销 / 三指轻点重做", isOn: $settings.twoFingerUndoEnabled)
                    Toggle("允许手指书写", isOn: $settings.fingerDrawing)
                    Toggle("画完停顿自动吸附规整形状", isOn: $settings.shapeSnapEnabled)
                }

                Section("导航栏与工具栏外观") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("导航栏与工具栏不透明度")
                            Spacer()
                            Text("\(Int(settings.glassOpacity * 100))%")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $settings.glassOpacity, in: 0.14...0.85)
                    }
                }

                Section("工具栏工具排序与隐藏") {
                    ForEach(Array(settings.normalizedToolbarOrder.enumerated()), id: \.element) { index, kind in
                        let isVisible = !settings.hiddenTools.contains(kind)
                        let visibleCount = settings.visibleOrderedTools.count
                        HStack(spacing: 12) {
                            Image(systemName: kind.systemImage)
                                .frame(width: 24)
                                .foregroundStyle(isVisible ? Color(red: 0, green: 0.45, blue: 0.48) : .secondary)
                            Text(kind.title)
                                .foregroundStyle(isVisible ? .primary : .secondary)
                            Spacer()
                            Button {
                                var order = settings.normalizedToolbarOrder
                                guard index > 0 else { return }
                                order.swapAt(index, index - 1)
                                settings.toolbarOrder = order
                            } label: {
                                Image(systemName: "arrow.up")
                                    .font(.caption.weight(.semibold))
                                    .frame(width: 28, height: 28)
                            }
                            .buttonStyle(.bordered)
                            .disabled(index == 0)

                            Button {
                                var order = settings.normalizedToolbarOrder
                                guard index + 1 < order.count else { return }
                                order.swapAt(index, index + 1)
                                settings.toolbarOrder = order
                            } label: {
                                Image(systemName: "arrow.down")
                                    .font(.caption.weight(.semibold))
                                    .frame(width: 28, height: 28)
                            }
                            .buttonStyle(.bordered)
                            .disabled(index == settings.normalizedToolbarOrder.count - 1)

                            Toggle("", isOn: Binding(
                                get: { isVisible },
                                set: { show in
                                    if show {
                                        settings.hiddenTools.remove(kind)
                                    } else if visibleCount > 1 {
                                        settings.hiddenTools.insert(kind)
                                        if settings.selectedTool == kind,
                                           let first = settings.visibleOrderedTools.first {
                                            settings.selectedTool = first
                                        }
                                    }
                                }
                            ))
                            .labelsHidden()
                            .disabled(isVisible && visibleCount <= 1)
                        }
                    }

                    Button("恢复默认工具顺序与显示") {
                        settings.toolbarOrder = ToolKind.allCases
                        settings.hiddenTools = []
                    }
                }
            }
            .onChange(of: settings) { updated in
                updated.saveToDefaults()
            }
            .navigationTitle("Markable 设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        settings.saveToDefaults()
                        dismiss()
                    }
                }
            }
        }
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

    private func tipRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color(red: 0, green: 0.45, blue: 0.48))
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
