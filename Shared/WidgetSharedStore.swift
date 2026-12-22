import Foundation

/// Lightweight note summary shared between the main Markable app and its WidgetKit extension.
struct WidgetNoteEntry: Codable, Identifiable, Equatable {
    var id: UUID
    var title: String
    var folder: String
    var pageCount: Int
    var isWhiteboard: Bool
    var modifiedAt: Date
}

enum WidgetSharedStore {
    static let appGroupID = "group.com.lou.inkpage"
    private static let fileName = "widget_recent_notes.json"
    private static let defaultsKey = "markable.widget.recentNotes"

    private static var containerFileURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent(fileName)
    }

    static func save(_ entries: [WidgetNoteEntry]) {
        guard let data = try? JSONEncoder().encode(Array(entries.prefix(12))) else { return }
        if let url = containerFileURL {
            try? data.write(to: url, options: .atomic)
        }
        UserDefaults(suiteName: appGroupID)?.set(data, forKey: defaultsKey)
    }

    static func load() -> [WidgetNoteEntry] {
        if let url = containerFileURL,
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([WidgetNoteEntry].self, from: data) {
            return decoded
        }
        if let data = UserDefaults(suiteName: appGroupID)?.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode([WidgetNoteEntry].self, from: data) {
            return decoded
        }
        return []
    }
}
