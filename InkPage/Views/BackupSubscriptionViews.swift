import StoreKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Standalone "备份设置" Pane (iCloud Sync + .mark / PDF Backup & Restore)

struct BackupSettingsPane: View {
    @EnvironmentObject private var library: DocumentStore
    @EnvironmentObject private var cloudSync: CloudSyncService
    @EnvironmentObject private var subscription: SubscriptionManager
    @State private var isExportingBackup = false
    @State private var showingRestoreImporter = false
    @State private var backupExportPayload: ExportActivityPayload?
    @State private var backupAlertTitle: String?
    @State private var backupAlertMessage: String?

    var body: some View {
        Group {
            // Top iCloud + Plus Entitlement Header Card
            Section {
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.blue.opacity(0.12))
                            .frame(width: 44, height: 44)
                        Image(systemName: cloudSync.isEnabled ? "icloud.and.arrow.up.fill" : "icloud")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.blue)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text("iCloud 云同步")
                                .font(.headline)
                            if subscription.isPlusActive {
                                Image("PlusBadge")
                                    .resizable()
                                    .scaledToFit()
                                    .frame(height: 16)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                                    .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 0.7))
                            }
                        }
                        Text(cloudSync.state.label)
                            .font(.caption)
                            .foregroundStyle(statusColor)
                    }
                    Spacer()
                    if cloudSync.state == .syncing {
                        ProgressView()
                    }
                }
                .padding(.vertical, 4)

                Toggle("开启 iCloud 云同步", isOn: $cloudSync.isEnabled)
                    .tint(.teal)

                Picker("备份格式", selection: $cloudSync.backupFormat) {
                    ForEach(MarkBackupFormat.allCases) { fmt in
                        Text(fmt.title).tag(fmt)
                    }
                }

                Toggle("备份包含录音（与笔记同文件夹保存）", isOn: $cloudSync.syncAudio)
                    .tint(.teal)

                if cloudSync.isEnabled {
                    Button {
                        cloudSync.syncNow()
                    } label: {
                        HStack {
                            Label("立即同步", systemImage: "arrow.triangle.2.circlepath")
                            Spacer()
                            if let date = cloudSync.lastSyncDate {
                                Text(date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(cloudSync.state == .syncing)
                }
            } header: {
                Text("iCloud 同步与备份格式")
            } footer: {
                Text(cloudSync.statusFootnote.isEmpty
                     ? "笔记与白板默认以原生 .mark 格式无损备份（也可切换为 PDF）；含录音的笔记会将 .mark/PDF 与录音文件打包在同一个文件夹中。"
                     : cloudSync.statusFootnote)
            }
            .onAppear {
                cloudSync.refreshAvailability()
            }
            .sheet(item: $backupExportPayload) { payload in
                ActivityView(items: payload.urls, cleanup: payload.urls.first)
            }
            .fileImporter(
                isPresented: $showingRestoreImporter,
                allowedContentTypes: [.markableDocument, .zip],
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls):
                    var totalNotes = 0
                    var totalAudios = 0
                    for url in urls {
                        let r = library.importMarkOrBackupArchive(from: url)
                        totalNotes += r.notes
                        totalAudios += r.audios
                    }
                    backupAlertTitle = "恢复导入完成"
                    if totalNotes > 0 {
                        let audioPart = totalAudios > 0 ? "（含 \(totalAudios) 份笔记录音）" : ""
                        backupAlertMessage = "已成功恢复导入 \(totalNotes) 份笔记/白板\(audioPart)。"
                    } else {
                        backupAlertMessage = "未在所选文件中发现可导入的 .mark 或备份数据。"
                    }
                case .failure(let error):
                    backupAlertTitle = "导入失败"
                    backupAlertMessage = error.localizedDescription
                }
            }
            .alert(backupAlertTitle ?? "提示", isPresented: Binding(
                get: { backupAlertMessage != nil },
                set: { if !$0 { backupAlertMessage = nil; backupAlertTitle = nil } }
            )) {
                Button("好", role: .cancel) {
                    backupAlertMessage = nil
                    backupAlertTitle = nil
                }
            } message: {
                Text(backupAlertMessage ?? "")
            }

            // Status Overview Section
            Section("同步状态") {
                LabeledContent("会员权益") {
                    Text(subscription.isPlusActive ? "Markable Plus（已解锁）" : "基础版")
                        .foregroundStyle(subscription.isPlusActive ? Color.teal : .secondary)
                }
                LabeledContent("iCloud 账户") {
                    Text(cloudSync.iCloudAccountSignedIn ? "已登录" : "未登录")
                        .foregroundStyle(cloudSync.iCloudAccountSignedIn ? .primary : .secondary)
                }
                LabeledContent("本地笔记数", value: "\(library.items.count) 份")
                if cloudSync.isEnabled && cloudSync.syncedNoteCount > 0 {
                    LabeledContent("云端同步数", value: "\(cloudSync.syncedNoteCount) 份")
                }
            }

            // Manual Backup & Restore (.mark / PDF)
            Section {
                Button {
                    exportBackup()
                } label: {
                    HStack {
                        Label("备份全部笔记（\(cloudSync.backupFormat.shortLabel) 格式）到 iCloud 云盘 / 文件",
                              systemImage: "externaldrive.badge.icloud")
                        Spacer()
                        if isExportingBackup {
                            ProgressView()
                        }
                    }
                }
                .disabled(isExportingBackup)

                Button {
                    showingRestoreImporter = true
                } label: {
                    Label("从 .mark 文件或备份压缩包导入恢复", systemImage: "arrow.down.doc")
                }
            } header: {
                Text("手动备份与恢复")
            } footer: {
                Text("按文件夹层级备份所有笔记与白板（可选 .mark 无损源文件或 PDF）；若笔记包含录音且已开启“备份包含录音”，将把 .mark/PDF 与录音文件一起放在同名文件夹内备份。")
            }
        }
    }

    private var statusColor: Color {
        switch cloudSync.state {
        case .synced: return .teal
        case .syncing: return .blue
        case .failed: return .red
        case .unavailable: return .orange
        case .idle, .disabled: return .secondary
        }
    }

    private func exportBackup() {
        isExportingBackup = true
        Task {
            do {
                let url = try await cloudSync.exportManualBackupArchive(from: library)
                await MainActor.run {
                    isExportingBackup = false
                    backupExportPayload = ExportActivityPayload(urls: [url], temporary: true)
                }
            } catch {
                await MainActor.run {
                    isExportingBackup = false
                    backupAlertTitle = "备份失败"
                    backupAlertMessage = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - "管理订阅" Pane (Matches User Reference UI + PlusBadge + Native StoreKit 2)

struct SubscriptionManagementPane: View {
    @EnvironmentObject private var subscription: SubscriptionManager

    var body: some View {
        Section {
            // Current Plan Header inside the unified card (matches Screenshot 2)
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(subscription.planDisplayName)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.primary)
                    Text(subscription.subtitleText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image("PlusBadge")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 78, height: 36)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color(uiColor: .systemBackground))
                            .shadow(color: .black.opacity(0.08), radius: 5, y: 2)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color.primary.opacity(0.07), lineWidth: 0.8)
                    )
            }
            .padding(.vertical, 8)

            // Row 1: Native iOS Manage Subscriptions
            Button {
                Task { await subscription.openNativeManageSubscriptions() }
            } label: {
                HStack {
                    Text("管理订阅")
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }

            // Row 2: Restore Purchases (StoreKit 2 sync + iCloud KVS)
            Button {
                Task { await subscription.restorePurchases() }
            } label: {
                HStack {
                    Text("恢复购买")
                        .foregroundStyle(.primary)
                    Spacer()
                    if subscription.isSyncingStore {
                        ProgressView()
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .disabled(subscription.isSyncingStore)

            // Row 3: Redeem Code (Native iOS StoreKit Offer Code Sheet)
            Button {
                subscription.presentCodeRedemption()
            } label: {
                HStack {
                    Text("兑换代码")
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }

            // Row 4: View Plans & Benefits
            NavigationLink {
                PlusPlanDetailView()
            } label: {
                Text("查看套餐")
            }
        } header: {
            Text("当前计划")
        } footer: {
            Text("当前状态：\(subscription.entitlementSource.rawValue)。已接入 iOS 原生 StoreKit 订阅管理与 iCloud 会员权益同步。")
        }
        .offerCodeRedemption(isPresented: $subscription.isPresentingCodeRedemption) { result in
            if case .failure(let error) = result {
                subscription.alertTitle = "兑换代码"
                subscription.alertMessage = error.localizedDescription
            } else {
                Task { await subscription.refreshEntitlements(userInitiated: false) }
            }
        }
        .alert(subscription.alertTitle ?? "提示", isPresented: Binding(
            get: { subscription.alertMessage != nil },
            set: { if !$0 { subscription.alertMessage = nil; subscription.alertTitle = nil } }
        )) {
            Button("好", role: .cancel) {
                subscription.alertMessage = nil
                subscription.alertTitle = nil
            }
        } message: {
            Text(subscription.alertMessage ?? "")
        }
    }
}

// MARK: - Plus Plan Details & Benefits View

struct PlusPlanDetailView: View {
    @EnvironmentObject private var subscription: SubscriptionManager

    private let benefits: [(icon: String, color: Color, title: String, desc: String)] = [
        ("icloud.fill", .blue, "iCloud 多端云同步", "自动通过 iCloud 同步笔记、文件夹、矢量批注与会员权益"),
        ("infinity", .teal, "无限笔记与无限白板", "不限页数与画布边界，支持自由缩放与快速搜索定位"),
        ("function", .purple, "手写转文字与 LaTeX 公式", "离线中英文手写与数学公式智能识别，一键插入排版"),
        ("clock.arrow.circlepath", .orange, "30 天历史版本恢复", "每次打开自动保留快照，随时一键恢复或另存副本"),
        ("scribble.variable", .indigo, "全套专业矢量笔刷引擎", "流锋钢笔、墨羽笔、真实铅笔与高级防抖参数自由调节"),
        ("waveform", .pink, "同步录音回放与音频导出", "笔记与录音时间轴精准联动，支持 MP3 压缩包导出")
    ]

    var body: some View {
        List {
            Section {
                VStack(spacing: 12) {
                    Image("PlusBadge")
                        .resizable()
                        .scaledToFit()
                        .frame(height: 58)
                    Text("Markable Plus")
                        .font(.title2.weight(.bold))
                    Text(subscription.isPlusActive ? "当前已激活 Plus 全部权益" : "升级解锁全部高级功能")
                        .font(.subheadline)
                        .foregroundStyle(.teal)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color.teal.opacity(0.12), in: Capsule())
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }

            Section("已解锁权益") {
                ForEach(benefits, id: \.title) { item in
                    HStack(spacing: 12) {
                        Image(systemName: item.icon)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(item.color)
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.subheadline.weight(.semibold))
                            Text(item.desc)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            if !subscription.availableProducts.isEmpty {
                Section("App Store 订阅方案") {
                    ForEach(subscription.availableProducts, id: \.id) { product in
                        Button {
                            Task { await subscription.purchase(product) }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(product.displayName)
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    Text(product.description)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(product.displayPrice)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(Color.teal, in: Capsule())
                            }
                        }
                    }
                }
            }

            Section {
                Button("前往 Apple ID 管理订阅") {
                    Task { await subscription.openNativeManageSubscriptions() }
                }
                Button("恢复购买") {
                    Task { await subscription.restorePurchases() }
                }
            }
        }
        .navigationTitle("Markable Plus 套餐")
        .navigationBarTitleDisplayMode(.inline)
    }
}
