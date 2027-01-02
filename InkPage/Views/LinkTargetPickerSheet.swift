import SwiftUI

/// Rich picker sheet for creating or editing a custom internal page link,
/// cross-note page link, or external web URL link.
struct LinkTargetPickerSheet: View {
    @Environment(\.dismiss) private var dismiss

    enum LinkMode: Int, CaseIterable, Identifiable {
        case currentPage = 0
        case otherNote = 1
        case webURL = 2
        var id: Int { rawValue }
    }

    let currentItemID: UUID
    let currentPageCount: Int
    let currentOutline: [OutlineItem]
    let allItems: [LibraryItem]
    let initialLabel: String
    let initialTarget: InkLinkTarget?
    let initialColorHex: String
    let allowRemove: Bool
    let onConfirm: (_ target: InkLinkTarget, _ label: String, _ colorHex: String) -> Void
    var onRemove: (() -> Void)? = nil

    @State private var mode: LinkMode = .currentPage
    @State private var selectedPage: Int = 0
    @State private var selectedNoteID: UUID? = nil
    @State private var selectedNotePage: Int = 0
    @State private var noteSearch: String = ""
    @State private var urlInput: String = ""
    @State private var labelInput: String = ""
    @State private var colorHex: String = "#0A5CFF"

    private var otherNotes: [LibraryItem] {
        let q = noteSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return allItems.filter { item in
            guard item.deletedAt == nil, item.id != currentItemID else { return false }
            if q.isEmpty { return true }
            return item.title.localizedCaseInsensitiveContains(q)
                || item.folder.localizedCaseInsensitiveContains(q)
        }
    }

    private var selectedNote: LibraryItem? {
        allItems.first { $0.id == selectedNoteID }
    }

    private var canConfirm: Bool {
        switch mode {
        case .currentPage:
            return currentPageCount > 0
        case .otherNote:
            return selectedNote != nil
        case .webURL:
            return !urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("链接类型", selection: $mode) {
                        Text("本笔记页面").tag(LinkMode.currentPage)
                        Text("其他笔记").tag(LinkMode.otherNote)
                        Text("外部网页").tag(LinkMode.webURL)
                    }
                    .pickerStyle(.segmented)
                }

                if mode == .currentPage {
                    Section("目标页码") {
                        Stepper(
                            value: $selectedPage,
                            in: 0...max(0, currentPageCount - 1)
                        ) {
                            HStack {
                                Text("跳转到第")
                                Text("\(selectedPage + 1)")
                                    .font(.headline.monospacedDigit())
                                    .foregroundStyle(Color.markAccent)
                                Text("页（共 \(max(1, currentPageCount)) 页）")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if !currentOutline.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("从目录快速选择")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        ForEach(currentOutline) { entry in
                                            let active = selectedPage == entry.page
                                            Button {
                                                selectedPage = min(max(0, entry.page), max(0, currentPageCount - 1))
                                                if labelInput.isEmpty {
                                                    labelInput = entry.title
                                                }
                                            } label: {
                                                Text("\(entry.title) (P\(entry.page + 1))")
                                                    .font(.caption.weight(.medium))
                                                    .padding(.horizontal, 10)
                                                    .padding(.vertical, 6)
                                                    .background(
                                                        Capsule().fill(active ? Color.markAccent.opacity(0.18) : Color.secondary.opacity(0.12))
                                                    )
                                                    .foregroundStyle(active ? Color.markAccent : .primary)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                } else if mode == .otherNote {
                    Section("选择目标笔记") {
                        HStack {
                            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                            TextField("搜索笔记标题或文件夹…", text: $noteSearch)
                                .textInputAutocapitalization(.never)
                        }
                        if otherNotes.isEmpty {
                            Text("暂无可选的其他笔记")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(otherNotes.prefix(12)) { note in
                                let picked = selectedNoteID == note.id
                                Button {
                                    selectedNoteID = note.id
                                    selectedNotePage = min(selectedNotePage, max(0, note.pageCount - 1))
                                    if labelInput.isEmpty {
                                        labelInput = note.title
                                    }
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: note.isWhiteboard ? "rectangle.dashed" : "doc.text")
                                            .foregroundStyle(picked ? Color.markAccent : .secondary)
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 4) {
                                                Text(note.title)
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                if PrivacyLockService.shared.isNoteProtected(note) {
                                                    Image(systemName: "lock.fill")
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                            Text(L10nFormat("共 %d 页 · %@", max(1, note.pageCount), note.folder))
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if picked {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundStyle(Color.markAccent)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if let targetNote = selectedNote, !targetNote.isWhiteboard {
                        Section("目标笔记页码") {
                            Stepper(
                                value: $selectedNotePage,
                                in: 0...max(0, targetNote.pageCount - 1)
                            ) {
                                HStack {
                                    Text("跳转到第")
                                    Text("\(selectedNotePage + 1)")
                                        .font(.headline.monospacedDigit())
                                        .foregroundStyle(Color.markAccent)
                                    Text("页（共 \(max(1, targetNote.pageCount)) 页）")
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } else {
                    Section("网页地址") {
                        TextField("https://example.com", text: $urlInput)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section("显示名称与颜色（可选）") {
                    TextField("链接标签文字（留空自动生成）", text: $labelInput)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(TagColorStore.paletteHexes, id: \.self) { hex in
                                let picked = colorHex.caseInsensitiveCompare(hex) == .orderedSame
                                Button {
                                    colorHex = hex
                                } label: {
                                    Circle()
                                        .fill(Color(hex: hex))
                                        .frame(width: 24, height: 24)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(.white, lineWidth: picked ? 2 : 0)
                                        )
                                        .overlay(
                                            Circle()
                                                .stroke(picked ? Color(hex: hex) : .clear, lineWidth: 2)
                                                .padding(-2)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                if allowRemove, let onRemove {
                    Section {
                        Button(role: .destructive) {
                            onRemove()
                            dismiss()
                        } label: {
                            HStack {
                                Spacer()
                                Label("移除链接", systemImage: "trash")
                                Spacer()
                            }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(Text("跳转链接"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确定") {
                        commitSelection()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canConfirm)
                }
            }
        }
        .tint(Color.markAccent)
        .onAppear {
            labelInput = initialLabel
            colorHex = initialColorHex
            if let initialTarget {
                switch initialTarget {
                case .page(let p):
                    mode = .currentPage
                    selectedPage = min(max(0, p), max(0, currentPageCount - 1))
                case .note(let id, let p, _):
                    mode = .otherNote
                    selectedNoteID = id
                    selectedNotePage = max(0, p)
                case .url(let u):
                    mode = .webURL
                    urlInput = u
                }
            }
        }
    }

    private func commitSelection() {
        let trimmedLabel = labelInput.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case .currentPage:
            let finalLabel = trimmedLabel.isEmpty ? L10nFormat("第 %d 页", selectedPage + 1) : trimmedLabel
            onConfirm(.page(selectedPage), finalLabel, colorHex)
        case .otherNote:
            guard let targetNote = selectedNote else { return }
            let finalLabel = trimmedLabel.isEmpty ? targetNote.title : trimmedLabel
            onConfirm(.note(noteID: targetNote.id, page: selectedNotePage, title: targetNote.title), finalLabel, colorHex)
        case .webURL:
            var u = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !u.contains("://") { u = "https://" + u }
            let finalLabel = trimmedLabel.isEmpty ? u : trimmedLabel
            onConfirm(.url(u), finalLabel, colorHex)
        }
        dismiss()
    }
}
