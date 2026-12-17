import PhotosUI
import SwiftUI
import UIKit
import Vision

struct EditorView: View {
    @StateObject private var viewModel: EditorViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var showingSettings = false
    @State private var exportItem: ExportItem?
    @State private var confirmingClearPage = false
    @State private var confirmingDeletePage = false
    @State private var showingThumbnails = false
    @State private var showingAudio = false
    @State private var showingSearch = false
    @State private var showingExportOptions = false
    @State private var photoItem: PhotosPickerItem?
    @State private var showingPhotoPicker = false
    @State private var showingLayers = false
    @State private var showingPalette = false
    @State private var showColorRow = false
    @State private var splitItem: LibraryItem?
    @State private var showingSplitPicker = false
    @State private var recognizedText: String?
    @State private var sidebarTab = 0
    @State var showingAddOutline = false
    @State private var newOutlineTitle = ""
    @StateObject private var audio: AudioService
    let store: DocumentStore
    let isSecondary: Bool

    init(item: LibraryItem, store: DocumentStore, isSecondary: Bool = false) {
        self.store = store
        self.isSecondary = isSecondary
        _viewModel = StateObject(wrappedValue: EditorViewModel(item: item, store: store))
        _audio = StateObject(wrappedValue: AudioService(folder: store.audioFolderURL(for: item)))
    }

    private var settings: ToolSettings { viewModel.settings }
    private var tool: ToolKind { settings.selectedTool }

