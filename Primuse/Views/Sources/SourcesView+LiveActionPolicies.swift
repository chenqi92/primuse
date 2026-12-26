import Foundation
import PrimuseKit
import SwiftUI

enum SourceLiveActionPolicy {
    /// 异步确认（如明文 HTTP 信任弹窗）返回后，按源 ID 从当前仓库重新核对目标仍存在、未软删、未在撤销窗口内隐藏且处于启用状态。
    @MainActor
    static func actionableSource(
        id: String,
        in store: SourcesStore,
        optimisticallyHiddenIDs: Set<String> = []
    ) -> MusicSource? {
        guard !optimisticallyHiddenIDs.contains(id),
              let source = store.source(id: id),
              !source.isDeleted,
              source.isEnabled else {
            return nil
        }
        return source
    }
}

/// 音乐源卡片名字旁的两个小标记:这台设备上禁用了它、这台设备关了它的 iCloud 同步。
/// 两件事都只关于这台设备,标出来免得以为是在所有设备上停用或删除。
struct SourceDeviceStateMarks: View {
    let source: MusicSource

    var body: some View {
        if !source.isEnabled {
            Text("source_disabled_on_this_device")
                .font(.caption2).fontWeight(.medium)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Color.red.opacity(0.12))
                .foregroundStyle(.red)
                .clipShape(Capsule())
                .fixedSize()
        }
        if MusicSourceCloudSyncPolicy.isEligible(source),
           !AppServices.shared.sourcesStore.syncsViaICloud(source.id) {
            Image(systemName: "icloud.slash")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text("source_not_syncing_via_icloud"))
                .help(Text("source_not_syncing_via_icloud"))
        }
    }
}

/// 卡片头:图标、名字、精简地址与线路、右侧单源离线开关与进入箭头。
struct SourceCardHeader: View {
    let source: MusicSource
    let openHint: LocalizedStringKey
    let showsAccount: Bool
    let onOpen: () -> Void

    @Environment(SourceManager.self) private var sourceManager

    var body: some View {
        let supportsOffline = OfflineModeState.supportsOfflineMode(for: source.type)
        let isOffline = supportsOffline && sourceManager.isSourceManuallyOffline(source)
        let isGlobalOffline = sourceManager.isGlobalOfflineMode
        return HStack(alignment: .center, spacing: 12) {
            SourceTypeIcon(type: source.type, size: 44, glyph: .title3.weight(.medium), cornerRadius: 12,
                           state: !source.isEnabled ? .disabled : (isOffline ? .offline : .normal))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Button(action: onOpen) {
                    HStack(spacing: 6) {
                        Text(source.name)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        SourceDeviceStateMarks(source: source)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text(openHint))
                SourceCardConnectionLine(source: source, showsAccount: showsAccount)
                if source.type.isAwaitingPublicAPI {
                    Label(source.type.subtitle, systemImage: "clock.badge.exclamationmark")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 6)
            if supportsOffline {
                Button {
                    if !isGlobalOffline {
                        sourceManager.setSourceManuallyOffline(!isOffline, sourceID: source.id)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "wifi.slash")
                            .font(.system(size: 11, weight: .semibold))
                        if isOffline {
                            Text("offline_mode_short")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, isOffline ? 8 : 7)
                    .padding(.vertical, 5)
                    .foregroundStyle(isOffline ? .orange : .secondary)
                    .background(
                        isOffline ? Color.orange.opacity(0.16) : Color.primary.opacity(0.06),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .disabled(isGlobalOffline)
                .opacity(isGlobalOffline ? 0.85 : 1)
                .accessibilityLabel(Text(LocalizedStringKey(isOffline ? "offline_mode_disable_source" : "offline_mode_enable_source")))
                .accessibilityIdentifier("sources.card.offline.\(source.id)")
            }
            Button(action: onOpen) {
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .frame(minWidth: 24, minHeight: 44, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(openHint))
            .accessibilityValue(Text(source.name))
        }
    }
}

/// 类型、线路与精简主机地址。切线路时地址同步跟着切，方便直观确认当前连的是哪台主机。
struct SourceCardConnectionLine: View {
    let source: MusicSource
    let showsAccount: Bool

    @Environment(SourceManager.self) private var sourceManager

    var body: some View {
        let activeRoute = route
        let address = SourceCardPresentationPolicy.compactAddress(for: source, displayedRoute: activeRoute)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text(verbatim: typeAndAccountLabel)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let activeRoute {
                    SourceRouteChip(source: source, route: activeRoute)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if let address {
                Text(verbatim: address)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private var typeAndAccountLabel: String {
        if let account {
            return "\(source.type.displayName) · \(account)"
        }
        return source.type.displayName
    }

    private var route: SourceConnectionCandidate? {
        LocalRouteRejectionProjection.displayedRoute(for: source, in: sourceManager)
    }

    private var account: String? {
        guard showsAccount,
              let name = source.username?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else { return nil }
        return name
    }
}
