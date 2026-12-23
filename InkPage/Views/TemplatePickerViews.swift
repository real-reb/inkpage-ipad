import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Live Paper Template Preview Card

struct PaperStylePreviewCard: View {
    let style: PaperStyle
    let title: String
    let isSelected: Bool
    var subtitle: String? = nil

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                PaperTemplateThumbnailView(style: style)
                    .aspectRatio(style.pageDimensions.width / style.pageDimensions.height, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                isSelected ? Color.markAccent : Color.primary.opacity(0.14),
                                lineWidth: isSelected ? 2.5 : 1
                            )
                    )
                    .shadow(color: .black.opacity(isSelected ? 0.14 : 0.06), radius: isSelected ? 5 : 2, y: 1)

                if isSelected {
                    VStack {
                        HStack {
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(.white, Color.markAccent)
                                .padding(6)
                        }
                        Spacer()
                    }
                }
            }

            Text(title)
                .font(.caption.weight(isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? Color.markAccent : .primary)
                .lineLimit(1)

            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

struct PaperTemplateThumbnailView: View {
    let style: PaperStyle

    var body: some View {
        Image(uiImage: renderPreview())
            .resizable()
            .interpolation(.high)
            .scaledToFill()
    }

    private func renderPreview() -> UIImage {
        let pageSize = style.pageDimensions
        let size = CGSize(width: 180, height: 180 * pageSize.height / pageSize.width)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2.0
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            cg.setFillColor(UIColor.white.cgColor)
            cg.fill(CGRect(origin: .zero, size: size))
            // Scale down a standard A4-proportion rect so template proportions match the actual page

            cg.saveGState()
            cg.scaleBy(x: size.width / pageSize.width, y: size.height / pageSize.height)
            StrokeRenderer.drawTemplate(style, in: CGRect(origin: .zero, size: pageSize), context: cg, infiniteBoard: false, nightPaper: false)
            cg.restoreGState()
        }
    }
}

// MARK: - In-Note Deep Template Picker Sheet (Single-Page Override + All-Pages + Custom PDF/Image)

struct NoteTemplatePickerSheet: View {
    @ObservedObject private var templateStore = CustomTemplateStore.shared
    @Environment(\.dismiss) private var dismiss

    let allowsResizing: Bool
    let onResize: ((PaperStyle, Bool) -> Void)?
    @State private var sizeChanged = false
    let creating: Bool
    let isWhiteboard: Bool
    let targetPageIndex: Int
    let totalPages: Int
    let initialStyle: PaperStyle
    let hasPageOverride: Bool
    let onApply: (_ style: PaperStyle, _ applyToAllPages: Bool) -> Void
    let onClearOverride: (() -> Void)?

    @State private var draftStyle: PaperStyle
    @State private var applyToAllPages: Bool
    @State private var customColor: Color = .white
    @State private var showingFileImporter = false
    @State private var showingPhotoPicker = false
    @State private var importError: String?
    @State private var savedDefaultFeedback = false

    init(
        isWhiteboard: Bool,
        targetPageIndex: Int,
        totalPages: Int,
        initialStyle: PaperStyle,
        hasPageOverride: Bool,
        defaultSinglePage: Bool = false,
        creating: Bool = false,
        allowsResizing: Bool = true,
        onResize: ((PaperStyle, Bool) -> Void)? = nil,
        onApply: @escaping (_ style: PaperStyle, _ applyToAllPages: Bool) -> Void,
        onClearOverride: (() -> Void)? = nil
    ) {
        self.creating = creating
        self.allowsResizing = allowsResizing
        self.onResize = onResize
        self.isWhiteboard = isWhiteboard
        self.targetPageIndex = targetPageIndex
        self.totalPages = totalPages
        self.initialStyle = initialStyle
        self.hasPageOverride = hasPageOverride
        self.onApply = onApply
        self.onClearOverride = onClearOverride
        _draftStyle = State(initialValue: initialStyle)
        _applyToAllPages = State(initialValue: isWhiteboard ? true : !defaultSinglePage)
        _customColor = State(initialValue: Color(hex: initialStyle.backgroundHex))
    }

    private var showCustomSection: Bool { !isWhiteboard }

    private var supportsLineSpacing: Bool {
        draftStyle.template != .none && draftStyle.template != .custom
    }