    var body: some View {
        Group {
            if let splitItem, !isSecondary {
                HStack(spacing: 0) {
                    editorContent
                    Divider()
                    ZStack(alignment: .topTrailing) {
                        EditorView(item: splitItem, store: store, isSecondary: true)
                        Button {
                            self.splitItem = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.subheadline.weight(.semibold))
                                .frame(width: 32, height: 32)
                                .liquidGlass(cornerRadius: 999, interactive: true)
                        }
                        .buttonStyle(.plain)
                        .padding(10)
                        .accessibilityLabel("关闭双开")
                    }
                }
            } else {
                editorContent
            }
        }
        .sheet(isPresented: $showingSplitPicker) {
            splitPicker
        }
        .sheet(item: Binding(
            get: { recognizedText.map { RecognizedTextItem(text: $0) } },
            set: { recognizedText = $0?.text }
        )) { item in
            recognizedTextSheet(item.text)
        }
    }

    private var splitPicker: some View {
        NavigationStack {
            List(store.items) { item in
                Button {
                    splitItem = item
                    showingSplitPicker = false
                } label: {
                    HStack {
                        Image(systemName: item.isNotebook ? "note.text" : "doc.richtext")
                        VStack(alignment: .leading) {
                            Text(item.title).foregroundStyle(.primary)
                            Text(item.folder)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("双开笔记")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showingSplitPicker = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func recognizedTextSheet(_ text: String) -> some View {
        NavigationStack {
            ScrollView {
                Text(text.isEmpty ? "没有识别到文字，试着写得更工整一些，或圈选范围小一点。" : text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .textSelection(.enabled)
            }
            .navigationTitle("手写识别")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { recognizedText = nil }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("复制") {
                        UIPasteboard.general.string = text
                    }
                    .disabled(text.isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var editorContent: some View {
        HStack(spacing: 0) {
            ZStack {
                PDFCanvasView(viewModel: viewModel)
                    .ignoresSafeArea(edges: .bottom)
                VStack(spacing: 8) {
                    toolbar
                    if viewModel.selection != nil {
                        selectionBar
                    }
                    Spacer()
                    HStack {
                        Spacer()
                        pageIndicator
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 14)
            }
            if showingThumbnails {
                Divider()
                thumbnailSidebar
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.easeOut(duration: 0.25), value: showingThumbnails)
        .animation(.easeOut(duration: 0.22), value: viewModel.selection != nil)
        .navigationBarHidden(true)
        .sheet(item: $exportItem) { item in
            ActivityView(items: [item.url])
        }
        .alert("出错了", isPresented: Binding(
            get: { viewModel.errorMessage != nil },
            set: { if !$0 { viewModel.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { viewModel.errorMessage = nil }
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
        .confirmationDialog("清空本页所有批注？", isPresented: $confirmingClearPage,
                            titleVisibility: .visible) {
            Button("清空本页", role: .destructive) { viewModel.clearCurrentPage() }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("删除当前页？此操作不能撤销。", isPresented: $confirmingDeletePage,
                            titleVisibility: .visible) {
            Button("删除本页", role: .destructive) { viewModel.deleteCurrentPage() }
            Button("取消", role: .cancel) {}
        }
        .sheet(isPresented: $showingExportOptions) {
            ExportOptionsView(viewModel: viewModel) { url in
                showingExportOptions = false
                exportItem = ExportItem(url: url)
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $viewModel.showTextEditor) {
            TextAnnotationEditor(viewModel: viewModel)
                .presentationDetents([.medium])
        }
        .sheet(isPresented: $showingSearch) {
            SearchView(viewModel: viewModel)
        }
        .photosPicker(isPresented: $showingPhotoPicker, selection: $photoItem,
                      matching: .images)
        .onChange(of: photoItem) { newItem in
            guard let newItem else { return }
            Task {
                if let data = try? await newItem.loadTransferable(type: Data.self),
                   let image = UIImage(data: data) {
                    await MainActor.run { viewModel.insertImage(image) }
                }
            }
        }
        .onChange(of: audio.playbackTime) { _ in
            viewModel.audioHighlightUntil = audio.highlightDate()
        }
        .onChange(of: audio.playingURL) { _ in
            viewModel.audioHighlightUntil = audio.highlightDate()
        }
    }

    private func export(_ kind: DocumentStore.ExportKind) {
        if let url = viewModel.export(kind: kind) {
            exportItem = ExportItem(url: url)
        }
    }

    // MARK: Toolbar

    /// Split top bar: left capsule (back/title/undo), toolbox centered,
    /// right capsule (layers/settings/page menu/dual/export/sidebar).
    private var toolbar: some View {
        GeometryReader { geo in
        let compact = geo.size.width < 1150
        ZStack {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.left")
                            .font(.headline)
                            .frame(width: 34, height: 36)
                    }
                    .accessibilityLabel("返回")
                    if !compact {
                        Text(viewModel.item.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .frame(maxWidth: 72, alignment: .leading)
                    }
                    Button { viewModel.undo() } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .frame(width: 32, height: 36)
                    }
                    .disabled(!viewModel.canUndo)
                    Button { viewModel.redo() } label: {
                        Image(systemName: "arrow.uturn.forward")
                            .frame(width: 32, height: 36)
                    }
                    .disabled(!viewModel.canRedo)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .liquidGlass(cornerRadius: 999, interactive: true)

                Spacer(minLength: 0)

                HStack(spacing: 2) {
                    Button { showingLayers = true } label: {
                        Image(systemName: "square.3.layers.3d")
                            .frame(width: 36, height: 36)
                    }
                    .accessibilityLabel("图层")
                    .popover(isPresented: $showingLayers) {
                        LayersPanel(viewModel: viewModel)
                            .frame(width: 340, height: 480)
                    }
                    Button { showingSettings = true } label: {
                        Image(systemName: "slider.horizontal.3")
                            .frame(width: 36, height: 36)
                    }
                    .accessibilityLabel("笔刷设置")
                    .popover(isPresented: $showingSettings) {
                        BrushSettingsView(viewModel: viewModel)
                            .frame(width: 340, height: 560)
                    }
                    Menu {
                        Button { viewModel.addBlankPageAfterCurrent() } label: {
                            Label("添加页面（在后面）", systemImage: "doc.badge.plus")
                        }
                        Button { viewModel.duplicateCurrentPage() } label: {
                            Label("复制当前页（含批注）", systemImage: "doc.on.doc")
                        }
                        Button { viewModel.toggleBookmarkCurrentPage() } label: {
                            Label(viewModel.ink.bookmarks.contains {
                                      $0.page == viewModel.currentPage
                                  } ? "移除本页页签" : "为本页添加页签",
                                  systemImage: "bookmark")
                        }
                        Button { showingAddOutline = true } label: {
                            Label("添加大纲条目", systemImage: "list.bullet.indent")
                        }
                        Button(role: .destructive) {
                            confirmingDeletePage = true
                        } label: {
                            Label("删除当前页", systemImage: "trash")
                        }
                        Divider()
                        Menu {
                            ForEach(PageTemplate.allCases) { template in
                                Button {
                                    viewModel.setTemplate(template)
                                } label: {
                                    if viewModel.ink.template == template {
                                        Label(template.title, systemImage: "checkmark")
                                    } else {
                                        Text(template.title)
                                    }
                                }
                            }
                        } label: {
                            Label("纸张模板", systemImage: "square.grid.3x3")
                        }
                        Button(role: .destructive) {
                            confirmingClearPage = true
                        } label: {
                            Label("清空本页批注", systemImage: "xmark.circle")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .frame(width: 36, height: 36)
                    }
                    .accessibilityLabel("页面操作")
                    if !isSecondary {
                        Button { showingSplitPicker = true } label: {
                            Image(systemName: "rectangle.split.2x1")
                                .frame(width: 36, height: 36)
                        }
                        .accessibilityLabel("双开笔记")
                    }
                    Button { showingExportOptions = true } label: {
                        Label(compact ? "" : "导出",
                              systemImage: "square.and.arrow.up")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12)
                            .frame(height: 36)
                            .background(Color(red: 0, green: 0.45, blue: 0.48),
                                        in: Capsule())
                            .foregroundStyle(.white)
                    }
                    Button {
                        withAnimation(.easeOut(duration: 0.25)) {
                            showingThumbnails.toggle()
                        }
                    } label: {
                        Image(systemName: "sidebar.right")
                            .frame(width: 36, height: 36)
                    }
                    .accessibilityLabel("页面侧栏")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .liquidGlass(cornerRadius: 999, interactive: true)
            }
            toolPalette
        }
        .alert("添加大纲条目", isPresented: $showingAddOutline) {
            TextField("标题", text: $newOutlineTitle)
            Button("添加") {
                let title = newOutlineTitle.trimmingCharacters(in: .whitespaces)
                if !title.isEmpty {
                    viewModel.addOutlineItem(title: title, level: 0)
                }
                newOutlineTitle = ""
            }
            Button("取消", role: .cancel) { newOutlineTitle = "" }
        } message: {
            Text("将添加到第 \(viewModel.currentPage + 1) 页")
        }
        }
        .frame(height: 54)
    }

    /// Floating toolbox (Notability-style): tools on top, color/width below.
    private var toolPalette: some View {
        VStack(spacing: 8) {
            HStack(spacing: 4) {
                ForEach(ToolKind.allCases) { kind in
                    toolButton(kind)
                }
                Divider().frame(height: 24)
                Button { showingAudio = true } label: {
                    Image(systemName: audio.isRecording ? "record.circle.fill" : "mic")
                        .font(.system(size: 19))
                        .foregroundStyle(audio.isRecording ? Color.red : Color.primary)
                        .frame(width: 34, height: 36)
                }
                .accessibilityLabel("录音")
                .popover(isPresented: $showingAudio) {
                    AudioNotesView(audio: audio)
                        .frame(width: 360, height: 420)
                }
                Button { showingPhotoPicker = true } label: {
                    Image(systemName: "plus.circle")
                        .font(.system(size: 19))
                        .frame(width: 34, height: 36)
                }
                .accessibilityLabel("插入图片")
                Button {
                    withAnimation(.easeOut(duration: 0.22)) {
                        showColorRow.toggle()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Circle()
                            .fill(Color(hex: settings.colorHex(for: tool)))
                            .frame(width: 18, height: 18)
                            .overlay(Circle().stroke(
                                Color.secondary.opacity(0.35), lineWidth: 1))
                        Image(systemName: showColorRow
                              ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: 40, height: 36)
                }
                .accessibilityLabel(showColorRow ? "收起颜色栏" : "展开颜色栏")
            }
            if showColorRow && tool.usesColorAndWidth {
                HStack(spacing: 12) {
                    colorPalette
                    Divider().frame(height: 24)
                    widthControl
                    Divider().frame(height: 24)
                    favoritesBar
                    if tool == .text {
                        Toggle("粗体", isOn: Binding(
                            get: { settings.textBold },
                            set: { viewModel.settings.textBold = $0 }
                        ))
                        .toggleStyle(.button)
                        .font(.caption)
                    }
                }
            }
            if showColorRow && tool == .shape {
                Picker("形状", selection: Binding(
                    get: { settings.shapeKind },
                    set: { viewModel.settings.shapeKind = $0 }
                )) {
                    ForEach(ShapeKind.allCases) { kind in
                        Label(kind.title, systemImage: kind.systemImage).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 380)
            }
            if showColorRow && tool == .eraser {
                HStack(spacing: 12) {
                    Picker("橡皮擦模式", selection: Binding(
                        get: { settings.eraserMode },
                        set: { viewModel.settings.eraserMode = $0 }
                    )) {
                        ForEach(EraserMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 130)
                    widthControl
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .liquidGlass(cornerRadius: 24, interactive: true)
        .animation(.easeOut(duration: 0.22), value: tool)
        .animation(.easeOut(duration: 0.22), value: showColorRow)
    }

    private func toolButton(_ kind: ToolKind) -> some View {
        let selected = tool == kind
        return Button {
            if selected {
                withAnimation(.easeOut(duration: 0.22)) {
                    showColorRow.toggle()
                }
            } else {
                viewModel.settings.selectedTool = kind
            }
        } label: {
            Image(systemName: kind.systemImage)
                .font(.system(size: 21, weight: .semibold))
                .frame(width: 38, height: 36)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.white)
                        .overlay {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color(red: 0, green: 0.45, blue: 0.48), lineWidth: 2)
                        }
                        .shadow(color: Color.black.opacity(0.25), radius: 6, y: 2)
                }
            }
            .foregroundStyle(selected ? Color(red: 0, green: 0.32, blue: 0.36) : Color.primary)
        }
        .accessibilityLabel(kind.title)
    }

    private var colorPalette: some View {
        let hexes = ["#1C1C1E", "#0A5CFF", "#FF3B30", "#34C759",
                     "#FF9500", "#AF52DE", "#FFD60A", "#64D2FF"]
        return HStack(spacing: 6) {
            ForEach(hexes, id: \.self) { hex in
                let selected = settings.colorHex(for: tool).uppercased() == hex
                Button {
                    viewModel.settings.setColorHex(hex, for: tool)
                } label: {
                    Circle()
                        .fill(Color(hex: hex))
                        .frame(width: 22, height: 22)
                        .overlay(
                            Circle().stroke(Color.primary.opacity(selected ? 0.7 : 0.12),
                                            lineWidth: selected ? 2 : 1)
                        )
                }
                .accessibilityLabel("颜色 \(hex)")
            }
            Button { showingPalette = true } label: {
                ZStack {
                    Circle()
                        .fill(AngularGradient(
                            colors: [.red, .orange, .yellow, .green, .blue, .purple, .red],
                            center: .center))
                        .frame(width: 24, height: 24)
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                }
            }
            .accessibilityLabel("调色盘")
            .popover(isPresented: $showingPalette) {
                PalettePanel(viewModel: viewModel)
                    .frame(width: 360, height: 460)
            }
        }
    }

    private var widthControl: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(tool == .eraser ? Color.secondary : Color(hex: settings.colorHex(for: tool)))
                .frame(width: min(max(settings.width(for: tool), 3), 22),
                       height: min(max(settings.width(for: tool), 3), 22))
                .frame(width: 24, height: 24)
            Slider(
                value: Binding(
                    get: { settings.width(for: tool) },
                    set: { viewModel.settings.setWidth($0, for: tool) }
                ),
                in: tool.widthRange
            )
            .frame(width: 110)
            Text(String(format: "%.1f", settings.width(for: tool)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 30, alignment: .leading)
        }
    }

    private var favoritesBar: some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { slot in
                let favorite = settings.favorites[slot]
                Button {
                    if favorite != nil {
                        viewModel.applyFavorite(slot: slot)
                    } else {
                        viewModel.saveFavorite(slot: slot)
                    }
                } label: {
                    Image(systemName: favorite == nil ? "star" : "star.fill")
                        .font(.system(size: 14))
                        .frame(width: 30, height: 30)
                        .foregroundStyle(favorite == nil ? Color.secondary : Color.orange)
                }
                .simultaneousGesture(LongPressGesture().onEnded { _ in
                    viewModel.saveFavorite(slot: slot)
                })
                .accessibilityLabel("收藏笔 \(slot + 1)，长按保存当前笔")
            }
        }
    }

    private var pageIndicator: some View {
        VStack(spacing: 6) {
            Button { viewModel.goToPage(viewModel.currentPage - 1) } label: {
                Image(systemName: "chevron.up")
            }
            .disabled(viewModel.currentPage <= 0)
            Text("\(viewModel.currentPage + 1)")
                .font(.subheadline.monospacedDigit().weight(.semibold))
            Rectangle()
                .fill(Color.secondary.opacity(0.4))
                .frame(width: 16, height: 1)
            Text("\(viewModel.pageCount)")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
            Button { viewModel.goToPage(viewModel.currentPage + 1) } label: {
                Image(systemName: "chevron.down")
            }
            .disabled(viewModel.currentPage >= viewModel.pageCount - 1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .liquidGlass(cornerRadius: 999, interactive: true)
    }

    // MARK: Selection action bar (lasso)

    private var selectionBar: some View {
        HStack(spacing: 14) {
            Text("已选 \(viewModel.selection?.count ?? 0) 项")
                .font(.caption.weight(.semibold))
            Button(role: .destructive) { viewModel.deleteSelection() } label: {
                Label("删除", systemImage: "trash")
            }
            Button { viewModel.duplicateSelection() } label: {
                Label("复制", systemImage: "plus.square.on.square")
            }
            Button {
                Task {
                    recognizedText = await viewModel.recognizeSelectionText()
                }
            } label: {
                Label("转文字", systemImage: "text.viewfinder")
            }
            Menu {
                ForEach(["#1C1C1E", "#0A5CFF", "#FF3B30", "#34C759",
                         "#FF9500", "#AF52DE"], id: \.self) { hex in
                    Button {
                        viewModel.recolorSelection(hex: hex)
                    } label: {
                        Label(hex, systemImage: "circle.fill")
                    }
                }
            } label: {
                Label("改色", systemImage: "paintpalette")
            }
            HStack(spacing: 6) {
                Button { viewModel.scaleSelection(factor: 0.85) } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                Button { viewModel.scaleSelection(factor: 1.18) } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
            }
            Button { viewModel.clearSelection() } label: {
                Label("完成", systemImage: "checkmark")
            }
        }
        .font(.caption)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .liquidGlass(cornerRadius: 999, interactive: true, tint: .blue)
    }

    // MARK: Thumbnail sidebar

    private var thumbnailSidebar: some View {
        VStack(spacing: 0) {
            Button { showingSearch = true } label: {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    Text("搜索")
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .liquidGlass(cornerRadius: 999, interactive: true)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.top, 14)
            Picker("", selection: $sidebarTab) {
                Text("页面").tag(0)
                Text("页签").tag(1)
                Text("大纲").tag(2)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            if sidebarTab == 1 {
                bookmarkList
            } else if sidebarTab == 2 {
                outlineList
            }
            if sidebarTab == 0 {
            HStack {
                Text("所有页面")
                    .font(.headline)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                Spacer()
                Button {
                    withAnimation(.easeOut(duration: 0.25)) {
                        showingThumbnails = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 30, height: 30)
                        .liquidGlass(cornerRadius: 999, interactive: true)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            ScrollView {
            LazyVStack(spacing: 14) {
                ForEach(0..<viewModel.pageCount, id: \.self) { page in
                    Button { viewModel.goToPage(page) } label: {
                        VStack(spacing: 4) {
                            if let image = viewModel.thumbnail(page: page) {
                                Image(uiImage: image)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 150)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(page == viewModel.currentPage
                                                    ? Color(red: 0, green: 0.45, blue: 0.48)
                                                    : Color.secondary.opacity(0.3),
                                                    lineWidth: page == viewModel.currentPage ? 2.5 : 1)
                                    )
                            } else {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(Color.secondary.opacity(0.15))
                                    .frame(width: 150, height: 200)
                            }
                            HStack(spacing: 4) {
                                if viewModel.ink.bookmarks.contains(
                                    where: { $0.page == page }) {
                                    Image(systemName: "bookmark.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                                Text("\(page + 1)")
                            }
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(page == viewModel.currentPage
                                                 ? Color.accentColor : Color.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
                Button { viewModel.addBlankPageAfterCurrent() } label: {
                    Label("添加页", systemImage: "plus")
                        .font(.caption)
                }
                .padding(.bottom, 16)
            }
            .padding(.vertical, 14)
            .frame(width: 190)
            }
            }
        }
        .frame(width: 220)
        .background(Color(.systemGroupedBackground))
    }

}

// MARK: Brush settings popover

struct BrushSettingsView: View {
    @ObservedObject var viewModel: EditorViewModel

    var body: some View {
        Form {
            Section("书写手感") {
                sliderRow(title: "笔画稳定器", value: binding(\.stabilization),
                          hint: "越高越平滑，太高会拖尾")
                sliderRow(title: "压感灵敏度", value: binding(\.pressureSensitivity),
                          hint: "越高轻压越容易出粗线")
                sliderRow(title: "笔尖锐度", value: binding(\.tipSharpness),
                          hint: "起笔收笔的收锋程度")
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("钢笔笔尖角度")
                        Spacer()
                        Text("\(Int(viewModel.settings.nibAngleDegrees))°")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: Binding(
                        get: { viewModel.settings.nibAngleDegrees },
                        set: { viewModel.settings.nibAngleDegrees = $0 }
                    ), in: -90...90, step: 5)
                }
                Picker("压感曲线", selection: Binding(
                    get: { viewModel.settings.pressureSensitivity },
                    set: { viewModel.settings.pressureSensitivity = $0 }
                )) {
                    Text("柔和").tag(0.25)
                    Text("标准").tag(0.55)
                    Text("强劲").tag(0.85)
                }
                .pickerStyle(.segmented)
                sliderRow(title: "最细线宽比例", value: binding(\.minWidthFactor),
                          hint: "轻压时钢笔的最细程度")
                Toggle("铅笔倾斜阴影", isOn: Binding(
                    get: { viewModel.settings.tiltShading },
                    set: { viewModel.settings.tiltShading = $0 }
                ))
                Toggle("速度变细", isOn: Binding(
                    get: { viewModel.settings.velocityThinning },
                    set: { viewModel.settings.velocityThinning = $0 }
                ))
                Toggle("画完停顿自动变形状", isOn: Binding(
                    get: { viewModel.settings.shapeSnapEnabled },
                    set: { viewModel.settings.shapeSnapEnabled = $0 }
                ))
            }
            Section("橡皮擦") {
                Picker("模式", selection: Binding(
                    get: { viewModel.settings.eraserMode },
                    set: { viewModel.settings.eraserMode = $0 }
                )) {
                    ForEach(EraserMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                Toggle("整笔模式仅擦荧光笔", isOn: Binding(
                    get: { viewModel.settings.eraserHighlighterOnly },
                    set: { viewModel.settings.eraserHighlighterOnly = $0 }
                ))
            }
            Section("输入") {
                Toggle("手指也可以书写", isOn: Binding(
                    get: { viewModel.settings.fingerDrawing },
                    set: { viewModel.settings.fingerDrawing = $0 }
                ))
                Text("关闭时手指滚动/缩放页面，Apple Pencil 书写，防误触最好。双击 Pencil 切换橡皮擦，Pencil Pro 挤压按住为橡皮擦。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func binding(_ keyPath: WritableKeyPath<ToolSettings, Double>) -> Binding<Double> {
        Binding(
            get: { viewModel.settings[keyPath: keyPath] },
            set: { viewModel.settings[keyPath: keyPath] = $0 }
        )
    }

    private func sliderRow(title: String, value: Binding<Double>, hint: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(value.wrappedValue * 100))%")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: value, in: 0...1)
            Text(hint)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: Share sheet

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct ExportItem: Identifiable {
    let url: URL
    var id: String { url.path }
}

// MARK: Text annotation editor

struct TextAnnotationEditor: View {
    @ObservedObject var viewModel: EditorViewModel
    @State private var draft = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                TextEditor(text: $draft)
                    .font(.body)
                    .frame(minHeight: 140)
                    .overlay(RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.secondary.opacity(0.3)))
                HStack {
                    if viewModel.editingText != nil {
                        Button("删除文本", role: .destructive) {
                            viewModel.deleteEditingText()
                        }
                    }
                    Spacer()
                    Button("取消") { viewModel.showTextEditor = false }
                    Button("保存") { viewModel.saveText(draft) }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding()
            .navigationTitle(viewModel.editingText == nil ? "添加文本" : "编辑文本")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { draft = viewModel.editingText?.text ?? "" }
        }
    }
}

// MARK: Audio notes

struct AudioNotesView: View {
    @ObservedObject var audio: AudioService

    var body: some View {
        VStack(spacing: 14) {
            Text("录音笔记")
                .font(.headline)
            Button {
                audio.toggleRecording()
            } label: {
                Label(audio.isRecording ? "停止录音" : "开始录音",
                      systemImage: audio.isRecording ? "stop.circle.fill" : "record.circle")
                    .font(.headline)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(audio.isRecording ? Color.red : Color.accentColor,
                                in: Capsule())
                    .foregroundStyle(.white)
            }
            Text("录音时正常书写；回放时，录到那个时刻写下的笔画会发光高亮。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let error = audio.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            List {
                ForEach(audio.recordings) { recording in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(recording.startedAt.formatted(
                                date: .abbreviated, time: .shortened))
                                .font(.subheadline)
                            Text("时长 \(Int(recording.duration)) 秒")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            audio.togglePlayback(recording)
                        } label: {
                            Image(systemName: audio.playingURL == recording.url
                                  ? "stop.circle.fill" : "play.circle.fill")
                                .font(.title2)
                        }
                        Button(role: .destructive) {
                            audio.delete(recording)
                        } label: {
                            Image(systemName: "trash")
                        }
                    }
                }
            }
            .listStyle(.plain)
        }
        .padding()
    }
}

// MARK: Search (PDF text + handwriting OCR)

extension EditorView {
    var bookmarkList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if viewModel.ink.bookmarks.isEmpty {
                    Text("还没有页签。在页面菜单里为当前页添加页签。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(viewModel.ink.bookmarks) { bookmark in
                    HStack {
                        Button { viewModel.goToPage(bookmark.page) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "bookmark.fill")
                                    .foregroundStyle(Color(hex: bookmark.colorHex))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bookmark.title)
                                        .foregroundStyle(.primary)
                                    Text("第 \(bookmark.page + 1) 页")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                        }
                        .buttonStyle(.plain)
                        Button(role: .destructive) {
                            viewModel.deleteBookmark(bookmark)
                        } label: {
                            Image(systemName: "trash").font(.caption)
                        }
                    }
                }
            }
            .padding(16)
        }
    }

    var outlineList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if viewModel.ink.outline.isEmpty {
                    Text("还没有大纲。在页面菜单里添加大纲条目。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(viewModel.ink.outline) { entry in
                    HStack {
                        Button { viewModel.goToPage(entry.page) } label: {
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
                            viewModel.deleteOutlineItem(entry)
                        } label: {
                            Image(systemName: "trash").font(.caption)
                        }
                    }
                }
                Button { showingAddOutline = true } label: {
                    Label("在本页添加大纲", systemImage: "plus")
                        .font(.caption)
                }
            }
            .padding(16)
        }
    }
}

struct SearchView: View {
    @ObservedObject var viewModel: EditorViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var hits: [EditorViewModel.SearchHit] = []
    @State private var searchingOCR = false
    @State private var searched = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    TextField("搜索 PDF 文本和手写内容", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { runSearch() }
                    Button("搜索") { runSearch() }
                        .buttonStyle(.borderedProminent)
                        .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty || searchingOCR)
                }
                .padding()
                if searchingOCR {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在识别手写内容…").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.bottom, 8)
                }
                List(hits) { hit in
                    Button {
                        viewModel.showSearchHit(hit)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("第 \(hit.page + 1) 页 · \(hit.source)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                            Text(hit.snippet)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                        }
                    }
                }
                .listStyle(.plain)
                if searched && hits.isEmpty && !searchingOCR {
                    Text("没有找到相关内容")
                        .foregroundStyle(.secondary)
                        .padding()
                }
                Spacer()
            }
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func runSearch() {
        let keyword = query.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return }
        hits = viewModel.searchPDFText(keyword)
        searched = true
        searchingOCR = true
        let pageCount = viewModel.pageCount
        Task {
            let mlKitHits = await viewModel.searchHandwritingMLKit(keyword)
            if !mlKitHits.isEmpty {
                await MainActor.run {
                    hits += mlKitHits
                    searchingOCR = false
                }
                return
            }
            var ocrHits: [EditorViewModel.SearchHit] = []
            for page in 0..<pageCount {
                guard let image = await MainActor.run(body: {
                    viewModel.pageImageForOCR(page)
                }), let cgImage = image.cgImage else { continue }
                let observations = await Self.recognizeObservations(in: cgImage)
                let pageSize = await MainActor.run { viewModel.pageSize(page) }
                for observation in observations
                where observation.text.localizedCaseInsensitiveContains(keyword) {
                    let box = observation.boundingBox
                    let rect = CGRect(
                        x: box.minX * pageSize.width,
                        y: (1 - box.maxY) * pageSize.height,
                        width: box.width * pageSize.width,
                        height: box.height * pageSize.height)
                    ocrHits.append(EditorViewModel.SearchHit(
                        page: page, snippet: observation.text,
                        source: "手写识别", rects: [rect]))
                }
            }
            await MainActor.run {
                hits += ocrHits
                searchingOCR = false
            }
        }
    }

    private struct OCRObservation {
        var text: String
        var boundingBox: CGRect
    }

    private static func recognizeObservations(in cgImage: CGImage) async -> [OCRObservation] {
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
                do {
                    try handler.perform([request])
                } catch {
                    finish([])
                }
            }
        }
    }
}

// MARK: - Layers panel (Freenotes-style)

struct LayersPanel: View {
    @ObservedObject var viewModel: EditorViewModel
    @State private var renamingLayer: InkLayer?
    @State private var renameText = ""
    @State private var deletingLayer: InkLayer?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("图层")
                    .font(.headline)
                Spacer()
                Button {
                    viewModel.addLayer()
                } label: {
                    Label("新建图层", systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                }
            }
            .padding(16)
            Divider()
            ScrollView {
                VStack(spacing: 8) {
                    // Top layer first, like Freenotes / Procreate.
                    ForEach(Array(viewModel.ink.layers.reversed())) { layer in
                        layerRow(layer)
                    }
                }
                .padding(12)
            }
            Divider()
            Text("新内容画在选中图层上。隐藏图层不导出，锁定图层不会被橡皮擦和套索动到。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(12)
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
    }

    private func layerRow(_ layer: InkLayer) -> some View {
        let active = viewModel.ink.activeLayer.id == layer.id
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    var copy = layer
                    copy.visible.toggle()
                    viewModel.updateLayer(copy)
                } label: {
                    Image(systemName: layer.visible ? "eye" : "eye.slash")
                        .foregroundStyle(layer.visible ? Color.primary : Color.secondary)
                        .frame(width: 30, height: 30)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(layer.name)
                        .font(.body.weight(active ? .semibold : .regular))
                        .lineLimit(1)
                    Text("\(viewModel.layerContentCount(layer)) 个元素")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    var copy = layer
                    copy.locked.toggle()
                    viewModel.updateLayer(copy)
                } label: {
                    Image(systemName: layer.locked ? "lock.fill" : "lock.open")
                        .foregroundStyle(layer.locked ? Color.orange : Color.secondary)
                        .frame(width: 30, height: 30)
                }
                Menu {
                    Button {
                        renamingLayer = layer
                        renameText = layer.name
                    } label: { Label("重命名", systemImage: "pencil") }
                    Button { viewModel.moveLayer(layer, up: true) } label: {
                        Label("上移一层", systemImage: "arrow.up")
                    }
                    Button { viewModel.moveLayer(layer, up: false) } label: {
                        Label("下移一层", systemImage: "arrow.down")
                    }
                    if viewModel.ink.layers.count > 1 {
                        Button(role: .destructive) {
                            deletingLayer = layer
                        } label: { Label("删除图层", systemImage: "trash") }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .frame(width: 30, height: 30)
                }
            }
            if active {
                HStack(spacing: 8) {
                    Text("不透明度")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Slider(value: Binding(
                        get: { layer.opacity },
                        set: { value in
                            var copy = layer
                            copy.opacity = value
                            viewModel.updateLayer(copy)
                        }
                    ), in: 0.1...1)
                    Text("\(Int(layer.opacity * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }
            }
        }
        .padding(12)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(active ? Color.accentColor.opacity(0.12)
                             : Color.secondary.opacity(0.08))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(active ? Color.accentColor.opacity(0.5)
                                             : Color.clear, lineWidth: 1)
                }
        }
        .contentShape(Rectangle())
        .onTapGesture { viewModel.selectLayer(layer) }
    }
}

// MARK: - Color palette panel

struct PalettePanel: View {
    @ObservedObject var viewModel: EditorViewModel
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
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("调色盘")
                    .font(.headline)
                Spacer()
                Circle()
                    .fill(Color(hex: viewModel.settings.colorHex(for: tool)))
                    .frame(width: 26, height: 26)
                    .overlay(Circle().stroke(Color.secondary.opacity(0.3)))
                Text(viewModel.settings.colorHex(for: tool).uppercased())
                    .font(.subheadline.monospaced())
                    .foregroundStyle(.secondary)
            }

            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(palette, id: \.self) { hex in
                    colorDot(hex, size: 38)
                }
            }

            if !viewModel.settings.recentColors.isEmpty {
                Text("最近使用")
                    .font(.subheadline.weight(.semibold))
                HStack(spacing: 10) {
                    ForEach(viewModel.settings.recentColors.prefix(8), id: \.self) { hex in
                        colorDot(hex, size: 30)
                    }
                    Spacer()
                }
            }

            Divider()

            HStack(spacing: 12) {
                ColorPicker("自定义颜色", selection: Binding(
                    get: { Color(hex: viewModel.settings.colorHex(for: tool)) },
                    set: { pick($0.hexString) }
                ))
                .font(.subheadline)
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
            Spacer(minLength: 0)
        }
        .padding(18)
    }

    private func colorDot(_ hex: String, size: CGFloat) -> some View {
        let selected = viewModel.settings.colorHex(for: tool).uppercased() == hex
        return Button { pick(hex) } label: {
            Circle()
                .fill(Color(hex: hex))
                .frame(width: size, height: size)
                .overlay(
                    Circle().stroke(
                        selected ? Color.accentColor : Color.secondary.opacity(0.25),
                        lineWidth: selected ? 3 : 1))
        }
        .accessibilityLabel("颜色 \(hex)")
    }

    private func pick(_ hex: String) {
        viewModel.settings.setColorHex(hex, for: tool)
        var recent = viewModel.settings.recentColors
        recent.removeAll { $0.uppercased() == hex.uppercased() }
        recent.insert(hex.uppercased(), at: 0)
        viewModel.settings.recentColors = Array(recent.prefix(12))
    }
}


struct RecognizedTextItem: Identifiable {
    var id = UUID()
    var text: String
}

// MARK: Export options (pages / notes / tape / background)

struct ExportOptionsView: View {
    @ObservedObject var viewModel: EditorViewModel
    var onExport: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var pageMode = 0 // 0 all, 1 current, 2 range
    @State private var rangeStart = 1
    @State private var rangeEnd = 1
    @State private var includeNotes = true
    @State private var includeTape = true
    @State private var includeBackground = true
    @State private var asPNG = false

    var body: some View {
        NavigationStack {
            Form {
                Section("页面") {
                    Picker("导出页面", selection: $pageMode) {
                        Text("全部页").tag(0)
                        Text("当前页").tag(1)
                        Text("页码范围").tag(2)
                    }
                    .pickerStyle(.segmented)
                    if pageMode == 2 {
                        Stepper("起始页：第 \(rangeStart) 页",
                                value: $rangeStart,
                                in: 1...max(1, viewModel.pageCount))
                        Stepper("结束页：第 \(rangeEnd) 页",
                                value: $rangeEnd,
                                in: 1...max(1, viewModel.pageCount))
                    }
                }
                Section("包含内容") {
                    Toggle("笔记批注", isOn: $includeNotes)
                    Toggle("胶带", isOn: $includeTape)
                    Toggle("页面背景（原始 PDF / 纸张）", isOn: $includeBackground)
                }
                Section("格式") {
                    Picker("格式", selection: $asPNG) {
                        Text("PDF").tag(false)
                        Text("PNG 图片（首个所选页）").tag(true)
                    }
                    .pickerStyle(.segmented)
                }
            }
            .navigationTitle("导出")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("导出") {
                        let pages: [Int]
                        switch pageMode {
                        case 1:
                            pages = [viewModel.currentPage]
                        case 2:
                            let lo = min(rangeStart, rangeEnd) - 1
                            let hi = max(rangeStart, rangeEnd) - 1
                            pages = Array(lo...hi)
                        default:
                            pages = Array(0..<viewModel.pageCount)
                        }
                        var options = DocumentStore.ExportOptions(pages: pages)
                        options.includeNotes = includeNotes
                        options.includeTape = includeTape
                        options.includeBackground = includeBackground
                        options.asPNG = asPNG
                        if let url = viewModel.exportCustom(options) {
                            onExport(url)
                        }
                    }
                    .font(.headline)
                }
            }
            .onAppear {
                rangeStart = viewModel.currentPage + 1
                rangeEnd = viewModel.pageCount
            }
        }
    }
}
