import PrimuseKit
import SwiftUI

struct ListeningHistoryCacheRow: View {
    #if !os(tvOS)
    @Environment(ServerListeningStatsService.self) private var serverStats: ServerListeningStatsService?
    #endif
    private struct Revision: Equatable {
        let history: Int
        let servers: Int
    }

    private var revision: Revision {
        #if os(tvOS)
        let servers = 0
        #else
        let servers = serverStats?.snapshotsRevision ?? 0
        #endif
        return Revision(history: PlayHistoryStore.shared.ledgerRevision, servers: servers)
    }

    var body: some View {
        StorageRemovalRow(
            title: String(localized: "listening_history_cache"),
            actionTitle: String(localized: "clear_cache"),
            confirmation: String(localized: "listening_history_cache_confirm"),
            icon: "clock.arrow.circlepath", identifier: "settings.storage.listeningHistoryCache",
            revision: revision, usage: { .bytes(try await measureBytes()) }, remove: clearCache
        )
    }

    private func measureBytes() async throws -> Int64 {
        let ledger = try await PlayHistoryStore.shared.historyDatabase()
        var total = try await Task.detached(priority: .utility) { try ledger.cacheBytes() }.value
        #if !os(tvOS)
        total += try await serverStats?.cacheBytes() ?? 0
        #endif
        return total
    }

    private func clearCache() async throws {
        let ledger = try await PlayHistoryStore.shared.historyDatabase()
        try await Task.detached(priority: .utility) { try ledger.clearCache() }.value
        #if !os(tvOS)
        try await serverStats?.clearCache()
        #endif
    }
}

#if !os(tvOS)
struct KaraokeStorageRows: View {
    var body: some View {
        KaraokeModelStorageRow().settingsAnchor("storage.removeKaraokeModel")
        KaraokeKeepsHarmoniesRow().settingsAnchor("storage.karaokeKeepsHarmonies")
        KaraokeSeparationCacheRow().settingsAnchor("storage.clearKaraokeCache")
    }
}
#endif

/// 「保留和声」:AI 分离默认用 HTDemucs,把和声与背景人声也一起去掉;打开改用只去主唱的模型。
/// 换了以后按新模型重新分离,另一个模型分好的人声轨留在分离缓存里,换回来还能用。
struct KaraokeKeepsHarmoniesRow: View {
    var body: some View {
        let separation = KaraokeSeparationService.shared
        #if os(tvOS)
        TVSettingsToggleRow(
            icon: "person.2.wave.2", title: String(localized: "karaoke_ai_keep_harmonies"), detail: nil,
            note: .app("karaoke_ai_keep_harmonies_detail"), kind: .general,
            isOn: Binding(get: { separation.keepsHarmonies }, set: { separation.setKeepsHarmonies($0) })
        )
        .disabled(!separation.canChangeModelSelection)
        .accessibilityIdentifier("tv.settings.storage.karaokeKeepsHarmonies")
        #elseif os(macOS)
        MacSTRow(
            String(localized: "karaoke_ai_keep_harmonies"),
            help: String(localized: "karaoke_ai_keep_harmonies_detail")
        ) {
            MacSTToggle(isOn: Binding(snapshot: separation.keepsHarmonies) { [separation] in
                separation.setKeepsHarmonies($0)
            })
            .disabled(!separation.canChangeModelSelection)
        }
        .accessibilityIdentifier("settings.storage.karaokeKeepsHarmonies")
        #else
        Toggle(isOn: Binding(snapshot: separation.keepsHarmonies) { [separation] in
            separation.setKeepsHarmonies($0)
        }) {
            SettingsInfoLabel("karaoke_ai_keep_harmonies") {
                Text("karaoke_ai_keep_harmonies_detail")
            }
        }
        .disabled(!separation.canChangeModelSelection)
        .accessibilityIdentifier("settings.storage.karaokeKeepsHarmonies")
        #endif
    }
}

struct KaraokeModelStorageRow: View {
    var body: some View {
        let separation = KaraokeSeparationService.shared
        let state = separation.modelStorageState
        StorageRemovalRow(
            title: String(localized: "karaoke_ai_model"),
            actionTitle: String(localized: "karaoke_ai_remove_model"),
            confirmation: String(localized: "karaoke_ai_remove_model_confirm"),
            icon: "cpu", identifier: "settings.storage.karaokeModel",
            revision: state,
            usage: {
                if case .downloading = state {
                    return StorageUsage(label: String(localized: "karaoke_ai_downloading"), canRemove: false)
                }
                return await Task.detached(priority: .utility) {
                    guard let packs = KaraokeVocalModel.LocalPacks.current, packs.hasInstalledPack else {
                        return StorageUsage(label: String(localized: "karaoke_ai_model_absent"), canRemove: false)
                    }
                    guard let bytes = try? await packs.installedBytes(), bytes > 0 else {
                        return StorageUsage(label: String(localized: "filter_downloaded"), canRemove: true)
                    }
                    return StorageUsage.bytes(bytes)
                }.value
            },
            remove: { try await separation.removeModel() }
        )
        .disabled(separation.isRemovingModel)
    }
}

