import StoreKit
import SwiftUI

// MARK: - Standalone "备份设置" Pane (iCloud Sync + Manual iCloud Drive Backup)

struct BackupSettingsPane: View {
    @EnvironmentObject private var library: DocumentStore
    @EnvironmentObject private var cloudSync: CloudSyncService
    @EnvironmentObject private var subscription: SubscriptionManager
    @State private var isExportingBackup = false
    @State private var backupExportPayload: ExportActivityPayload?
    @State private var backupError: String?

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

                if cloudSync.isEnabled {
                    Toggle("同步笔记录音文件", isOn: $cloudSync.syncAudio)
                        .tint(.teal)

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
                Text("iCloud 同步")
            } footer: {
                Text(cloudSync.statusFootnote.isEmpty
                     ? "开启后，笔记、文件夹、手写批注与 Plus 会员权益将自动通过 iCloud 在您的设备间保持同步。"
                     : cloudSync.statusFootnote)
            }
            .onAppear {
                cloudSync.refreshAvailability()
            }
            .sheet(item: $backupExportPayload) { payload in
                ActivityView(items: payload.urls, cleanup: payload.urls.first)
            }
            .alert("备份失败", isPresented: Binding(
                get: { backupError != nil },
                set: { if !$0 { backupError = nil } }
            )) {
                Button("好", role: .cancel) { backupError = nil }
            } message: {
                Text(backupError ?? "")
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

            // Manual Backup to iCloud Drive / Files
            Section {
                Button {
                    exportBackup()
                } label: {
                    HStack {
                        Label("备份全部笔记到「iCloud 云盘 / 文件」", systemImage: "externaldrive.badge.icloud")
                        Spacer()
                        if isExportingBackup {
                            ProgressView()
                        }
                    }
                }
                .disabled(isExportingBackup)
            } header: {
                Text("手动备份")
            } footer: {
                Text("可将所有笔记、PDF、矢量笔迹与文件夹打包为 ZIP 归档并保存到系统「文件」或「iCloud 云盘」任意位置。")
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
                    backupError = error.localizedDescription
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
