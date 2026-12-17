import SwiftUI
import UniformTypeIdentifiers
import VisionKit

/// Notability-style library: subject sidebar on the left, note cards on the
/// right, glass "新建" menu in the top-right corner.
struct LibraryView: View {
    @EnvironmentObject private var store: DocumentStore
    @State private var showingImporter = false
    @State private var renameTarget: LibraryItem?
    @State private var renameText = ""
    @State private var deleteTarget: LibraryItem?
    @State private var searchText = ""
    @State private var selectedFolder: String? // nil = 全部笔记
    @State private var expandedFolders: Set<String> = []
    @State private var showingNewFolder = false
    @State private var newFolderName = ""
    @State private var deleteFolderTarget: String?
    @State private var showingScanner = false

    private let columns = [GridItem(.adaptive(minimum: 230, maximum: 300), spacing: 22)]
    private let folderColors: [Color] = [.teal, .blue, .purple, .orange,
                                         .pink, .green, .indigo, .brown]

    private var visibleItems: [LibraryItem] {
        store.items.filter { item in
            let inFolder = selectedFolder == nil
                || item.folder == selectedFolder
                || item.folder.hasPrefix((selectedFolder ?? "") + "/")
            let matchesSearch = searchText.isEmpty
                || item.title.localizedCaseInsensitiveContains(searchText)
            return inFolder && matchesSearch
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
        store.folders.filter { $0.hasPrefix(top + "/") }
    }

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
                sidebar
                    .frame(width: 340)
                Divider()
                mainContent
            }
            .background(Color(red: 0.96, green: 0.97, blue: 0.98))
            .navigationBarHidden(true)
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
            .sheet(isPresented: $showingScanner) {
                DocumentScannerView { images in
                    showingScanner = false
                    _ = store.importScannedImages(
                        images, folder: selectedFolder ?? "未分类")
                }
                .ignoresSafeArea()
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
            .alert("新建主题", isPresented: $showingNewFolder) {
                TextField("主题名称，如 电机学/电机学II", text: $newFolderName)
                Button("取消", role: .cancel) { newFolderName = "" }
                Button("创建") {
                    store.addFolder(newFolderName)
                    selectedFolder = newFolderName
                        .trimmingCharacters(in: .whitespaces)
                    newFolderName = ""
                }
            } message: {
                Text("用 / 可以建子主题，例如 电机学/电机学II")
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

    // MARK: Sidebar (subjects)

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "gearshape")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                Text("Markable")
                    .font(.headline)
                Spacer()
                Button { showingNewFolder = true } label: {
                    Image(systemName: "folder.badge.plus")
                        .font(.title3)
                }
                .accessibilityLabel("新建主题")
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索", text: $searchText)
                    .textFieldStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(Color.white.opacity(0.9),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    folderRow(title: "全部笔记", path: nil,
                              color: .gray, indent: 0,
                              count: store.items.count, expandable: false)
                    ForEach(Array(topLevelFolders.enumerated()), id: \.element) { index, top in
                        let subs = subfolders(of: top)
                        folderRow(title: top, path: top,
                                  color: folderColors[index % folderColors.count],
                                  indent: 0, count: store.count(in: top),
                                  expandable: !subs.isEmpty)
                        if expandedFolders.contains(top) {
                            ForEach(subs, id: \.self) { sub in
                                folderRow(
                                    title: sub.components(separatedBy: "/")
                                        .dropFirst().joined(separator: "/"),
                                    path: sub,
                                    color: folderColors[index % folderColors.count],
                                    indent: 26, count: store.count(in: sub),
                                    expandable: false)
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 24)
            }
            Spacer(minLength: 0)
        }
        .background {
            ZStack {
                Color(red: 0.88, green: 0.93, blue: 0.94)
                Circle()
                    .fill(Color.teal.opacity(0.20))
                    .frame(width: 340, height: 340)
                    .blur(radius: 70)
                    .offset(x: -120, y: 420)
                Circle()
                    .fill(Color.blue.opacity(0.16))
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
        let selected = selectedFolder == path
        return HStack(spacing: 10) {
            Image(systemName: "triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(color)
                .frame(width: 16)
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
                Image(systemName: expandedFolders.contains(path)
                      ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.leading, 12 + indent)
        .padding(.trailing, 12)
        .padding(.vertical, 10)
        .background {
            if selected {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(0.65))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.8), lineWidth: 1)
                    }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            selectedFolder = path
            if expandable, let path {
                if expandedFolders.contains(path) {
                    expandedFolders.remove(path)
                } else {
                    expandedFolders.insert(path)
                }
            }
        }
        .contextMenu {
            if let path {
                Button { showingNewFolder = true } label: {
                    Label("新建子主题", systemImage: "folder.badge.plus")
                }
                Button(role: .destructive) {
                    deleteFolderTarget = path
                } label: {
                    Label("删除主题", systemImage: "trash")
                }
            }
        }
    }

    // MARK: Main grid

    private var mainContent: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center) {
                Text(selectedFolder?.components(separatedBy: "/").last ?? "全部笔记")
                    .font(.system(size: 34, weight: .bold))
                Spacer()
                Image(systemName: "bell")
                    .frame(width: 42, height: 42)
                    .liquidGlass(cornerRadius: 999, interactive: true)
                Image(systemName: "ellipsis")
                    .frame(width: 42, height: 42)
                    .liquidGlass(cornerRadius: 999, interactive: true)
                newMenu
            }
            .padding(.horizontal, 28)
            .padding(.top, 22)
            .padding(.bottom, 14)

            if visibleItems.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 22) {
                        ForEach(visibleItems) { item in
                            NavigationLink {
                                EditorView(item: item, store: store)
                            } label: {
                                DocumentCard(item: item,
                                             thumbnail: store.thumbnail(for: item))
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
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
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.bottom, 32)
                }
            }
        }
    }

    private var newMenu: some View {
        Menu {
            Button {
                _ = store.createNotebook(template: .none,
                                         folder: selectedFolder ?? "未分类")
            } label: {
                Label("白板", systemImage: "rectangle.dashed")
            }
            Button { showingImporter = true } label: {
                Label("导入", systemImage: "square.and.arrow.down")
            }
            Button { showingImporter = true } label: {
                Label("批量导入", systemImage: "square.and.arrow.down.on.square")
            }
            Menu {
                ForEach(PageTemplate.allCases) { template in
                    Button {
                        _ = store.createNotebook(
                            template: template,
                            folder: selectedFolder ?? "未分类")
                    } label: {
                        Label("\(template.title)纸", systemImage: "note.text")
                    }
                }
            } label: {
                Label("模板", systemImage: "doc.richtext")
            }
            Button { showingScanner = true } label: {
                Label("文件扫描", systemImage: "doc.viewfinder")
            }
            Button { showingNewFolder = true } label: {
                Label("新建主题", systemImage: "folder.badge.plus")
            }
        } label: {
            Label("新建", systemImage: "plus")
                .font(.headline)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(Color(red: 0, green: 0.45, blue: 0.48),
                            in: Capsule())
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "pen.nib")
                .font(.system(size: 54))
                .foregroundStyle(Color.accentColor)
            Text("把 PDF 变成可以手写的纸")
                .font(.title2.weight(.semibold))
            Text("导入一份 PDF，或新建一本笔记。\n钢笔、铅笔、荧光笔、套索都在本地运行，没有广告和订阅。")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button { showingImporter = true } label: {
                    Label("导入 PDF", systemImage: "doc.badge.plus")
                }
                .buttonStyle(.borderedProminent)
                Button {
                    _ = store.createNotebook(
                        template: .lined,
                        folder: selectedFolder ?? "未分类")
                } label: {
                    Label("新建笔记", systemImage: "square.and.pencil")
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 6)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct DocumentCard: View {
    let item: LibraryItem
    let thumbnail: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Color.white
                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: item.isNotebook ? "note.text" : "doc.richtext")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                }
            }
            .aspectRatio(1.25, contentMode: .fit)
            .clipped()

            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.headline)
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                Text(item.modifiedAt.formatted(
                    .dateTime.year().month().day()))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white)
        }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.10), radius: 12, y: 4)
    }
}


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
