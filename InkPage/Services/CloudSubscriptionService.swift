import Foundation
import StoreKit
import SwiftUI
import UIKit

// MARK: - Markable Plus Subscription & iCloud Entitlement Manager

@MainActor
final class SubscriptionManager: ObservableObject {
    enum EntitlementSource: String {
        case defaultPlus = "默认 Plus 会员（iCloud 已同步）"
        case iCloudSynced = "iCloud 会员权益已同步"
        case appStoreSubscription = "App Store 订阅有效"
    }

    static let plusProductIDs: [String] = [
        "com.lou.inkpage.plus.yearly",
        "com.lou.inkpage.plus.monthly"
    ]

    private static let kvsEntitlementKey = "markable.plus.entitlement.v1"
    private static let kvsRenewalTimeKey = "markable.plus.renewalTime.v1"
    private static let kvsPlanNameKey = "markable.plus.planName.v1"
    private static let defaultsRenewalKey = "markable.plus.localRenewalTime"

    /// Defaults to active Markable Plus membership with iCloud entitlements unlocked.
    @Published var isPlusActive: Bool = true
    @Published var planDisplayName: String = "Markable Plus"
    @Published var renewalDate: Date?
    @Published var entitlementSource: EntitlementSource = .defaultPlus
    @Published var isSyncingStore: Bool = false
    @Published var isPresentingCodeRedemption: Bool = false
    @Published var alertTitle: String?
    @Published var alertMessage: String?
    @Published var availableProducts: [Product] = []

    private var updatesTask: Task<Void, Never>?
    private var kvsObserver: NSObjectProtocol?
    private var isRefreshingEntitlements = false
    private var lastAutoRefreshTime: TimeInterval = 0

    init() {
        bootstrapDefaultPlusEntitlement()
        startObservingICloudKVS()
        startListeningForStoreTransactions()
        Task {
            await refreshEntitlements(userInitiated: false)
        }
    }

    deinit {
        updatesTask?.cancel()
        if let kvsObserver {
            NotificationCenter.default.removeObserver(kvsObserver)
        }
    }

    var subtitleText: String {
        if let renewalDate {
            return L10nFormat("您的订阅将于 %@ 自动续订", Self.formatLocalizedDate(renewalDate))
        }
        return L10n("您的 Markable Plus 会员已激活（默认 Plus 权益 · 支持 iCloud 云同步）")
    }

