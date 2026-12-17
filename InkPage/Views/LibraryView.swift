import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @EnvironmentObject private var store: DocumentStore
    @State private var showingImporter = false
    @State private var renameTarget: LibraryItem?
    @State private var renameText = ""
    @State private var deleteTarget: LibraryItem?
    @State private var searchText = ""

    private let columns = [GridItem(.adaptive(minimum: 170, maximum: 220), spacing: 20)]

    var body: some View {
        NavigationStack {
            ZStack {
                GlassBackdrop()
                Group {
                if store.items.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 24) {
                            ForEach(store.items.filter { searchText.isEmpty || $0.title.localizedCaseInsensitiveContains(searchText) }) { item in
                                NavigationLink {
                                    EditorView(item: item, store: store)
                                } label: {
                                    DocumentCard(item: item, thumbnail: store.thumbnail(for: item))
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button {
                                        renameTarget = item
                                        renameText = item.title
                                    } label: {
                                        Label("重命名", systemImage: "pencil")
                                    }
                                    Button(role: .destructive) {
                                        deleteTarget = item
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                            }
                        }
                        .padding(24)
                    }
                }
                }
            }
            .navigationTitle("墨页")
            .searchable(text: $searchText, prompt: "搜索笔记")
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        showingImporter = true
                    } label: {
                        Label("导入 PDF", systemImage: "doc.badge.plus")
                    }
                    Menu {
                        ForEach(PageTemplate.allCases) { template in
                            Button {
                                _ = store.createNotebook(template: template)
                            } label: {
                                Label("\(template.title)纸", systemImage: "note.text")
                            }
                        }
                    } label: {
                        Label("新建笔记", systemImage: "square.and.pencil")
                    }
                }
            }
            .fileImporter(isPresented: $showingImporter,
                          allowedContentTypes: [.pdf],
                          allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first {
                        _ = store.importPDF(from: url)
                    }
                case .failure(let error):
                    store.errorMessage = "导入失败：\(error.localizedDescription)"
                }
            }
            .alert("重命名", isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            )) {
                TextField("名称", text: $renameText)
                Button("取消", role: .cancel) { renameTarget = nil }
                Button("保存") {
                    if let renameTarget, !renameText.trimmingCharacters(in: .whitespaces).isEmpty {
                        store.rename(renameTarget, to: renameText)
                    }
                    renameTarget = nil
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
            .alert("出错了", isPresented: Binding(
                get: { store.errorMessage != nil },
                set: { if !$0 { store.errorMessage = nil } }
            )) {
                Button("好", role: .cancel) { store.errorMessage = nil }
            } message: {
                Text(store.errorMessage ?? "")
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "pen.nib")
                .font(.system(size: 54))
                .foregroundStyle(Color.accentColor)
            Text("把 PDF 变成可以手写的纸")
                .font(.title2.weight(.semibold))
            Text("导入一份 PDF，或新建一本笔记。\n钢笔、铅笔、荧光笔、橡皮擦都在本地运行，没有广告和订阅。")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button {
                    showingImporter = true
                } label: {
                    Label("导入 PDF", systemImage: "doc.badge.plus")
                }
                .buttonStyle(.borderedProminent)
                Button {
                    _ = store.createNotebook(template: .lined)
                } label: {
                    Label("新建笔记", systemImage: "square.and.pencil")
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 6)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct DocumentCard: View {
    let item: LibraryItem
    let thumbnail: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(0.92))
                    .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .padding(4)
                } else {
                    Image(systemName: item.isNotebook ? "note.text" : "doc.richtext")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                }
            }
            .aspectRatio(0.72, contentMode: .fit)

            Text(item.title)
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
                .foregroundStyle(.primary)
            Text("\(item.pageCount) 页 · \(item.modifiedAt.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
