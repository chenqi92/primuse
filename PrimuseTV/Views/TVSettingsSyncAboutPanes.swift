#if os(tvOS)
import SwiftUI
import PrimuseKit

/// 设置 › 同步:iCloud 同步总开关(改了当场让引擎起停)、立即同步、启动时自动同步。
/// 手动同步的进度和结果放在页面那一层(`TVSettingsPageState`),同步到一半切到别的类再回来不丢。
struct TVSettingsSyncPane: View, TVSettingsRowBuilding {
    let pageState: TVSettingsPageState
    @Environment(TVStore.self) private var store
    @AppStorage("tvAutoSync") private var autoSync = true
    /// 与 iOS / macOS 同一个键、同一个默认值。CloudKit 在账号退出或切换时会把它
    /// 强制关掉,Apple TV 上必须有地方能再打开。
    @AppStorage(CloudSyncChannel.masterDefaultsKey) private var iCloudSyncEnabled = true

    var body: some View {
        TVSettingsSection {
            toggleRow(
                "icloud",
                PMString("ext.tv.settings.icloudSyncEnabled"),
                note: .app("icloud_sync_footer"),
                kind: .library,
                isOn: $iCloudSyncEnabled
            )
                .onChange(of: iCloudSyncEnabled) { _, value in
                    // 只改偏好不生效:引擎要跟着起停,与 iOS 的
                    // CloudSyncSettingsView 做同一件事。
                    pageState.syncMessage = nil   // 上一次的结果对新状态不再成立
                    Task { await store.setCloudSyncEnabled(value) }
                }
            settingDivider
            navRow(
                "icloud.fill",
                PMString("ext.tv.settings.icloudSync"),
                syncValue,
                trailing: "arrow.clockwise",
                note: .app("tv_settings_context_sync_now"),
                kind: .library,
                action: sync
            )
            settingDivider
            toggleRow(
                "arrow.triangle.2.circlepath",
                PMString("ext.tv.settings.autoSync"),
                note: .app("tv_settings_context_auto_sync"),
                kind: .library,
                isOn: $autoSync
            )
        }
    }

    private var syncValue: String {
        if pageState.isSyncing { return PMString("ext.tv.settings.syncing") }
        if let message = pageState.syncMessage { return message }
        // 总开关关着时别再写「点按拉取最新曲库」—— 点了也不会拉。
        return iCloudSyncEnabled
            ? PMString("ext.tv.settings.tapToPull")
            : PMString("ext.tv.settings.syncDisabled")
    }

    private func sync() {
        guard !pageState.isSyncing else { return }
        pageState.isSyncing = true
        pageState.syncMessage = nil
        Task {
            let outcome = await store.bootstrapWithOutcome()
            pageState.isSyncing = false
            pageState.syncMessage = syncStatusText(for: outcome)
        }
    }

    /// 同步结果的一句话解释。没登录、连不上、云端没快照、本机写不进去要分开讲,
    /// 「装上了但一首歌都用不了」也得说明白是手机本机文件不跨设备,而不是没同步。
    private func syncStatusText(for outcome: TVSyncOutcome) -> String {
        switch outcome {
        case .installed:
            return PMString("ext.tv.settings.synced", TVFmt.count(store.songs.count))
        case .installedWithoutTransferableSongs:
            return PMString("ext.tv.settings.syncedNoTransferable")
        case .accountUnavailable:
            return PMString("ext.tv.settings.syncNoAccount")
        case .cloudUnreachable:
            return PMString("ext.tv.settings.syncUnreachable")
        case .noSnapshot:
            return store.cloudSnapshotNeedsUpload ? PMString("ext.tv.settings.snapshotMissing") : PMString("ext.tv.settings.noSnapshot")
        case .localStorageUnavailable:
            return PMString("ext.tv.persistence.failed")
        case .syncDisabled:
            return PMString("ext.tv.settings.syncDisabled")
        }
    }
}

/// 设置 › 关于:去 App Store 评分、诊断报告、版本号(连点七下打开隐藏图标)。
struct TVSettingsAboutPane: View, TVSettingsRowBuilding {
    let pageState: TVSettingsPageState
    @Environment(\.openURL) private var openURL
    @State private var iconEasterEgg = AppIconEasterEggTrigger()

    var body: some View {
        TVSettingsSection {
            navRow("star.bubble", PMString("rate_on_app_store"), "App Store", trailing: "arrow.up.right",
                   note: .app("tv_settings_context_rate")) {
                openURL(PrimuseAppStore.reviewURL)
            }
            settingDivider
            navRow(
                "stethoscope",
                String(localized: "diagnostics_title"),
                pageState.diagnosticModeActive ? PMString("ext.tv.sources.status.enabled") : "",
                note: .app("tv_diagnostics_how_body"),
                kind: .diagnostics
            ) {
                pageState.showsDiagnostics = true
            }
            settingDivider
            navRow(
                "info.circle",
                PMString("ext.tv.settings.about"),
                "\(TVSettingsAppInfo.version) (\(TVSettingsAppInfo.build)) · tvOS \(TVSettingsAppInfo.osVersion)",
                trailing: "",
                kind: .about
            ) {
                if iconEasterEgg.recordTap() { pageState.showsHiddenAppIcons = true }
            }
            .accessibilityIdentifier("settings.about.version")
        }
        .onDisappear { iconEasterEgg = AppIconEasterEggTrigger() }
    }
}
#endif