    static func formatLocalizedDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = AppLanguageManager.shared.resolvedLocale
        f.dateStyle = .long
        f.timeStyle = .none
        return f.string(from: date)
    }

    private func bootstrapDefaultPlusEntitlement() {
        let kvs = NSUbiquitousKeyValueStore.default
        kvs.synchronize()

        // Always default to Plus membership enabled and mirror to iCloud Key-Value Store for cross-device continuity.
        isPlusActive = true
        if let storedPlan = kvs.string(forKey: Self.kvsPlanNameKey), !storedPlan.isEmpty {
            planDisplayName = storedPlan
        } else {
            planDisplayName = "Markable Plus"
            kvs.set(planDisplayName, forKey: Self.kvsPlanNameKey)
        }

        let kvsTime = kvs.double(forKey: Self.kvsRenewalTimeKey)
        let localTime = UserDefaults.standard.double(forKey: Self.defaultsRenewalKey)
        if kvsTime > Date().timeIntervalSince1970 {
            renewalDate = Date(timeIntervalSince1970: kvsTime)
            entitlementSource = .iCloudSynced
        } else if localTime > Date().timeIntervalSince1970 {
            renewalDate = Date(timeIntervalSince1970: localTime)
            entitlementSource = .defaultPlus
        } else {
            renewalDate = nil
            entitlementSource = kvs.bool(forKey: Self.kvsEntitlementKey) ? .iCloudSynced : .defaultPlus
        }

        kvs.set(true, forKey: Self.kvsEntitlementKey)
        kvs.synchronize()
    }

    private func startObservingICloudKVS() {
        kvsObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: NSUbiquitousKeyValueStore.default,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyICloudEntitlementUpdate()
            }
        }
    }

    private func applyICloudEntitlementUpdate() {
        let kvs = NSUbiquitousKeyValueStore.default
        if let plan = kvs.string(forKey: Self.kvsPlanNameKey), !plan.isEmpty {
            planDisplayName = plan
        }
        let kvsTime = kvs.double(forKey: Self.kvsRenewalTimeKey)
        if kvsTime > Date().timeIntervalSince1970 {
            renewalDate = Date(timeIntervalSince1970: kvsTime)
            entitlementSource = .iCloudSynced
        }
        // Keep Plus active by default.
        isPlusActive = true
    }

    private func startListeningForStoreTransactions() {
        updatesTask = Task.detached(priority: .utility) { [weak self] in
            for await result in Transaction.updates {
                if case .verified(let transaction) = result {
                    await transaction.finish()
                    await self?.refreshEntitlements(userInitiated: false)
                }
            }
        }
    }

    /// Refreshes StoreKit 2 entitlements and syncs Plus status into iCloud Key-Value Store.
    func refreshEntitlements(userInitiated: Bool) async {
        let now = Date().timeIntervalSince1970
        if isRefreshingEntitlements { return }
        if !userInitiated && (now - lastAutoRefreshTime) < 60 { return }
        isRefreshingEntitlements = true
        defer {
            isRefreshingEntitlements = false
            if !userInitiated { lastAutoRefreshTime = Date().timeIntervalSince1970 }
        }
        if userInitiated && !isSyncingStore { isSyncingStore = true }
        defer { if userInitiated && isSyncingStore { isSyncingStore = false } }

        // Fetch catalog products if available (gracefully ignored on unsigned/sideloaded builds).
        if let products = try? await Product.products(for: Self.plusProductIDs), !products.isEmpty {
            let sorted = products.sorted { $0.price < $1.price }
            if availableProducts.map(\.id) != sorted.map(\.id) {
                availableProducts = sorted
            }
        }

        var latestExpiration: Date?
        var foundStoreEntitlement = false

        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result else { continue }
            guard Self.plusProductIDs.contains(transaction.productID),
                  transaction.revocationDate == nil else { continue }
            foundStoreEntitlement = true
            if let exp = transaction.expirationDate {
                if latestExpiration == nil || exp > latestExpiration! {
                    latestExpiration = exp
                }
            }
        }

        let kvs = NSUbiquitousKeyValueStore.default
        if foundStoreEntitlement {
            if !isPlusActive { isPlusActive = true }
            if planDisplayName != "Markable Plus" { planDisplayName = "Markable Plus" }
            if renewalDate != latestExpiration { renewalDate = latestExpiration }
            if entitlementSource != .appStoreSubscription { entitlementSource = .appStoreSubscription }
            kvs.set(true, forKey: Self.kvsEntitlementKey)
            kvs.set(planDisplayName, forKey: Self.kvsPlanNameKey)
            if let exp = latestExpiration {
                kvs.set(exp.timeIntervalSince1970, forKey: Self.kvsRenewalTimeKey)
                UserDefaults.standard.set(exp.timeIntervalSince1970, forKey: Self.defaultsRenewalKey)
            }
            kvs.synchronize()
        } else {
            // Preserve default Plus membership & iCloud entitlement sync without firing redundant @Published updates.
            if !isPlusActive { isPlusActive = true }
            if planDisplayName != "Markable Plus" { planDisplayName = "Markable Plus" }
            kvs.set(true, forKey: Self.kvsEntitlementKey)
            kvs.set(planDisplayName, forKey: Self.kvsPlanNameKey)
            kvs.synchronize()
            if entitlementSource != .iCloudSynced && entitlementSource != .defaultPlus {
                entitlementSource = .defaultPlus
            }
        }
    }

    /// Opens iOS native StoreKit 2 subscription management sheet, falling back to Apple Account Subscriptions.
    func openNativeManageSubscriptions() async {
        if let scene = activeWindowScene() {
            do {
                try await AppStore.showManageSubscriptions(in: scene)
                await refreshEntitlements(userInitiated: false)
                return
            } catch {
                // On unsigned/sideloaded installs without an App Store receipt, open iOS system Subscriptions page.
            }
        }
        if let url = URL(string: "https://apps.apple.com/account/subscriptions") {
            await UIApplication.shared.open(url)
        }
    }

    /// Runs native StoreKit 2 `AppStore.sync()` and synchronizes iCloud Key-Value Store entitlements.
    func restorePurchases() async {
        isSyncingStore = true
        defer { isSyncingStore = false }
        var syncedAppStore = false
        do {
            try await AppStore.sync()
            syncedAppStore = true
        } catch {
            syncedAppStore = false
        }
        NSUbiquitousKeyValueStore.default.synchronize()
        await refreshEntitlements(userInitiated: false)
        alertTitle = L10n("恢复购买")
        if syncedAppStore {
            alertMessage = L10n("已完成 App Store 订阅同步，您的 Markable Plus 会员与 iCloud 权益处于激活状态。")
        } else {
            alertMessage = L10n("已同步本地与 iCloud 权益，您的 Markable Plus 默认会员已激活。")
        }
    }

    /// Triggers native iOS StoreKit offer/promo code redemption sheet.
    func presentCodeRedemption() {
        isPresentingCodeRedemption = true
    }

    /// Initiates a native StoreKit 2 purchase when StoreKit products are configured.
    func purchase(_ product: Product) async {
        isSyncingStore = true
        defer { isSyncingStore = false }
        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                if case .verified(let tx) = verification {
                    await tx.finish()
                    await refreshEntitlements(userInitiated: false)
                    alertTitle = L10n("订阅成功")
                    alertMessage = L10n("感谢订阅 Markable Plus，所有权益已同步至 iCloud。")
                }
            case .userCancelled:
                break
            case .pending:
                alertTitle = L10n("等待批准")
                alertMessage = L10n("订阅请求正在等待处理，完成后会自动激活。")
            @unknown default:
                break
            }
        } catch {
            alertTitle = L10n("无法完成购买")
            alertMessage = error.localizedDescription
        }
    }

    private func activeWindowScene() -> UIWindowScene? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    }
}