    private var paperSample: some View {
        VStack(spacing: 10) {
            Text("纸张预览")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            ZStack {
                PaperTemplateThumbnailView(style: draftStyle)
                    .aspectRatio(draftStyle.pageDimensions.width / draftStyle.pageDimensions.height, contentMode: .fit)
                    .frame(maxWidth: 192, maxHeight: 232)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.14), radius: 8, y: 2)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 236)
            VStack(spacing: 4) {
                Text(draftStyle.template.title)
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if !isWhiteboard {
                    Text("\(draftStyle.sheetSize ?? "A4") · \(draftStyle.landscape == true ? "横向" : "纵向")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Capsule().fill(Color.markAccent).frame(width: 64, height: 3)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var paperControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !isWhiteboard && allowsResizing {
                if creating || onResize == nil {
                    Toggle("封面", isOn: Binding(get: { draftStyle.cover == true }, set: { draftStyle.cover = $0 }))
                }
                HStack {
                    Text("纸张尺寸")
                    Spacer()
                    Menu {
                        ForEach(PaperStyle.sizes, id: \.self) { name in
                            Button(name) {
                                draftStyle.sheetSize = name
                                sizeChanged = true
                            }
                        }
                    } label: {
                        Label(draftStyle.sheetSize ?? "A4", systemImage: "chevron.up.chevron.down")
                    }
                }
                Picker("方向", selection: Binding(get: { draftStyle.landscape == true }, set: { draftStyle.landscape = $0; sizeChanged = true })) {
                    Text("纵向").tag(false)
                    Text("横向").tag(true)
                }.pickerStyle(.segmented)
                if onResize != nil {
                    Text(sizeChanged ? "页面内容会等比缩放并居中，可撤销。" : "可随时切换尺寸与方向，应用后支持撤销。")
                        .font(.caption)
                        .foregroundStyle(sizeChanged ? Color.markAccent : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            HStack {
                Text("纸张底色")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                ColorPicker("自定义", selection: $customColor, supportsOpacity: false)
                    .labelsHidden()
                    .onChange(of: customColor) { newColor in
                        draftStyle.backgroundHex = UIColor(newColor).hexString
                    }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(PaperColorPreset.presets) { preset in
                        let active = draftStyle.backgroundHex.caseInsensitiveCompare(preset.hex) == .orderedSame
                        Button {
                            draftStyle.backgroundHex = preset.hex
                            customColor = Color(hex: preset.hex)
                        } label: {
                            VStack(spacing: 4) {
                                Circle()
                                    .fill(Color(hex: preset.hex))
                                    .frame(width: 28, height: 28)
                                    .overlay(
                                        Circle().strokeBorder(
                                            active ? Color.markAccent : Color.primary.opacity(0.22),
                                            lineWidth: active ? 2.5 : 1
                                        )
                                    )
                                    .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
                                Text(preset.name)
                                    .font(.caption2)
                                    .foregroundStyle(active ? Color.markAccent : .secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("行距 / 格距")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(supportsLineSpacing ? "\(Int(round(draftStyle.lineSpacing))) pt" : "当前模板无间距")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 12) {
                    ForEach([("紧凑", 20.0), ("标准", 28.0), ("宽松", 36.0)], id: \.0) { label, val in
                        Button(label) {
                            draftStyle.lineSpacing = val
                        }
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            supportsLineSpacing && abs(draftStyle.lineSpacing - val) < 1
                                ? Color.markAccent.opacity(0.18)
                                : Color.secondary.opacity(0.12),
                            in: Capsule()
                        )
                        .buttonStyle(.plain)
                    }
                }
                Slider(value: $draftStyle.lineSpacing, in: 12...64, step: 1)
                    .tint(Color.markAccent)
            }
            .disabled(!supportsLineSpacing)
            .opacity(supportsLineSpacing ? 1.0 : 0.42)
        }
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

    }

    private var gallery: some View {
        let templates = isWhiteboard ? PageTemplate.whiteboardCases : PageTemplate.builtInCases
        return VStack(alignment: .leading, spacing: 18) {
            ForEach(TemplateCategory.allCases) { category in
                let items = templates.filter { $0.category == category && $0 != .lined }
                if !items.isEmpty {
                    Text(category.rawValue).font(.headline)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 91), spacing: 16)], spacing: 16) {
                        ForEach(items) { template in
                            tile(template, title: template.title)
                        }
                        if category == .basic {
                            if isWhiteboard { tile(.lined, title: "横线") }
                            tile(.lined, title: "窄行距", spacing: 20)
                            tile(.lined, title: "宽行距", spacing: 36)
                        }
                        if category == .writing {
                            tile(.lined, title: "单栏")
                        }
                    }
                }
            }
        }.padding().background(Color(uiColor: .secondarySystemGroupedBackground))
    }

    private func tile(_ template: PageTemplate, title: String, spacing: Double? = nil) -> some View {
        var preview = draftStyle
        preview.template = template
        preview.customTemplateID = nil
        if let spacing { preview.lineSpacing = spacing }
        let selected = preview == draftStyle && (template != .lined || spacing != nil || ![20.0, 36.0].contains(preview.lineSpacing))
        return Button { draftStyle = preview } label: {
            VStack {
                PaperStylePreviewCard(style: preview, title: title, isSelected: selected)
                HStack(spacing: 5) {
                    ForEach(["#FBF6E8", "#FFFFFF", "#1E1F22"], id: \.self) { hex in
                        Circle().fill(Color(hex: hex)).frame(width: 10, height: 10)
                            .overlay(Circle().stroke(Color.secondary.opacity(0.2)))
                    }
                }
            }
        }.buttonStyle(.plain)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // 1) Scope selector (GoodNotes / Notability style: This Page vs All Pages)
                    if !isWhiteboard && totalPages > 1 {
                        VStack(alignment: .leading, spacing: 8) {
                            Picker("应用范围", selection: $applyToAllPages) {
                                Text("仅当前页（第 \(targetPageIndex + 1) 页）").tag(false)
                                Text("应用到全部 \(totalPages) 页").tag(true)
                            }
                            .pickerStyle(.segmented)

                            if hasPageOverride && !applyToAllPages, let onClearOverride {
                                Button {
                                    onClearOverride()
                                    dismiss()
                                } label: {
                                    Label("恢复本页跟随全本默认模板", systemImage: "arrow.uturn.backward")
                                        .font(.caption)
                                }
                                .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal)
                    }

                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .center, spacing: 20) {
                            paperSample
                                .frame(width: 236)
                            paperControls
                                .frame(minWidth: 310, idealWidth: 390, maxWidth: 440)
                                .layoutPriority(1)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 700)
                        .frame(maxWidth: .infinity, alignment: .center)

                        VStack(spacing: 14) {
                            paperSample
                                .frame(maxWidth: 260)
                            paperControls
                                .frame(maxWidth: 460)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .padding(.horizontal)
                    Divider()
                    Text(isWhiteboard ? "白板模板" : "纸张模板").font(.title2.bold()).padding(.horizontal)
                    gallery

                    // 5) Custom Imported PDF / Image Templates
                    if showCustomSection {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("我的自定义模板")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Button {
                                    showingFileImporter = true
                                } label: {
                                    Label("导入 PDF / 图片", systemImage: "doc.badge.plus")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.bordered)
                                .tint(Color.markAccent)

                                Button {
                                    showingPhotoPicker = true
                                } label: {
                                    Label("从相册", systemImage: "photo.badge.plus")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.bordered)
                            }

                            if templateStore.items.isEmpty {
                                Text("可导入任意 PDF 或图片作为常用纸张背景，导入后将长期保存在模板库中。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(14)
                                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                            } else {
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 108, maximum: 140), spacing: 14)], spacing: 16) {
                                    ForEach(templateStore.items) { custom in
                                        let style = PaperStyle(
                                            template: .custom,
                                            backgroundHex: draftStyle.backgroundHex,
                                            lineSpacing: draftStyle.lineSpacing,
                                            customTemplateID: custom.id
                                        )
                                        let selected = draftStyle.template == .custom && draftStyle.customTemplateID == custom.id
                                        Button {
                                            draftStyle.template = .custom
                                            draftStyle.customTemplateID = custom.id
                                        } label: {
                                            PaperStylePreviewCard(
                                                style: style,
                                                title: custom.name,
                                                isSelected: selected,
                                                subtitle: custom.isPDF ? "PDF 矢量" : "图片"
                                            )
                                        }
                                        .buttonStyle(.plain)
                                        .contextMenu {
                                            Button(role: .destructive) {
                                                templateStore.delete(custom)
                                                if draftStyle.customTemplateID == custom.id {
                                                    draftStyle.template = .lined
                                                    draftStyle.customTemplateID = nil
                                                }
                                            } label: {
                                                Label("删除自定义模板", systemImage: "trash")
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal)
                    }

                    // 6) Save as Default convenience action
                    Button {
                        CustomTemplateStore.saveDefaultPaperStyle(draftStyle, board: isWhiteboard)
                        savedDefaultFeedback = true
                    } label: {
                        HStack {
                            Image(systemName: savedDefaultFeedback ? "checkmark.circle.fill" : "star")
                            Text(savedDefaultFeedback
                                 ? "已设为新建\(isWhiteboard ? "白板" : "笔记")默认模板"
                                 : "将此配置设为新建\(isWhiteboard ? "白板" : "笔记")默认模板")
                        }
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal)
                    .padding(.bottom, 16)
                }
                .padding(.top, 12)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(isWhiteboard ? "白板背景与网格" : "笔记本模板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(creating ? "创建" : "应用") {
                        if sizeChanged, let onResize {
                            onResize(draftStyle, applyToAllPages)
                        } else {
                            onApply(draftStyle, applyToAllPages)
                        }
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: [.pdf, .image],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first {
                        do {
                            let item = try templateStore.importTemplate(from: url)
                            draftStyle.template = .custom
                            draftStyle.customTemplateID = item.id
                        } catch {
                            importError = error.localizedDescription
                        }
                    }
                case .failure(let error):
                    importError = error.localizedDescription
                }
            }
            .sheet(isPresented: $showingPhotoPicker) {
                PhotoLibraryPicker(
                    selectionLimit: 1,
                    onPick: { images in
                        guard let image = images.first else { return }
                        do {
                            let item = try templateStore.importImageTemplate(image, name: "图片模板 \(templateStore.items.count + 1)")
                            draftStyle.template = .custom
                            draftStyle.customTemplateID = item.id
                        } catch {
                            importError = error.localizedDescription
                        }
                    },
                    onError: { msg in importError = msg }
                )
                .ignoresSafeArea()
            }
            .alert("导入失败", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
                Button("好", role: .cancel) { importError = nil }
            } message: {
                Text(importError ?? "")
            }
        }
        .tint(Color.markAccent)
        .modifier(LargePageSheetSizingModifier())
    }
}

