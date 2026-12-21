import SwiftUI

struct NoteDetails: View {
    let item: LibraryItem
    let store: DocumentStore
    let history: Bool
    var onRestoredInPlace: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var message = ""
    @State private var revisions: [DocumentStore.Revision] = []
    @State private var selectedRevision: DocumentStore.Revision?

    var body: some View {
        NavigationStack {
            List {
                if history {
                    Section {
                        ForEach(revisions) { revision in
                            Button {
                                selectedRevision = revision
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .foregroundStyle(Color.teal)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(revision.date.formatted(date: .abbreviated, time: .standard))
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(Color.primary)
                                        Text(relativeLabel(for: revision.date))
                                            .font(.caption)
                                            .foregroundStyle(Color.primary.opacity(0.68))
                                    }
                                    Spacer()
                                    Text("恢复")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color.teal)
                                }
                                .padding(.vertical, 3)
                            }
                            .buttonStyle(.plain)
                        }
                        if revisions.isEmpty {
                            Text("暂无历史版本")
                                .foregroundStyle(Color.primary)
                        }
                    } header: {
                        Text(item.title)
                            .foregroundStyle(Color.primary)
                    } footer: {
                        Text("每次打开笔记时自动记录一次，最多保留最近 30 天内的历史版本。点击任意版本可直接恢复到当前笔记（当前内容会自动备份），或另存为独立副本。")
                            .foregroundStyle(Color.primary.opacity(0.75))
                    }
                } else {
                    Section {
                        infoRow(title: "名称", value: item.title)
                        infoRow(title: "类型", value: item.isWhiteboard ? "无限白板" : (item.isNotebook ? "手写笔记本" : "PDF 文档"))
                        infoRow(title: "文件夹", value: item.folder == "未分类" ? "未归档" : item.folder)
                        if !item.isWhiteboard {
                            infoRow(title: "页数", value: "\(item.pageCount) 页")
                        }
                        infoRow(title: "历史版本数", value: "\(store.revisions(item).count) 个（保留 30 天）")
                        infoRow(title: "创建时间", value: item.createdAt.formatted(date: .abbreviated, time: .standard))
                        infoRow(title: "修改时间", value: item.modifiedAt.formatted(date: .abbreviated, time: .standard))
                    }
                }
            }
            .navigationTitle(history ? "版本历史" : "笔记信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                if history { revisions = store.revisions(item) }
            }
            .confirmationDialog(
                "恢复此历史版本",
                isPresented: Binding(
                    get: { selectedRevision != nil },
                    set: { if !$0 { selectedRevision = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let rev = selectedRevision {
                    Button("直接恢复到此版本（自动备份当前内容）") {
                        do {
                            try store.restoreRevisionInPlace(rev, for: item)
                            revisions = store.revisions(item)
                            onRestoredInPlace?()
                            message = "已成功恢复到 \(rev.date.formatted(date: .abbreviated, time: .standard)) 的版本。"
                        } catch {
                            message = "恢复失败：" + error.localizedDescription
                        }
                        selectedRevision = nil
                    }
                    Button("另存为独立副本（保留当前笔记不变）") {
                        do {
                            let title = try store.recoverRevision(rev)
                            message = "已恢复副本到笔记库：\(title)"
                        } catch {
                            message = "恢复失败：" + error.localizedDescription
                        }
                        selectedRevision = nil
                    }
                }
                Button("取消", role: .cancel) { selectedRevision = nil }
            } message: {
                if let rev = selectedRevision {
                    Text("版本时间：\(rev.date.formatted(date: .abbreviated, time: .standard))")
                }
            }
            .alert(
                message,
                isPresented: Binding(get: { !message.isEmpty }, set: { if !$0 { message = "" } })
            ) {
                Button("好") {}
            }
        }
    }

    /// Explicit primary foreground colors on both label and value so iOS List never dims text to unreadable gray.
    private func infoRow(title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .font(.body.weight(.medium))
                .foregroundStyle(Color.primary)
            Spacer(minLength: 16)
            Text(value)
                .font(.body)
                .foregroundStyle(Color.primary)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 2)
    }

    private func relativeLabel(for date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