struct KaraokeSeparationCacheRow: View {
    var body: some View {
        let separation = KaraokeSeparationService.shared
        StorageRemovalRow(
            title: String(localized: "karaoke_ai_cache"),
            actionTitle: String(localized: "clear_cache"),
            confirmation: String(localized: "karaoke_ai_cache_confirm"),
            icon: "waveform.badge.mic", identifier: "settings.storage.karaokeCache",
            revision: separation.cacheRevision,
            usage: {
                let bytes = try await Task.detached(priority: .utility) { try KaraokeSeparationService.cacheSizeBytes() }.value
                return .bytes(bytes)
            },
            remove: { try await separation.clearCache() }
        )
        .disabled(separation.isRemovingModel)
    }
}

private struct StorageUsage: Sendable {
    let label: String
    let canRemove: Bool

    static func bytes(_ bytes: Int64) -> Self {
        Self(label: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file), canRemove: bytes > 0)
    }
}

private struct StorageRemovalRow<Revision: Equatable>: View {
    let title: String
    let actionTitle: String
    let confirmation: String
    let icon: String
    let identifier: String
    let revision: Revision
    let usage: @MainActor () async throws -> StorageUsage
    let remove: @MainActor () async throws -> Void
    @State private var measured: StorageUsage?
    @State private var isMeasuring = false
    @State private var isClearing = false
    @State private var confirmsClear = false
    @State private var failed = false
    @State private var request = 0
    @State private var retryNonce = 0

    private struct MeasureKey: Equatable {
        let revision: Revision
        let retryNonce: Int
    }

    private var size: String {
        if isClearing || isMeasuring { return "…" }
        if failed { return String(localized: "failed") }
        return measured?.label ?? "…"
    }

    var body: some View {
        row
            .disabled(isClearing || isMeasuring || (!failed && measured?.canRemove != true))
            .task(id: MeasureKey(revision: revision, retryNonce: retryNonce)) {
                if !isClearing { await measure() }
            }
            .alert(title, isPresented: $confirmsClear) {
                Button(actionTitle, role: .destructive) { clear() }
                Button("cancel", role: .cancel) {}
            } message: {
                Text(confirmation)
            }
    }

    @ViewBuilder private var row: some View {
        #if os(tvOS)
        TVSettingsNavigationRow(
            icon: icon, title: title,
            value: size, trailing: failed ? "arrow.clockwise" : "trash", note: nil, kind: .general,
            action: selected
        )
        .accessibilityIdentifier("tv.\(identifier)")
        #elseif os(macOS)
        MacSTRow(title) {
            sizeLabel
            MacSTButton(title: failed ? String(localized: "retry") : actionTitle, action: selected)
                .accessibilityIdentifier(identifier)
        }
        #else
        HStack {
            Label(title, systemImage: icon)
            Spacer()
            sizeLabel
            Button(role: failed ? nil : .destructive, action: selected) {
                Image(systemName: failed ? "arrow.clockwise" : "trash")
                    .font(.caption)
            }
            .accessibilityLabel(failed ? String(localized: "retry") : actionTitle)
            .accessibilityIdentifier(identifier)
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        #endif
    }

    #if !os(tvOS)
    @ViewBuilder private var sizeLabel: some View {
        if isClearing || isMeasuring {
            ProgressView().controlSize(.small)
        } else {
            Text(verbatim: size).foregroundStyle(.secondary).monospacedDigit()
        }
    }
    #endif

    private func selected() {
        guard !isClearing, !isMeasuring else { return }
        if failed {
            retryNonce &+= 1
        } else {
            confirmsClear = true
        }
    }

    private func measure() async {
        request &+= 1
        let current = request
        isMeasuring = true
        failed = false
        defer {
            if current == request { isMeasuring = false }
        }
        do {
            let total = try await usage()
            guard current == request, !Task.isCancelled else { return }
            measured = total
            failed = false
        } catch is CancellationError {
            return
        } catch {
            guard current == request, !Task.isCancelled else { return }
            failed = true
        }
    }

    private func clear() {
        guard !isClearing else { return }
        isClearing = true
        request &+= 1
        Task {
            defer { isClearing = false }
            do {
                try await remove()
                await measure()
            } catch {
                failed = true
            }
        }
    }
}
