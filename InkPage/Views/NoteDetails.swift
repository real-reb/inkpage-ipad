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
                                Button {
                                    selectedRevision = revision
                                } label: {
                                    Text("恢复")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color.teal)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .popover(
                                    isPresented: Binding(
                                        get: { selectedRevision?.id == revision.id },
                                        set: { if !$0 && selectedRevision?.id == revision.id { selectedRevision = nil } }
                                    ),
                                    attachmentAnchor: .rect(.bounds),
                                    arrowEdge: .leading
                                ) {
                                    VStack(alignment: .leading, spacing: 10) {
                                        Text("恢复此历史版本")
                                            .font(.headline)
                                            .foregroundStyle(Color.primary)
                                        Text("版本时间：\(revision.date.formatted(date: .abbreviated, time: .standard))")
                                            .font(.subheadline)
                                            .foregroundStyle(Color.secondary)
                                        Divider()
                                        Button {
                                            do {
                                                try store.restoreRevisionInPlace(revision, for: item)
                                                revisions = store.revisions(item)
                                                onRestoredInPlace?()
                                                message = L10nFormat("已成功恢复到 %@ 的版本。", revision.date.formatted(date: .abbreviated, time: .standard))
                                            } catch {
                                                message = L10nFormat("恢复失败：%@", error.localizedDescription)
                                            }
                                            selectedRevision = nil
                                        } label: {
                                            Text("直接恢复到此版本（自动备份当前内容）")
                                                .font(.subheadline.weight(.medium))
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 9)
                                                .padding(.horizontal, 12)
                                                .background(Color(uiColor: .secondarySystemFill), in: Capsule())
                                                .foregroundStyle(Color.primary)
                                        }
                                        .buttonStyle(.plain)
                                        Button {
                                            do {
                                                let title = try store.recoverRevision(revision)
                                                message = L10nFormat("已恢复副本到笔记库：%@", title)
                                            } catch {
                                                message = L10nFormat("恢复失败：%@", error.localizedDescription)
                                            }
                                            selectedRevision = nil
                                        } label: {
                                            Text("另存为独立副本（保留当前笔记不变）")
                                                .font(.subheadline.weight(.medium))
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 9)
                                                .padding(.horizontal, 12)
                                                .background(Color(uiColor: .secondarySystemFill), in: Capsule())
                                                .foregroundStyle(Color.primary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(16)
                                    .frame(width: 310)
                                }
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                selectedRevision = revision
                            }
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
                        infoRow(title: "类型", value: L10n(item.isWhiteboard ? "无限白板" : (item.isNotebook ? "手写笔记本" : "PDF 文档")))
                        infoRow(title: "文件夹", value: item.folder == "未分类" ? L10n("未归档") : item.folder)
                        if !item.isWhiteboard {
                            infoRow(title: "页数", value: L10nFormat("%d 页", item.pageCount))
                        }
                        infoRow(title: "历史版本数", value: L10nFormat("%d 个（保留 30 天）", store.revisions(item).count))
                        infoRow(title: "创建时间", value: item.createdAt.formatted(date: .abbreviated, time: .standard))
                        infoRow(title: "修改时间", value: item.modifiedAt.formatted(date: .abbreviated, time: .standard))
                    }
                }
            }
            .navigationTitle(LocalizedStringKey(history ? "版本历史" : "笔记信息"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                if history { revisions = store.revisions(item) }
            }
            .alert(
                message,
                isPresented: Binding(get: { !message.isEmpty }, set: { if !$0 { message = "" } })
            ) {
                Button("好") {}
            }
        }
        .appLocaleScope()
    }

    /// Explicit primary foreground colors on both label and value so iOS List never dims text to unreadable gray.
    private func infoRow(title: LocalizedStringKey, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .font(.body.weight(.medium))
                .foregroundStyle(Color.primary)
            Spacer(minLength: 16)
            Text(verbatim: value)
                .font(.body)
                .foregroundStyle(Color.primary)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 2)
    }

    private func relativeLabel(for date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = AppLanguageManager.shared.resolvedLocale
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
