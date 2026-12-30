import os
import StoreKit
import SwiftUI
import UniformTypeIdentifiers

/// Adaptive Markable Plus badge that inverts luminance in Dark Mode while preserving hue vibrancy.
struct PlusBadgeView: View {
    @Environment(\.colorScheme) private var colorScheme
    var height: CGFloat = 18

    var body: some View {
        Image("PlusBadge")
            .resizable()
            .scaledToFit()
            .frame(height: height)
            .modifier(DarkModeInvertModifier(enabled: colorScheme == .dark))
    }
}

private struct DarkModeInvertModifier: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content
                .colorInvert()
                .hueRotation(.degrees(180))
        } else {
            content
        }
    }
}

// MARK: - Standalone "备份设置" Pane (iCloud Sync + .mark / PDF Backup & Restore)

struct BackupSettingsPane: View {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.lou.inkpage",
        category: "BackupSettings"
    )
    @EnvironmentObject private var library: DocumentStore
    @EnvironmentObject private var cloudSync: CloudSyncService
    @EnvironmentObject private var subscription: SubscriptionManager
    @ObservedObject private var appTheme = AppTheme.shared
    @Environment(\.colorScheme) private var colorScheme
    @Binding var backupExportPayload: ExportActivityPayload?
    @Binding var showingRestoreImporter: Bool
    @Binding var backupAlertTitle: String?
    @Binding var backupAlertMessage: String?
    @State private var isExportingBackup = false

    private var themeAccent: Color {
        AppTheme.accentColor(for: appTheme.themeHex, isDark: colorScheme == .dark)
    }

    var body: some View {
        let _ = appTheme.themeHex
        let accent = themeAccent
        Group {
            // Top iCloud + Plus Entitlement Header Card
            Section {
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(accent.opacity(0.13))
                            .frame(width: 44, height: 44)
                        Image(systemName: cloudSync.isEnabled ? "icloud.and.arrow.up.fill" : "icloud")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(accent)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text("iCloud 云同步")
                                .font(.headline)
                            if subscription.isPlusActive {
                                PlusBadgeView(height: 16)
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
                    .tint(accent)

                Picker("备份格式", selection: $cloudSync.backupFormat) {
                    ForEach(MarkBackupFormat.allCases) { fmt in
                        Text(LocalizedStringKey(fmt.title)).tag(fmt)
                    }
                }

                Toggle("备份包含录音（与笔记同文件夹保存）", isOn: $cloudSync.syncAudio)
                    .tint(accent)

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
                Text(LocalizedStringKey(cloudSync.statusFootnote.isEmpty
                     ? "笔记与白板默认以原生 .mark 格式无损备份（也可切换为 Notability .ntb 或 PDF）；含录音的笔记会将 .mark/PDF 与录音文件打包在同一个文件夹中，.ntb 则直接内嵌录音。"
                     : cloudSync.statusFootnote))
            }
            .onAppear {
                cloudSync.refreshAvailability()
            }

            // Status Overview Section
            Section("同步状态") {
                LabeledContent("会员权益") {
                    Text(LocalizedStringKey(subscription.isPlusActive ? "Markable Plus（已解锁）" : "基础版"))
                        .foregroundStyle(subscription.isPlusActive ? accent : .secondary)
                }
                LabeledContent("iCloud 账户") {
                    Text(LocalizedStringKey(cloudSync.iCloudAccountSignedIn ? "已登录" : "未登录"))
                        .foregroundStyle(cloudSync.iCloudAccountSignedIn ? .primary : .secondary)
                }
                LabeledContent("本地笔记数") {
                    Text("\(library.items.count) 份")
                        .foregroundStyle(.secondary)
                }
                if cloudSync.isEnabled && cloudSync.syncedNoteCount > 0 {
                    LabeledContent("云端同步数") {
                        Text("\(cloudSync.syncedNoteCount) 份")
                            .foregroundStyle(.secondary)
                    }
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
                    Label("从 .mark / .ntb 或备份压缩包导入恢复", systemImage: "arrow.down.doc")
                }
            } header: {
                Text("手动备份与恢复")
            } footer: {
                Text("按文件夹层级备份所有笔记与白板（可选 .mark 无损源文件、Notability .ntb 或 PDF）；开启“备份包含录音”时会自动保留同步录音。")
            }
        }
    }

    private var statusColor: Color {
        switch cloudSync.state {
        case .synced, .syncing: return themeAccent
        case .failed: return .red
        case .unavailable: return .orange
        case .idle, .disabled: return .secondary
        }
    }

    private func exportBackup() {
        guard !isExportingBackup, backupExportPayload == nil else {
            Self.logger.info("Skipping duplicate backup export request (isExporting=\(isExportingBackup), sheetActive=\(backupExportPayload != nil))")
            return
        }
        isExportingBackup = true
        Self.logger.info("Starting manual backup export (format=\(cloudSync.backupFormat.rawValue, privacy: .public), includeAudio=\(cloudSync.syncAudio))")
        Task {
            do {
                let url = try await cloudSync.exportManualBackupArchive(from: library)
                let size = try MarkArchiveService.verifyReadableNonEmptyZip(at: url)
                await MainActor.run {
                    isExportingBackup = false
                    Self.logger.info("Presenting backup share sheet for \(url.lastPathComponent, privacy: .public) (\(size)B)")
                    backupExportPayload = ExportActivityPayload(urls: [url], temporary: true)
                }
            } catch {
                await MainActor.run {
                    isExportingBackup = false
                    Self.logger.error("Manual backup export failed: \(error.localizedDescription, privacy: .public)")
                    backupAlertTitle = L10n("备份失败")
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
                PlusBadgeView(height: 36)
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
            Text("当前状态：\(L10n(subscription.entitlementSource.rawValue))。已接入 iOS 原生 StoreKit 订阅管理与 iCloud 会员权益同步。")
        }
        .offerCodeRedemption(isPresented: $subscription.isPresentingCodeRedemption) { result in
            if case .failure(let error) = result {
                subscription.alertTitle = L10n("兑换代码")
                subscription.alertMessage = error.localizedDescription
            } else {
                Task { await subscription.refreshEntitlements(userInitiated: false) }
            }
        }
        .alert(subscription.alertTitle ?? L10n("提示"), isPresented: Binding(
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
    @ObservedObject private var appTheme = AppTheme.shared
    @Environment(\.colorScheme) private var colorScheme

    private var themeAccent: Color {
        AppTheme.accentColor(for: appTheme.themeHex, isDark: colorScheme == .dark)
    }

    private let benefits: [(icon: String, color: Color, title: String, desc: String)] = [
        ("icloud.fill", .blue, "iCloud 多端云同步", "自动通过 iCloud 同步笔记、文件夹、矢量批注与会员权益"),
        ("infinity", .teal, "无限笔记与无限白板", "不限页数与画布边界，支持自由缩放与快速搜索定位"),
        ("function", .purple, "手写转文字与 LaTeX 公式", "离线中英文手写与数学公式智能识别，一键插入排版"),
        ("clock.arrow.circlepath", .orange, "30 天历史版本恢复", "每次打开自动保留快照，随时一键恢复或另存副本"),
        ("scribble.variable", .indigo, "全套专业矢量笔刷引擎", "流锋钢笔、墨羽笔、真实铅笔与高级防抖参数自由调节"),
        ("waveform", .pink, "同步录音回放与音频导出", "笔记与录音时间轴精准联动，支持 MP3 压缩包导出")
    ]

    var body: some View {
        let _ = appTheme.themeHex
        let accent = themeAccent
        List {
            Section {
                VStack(spacing: 12) {
                    PlusBadgeView(height: 58)
                    Text("Markable Plus")
                        .font(.title2.weight(.bold))
                    Text(LocalizedStringKey(subscription.isPlusActive ? "当前已激活 Plus 全部权益" : "升级解锁全部高级功能"))
                        .font(.subheadline)
                        .foregroundStyle(accent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(accent.opacity(0.12), in: Capsule())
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
                            Text(LocalizedStringKey(item.title))
                                .font(.subheadline.weight(.semibold))
                            Text(LocalizedStringKey(item.desc))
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
                                    .foregroundStyle(AppTheme.contrastingTextColor(for: appTheme.themeHex))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(Color(hex: appTheme.themeHex), in: Capsule())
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
