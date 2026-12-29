import SwiftUI
import WidgetKit

struct MarkableTimelineEntry: TimelineEntry {
    let date: Date
    let notes: [WidgetNoteEntry]
}

struct MarkableWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> MarkableTimelineEntry {
        AppLanguageManager.shared.refreshFromSharedStore()
        return MarkableTimelineEntry(
            date: Date(),
            notes: [
                WidgetNoteEntry(id: UUID(), title: L10n("电力系统分析笔记"), folder: L10n("专业课"), pageCount: 12, isWhiteboard: false, modifiedAt: Date()),
                WidgetNoteEntry(id: UUID(), title: L10n("期中公式推导白板"), folder: L10n("复习"), pageCount: 1, isWhiteboard: true, modifiedAt: Date().addingTimeInterval(-3600)),
                WidgetNoteEntry(id: UUID(), title: L10n("课堂录音速记"), folder: L10n("未归档"), pageCount: 5, isWhiteboard: false, modifiedAt: Date().addingTimeInterval(-7200))
            ]
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (MarkableTimelineEntry) -> Void) {
        AppLanguageManager.shared.refreshFromSharedStore()
        let items = WidgetSharedStore.load()
        completion(MarkableTimelineEntry(date: Date(), notes: items.isEmpty ? placeholder(in: context).notes : items))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<MarkableTimelineEntry>) -> Void) {
        AppLanguageManager.shared.refreshFromSharedStore()
        let items = WidgetSharedStore.load()
        let entry = MarkableTimelineEntry(date: Date(), notes: items)
        let nextUpdate = Calendar.current.date(byAdding: .minute, value: 30, to: Date()) ?? Date().addingTimeInterval(1800)
        completion(Timeline(entries: [entry], policy: .after(nextUpdate)))
    }
}

struct MarkableWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: MarkableTimelineEntry

    private let accent = Color(red: 0.02, green: 0.45, blue: 0.52)

    var body: some View {
        Group {
            switch family {
            case .systemSmall:
                smallView
            case .systemMedium:
                mediumView
            default:
                largeView
            }
        }
        .environment(\.locale, AppLanguageManager.shared.resolvedLocale)
        .modifier(WidgetBackgroundModifier())
    }

    // MARK: - Small Widget

    private var smallView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "pencil.and.outline")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(accent)
                Text("Markable")
                    .font(.subheadline.weight(.bold))
                Spacer()
            }

            if let latest = entry.notes.first {
                Link(destination: URL(string: "markable://note/\(latest.id.uuidString)")!) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(latest.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        if latest.isWhiteboard {
                            Text("无限白板")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("\(latest.pageCount) 页")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            } else {
                Spacer()
                Text("点击快速新建笔记")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                quickPill(title: "笔记", icon: "doc.badge.plus", url: "markable://new-note")
                quickPill(title: "白板", icon: "rectangle.dashed", url: "markable://new-whiteboard")
            }
        }
        .padding(14)
    }

    // MARK: - Medium Widget

    private var mediumView: some View {
        HStack(spacing: 14) {
            // Left: Quick Create Column
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "pencil.and.outline")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(accent)
                    Text("Markable")
                        .font(.subheadline.weight(.bold))
                }
                Spacer(minLength: 0)
                quickActionButton(title: "新建笔记", icon: "doc.badge.plus", url: "markable://new-note")
                quickActionButton(title: "无限白板", icon: "rectangle.dashed", url: "markable://new-whiteboard")
                quickActionButton(title: "快速录音", icon: "mic.fill", url: "markable://record")
            }
            .frame(width: 112)

            Divider()

            // Right: Recent Notes
            VStack(alignment: .leading, spacing: 6) {
                Text("最近笔记")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                if entry.notes.isEmpty {
                    Spacer()
                    Text("打开 Markable 创建你的第一篇笔记")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                } else {
                    ForEach(entry.notes.prefix(3)) { note in
                        noteRow(note)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(14)
    }

    // MARK: - Large Widget

    private var largeView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "pencil.and.outline")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(accent)
                    Text("Markable")
                        .font(.headline.weight(.bold))
                }
                Spacer()
                Text("快捷笔记")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                quickPill(title: "新建笔记", icon: "doc.badge.plus", url: "markable://new-note")
                quickPill(title: "无限白板", icon: "rectangle.dashed", url: "markable://new-whiteboard")
                quickPill(title: "录音笔记", icon: "mic.fill", url: "markable://record")
            }

            Divider()

            Text("最近修改")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if entry.notes.isEmpty {
                Spacer()
                Text("打开 Markable 创建或导入笔记后，这里会自动同步最近文档。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                Spacer()
            } else {
                VStack(spacing: 8) {
                    ForEach(entry.notes.prefix(5)) { note in
                        noteRow(note)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .padding(16)
    }

    private func noteRow(_ note: WidgetNoteEntry) -> some View {
        Link(destination: URL(string: "markable://note/\(note.id.uuidString)")!) {
            HStack(spacing: 8) {
                Image(systemName: note.isWhiteboard ? "rectangle.dashed" : "doc.text.fill")
                    .font(.caption)
                    .foregroundStyle(accent)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(note.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    let folderLabel = (note.folder.isEmpty || note.folder == "未分类") ? L10n("未归档") : note.folder
                    let typeLabel = note.isWhiteboard ? L10n("白板") : L10nFormat("%d 页", note.pageCount)
                    Text(verbatim: "\(folderLabel) · \(typeLabel)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Text(note.modifiedAt, style: .relative)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func quickPill(title: LocalizedStringKey, icon: String, url: String) -> some View {
        Link(destination: URL(string: url)!) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.caption2.weight(.semibold))
                Text(title).font(.caption2.weight(.semibold)).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(accent.opacity(0.14), in: Capsule())
            .foregroundStyle(accent)
        }
    }

    private func quickActionButton(title: LocalizedStringKey, icon: String, url: String) -> some View {
        Link(destination: URL(string: url)!) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.caption.weight(.semibold))
                Text(title).font(.caption.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .foregroundStyle(accent)
        }
    }
}

private struct WidgetBackgroundModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.containerBackground(for: .widget) {
                Color(uiColor: .systemBackground)
            }
        } else {
            content.background(Color(uiColor: .systemBackground))
        }
    }
}

@main
struct MarkableWidgetBundle: WidgetBundle {
    var body: some Widget {
        MarkableQuickWidget()
    }
}

struct MarkableQuickWidget: Widget {
    let kind: String = "MarkableQuickWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: MarkableWidgetProvider()) { entry in
            MarkableWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Markable 笔记")
        .description("快速新建笔记、无限白板或录音，一键直达最近修改的笔记。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}