// MARK: - Settings → 笔记编辑器 → 模板 (Full Template Manager)

struct TemplateManagerSettingsView: View {
    @ObservedObject private var templateStore = CustomTemplateStore.shared
    @State private var noteDefault: PaperStyle = CustomTemplateStore.defaultPaperStyle(board: false)
    @State private var boardDefault: PaperStyle = CustomTemplateStore.defaultPaperStyle(board: true)
    @State private var editingTargetBoard: Bool? = nil
    @State private var showingFileImporter = false
    @State private var showingPhotoPicker = false
    @State private var renamingTarget: CustomTemplateItem? = nil
    @State private var renameText = ""
    @State private var importError: String?

    var body: some View {
        Form {
            Section {
                HStack(spacing: 18) {
                    Button {
                        editingTargetBoard = false
                    } label: {
                        PaperStylePreviewCard(
                            style: noteDefault,
                            title: "默认笔记纸张",
                            isSelected: false,
                            subtitle: styleSummary(noteDefault)
                        )
                        .frame(width: 132)
                    }
                    .buttonStyle(.plain)

                    Button {
                        editingTargetBoard = true
                    } label: {
                        PaperStylePreviewCard(
                            style: boardDefault,
                            title: "默认白板背景",
                            isSelected: false,
                            subtitle: styleSummary(boardDefault)
                        )
                        .frame(width: 132)
                    }
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            } header: {
                Text("新建文档默认纸张")
            } footer: {
                Text("点击上方卡片可自定义新建笔记与白板的默认模板、纸张底色与行距。")
            }

            Section {
                Button {
                    showingFileImporter = true
                } label: {
                    Label("从「文件」导入 PDF / 图片模板", systemImage: "doc.badge.plus")
                }
                Button {
                    showingPhotoPicker = true
                } label: {
                    Label("从「相册」导入图片模板", systemImage: "photo.badge.plus")
                }

                if templateStore.items.isEmpty {
                    Text("尚未导入自定义模板。支持导入任意 PDF（保留高清矢量）或图片，在笔记内可针对单页或整本随时套用。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(templateStore.items) { item in
                        HStack(spacing: 12) {
                            PaperTemplateThumbnailView(style: PaperStyle(template: .custom, customTemplateID: item.id))
                                .frame(width: 42, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.8))

                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.name).font(.subheadline.weight(.medium))
                                Text(item.isPDF ? "PDF 矢量模板" : "图片模板")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("重命名") {
                                renamingTarget = item
                                renameText = item.name
                            }
                            .font(.caption)
                            .buttonStyle(.bordered)
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                templateStore.delete(item)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            } header: {
                Text("我的自定义模板库（\(templateStore.items.count)）")
            }
        }
        .navigationTitle("模板与纸张")
        .sheet(isPresented: Binding(get: { editingTargetBoard != nil }, set: { if !$0 { editingTargetBoard = nil } })) {
            if let isBoard = editingTargetBoard {
                NoteTemplatePickerSheet(
                    isWhiteboard: isBoard,
                    targetPageIndex: 0,
                    totalPages: 1,
                    initialStyle: isBoard ? boardDefault : noteDefault,
                    hasPageOverride: false,
                    onApply: { style, _ in
                    CustomTemplateStore.saveDefaultPaperStyle(style, board: isBoard)
                    if isBoard { boardDefault = style } else { noteDefault = style }
                })
            }
        }
        .fileImporter(isPresented: $showingFileImporter, allowedContentTypes: [.pdf, .image], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                do { _ = try templateStore.importTemplate(from: url) }
                catch { importError = error.localizedDescription }
            }
        }
        .sheet(isPresented: $showingPhotoPicker) {
            PhotoLibraryPicker(
                selectionLimit: 1,
                onPick: { images in
                    guard let image = images.first else { return }
                    do { _ = try templateStore.importImageTemplate(image, name: "相册模板 \(templateStore.items.count + 1)") }
                    catch { importError = error.localizedDescription }
                },
                onError: { msg in importError = msg }
            )
            .ignoresSafeArea()
        }
        .alert("重命名模板", isPresented: Binding(get: { renamingTarget != nil }, set: { if !$0 { renamingTarget = nil } })) {
            TextField("模板名称", text: $renameText)
            Button("保存") {
                if let target = renamingTarget {
                    templateStore.rename(target, to: renameText)
                }
                renamingTarget = nil
            }
            Button("取消", role: .cancel) { renamingTarget = nil }
        }
        .alert("导入失败", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
            Button("好", role: .cancel) { importError = nil }
        } message: {
            Text(importError ?? "")
        }
    }

    private func styleSummary(_ style: PaperStyle) -> String {
        if style.template == .custom, let id = style.customTemplateID,
           let item = templateStore.item(for: id) {
            return item.name
        }
        let colorName = PaperColorPreset.presets.first { $0.hex.caseInsensitiveCompare(style.backgroundHex) == .orderedSame }?.name ?? "自定义色"
        return "\(style.template.title) · \(colorName)"
    }
}

// MARK: - Page #Tags Editor Sheet

struct PageTagsEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let pageNumber: Int
    let isWhiteboard: Bool
    @State var tags: [String]
    let suggestedTags: [String]
    let onSave: ([String]) -> Void

