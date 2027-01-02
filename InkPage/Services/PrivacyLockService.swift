import Foundation
import LocalAuthentication
import SwiftUI

/// System-backed Face ID / Touch ID / Passcode privacy lock manager for private notes and folders.
/// Unlocked state is strictly in-memory for the active session and automatically re-locks when
/// the app enters the background.
@MainActor
final class PrivacyLockService: ObservableObject {
    static let shared = PrivacyLockService()

    private static let lockedFoldersKey = "markable.privacy.lockedFolders"
    private static let lockedNoteIDsKey = "markable.privacy.lockedNoteIDs"

    /// Folder paths explicitly locked by the user (applies recursively to descendant subfolders and notes).
    @Published private(set) var lockedFolders: Set<String> = []
    /// Note IDs explicitly locked by the user (mirrored with LibraryItem.isLocked for fast lookup).
    @Published private(set) var lockedNoteIDs: Set<UUID> = []

    /// Session-only unlocked tokens — cleared automatically on backgrounding or manual re-lock.
    @Published private(set) var unlockedNoteIDs: Set<UUID> = []
    @Published private(set) var unlockedFolders: Set<String> = []

    private init() {
        if let arr = UserDefaults.standard.stringArray(forKey: Self.lockedFoldersKey) {
            lockedFolders = Set(arr)
        }
        if let arr = UserDefaults.standard.stringArray(forKey: Self.lockedNoteIDsKey) {
            lockedNoteIDs = Set(arr.compactMap(UUID.init(uuidString:)))
        }
    }

    var biometryDisplayName: String {
        let ctx = LAContext()
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch ctx.biometryType {
        case .faceID: return L10n("面容 ID")
        case .touchID: return L10n("触控 ID")
        default:
            if #available(iOS 17.0, *), ctx.biometryType == .opticID {
                return L10n("视控 ID")
            }
            return L10n("设备密码")
        }
    }

    var biometrySystemImage: String {
        let ctx = LAContext()
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch ctx.biometryType {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        default:
            if #available(iOS 17.0, *), ctx.biometryType == .opticID {
                return "opticid"
            }
            return "lock.fill"
        }
    }

    var hasAnyUnlockedInSession: Bool {
        !unlockedNoteIDs.isEmpty || !unlockedFolders.isEmpty
    }

    /// Sync persisted per-note locks from DocumentStore index on startup / refresh.
    func syncFromLibraryItems(_ items: [LibraryItem]) {
        var changed = false
        for item in items where item.isLocked {
            if lockedNoteIDs.insert(item.id).inserted {
                changed = true
            }
        }
        if changed {
            persistLockedNotes()
        }
    }

    // MARK: - Folder Lock Queries

    /// Returns the locked folder path (either the folder itself or a locked ancestor), if any.
    func lockedAncestor(forFolder path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "未分类" else { return nil }
        if lockedFolders.contains(trimmed) { return trimmed }
        let parts = trimmed.split(separator: "/").map(String.init)
        var prefix = ""
        for part in parts {
            prefix = prefix.isEmpty ? part : "\(prefix)/\(part)"
            if lockedFolders.contains(prefix) { return prefix }
        }
        return nil
    }

    func isFolderProtected(_ path: String) -> Bool {
        lockedAncestor(forFolder: path) != nil
    }

    func isFolderCurrentlyLocked(_ path: String) -> Bool {
        guard let lockedRoot = lockedAncestor(forFolder: path) else { return false }
        return !unlockedFolders.contains(lockedRoot)
    }

    // MARK: - Note Lock Queries

    func isNoteProtected(_ item: LibraryItem) -> Bool {
        item.isLocked || lockedNoteIDs.contains(item.id) || isFolderProtected(item.folder)
    }

    func isNoteCurrentlyLocked(_ item: LibraryItem) -> Bool {
        if item.isLocked || lockedNoteIDs.contains(item.id) {
            if !unlockedNoteIDs.contains(item.id) {
                return true
            }
        }
        if let lockedRoot = lockedAncestor(forFolder: item.folder) {
            if !unlockedFolders.contains(lockedRoot) && !unlockedNoteIDs.contains(item.id) {
                return true
            }
        }
        return false
    }

    // MARK: - Mutations

    func setNoteLocked(_ locked: Bool, itemID: UUID) {
        if locked {
            lockedNoteIDs.insert(itemID)
            unlockedNoteIDs.remove(itemID)
        } else {
            lockedNoteIDs.remove(itemID)
            unlockedNoteIDs.remove(itemID)
        }
        persistLockedNotes()
    }

    func setFolderLocked(_ locked: Bool, path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "未分类" else { return }
        if locked {
            lockedFolders.insert(trimmed)
            unlockedFolders.remove(trimmed)
        } else {
            lockedFolders.remove(trimmed)
            unlockedFolders.remove(trimmed)
        }
        persistLockedFolders()
    }

    func handleFolderRenamed(from oldPath: String, to newPath: String) {
        var updatedLocked: Set<String> = []
        var updatedUnlocked: Set<String> = []
        for path in lockedFolders {
            if path == oldPath {
                updatedLocked.insert(newPath)
            } else if path.hasPrefix(oldPath + "/") {
                updatedLocked.insert(newPath + String(path.dropFirst(oldPath.count)))
            } else {
                updatedLocked.insert(path)
            }
        }
        for path in unlockedFolders {
            if path == oldPath {
                updatedUnlocked.insert(newPath)
            } else if path.hasPrefix(oldPath + "/") {
                updatedUnlocked.insert(newPath + String(path.dropFirst(oldPath.count)))
            } else {
                updatedUnlocked.insert(path)
            }
        }
        lockedFolders = updatedLocked
        unlockedFolders = updatedUnlocked
        persistLockedFolders()
    }

    func lockAllSessionItems() {
        guard hasAnyUnlockedInSession else { return }
        unlockedNoteIDs.removeAll()
        unlockedFolders.removeAll()
    }

    // MARK: - Biometric / Passcode Authentication

    func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        context.localizedCancelTitle = L10n("取消")
        var error: NSError?
        // Prefer deviceOwnerAuthentication (Face ID / Touch ID with automatic passcode fallback)
        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) {
            return await withCheckedContinuation { continuation in
                context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
                    continuation.resume(returning: success)
                }
            }
        }
        // Fallback when simulator/device has no passcode configured: allow gracefully
        return true
    }

    func unlockNote(_ item: LibraryItem) async -> Bool {
        guard isNoteCurrentlyLocked(item) else { return true }
        let reason = L10nFormat("验证以解锁笔记「%@」", item.title)
        let ok = await authenticate(reason: reason)
        if ok {
            unlockedNoteIDs.insert(item.id)
        }
        return ok
    }

    func unlockFolder(_ path: String) async -> Bool {
        guard let root = lockedAncestor(forFolder: path) else { return true }
        if unlockedFolders.contains(root) { return true }
        let name = root.split(separator: "/").last.map(String.init) ?? root
        let reason = L10nFormat("验证以解锁文件夹「%@」", name)
        let ok = await authenticate(reason: reason)
        if ok {
            unlockedFolders.insert(root)
        }
        return ok
    }

    private func persistLockedFolders() {
        UserDefaults.standard.set(Array(lockedFolders).sorted(), forKey: Self.lockedFoldersKey)
    }

    private func persistLockedNotes() {
        UserDefaults.standard.set(lockedNoteIDs.map(\.uuidString).sorted(), forKey: Self.lockedNoteIDsKey)
    }
}
