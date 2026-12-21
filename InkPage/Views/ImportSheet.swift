import PDFKit
import SwiftUI
import UIKit

// MARK: - Import Options & Request

enum ImportMarginPreset: String, CaseIterable, Identifiable {
    case none = "无"
    case narrow = "窄"
    case medium = "中"
    case wide = "宽"
    case rightSide = "右侧留白"

    var id: String { rawValue }

    /// Extra margin padding applied around (or to the right of) each imported PDF page in points.
    var insets: UIEdgeInsets {
        switch self {
        case .none: return .zero
        case .narrow: return UIEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)
        case .medium: return UIEdgeInsets(top: 48, left: 48, bottom: 48, right: 48)
        case .wide: return UIEdgeInsets(top: 72, left: 72, bottom: 72, right: 72)
        case .rightSide: return UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 220)
        }
    }
}

enum ImportInsertPosition: String, CaseIterable, Identifiable {
    case beginning = "最前面"
    case end = "最后面"
    var id: String { rawValue }
}

struct ImportRequest: Identifiable {
    let id = UUID()
    let urls: [URL]
    let currentNote: LibraryItem?
    let defaultFolder: String
}

enum ImportCompletionResult {
    case createdNew(LibraryItem)
    case appendedToNote(item: LibraryItem, insertedAtBeginning: Bool, insertedCount: Int)
}

// MARK: - Notability-Style Import Sheet

struct ImportSheetView: View {
    @ObservedObject var store: DocumentStore
    let request: ImportRequest
    var onCompleted: (ImportCompletionResult) -> Void

    @Environment(\.dismiss) private var dismiss

    private enum DestinationMode: Equatable {
        case currentNote
        case createNew
        case existingNote
    }

    @State private var mode: DestinationMode = .createNew
    @State private var selectedExistingNoteID: UUID?
    @State private var insertPosition: ImportInsertPosition = .end
    @State private var marginPreset: ImportMarginPreset = .none
    @State private var noteTitle: String = ""
    @State private var targetFolder: String = "未分类"
    @State private var selectedPages: Set<Int> = []
    @State private var totalPages: Int = 0
    @State private var previewImage: UIImage?
    @State private var isImporting = false
    @State private var showingExistingPicker = false
    @State private var showingFolderPicker = false
    @State private var showingPagePicker = false