    @State private var newTagInput = ""

    private let builtInPresets = ["必考", "错题", "公式", "重点", "复习", "课堂", "待整理", "实验"]

    private var allPresets: [String] {
        var merged = builtInPresets
        for s in suggestedTags where !merged.contains(s) {
            merged.append(s)
        }
        return merged
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("当前已添加标签") {
                    if tags.isEmpty {
                        Text("暂未添加标签，可在下方快捷点选或输入新标签。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        FlowTagChips(tags: tags, removable: true) { tag in
                            tags.removeAll { $0 == tag }
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section("新建标签") {
                    HStack {
                        Text("#").foregroundStyle(.secondary)
                        TextField("输入标签名（如：高数、期中）", text: $newTagInput)
                            .submitLabel(.done)
                            .onSubmit(addInputTag)
                        Button("添加", action: addInputTag)
                            .disabled(newTagInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                Section("常用学习标签") {
                    FlowTagChips(tags: allPresets, selectedTags: Set(tags), removable: false) { tag in
                        if let idx = tags.firstIndex(of: tag) {
                            tags.remove(at: idx)
                        } else {
                            tags.append(tag)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle(isWhiteboard ? "白板标签" : "第 \(pageNumber) 页标签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        addInputTag()
                        onSave(tags)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .tint(Color.markAccent)
    }

    private func addInputTag() {
        let cleaned = newTagInput
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard !cleaned.isEmpty else { return }
        if !tags.contains(cleaned) {
            tags.append(cleaned)
        }
        newTagInput = ""
    }
}

private struct FlowTagChips: View {
    let tags: [String]
    var selectedTags: Set<String> = []
    let removable: Bool
    let onTap: (String) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 8)], alignment: .leading, spacing: 8) {
            ForEach(tags, id: \.self) { tag in
                let active = removable || selectedTags.contains(tag)
                Button {
                    onTap(tag)
                } label: {
                    HStack(spacing: 4) {
                        Text("#\(tag)")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        if removable {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .bold))
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(active ? Color.markAccent.opacity(0.16) : Color.secondary.opacity(0.10), in: Capsule())
                    .overlay(Capsule().strokeBorder(active ? Color.markAccent.opacity(0.55) : Color.clear, lineWidth: 1))
                    .foregroundStyle(active ? Color.markAccent : .primary)
                }
                .buttonStyle(.plain)
            }
        }
    }
}
