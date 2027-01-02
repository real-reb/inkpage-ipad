import Foundation
import SwiftUI

// MARK: - Custom Page Tag Color Store

/// Persists user-customized colors for page tags globally across all notes,
/// sidebars, and tag filters. Starts with ZERO built-in preset tags.
@MainActor
final class TagColorStore: ObservableObject {
    static let shared = TagColorStore()

    private static let storageKey = "markable.pageTagColors.v1"

    /// Curated default palette choices for quick one-tap tag coloring (users can also pick any custom color).
    static let paletteHexes: [String] = [
        "#E11D48", // Rose Red
        "#EA580C", // Warm Orange
        "#D97706", // Amber
        "#16A34A", // Emerald
        "#0D9488", // Teal
        "#2563EB", // Royal Blue
        "#4F46E5", // Indigo
        "#9333EA", // Purple
        "#DB2777", // Pink
        "#475569", // Slate
    ]

    @Published private(set) var hexByTag: [String: String] = [:]

    private init() {
        if let dict = UserDefaults.standard.dictionary(forKey: Self.storageKey) as? [String: String] {
            hexByTag = dict
        }
    }

    func hex(for tag: String) -> String {
        if let saved = hexByTag[tag], !saved.isEmpty {
            return saved
        }
        return AppTheme.shared.themeHex
    }

    func color(for tag: String) -> Color {
        if let saved = hexByTag[tag], !saved.isEmpty {
            return Color(hex: saved)
        }
        return Color.markAccent
    }

    func setHex(_ hex: String, for tag: String) {
        let cleaned = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        hexByTag[cleaned] = hex
        UserDefaults.standard.set(hexByTag, forKey: Self.storageKey)
    }

    func removeColor(for tag: String) {
        hexByTag.removeValue(forKey: tag)
        UserDefaults.standard.set(hexByTag, forKey: Self.storageKey)
    }
}

// MARK: - Internal / Cross-Note Hyperlink Navigation Coordinator

/// Represents a jump-back checkpoint recorded immediately before following a PDF or custom hyperlink.
struct LinkJumpRecord: Identifiable, Equatable {
    let id = UUID()
    let sourceNoteID: UUID
    let sourceTitle: String
    let sourcePage: Int
    let isCrossNote: Bool
}

/// Unified parser & encoder for custom Markable internal/cross-note hyperlinks (`markable-link://`).
enum MarkableHyperlinkCodec {
    static let scheme = "markable-link"

    static func encode(_ target: InkLinkTarget) -> String {
        switch target {
        case .page(let pageIndex):
            return "\(scheme)://page/\(pageIndex)"
        case .note(let noteID, let pageIndex, let title):
            var comps = URLComponents()
            comps.scheme = scheme
            comps.host = "note"
            comps.path = "/\(noteID.uuidString)/\(pageIndex)"
            if !title.isEmpty {
                comps.queryItems = [URLQueryItem(name: "title", value: title)]
            }
            return comps.string ?? "\(scheme)://note/\(noteID.uuidString)/\(pageIndex)"
        case .url(let raw):
            return raw
        }
    }

    static func decode(_ raw: String) -> InkLinkTarget? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasPrefix("\(scheme)://"),
           let comps = URLComponents(string: trimmed) {
            let parts = comps.path.split(separator: "/").map(String.init)
            if comps.host == "page", let first = parts.first, let idx = Int(first) {
                return .page(max(0, idx))
            }
            if comps.host == "note", parts.count >= 1, let uuid = UUID(uuidString: parts[0]) {
                let pageIdx = parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
                let title = comps.queryItems?.first(where: { $0.name == "title" })?.value ?? ""
                return .note(noteID: uuid, page: max(0, pageIdx), title: title)
            }
        }
        return .url(trimmed)
    }
}

/// Shared coordinator managing hyperlink jump-back banners and cross-note jump requests.
@MainActor
final class LinkNavigationCoordinator: ObservableObject {
    static let shared = LinkNavigationCoordinator()

    struct PendingCrossNoteJump: Equatable, Identifiable {
        let id = UUID()
        let noteID: UUID
        let pageIndex: Int
        let fallbackTitle: String
    }

    @Published private(set) var jumpStack: [LinkJumpRecord] = []
    @Published private(set) var activeBanner: LinkJumpRecord?
    @Published var pendingCrossNoteJump: PendingCrossNoteJump?

    private var dismissTask: Task<Void, Never>?

    private init() {}

    func recordJump(fromNoteID: UUID, title: String, page: Int, isCrossNote: Bool) {
        let record = LinkJumpRecord(
            sourceNoteID: fromNoteID,
            sourceTitle: title,
            sourcePage: page,
            isCrossNote: isCrossNote
        )
        jumpStack.append(record)
        if jumpStack.count > 24 {
            jumpStack.removeFirst(jumpStack.count - 24)
        }
        activeBanner = record
        scheduleAutoDismiss(for: record.id)
    }

    func popJumpBack() -> LinkJumpRecord? {
        dismissTask?.cancel()
        dismissTask = nil
        activeBanner = nil
        guard !jumpStack.isEmpty else { return nil }
        return jumpStack.removeLast()
    }

    func dismissBanner() {
        dismissTask?.cancel()
        dismissTask = nil
        activeBanner = nil
    }

    func clearAll() {
        dismissTask?.cancel()
        dismissTask = nil
        activeBanner = nil
        jumpStack.removeAll()
    }

    func requestCrossNoteJump(noteID: UUID, pageIndex: Int, title: String) {
        pendingCrossNoteJump = PendingCrossNoteJump(
            noteID: noteID,
            pageIndex: max(0, pageIndex),
            fallbackTitle: title
        )
    }

    private func scheduleAutoDismiss(for id: UUID) {
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 7_500_000_000)
            guard !Task.isCancelled else { return }
            if self?.activeBanner?.id == id {
                withAnimation(.easeOut(duration: 0.22)) {
                    self?.activeBanner = nil
                }
            }
        }
    }
}
