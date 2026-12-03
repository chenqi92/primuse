#if os(tvOS)
import SwiftUI
import PrimuseKit

/// tvOS 版本升级曲库迁移与多设备大快照替换进度提示:
/// - 首次升级迁移、恢复失败或尚无本地曲库时居中呈现进度卡片;
/// - 已有曲库且后台正在替换大快照时在右上角呈现非阻塞进度条浮层,避免用户误判无响应而强退。
struct TVCatalogProgressOverlay: View {
    @Environment(TVStore.self) private var store

    var body: some View {
        let upgradeState = store.library.upgradeMigrationState
        let replaceState = store.library.snapshotReplaceState

        if case .migrating(let imported, let total, let phase) = upgradeState, upgradeState.showsProgressUI {
            centeredCard(
                imported: imported,
                total: total,
                titleKey: phase == .rebuildingGroups ? "library_upgrade_rebuilding_groups" : "library_preparing",
                hintKey: "library_upgrade_keep_open_hint",
                identifier: "tv.library.upgradeMigrationProgress"
            )
        } else if case .failed(let detail) = upgradeState {
            failedCard(detail: detail)
        } else if case .replacing(let imported, let total, let phase) = replaceState, replaceState.showsProgressUI {
            let titleKey: String.LocalizationValue = phase == .rebuildingGroups
                ? "library_upgrade_rebuilding_groups"
                : "library_snapshot_updating_title"
            if store.hasRealLibrary {
                bannerCard(
                    imported: imported,
                    total: total,
                    titleKey: titleKey,
                    hintKey: "library_snapshot_keep_open_hint"
                )
            } else {
                centeredCard(
                    imported: imported,
                    total: total,
                    titleKey: titleKey,
                    hintKey: "library_snapshot_keep_open_hint",
                    identifier: "tv.library.snapshotReplaceProgress"
                )
            }
        }
    }

    private func centeredCard(
        imported: Int,
        total: Int,
        titleKey: String.LocalizationValue,
        hintKey: String.LocalizationValue,
        identifier: String
    ) -> some View {
        let safeTotal = max(1, total)
        let clamped = min(max(0, imported), safeTotal)
        return ZStack {
            TVColor.bg.opacity(0.92).ignoresSafeArea()
            VStack(spacing: 18) {
                Text(String(localized: titleKey))
                    .tvFont(.cardTitle)
                    .foregroundStyle(TVColor.text)
                ProgressView(value: Double(clamped), total: Double(safeTotal))
                    .progressViewStyle(.linear)
                    .tint(TVColor.brand)
                    .frame(width: 520)
                Text("(\(clamped.formatted()) / \(total.formatted()))")
                    .tvFont(.meta, design: .monospaced)
                    .foregroundStyle(TVColor.textMuted)
                Text(String(localized: hintKey))
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textMuted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 560)
            }
            .padding(.horizontal, 48)
            .padding(.vertical, 36)
            .background(TVColor.card, in: .rect(cornerRadius: 24))
            .accessibilityIdentifier(identifier)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .zIndex(2)
    }

    private func bannerCard(
        imported: Int,
        total: Int,
        titleKey: String.LocalizationValue,
        hintKey: String.LocalizationValue
    ) -> some View {
        let safeTotal = max(1, total)
        let clamped = min(max(0, imported), safeTotal)
        return VStack {
            HStack {
                Spacer()
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Text(String(localized: titleKey))
                            .tvFont(.caption, weight: .semibold)
                            .foregroundStyle(TVColor.text)
                        Spacer(minLength: 16)
                        Text("\(clamped.formatted()) / \(total.formatted())")
                            .tvFont(.meta, design: .monospaced)
                            .foregroundStyle(TVColor.textMuted)
                    }
                    ProgressView(value: Double(clamped), total: Double(safeTotal))
                        .progressViewStyle(.linear)
                        .tint(TVColor.brand)
                    Text(String(localized: hintKey))
                        .tvFont(.meta)
                        .foregroundStyle(TVColor.textMuted)
                }
                .padding(.horizontal, 26)
                .padding(.vertical, 20)
                .frame(width: 520)
                .background(TVColor.card.opacity(0.96), in: .rect(cornerRadius: 20))
                .accessibilityIdentifier("tv.library.snapshotReplaceBanner")
            }
            .padding(.top, 118)
            .padding(.trailing, 64)
            Spacer()
        }
        .allowsHitTesting(false)
        .zIndex(2)
    }

    private func failedCard(detail: String) -> some View {
        ZStack {
            TVColor.bg.opacity(0.94).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 42, weight: .semibold))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(String(localized: "library_upgrade_failed_title"))
                    .tvFont(.cardTitle)
                    .foregroundStyle(TVColor.text)
                Text(String(localized: "library_upgrade_failed_message"))
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textMuted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 640)
                if !detail.isEmpty {
                    Text(detail)
                        .tvFont(.meta)
                        .foregroundStyle(TVColor.textMuted.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .frame(maxWidth: 640)
                }
            }
            .padding(.horizontal, 48)
            .padding(.vertical, 36)
            .background(TVColor.card, in: .rect(cornerRadius: 24))
            .accessibilityIdentifier("tv.library.upgradeMigrationFailed")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .zIndex(2)
    }
}
#endif