    private var isSingleFile: Bool { request.urls.count == 1 }
    private var primaryURL: URL? { request.urls.first }
    private var canAppendToCurrent: Bool {
        isSingleFile && request.currentNote != nil && request.currentNote?.isWhiteboard != true
    }
    private var appendableNotes: [LibraryItem] {
        store.items
            .filter { !$0.isWhiteboard }
            .sorted { $0.modifiedAt > $1.modifiedAt }
    }
    private var canCommit: Bool {
        guard !request.urls.isEmpty, !isImporting else { return false }
        if isSingleFile && totalPages > 0 && selectedPages.isEmpty { return false }
        if mode == .existingNote && selectedExistingNoteID == nil { return false }
        return true
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    filePreviewCard

                    // Import destination section
                    VStack(alignment: .leading, spacing: 6) {
                        Text("导入选项")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)

                        VStack(spacing: 0) {
                            if canAppendToCurrent, let current = request.currentNote {
                                destinationRow(
                                    title: "添加到 \"\(current.title)\"",
                                    selected: mode == .currentNote
                                ) {
                                    mode = .currentNote
                                }
                                Divider().padding(.leading, 16)
                            }

                            destinationRow(
                                title: isSingleFile ? "创建新笔记" : "逐个创建新笔记（共 \(request.urls.count) 个）",
                                selected: mode == .createNew
                            ) {
                                mode = .createNew
                            }

                            if isSingleFile && !appendableNotes.isEmpty {
                                Divider().padding(.leading, 16)
                                destinationRow(
                                    title: "添加到现有笔记",
                                    selected: mode == .existingNote
                                ) {
                                    mode = .existingNote
                                    if selectedExistingNoteID == nil {
                                        selectedExistingNoteID = appendableNotes.first(where: { $0.id != request.currentNote?.id })?.id
                                            ?? appendableNotes.first?.id
                                    }
                                    showingExistingPicker = true
                                }

                                if mode == .existingNote {
                                    Divider().padding(.leading, 16)
                                    Button {
                                        showingExistingPicker = true
                                    } label: {
                                        HStack {
                                            Text("目标笔记")
                                                .foregroundStyle(.secondary)
                                            Spacer()
                                            Text(appendableNotes.first(where: { $0.id == selectedExistingNoteID })?.title ?? "请选择")
                                                .lineLimit(1)
                                                .foregroundStyle(.primary)
                                            Image(systemName: "chevron.right")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.tertiary)
                                        }
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 12)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .background(Color(uiColor: .secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                        if !isSingleFile {
                            Text("多文件导入将逐个创建独立笔记，不支持合并到现有笔记。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 14)
                        }
                    }

                    // Insert position (only when appending to current or existing note)
                    if mode == .currentNote || mode == .existingNote {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("插入位置")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 14)

                            HStack {
                                Text("插入到")
                                    .foregroundStyle(.primary)
                                Spacer()
                                Picker("插入位置", selection: $insertPosition) {
                                    ForEach(ImportInsertPosition.allCases) { pos in
                                        Text(pos.rawValue).tag(pos)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .frame(width: 190)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .background(Color(uiColor: .secondarySystemGroupedBackground),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                    }

                    // Margin preset (添加留白)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("添加留白")
                                .foregroundStyle(.primary)
                            Spacer()
                            Menu {
                                ForEach(ImportMarginPreset.allCases) { preset in
                                    Button {
                                        marginPreset = preset
                                    } label: {
                                        if preset == marginPreset {
                                            Label(preset.rawValue, systemImage: "checkmark")
                                        } else {
                                            Text(preset.rawValue)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(marginPreset.rawValue)
                                        .foregroundStyle(.secondary)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 4)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(Color(uiColor: .secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                        Text("套用默认模板为每页增设版式留白，原 PDF 文件保持不变。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                    }

                    // Title (single new note)
                    if mode == .createNew && isSingleFile {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("笔记标题")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 14)

                            HStack {
                                TextField("输入笔记名称", text: $noteTitle)
                                    .textInputAutocapitalization(.never)
                                if !noteTitle.isEmpty {
                                    Button {
                                        noteTitle = ""
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(.tertiary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .background(Color(uiColor: .secondarySystemGroupedBackground),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                            Text("点按标题即可重命名")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 14)
                        }
                    }

                    // Folder picker (creating new note(s))
                    if mode == .createNew {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("文件夹")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 14)

                            Button {
                                showingFolderPicker = true
                            } label: {
                                HStack(spacing: 10) {
                                    Circle()
                                        .fill(folderTint(targetFolder))
                                        .frame(width: 11, height: 11)
                                    Text(targetFolder == "未分类" ? "未归档" : targetFolder)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 13)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .background(Color(uiColor: .secondarySystemGroupedBackground),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                    }

                    // Bottom page range selector (single PDF)
                    if isSingleFile && totalPages > 0 {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("页面范围")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 14)

                            Button {
                                showingPagePicker = true
                            } label: {
                                HStack {
                                    Text("选择页面")
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text(selectedPages.count == totalPages
                                         ? "全部 (\(totalPages) 页)"
                                         : "已选 \(selectedPages.count) / \(totalPages) 页")
                                        .foregroundStyle(.secondary)
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 13)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .background(Color(uiColor: .secondarySystemGroupedBackground),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("导入到 Markable")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 34, height: 34)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: Circle())
                    }
                    .accessibilityLabel("取消导入")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        performImport()
                    } label: {
                        if isImporting {
                            ProgressView()
                                .tint(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Color.markButton, in: Capsule())
                        } else {
                            Text("导入")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 7)
                                .background(canCommit ? Color.markButton : Color.secondary.opacity(0.4), in: Capsule())
                        }
                    }
                    .disabled(!canCommit)
                }
            }
            .navigationDestination(isPresented: $showingFolderPicker) {
                ImportFolderPickerView(store: store, selectedFolder: $targetFolder)
            }
            .navigationDestination(isPresented: $showingExistingPicker) {
                ImportExistingNotePickerView(notes: appendableNotes, selectedNoteID: $selectedExistingNoteID)
            }
            .navigationDestination(isPresented: $showingPagePicker) {
                if let url = primaryURL {
                    ImportPageGridPicker(url: url, totalPages: totalPages, selectedPages: $selectedPages)
                }
            }
        }
        .onAppear(perform: loadInitialMetadata)
    }

    private var filePreviewCard: some View {
        HStack(spacing: 14) {
            ZStack {
                if let img = previewImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 48, height: 62)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.8))
                } else {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(uiColor: .tertiarySystemFill))
                        .frame(width: 48, height: 62)
                        .overlay {
                            Image(systemName: isSingleFile ? "doc.richtext" : "doc.on.doc")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                        }
                }
            }
            .overlay(alignment: .topTrailing) {
                if request.urls.count > 1 {
                    Text("\(request.urls.count)")
                        .font(.caption2.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.markButton, in: Capsule())
                        .offset(x: 6, y: -6)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                if isSingleFile, let url = primaryURL {
                    Text(url.lastPathComponent)
                        .font(.body.weight(.medium))
                        .lineLimit(2)
                    if totalPages > 0 {
                        Text("PDF 文档 · 共 \(totalPages) 页")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("已选择 \(request.urls.count) 个 PDF 文件")
                        .font(.body.weight(.medium))
                    Text(request.urls.prefix(3).map { $0.lastPathComponent }.joined(separator: "、"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func destinationRow(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 10)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.markAccent)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func folderTint(_ path: String) -> Color {
        if path == "未分类" || path.isEmpty { return .secondary }
        let palette: [Color] = [.teal, .blue, .purple, .orange, .pink, .green, .indigo, .brown]
        return palette[path.utf8.reduce(0) { ($0 * 31 + Int($1)) % palette.count }]
    }

    private func loadInitialMetadata() {
        targetFolder = request.defaultFolder.isEmpty ? "未分类" : request.defaultFolder
        mode = canAppendToCurrent ? .currentNote : .createNew
        guard let url = primaryURL else { return }
        noteTitle = url.deletingPathExtension().lastPathComponent
        DispatchQueue.global(qos: .userInitiated).async {
            guard let doc = PDFDocument(url: url) else { return }
            let count = doc.pageCount
            let thumb = doc.page(at: 0)?.thumbnail(of: CGSize(width: 144, height: 186), for: .cropBox)
            DispatchQueue.main.async {
                totalPages = count
                if selectedPages.isEmpty {
                    selectedPages = Set(0..<count)
                }
                previewImage = thumb
            }
        }
    }

    private func performImport() {
        guard canCommit else { return }
        isImporting = true
        let template = EditorDefaults.template(board: false)
        let urls = request.urls
        let selectedMode = mode
        let targetNote: LibraryItem? = {
            switch selectedMode {
            case .currentNote: return request.currentNote
            case .existingNote: return appendableNotes.first(where: { $0.id == selectedExistingNoteID })
            case .createNew: return nil
            }
        }()
        let pageList: [Int]? = (isSingleFile && totalPages > 0 && selectedPages.count < totalPages)
            ? selectedPages.sorted()
            : nil
        let cleanTitle = noteTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenFolder = targetFolder.isEmpty ? "未分类" : targetFolder
        let chosenMargin = marginPreset
        let chosenPosition = insertPosition

        DispatchQueue.global(qos: .userInitiated).async {
            if let target = targetNote, let url = urls.first {
                let insertedCount = store.appendPreparedPDF(
                    url: url,
                    to: target,
                    selectedPages: pageList,
                    margin: chosenMargin,
                    defaultTemplate: template,
                    position: chosenPosition
                )
                DispatchQueue.main.async {
                    isImporting = false
                    if insertedCount > 0 {
                        let refreshed = store.items.first(where: { $0.id == target.id }) ?? target
                        dismiss()
                        onCompleted(.appendedToNote(
                            item: refreshed,
                            insertedAtBeginning: chosenPosition == .beginning,
                            insertedCount: insertedCount
                        ))
                    } else {
                        dismiss()
                    }
                }
                return
            }

            var lastCreated: LibraryItem?
            for (idx, url) in urls.enumerated() {
                let title = (idx == 0 && urls.count == 1 && !cleanTitle.isEmpty)
                    ? cleanTitle
                    : url.deletingPathExtension().lastPathComponent
                if let item = store.importPreparedPDF(
                    url: url,
                    title: title,
                    folder: chosenFolder,
                    selectedPages: urls.count == 1 ? pageList : nil,
                    margin: chosenMargin,
                    defaultTemplate: template
                ) {
                    lastCreated = item
                }
            }
            DispatchQueue.main.async {
                isImporting = false
                dismiss()
                if let created = lastCreated {
                    onCompleted(.createdNew(created))
                }
            }
        }
    }
}

// MARK: - Sub-views for Import Sheet (Folder Picker, Existing Note Picker, Page Thumbnail Grid)

private struct ImportFolderPickerView: View {
    @ObservedObject var store: DocumentStore
    @Binding var selectedFolder: String
    @Environment(\.dismiss) private var dismiss

    private var allFolders: [String] {
        ["未分类"] + store.folders.filter { $0 != "未分类" && !$0.isEmpty }
    }

    var body: some View {
        List {
            ForEach(allFolders, id: \.self) { folder in
                Button {
                    selectedFolder = folder
                    dismiss()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: folder == "未分类" ? "tray" : "folder.fill")
                            .foregroundStyle(folder == "未分类" ? Color.secondary : Color.markAccent)
                        Text(folder == "未分类" ? "未归档" : folder)
                            .foregroundStyle(.primary)
                        Spacer()
                        if selectedFolder == folder {
                            Image(systemName: "checkmark")
                                .foregroundStyle(Color.markAccent)
                        }
                    }
                }
            }
        }
        .navigationTitle("选择文件夹")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ImportExistingNotePickerView: View {
    let notes: [LibraryItem]
    @Binding var selectedNoteID: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var filtered: [LibraryItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return notes }
        return notes.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        List {
            ForEach(filtered) { note in
                Button {
                    selectedNoteID = note.id
                    dismiss()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "doc.text")
                            .foregroundStyle(Color.markAccent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(note.title)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text("\(note.pageCount) 页 · \(note.folder == "未分类" ? "未归档" : note.folder)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if selectedNoteID == note.id {
                            Image(systemName: "checkmark")
                                .foregroundStyle(Color.markAccent)
                        }
                    }
                }
            }
        }
        .searchable(text: $query, prompt: "搜索现有笔记")
        .navigationTitle("添加到现有笔记")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Grid-based page thumbnail selector for choosing specific PDF pages during import.
private struct ImportPageGridPicker: View {
    let url: URL
    let totalPages: Int
    @Binding var selectedPages: Set<Int>
    @Environment(\.dismiss) private var dismiss

    @State private var rangeText = ""
    @State private var thumbCache: [Int: UIImage] = [:]

    private let columns = [GridItem(.adaptive(minimum: 112, maximum: 145), spacing: 14)]

    var body: some View {
        VStack(spacing: 0) {
            // Range input + quick select controls
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "number")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("输入页码范围，如 1-5, 8", text: $rangeText)
                        .font(.subheadline)
                        .keyboardType(.numbersAndPunctuation)
                        .submitLabel(.done)
                        .onSubmit { applyRangeText() }
                        .onChange(of: rangeText) { _ in applyRangeText() }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                Button(selectedPages.count == totalPages ? "全不选" : "全选") {
                    if selectedPages.count == totalPages {
                        selectedPages.removeAll()
                    } else {
                        selectedPages = Set(0..<totalPages)
                    }
                    syncRangeTextFromSelection()
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Color.markAccent)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            ScrollView {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(0..<totalPages, id: \.self) { index in
                        let isSelected = selectedPages.contains(index)
                        Button {
                            if isSelected {
                                selectedPages.remove(index)
                            } else {
                                selectedPages.insert(index)
                            }
                            syncRangeTextFromSelection()
                        } label: {
                            VStack(spacing: 6) {
                                ZStack(alignment: .topTrailing) {
                                    Group {
                                        if let img = thumbCache[index] {
                                            Image(uiImage: img)
                                                .resizable()
                                                .scaledToFit()
                                        } else {
                                            Color(uiColor: .secondarySystemGroupedBackground)
                                                .aspectRatio(0.707, contentMode: .fit)
                                                .overlay { ProgressView().scaleEffect(0.75) }
                                        }
                                    }
                                    .frame(maxWidth: .infinity)
                                    .background(Color.white)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(isSelected ? Color.markAccent : Color.secondary.opacity(0.28),
                                                          lineWidth: isSelected ? 2.5 : 1)
                                    )
                                    .shadow(color: .black.opacity(0.08), radius: 4, y: 2)

                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .font(.title3)
                                        .foregroundStyle(isSelected ? Color.markAccent : Color.secondary.opacity(0.6))
                                        .background(Color(uiColor: .systemBackground), in: Circle())
                                        .padding(6)
                                }
                                Text("\(index + 1)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(isSelected ? Color.markAccent : .secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .task(id: index) {
                            await loadThumb(index)
                        }
                    }
                }
                .padding(16)
            }
            .background(Color(uiColor: .systemGroupedBackground))
        }
        .navigationTitle("选择页面 (\(selectedPages.count)/\(totalPages))")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
                    .fontWeight(.semibold)
            }
        }
        .onAppear { syncRangeTextFromSelection() }
    }

    private func loadThumb(_ index: Int) async {
        guard thumbCache[index] == nil else { return }
        let targetURL = url
        let img: UIImage? = await Task.detached(priority: .userInitiated) {
            guard let doc = PDFDocument(url: targetURL),
                  let page = doc.page(at: index) else { return nil }
            return page.thumbnail(of: CGSize(width: 240, height: 340), for: .cropBox)
        }.value
        if let img {
            thumbCache[index] = img
        }
    }

    private func syncRangeTextFromSelection() {
        let sorted = selectedPages.sorted()
        guard !sorted.isEmpty else { rangeText = ""; return }
        var parts: [String] = []
        var start = sorted[0]
        var end = sorted[0]
        for p in sorted.dropFirst() {
            if p == end + 1 {
                end = p
            } else {
                parts.append(start == end ? "\(start + 1)" : "\(start + 1)-\(end + 1)")
                start = p; end = p
            }
        }
        parts.append(start == end ? "\(start + 1)" : "\(start + 1)-\(end + 1)")
        rangeText = parts.joined(separator: ", ")
    }

    private func applyRangeText() {
        let cleaned = rangeText.replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: "—", with: "-")
            .replacingOccurrences(of: "～", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        var parsed = Set<Int>()
        for token in cleaned.split(separator: ",") {
            let trimmed = token.trimmingCharacters(in: .whitespaces)
            if trimmed.contains("-") {
                let bounds = trimmed.split(separator: "-").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                if bounds.count == 2 {
                    let lo = max(1, min(bounds[0], bounds[1]))
                    let hi = min(totalPages, max(bounds[0], bounds[1]))
                    if lo <= hi {
                        for n in lo...hi { parsed.insert(n - 1) }
                    }
                }
            } else if let n = Int(trimmed), (1...totalPages).contains(n) {
                parsed.insert(n - 1)
            }
        }
        if !parsed.isEmpty {
            selectedPages = parsed
        }
    }
}

// MARK: - Stacked Folded Drag Preview (up to 3 fanned cards + true count badge)

struct StackedDragDeck<Item: Identifiable, CardContent: View>: View {
    let items: [Item]
    let totalCount: Int
    let cardSize: CGSize
    @ViewBuilder let card: (Item, Bool) -> CardContent

    var body: some View {
        let visible = Array(items.prefix(3))
        ZStack(alignment: .topTrailing) {
            ZStack {
                ForEach(Array(visible.enumerated().reversed()), id: \.offset) { idx, item in
                    let isFront = idx == 0
                    card(item, isFront)
                        .frame(width: cardSize.width, height: cardSize.height)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.primary.opacity(isFront ? 0.16 : 0.12), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(isFront ? 0.18 : 0.10),
                                radius: isFront ? 10 : 5,
                                x: 0,
                                y: isFront ? 5 : 3)
                        .rotationEffect(.degrees(Double(idx) * 2.1))
                        .offset(x: CGFloat(idx) * 5.5, y: CGFloat(idx) * 4.5)
                        .scaleEffect(1.0 - CGFloat(idx) * 0.02)
                }
            }
            .padding(.top, 10)
            .padding(.trailing, 14)
            .padding(.bottom, 12)
            .padding(.leading, 6)

            if totalCount > 1 {
                Text("\(totalCount)")
                    .font(.system(size: 16, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(minWidth: 32, minHeight: 32)
                    .padding(.horizontal, totalCount >= 10 ? 6 : 0)
                    .background(Color.blue, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white, lineWidth: 2))
                    .shadow(color: .black.opacity(0.22), radius: 5, y: 2)
                    .offset(x: -2, y: 0)
            }
        }
    }
}
