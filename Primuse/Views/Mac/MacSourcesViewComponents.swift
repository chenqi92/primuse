#if os(macOS)
import SwiftUI
import PrimuseKit

/// Delay connector construction until the user's selected account has been checked.
struct MacSourceCredentialAccess<Content: View>: View {
    let source: MusicSource
    @ViewBuilder var content: () -> Content
    @Environment(SourceManager.self) private var manager
    @State private var readyID: String?

    var body: some View {
        Group {
            if readyID == source.id { content() }
            else { ProgressView() }
        }
        .task(id: source.id) {
            guard readyID != source.id, !Task.isCancelled else { return }
            let recovered = await MacCredentialKeychain.prepareUserConnection(source)
            guard !Task.isCancelled else { return }
            if recovered { await manager.refreshConnector(for: source.id, force: true) }
            readyID = source.id
        }
    }
}

struct MacSourceActionBar<Actions: View, Toggle: View>: View {
    @ViewBuilder var actions: () -> Actions
    @ViewBuilder var toggle: () -> Toggle

    var body: some View {
        HStack(spacing: 16) {
            MacSearchFlowLayout(spacing: 6, rowSpacing: 6, constrainsItemWidth: true) { actions() }
            toggle().fixedSize()
        }
    }
}

// MARK: - Pill button

/// Small hover-aware text pill matching the design's `pm-mat-btn`. A standalone
/// view so each pill owns its own hover state.
struct MacPillButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    var tint: Color?
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(tint ?? PMColor.textMuted)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .frame(minHeight: 26)
            .background((tint ?? PMColor.text).opacity(isEnabled && hover ? 0.16 : 0.10), in: .rect(cornerRadius: 7))
            .opacity(isEnabled ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
    }
}

/// 卡片标题旁:这台设备关了这个源的 iCloud 同步。
struct MacSourceICloudSyncMark: View {
    let source: MusicSource

    var body: some View {
        if MusicSourceCloudSyncPolicy.isEligible(source),
           !AppServices.shared.sourcesStore.syncsViaICloud(source.id) {
            Image(systemName: "icloud.slash")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(PMColor.textFaint)
                .help(Text("source_not_syncing_via_icloud"))
                .accessibilityLabel(Text("source_not_syncing_via_icloud"))
        }
    }
}

extension View {
    func macConnectionSheetFrame(isReauthorization: Bool) -> some View {
        frame(
            minWidth: isReauthorization ? 560 : 880,
            idealWidth: isReauthorization ? 620 : 940,
            minHeight: isReauthorization ? 500 : 600,
            idealHeight: isReauthorization ? 560 : 680
        )
    }
}
#endif
