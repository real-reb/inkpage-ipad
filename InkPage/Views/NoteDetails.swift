import SwiftUI

struct NoteDetails: View {
    let item: LibraryItem
    let store: DocumentStore
    let history: Bool
    var onRestoredInPlace: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var message = ""
    @State private var revisions: [DocumentStore.Revision] = []
    @State private var selectedRevision: DocumentStore.Revision?
    @State private var renamingRevision: DocumentStore.Revision?
    @State private var renameDraft = ""
    @State private var containerWidth: CGFloat = 540

    private var isNarrowLayout: Bool {
        horizontalSizeClass == .compact || containerWidth < 500
    }

    var body: some View {
        NavigationStack {
            List {
                if history {
                    Section {
                        ForEach(revisions) { revision in
                            let formattedDate = revision.date.formatted(date: .abbreviated, time: .standard)
                            HStack(spacing: 10) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .foregroundStyle(Color.markAccent)
                                VStack(alignment: .leading, spacing: 2) {
                                    if let name = revision.customName, !name.isEmpty {
                                        Text(verbatim: name)
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(Color.primary)
                                            .lineLimit(1)
                                        Text("\(formattedDate) · \(relativeLabel(for: revision.date))")
                                            .font(.caption)
                                            .foregroundStyle(Color.primary.opacity(0.65))
                                            .lineLimit(1)
                                    } else {
                                        Text(formattedDate)
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(Color.primary)
                                            .lineLimit(1)
                                        Text(relativeLabel(for: revision.date))
                                            .font(.caption)
                                            .foregroundStyle(Color.primary.opacity(0.68))
                                    }
                                }
                                Spacer(minLength: 6)
                                Button {
                                    renamingRevision = revision
                                    renameDraft = revision.customName ?? ""
                                } label: {
                                    Image(systemName: "pencil")
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 30, height: 30)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("重命名")

                                Button {
                                    selectedRevision = revision
                                } label: {
                                    Text("恢复")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color.markAccent)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .popover(
                                    isPresented: Binding(
                                        get: { !isNarrowLayout && selectedRevision?.id == revision.id },
                                        set: { if !$0 && selectedRevision?.id == revision.id { selectedRevision = nil } }
                                    ),
                                    attachmentAnchor: .rect(.bounds),
                                    arrowEdge: .top
                                ) {
                                    restoreOptionsContent(for: revision)
                                        .frame(width: 286)
                                        .compactSheetAdaptationIfAvailable()
                                }
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                selectedRevision = revision
                            }
                            .contextMenu {
                                Button {
                                    renamingRevision = revision
                                    renameDraft = revision.customName ?? ""
                                } label: {
                                    Label("重命名", systemImage: "pencil")
                                }
                                Button {
                                    selectedRevision = revision
                                } label: {
                                    Label("恢复", systemImage: "clock.arrow.circlepath")
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button {
                                    renamingRevision = revision
                                    renameDraft = revision.customName ?? ""
                                } label: {
                                    Label("重命名", systemImage: "pencil")
                                }
                                .tint(Color.markAccent)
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
                        Text("自动保留最近 30 天内的历史版本。点击版本可恢复或另存，点铅笔图标可重命名。")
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
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear { containerWidth = geo.size.width }
                        .onChange(of: geo.size.width) { containerWidth = $0 }
                }
            )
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
            .overlay {
                if isNarrowLayout, let revision = selectedRevision {
                    ZStack {
                        Color.black.opacity(0.32)
                            .ignoresSafeArea()
                            .onTapGesture {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    selectedRevision = nil
                                }
                            }
                        restoreOptionsContent(for: revision, showCancel: true)
                            .frame(maxWidth: min(max(containerWidth - 32, 250), 340))
                            .systemLiquidGlassCard(cornerRadius: 24)
                            .shadow(color: .black.opacity(0.20), radius: 24, y: 10)
                            .padding(.horizontal, 16)
                            .transition(.scale(scale: 0.95).combined(with: .opacity))
                    }
                    .zIndex(50)
                }
            }
            .alert(
                "重命名历史版本",
                isPresented: Binding(
                    get: { renamingRevision != nil },
                    set: { if !$0 { renamingRevision = nil } }
                )
            ) {
                TextField("版本名称（留空使用时间）", text: $renameDraft)
                Button("保存") {
                    if let target = renamingRevision {
                        do {
                            try store.renameRevision(target, to: renameDraft)
                            revisions = store.revisions(item)
                        } catch {
                            message = L10nFormat("重命名失败：%@", error.localizedDescription)
                        }
                    }
                    renamingRevision = nil
                }
                Button("取消", role: .cancel) {
                    renamingRevision = nil
                }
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

    @ViewBuilder
    private func restoreOptionsContent(for revision: DocumentStore.Revision, showCancel: Bool = false) -> some View {
        let displayLabel = (revision.customName?.isEmpty == false)
            ? revision.customName!
            : revision.date.formatted(date: .abbreviated, time: .standard)
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("恢复版本")
                    .font(.headline)
                    .foregroundStyle(Color.primary)
                Text(verbatim: displayLabel)
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }

            Divider()

            Button {
                do {
                    try store.restoreRevisionInPlace(revision, for: item)
                    revisions = store.revisions(item)
                    onRestoredInPlace?()
                    message = L10nFormat("已成功恢复到 %@ 的版本。", displayLabel)
                } catch {
                    message = L10nFormat("恢复失败：%@", error.localizedDescription)
                }
                selectedRevision = nil
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("恢复到当前笔记")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.primary)
                    Text("自动备份当前版本")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 9)
                .padding(.horizontal, 12)
                .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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
                VStack(alignment: .leading, spacing: 2) {
                    Text("另存为新笔记")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.primary)
                    Text("保留当前笔记不变")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 9)
                .padding(.horizontal, 12)
                .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)

            HStack(spacing: 8) {
                Button {
                    let target = revision
                    selectedRevision = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        renamingRevision = target
                        renameDraft = target.customName ?? ""
                    }
                } label: {
                    Label("重命名", systemImage: "pencil")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.markAccent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(Color.markAccent.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)

                if showCancel {
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            selectedRevision = nil
                        }
                    } label: {
                        Text("取消")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color.primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(Color(uiColor: .secondarySystemFill), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 2)
        }
        .padding(16)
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

private extension View {
    @ViewBuilder
    func compactSheetAdaptationIfAvailable() -> some View {
        if #available(iOS 16.4, *) {
            self.presentationCompactAdaptation(.sheet)
        } else {
            self
        }
    }
}