// MARK: - Bidirectional iCloud Drive Cloud Sync Service

final class CloudSyncService: ObservableObject {
    enum SyncState: Equatable {
        case disabled
        case idle
        case syncing
        case synced(Date)
        case unavailable(String)
        case failed(String)

        var label: String {
            switch self {
            case .disabled: return L10n("未开启")
            case .idle: return L10n("已就绪")
            case .syncing: return L10n("正在与 iCloud 同步…")
            case .synced(let date):
                let f = RelativeDateTimeFormatter()
                f.locale = AppLanguageManager.shared.resolvedLocale
                f.unitsStyle = .short
                return L10nFormat("已同步 · %@", f.localizedString(for: date, relativeTo: Date()))
            case .unavailable(let reason): return L10n(reason)
            case .failed(let msg): return L10nFormat("同步异常：%@", msg)
            }
        }
    }

    private static let enabledKey = "icloudSyncEnabled"
    private static let syncAudioKey = "icloudSyncAudio"
    private static let backupFormatKey = "icloudBackupFormat"
    private static let lastSyncKey = "icloudLastSyncTime"

    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            NSUbiquitousKeyValueStore.default.set(isEnabled, forKey: Self.enabledKey)
            NSUbiquitousKeyValueStore.default.synchronize()
            if isEnabled {
                startMonitoringCloud()
                syncNow()
            } else {
                stopMonitoringCloud()
                state = .disabled
            }
        }
    }

    @Published var syncAudio: Bool {
        didSet {
            UserDefaults.standard.set(syncAudio, forKey: Self.syncAudioKey)
            if isEnabled { syncNow() }
        }
    }

    @Published var backupFormat: MarkBackupFormat {
        didSet {
            UserDefaults.standard.set(backupFormat.rawValue, forKey: Self.backupFormatKey)
            NSUbiquitousKeyValueStore.default.set(backupFormat.rawValue, forKey: Self.backupFormatKey)
            NSUbiquitousKeyValueStore.default.synchronize()
            if isEnabled { syncNow() }
        }
    }

    @Published var state: SyncState = .disabled
    @Published var lastSyncDate: Date?
    @Published var iCloudAccountSignedIn: Bool = false
    @Published var containerAvailable: Bool = false
    @Published var syncedNoteCount: Int = 0
    @Published var statusFootnote: String = ""

    private weak var store: DocumentStore?
    private let syncQueue = DispatchQueue(label: "com.lou.inkpage.icloudsync", qos: .utility)
    private var metadataQuery: NSMetadataQuery?
    private var identityObserver: NSObjectProtocol?
    private var queryObservers: [NSObjectProtocol] = []
    private var debounceWork: DispatchWorkItem?
    private var isSyncInFlight = false
    private var needsAnotherSync = false

    init() {
        let savedEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        let savedAudio = UserDefaults.standard.object(forKey: Self.syncAudioKey) as? Bool ?? true
        let savedFormat = MarkBackupFormat(rawValue: UserDefaults.standard.string(forKey: Self.backupFormatKey) ?? "") ?? .mark
        self.isEnabled = savedEnabled
        self.syncAudio = savedAudio
        self.backupFormat = savedFormat
        let lastTs = UserDefaults.standard.double(forKey: Self.lastSyncKey)
        if lastTs > 0 {
            self.lastSyncDate = Date(timeIntervalSince1970: lastTs)
        }
        self.state = savedEnabled ? (self.lastSyncDate.map { .synced($0) } ?? .idle) : .disabled
        observeAccountIdentity()
    }

    deinit {
        stopMonitoringCloud()
        if let identityObserver {
            NotificationCenter.default.removeObserver(identityObserver)
        }
    }

    func attach(to store: DocumentStore) {
        self.store = store
        store.onLocalMutation = { [weak self] in
            self?.scheduleDebouncedSync()
        }
        refreshAvailability()
        if isEnabled {
            startMonitoringCloud()
            syncNow()
        }
    }

    func handleSceneDidBecomeActive() {
        refreshAvailability()
        if isEnabled {
            syncNow()
        }
    }

    func refreshAvailability() {
        syncQueue.async { [weak self] in
            let fm = FileManager.default
            let hasToken = fm.ubiquityIdentityToken != nil
            let container = fm.url(forUbiquityContainerIdentifier: nil)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let avail = (container != nil)
                let note: String
                if !hasToken {
                    note = "未检测到已登录的 iCloud 账户。请在 iPad「系统设置 → Apple ID → iCloud」中登录并开启 iCloud 云盘。"
                } else if container == nil {
                    note = "当前安装包签名未启用 iCloud 容器权限；使用支持 iCloud 的证书重签后即可自动同步，也可使用下方「导出备份到 iCloud 云盘」手动备份。"
                } else {
                    note = "已连接 iCloud 云盘容器（Markable Plus 专属权益），笔记、文件夹与批注将自动多端同步。"
                }
                if self.iCloudAccountSignedIn != hasToken { self.iCloudAccountSignedIn = hasToken }
                if self.containerAvailable != avail { self.containerAvailable = avail }
                if self.statusFootnote != note { self.statusFootnote = note }
            }
        }
    }

    func scheduleDebouncedSync() {
        guard isEnabled else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.debounceWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.syncNow()
            }
            self.debounceWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
        }
    }

    func syncNow() {
        guard isEnabled, let store else {
            DispatchQueue.main.async { [weak self] in
                if self?.isEnabled == false { self?.state = .disabled }
            }
            return
        }
        syncQueue.async { [weak self] in
            guard let self else { return }
            if self.isSyncInFlight {
                self.needsAnotherSync = true
                return
            }
            self.isSyncInFlight = true
            self.needsAnotherSync = false
            self.performSync(store: store)
        }
    }

    private func performSync(store: DocumentStore) {
        let fm = FileManager.default
        let hasToken = fm.ubiquityIdentityToken != nil
        guard hasToken else {
            finishSync(state: .unavailable("请先在系统设置中登录 iCloud"), account: false, container: false)
            return
        }
        guard let root = fm.url(forUbiquityContainerIdentifier: nil) else {
            finishSync(state: .unavailable("当前签名未开启 iCloud 容器"), account: true, container: false)
            return
        }

        DispatchQueue.main.async { [weak self] in
            self?.iCloudAccountSignedIn = true
            self?.containerAvailable = true
            self?.state = .syncing
        }

        let cloudLibrary = root
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("InkPageLibrary", isDirectory: true)
        let localLibrary = store.localLibraryRootURL
        let includeAudio = self.syncAudio

        do {
            try fm.createDirectory(at: cloudLibrary, withIntermediateDirectories: true)
            try fm.createDirectory(at: localLibrary, withIntermediateDirectories: true)
            // 作者信息随 iCloud 传输数据一同同步（明显水印）。
            try? AuthorInfo.authorFileContents.write(
                to: cloudLibrary.appendingPathComponent("AUTHOR.txt"),
                atomically: true, encoding: .utf8)
            try? AuthorInfo.authorFileContents.write(
                to: localLibrary.appendingPathComponent("AUTHOR.txt"),
                atomically: true, encoding: .utf8)
            let kvs = NSUbiquitousKeyValueStore.default
            kvs.set(AuthorInfo.author, forKey: "markableAuthor")
            kvs.set(AuthorInfo.repository, forKey: "markableRepository")
            kvs.set(AuthorInfo.copyright, forKey: "markableCopyright")
            kvs.set(AuthorInfo.fingerprint, forKey: "markableAuthorFingerprint")
            kvs.synchronize()

            let coordinator = NSFileCoordinator(filePresenter: nil)
            var coordErr: NSError?
            var syncError: Error?
            var pulledRemoteChanges = false
            var mergedCount = 0

            coordinator.coordinate(
                readingItemAt: cloudLibrary, options: .withoutChanges,
                writingItemAt: cloudLibrary, options: .forMerging,
                error: &coordErr
            ) { _, cloudURL in
                do {
                    // 1) Merge folders.json
                    let localFoldersURL = localLibrary.appendingPathComponent("folders.json")
                    let cloudFoldersURL = cloudURL.appendingPathComponent("folders.json")
                    self.downloadIfUbiquitous(cloudFoldersURL)

                    let localFolders = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: localFoldersURL))) ?? []
                    let cloudFolders = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: cloudFoldersURL))) ?? []
                    var mergedFolders = localFolders
                    for f in cloudFolders where !mergedFolders.contains(f) {
                        mergedFolders.append(f)
                        pulledRemoteChanges = true
                    }
                    if let data = try? JSONEncoder().encode(mergedFolders) {
                        try data.write(to: localFoldersURL, options: .atomic)
                        try data.write(to: cloudFoldersURL, options: .atomic)
                    }

                    // 2) Merge library.json by item UUID using latest modifiedAt / deletedAt timestamp
                    let localIndexURL = localLibrary.appendingPathComponent("library.json")
                    let cloudIndexURL = cloudURL.appendingPathComponent("library.json")
                    self.downloadIfUbiquitous(cloudIndexURL)

                    let localItems = (try? JSONDecoder().decode([LibraryItem].self, from: Data(contentsOf: localIndexURL))) ?? []
                    let cloudItems = (try? JSONDecoder().decode([LibraryItem].self, from: Data(contentsOf: cloudIndexURL))) ?? []

                    let localMap = Dictionary(uniqueKeysWithValues: localItems.map { ($0.id, $0) })
                    let cloudMap = Dictionary(uniqueKeysWithValues: cloudItems.map { ($0.id, $0) })
                    let allIDs = Set(localMap.keys).union(cloudMap.keys)

                    var mergedItems: [LibraryItem] = []
                    mergedItems.reserveCapacity(allIDs.count)

                    for id in allIDs {
                        let localItem = localMap[id]
                        let cloudItem = cloudMap[id]
                        let localDir = localLibrary.appendingPathComponent(id.uuidString, isDirectory: true)
                        let cloudDir = cloudURL.appendingPathComponent(id.uuidString, isDirectory: true)

                        switch (localItem, cloudItem) {
                        case let (l?, nil):
                            mergedItems.append(l)
                            try self.mirrorNoteDirectory(from: localDir, to: cloudDir, includeAudio: includeAudio)
                        case let (nil, c?):
                            self.downloadDirectoryContents(cloudDir)
                            if fm.fileExists(atPath: cloudDir.path) {
                                try self.mirrorNoteDirectory(from: cloudDir, to: localDir, includeAudio: includeAudio)
                                mergedItems.append(c)
                                pulledRemoteChanges = true
                            }
                        case let (l?, c?):
                            let lStamp = max(l.modifiedAt, l.deletedAt ?? .distantPast)
                            let cStamp = max(c.modifiedAt, c.deletedAt ?? .distantPast)
                            if cStamp > lStamp.addingTimeInterval(0.5) {
                                self.downloadDirectoryContents(cloudDir)
                                if fm.fileExists(atPath: cloudDir.path) {
                                    try self.mirrorNoteDirectory(from: cloudDir, to: localDir, includeAudio: includeAudio)
                                }
                                mergedItems.append(c)
                                pulledRemoteChanges = true
                            } else if lStamp > cStamp.addingTimeInterval(0.5) || !fm.fileExists(atPath: cloudDir.path) {
                                try self.mirrorNoteDirectory(from: localDir, to: cloudDir, includeAudio: includeAudio)
                                mergedItems.append(l)
                            } else {
                                mergedItems.append(l)
                            }
                        case (nil, nil):
                            break
                        }
                    }

                    mergedCount = mergedItems.filter { $0.deletedAt == nil }.count
                    if let data = try? JSONEncoder().encode(mergedItems) {
                        try data.write(to: localIndexURL, options: .atomic)
                        try data.write(to: cloudIndexURL, options: .atomic)
                    }
                } catch {
                    syncError = error
                }
            }

            if let error = coordErr ?? syncError {
                throw error
            }

            // Mirror portable `.mark` (or `.pdf`) + folder-grouped audio backups in iCloud Drive/Markable/Backups/
            let visibleBackupRoot = root
                .appendingPathComponent("Documents", isDirectory: true)
                .appendingPathComponent("Backups", isDirectory: true)
            self.mirrorVisibleCloudBackups(store: store, into: visibleBackupRoot, format: self.backupFormat, includeAudio: includeAudio)

            let now = Date()
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.lastSyncKey)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lastSyncDate = now
                self.syncedNoteCount = mergedCount
                if pulledRemoteChanges {
                    store.reloadLibraryFromDiskSilently()
                }
            }
            finishSync(state: .synced(now), account: true, container: true)
        } catch {
            finishSync(state: .failed(error.localizedDescription), account: hasToken, container: true)
        }
    }

    private func finishSync(state: SyncState, account: Bool, container: Bool) {
        let shouldRepeat = needsAnotherSync && isEnabled
        isSyncInFlight = false
        needsAnotherSync = false
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.iCloudAccountSignedIn = account
            self.containerAvailable = container
            self.state = self.isEnabled ? state : .disabled
        }
        if shouldRepeat {
            syncNow()
        }
    }

    private func downloadIfUbiquitous(_ url: URL) {
        let fm = FileManager.default
        if fm.isUbiquitousItem(at: url) {
            try? fm.startDownloadingUbiquitousItem(at: url)
        }
    }

    private func downloadDirectoryContents(_ dir: URL) {
        let fm = FileManager.default
        downloadIfUbiquitous(dir)
        guard let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for child in children {
            downloadIfUbiquitous(child)
        }
    }

    private func mirrorNoteDirectory(from source: URL, to destination: URL, includeAudio: Bool) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { return }
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let children = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey])
        for child in children {
            let name = child.lastPathComponent
            if name.hasPrefix(".save-") { continue }
            if !includeAudio && name == "audio" { continue }
            let target = destination.appendingPathComponent(name)
            let isDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                try mirrorNoteDirectory(from: child, to: target, includeAudio: includeAudio)
            } else {
                if fm.fileExists(atPath: target.path) {
                    let srcDate = (try? child.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let dstDate = (try? target.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    if srcDate <= dstDate { continue }
                    try? fm.removeItem(at: target)
                }
                try fm.copyItem(at: child, to: target)
            }
        }
    }

    private func observeAccountIdentity() {
        identityObserver = NotificationCenter.default.addObserver(
            forName: .NSUbiquityIdentityDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshAvailability()
            if self?.isEnabled == true {
                self?.syncNow()
            }
        }
    }

    private func startMonitoringCloud() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.metadataQuery == nil else { return }
            let query = NSMetadataQuery()
            query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
            query.predicate = NSPredicate(format: "%K LIKE '*'", NSMetadataItemFSNameKey)
            let center = NotificationCenter.default
            let o1 = center.addObserver(forName: .NSMetadataQueryDidFinishGathering, object: query, queue: .main) { [weak self] _ in
                self?.scheduleDebouncedSync()
            }
            let o2 = center.addObserver(forName: .NSMetadataQueryDidUpdate, object: query, queue: .main) { [weak self] _ in
                self?.scheduleDebouncedSync()
            }
            self.queryObservers = [o1, o2]
            self.metadataQuery = query
            query.start()
        }
    }

    private func stopMonitoringCloud() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.metadataQuery?.stop()
            self.metadataQuery = nil
            for obs in self.queryObservers {
                NotificationCenter.default.removeObserver(obs)
            }
            self.queryObservers.removeAll()
        }
    }

    private func mirrorVisibleCloudBackups(store: DocumentStore, into root: URL, format: MarkBackupFormat, includeAudio: Bool) {
        let fm = FileManager.default
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        let localIndexURL = store.localLibraryRootURL.appendingPathComponent("library.json")
        guard let data = try? Data(contentsOf: localIndexURL),
              let allItems = try? JSONDecoder().decode([LibraryItem].self, from: data) else { return }
        let activeItems = allItems.filter { $0.deletedAt == nil }
        for item in activeItems {
            let folderRel = item.folder
                .split(separator: "/")
                .map { MarkArchiveService.safeFilename(String($0), fallback: "未分类") }
                .joined(separator: "/")
            let folderURL = root.appendingPathComponent(folderRel.isEmpty ? "未分类" : folderRel, isDirectory: true)
            let baseName = MarkArchiveService.safeFilename(item.title)
            let ink = store.loadInk(for: item)
            let audioURLs = store.audioRecordingFiles(for: item)
            let withAudioFolder = format != .ntb && includeAudio && !audioURLs.isEmpty
            let targetDir = withAudioFolder ? folderURL.appendingPathComponent(baseName, isDirectory: true) : folderURL
            try? fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

            let ext: String = {
                switch format {
                case .mark: return "mark"
                case .ntb: return "ntb"
                case .pdf: return "pdf"
                }
            }()
            let docFile = targetDir.appendingPathComponent("\(baseName).\(ext)")
            let existingMod = (try? docFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if existingMod < item.modifiedAt {
                if format == .mark {
                    let pdfData = item.isWhiteboard ? nil : (try? Data(contentsOf: store.pdfURL(for: item)))
                    if let markData = try? MarkArchiveService.buildMarkData(item: item, ink: ink, pdfData: pdfData, hasAudio: !audioURLs.isEmpty) {
                        try? markData.write(to: docFile, options: .atomic)
                    }
                } else if format == .ntb {
                    let pdfData = item.isWhiteboard ? nil : (try? Data(contentsOf: store.pdfURL(for: item)))
                    if let ntbData = try? NTBArchiveService.buildNTBData(
                        item: item,
                        ink: ink,
                        store: store,
                        pdfData: pdfData,
                        audioURLs: includeAudio ? audioURLs : [],
                        includeNotes: true,
                        includeTape: true,
                        includeBackground: true
                    ) {
                        try? ntbData.write(to: docFile, options: .atomic)
                    }
                } else if let pdfURL = store.exportFlattenedPDF(item: item, ink: ink) {
                    if let pdfData = try? Data(contentsOf: pdfURL) {
                        try? pdfData.write(to: docFile, options: .atomic)
                    }
                    try? fm.removeItem(at: pdfURL)
                }
            }
            if withAudioFolder {
                let audioSubdir = targetDir.appendingPathComponent("录音", isDirectory: true)
                try? fm.createDirectory(at: audioSubdir, withIntermediateDirectories: true)
                for m4a in audioURLs {
                    let dst = audioSubdir.appendingPathComponent(m4a.lastPathComponent)
                    if !fm.fileExists(atPath: dst.path) {
                        try? fm.copyItem(at: m4a, to: dst)
                    }
                }
            }
        }
    }

    /// Creates a portable backup archive where every note & whiteboard is saved in the chosen format (`.mark` or `.pdf`),
    /// and notes with recordings group the note file + audio recordings together in one subfolder.
    func exportManualBackupArchive(from store: DocumentStore) async throws -> URL {
        let format = self.backupFormat
        let includeAudio = self.syncAudio
        let itemsSnapshot = store.items
        let foldersSnapshot = store.folders
        return try await Task.detached(priority: .userInitiated) {
            try MarkArchiveService.exportAllNotesAsBackup(
                store: store,
                format: format,
                includeAudio: includeAudio,
                itemsSnapshot: itemsSnapshot,
                foldersSnapshot: foldersSnapshot
            )
        }.value
    }
}
