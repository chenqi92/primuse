import PrimuseKit
import SwiftUI

struct ListeningHistoryCacheRow: View {
    #if !os(tvOS)
    @Environment(ServerListeningStatsService.self) private var serverStats: ServerListeningStatsService?
    #endif
    @State private var bytes: Int64?
    @State private var isClearing = false
    @State private var confirmsClear = false
    @State private var failed = false
    @State private var request = 0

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

    private var size: String {
        if isClearing { return "…" }
        if failed { return String(localized: "failed") }
        guard let bytes else { return "…" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var body: some View {
        row
            .disabled(isClearing || (!failed && (bytes ?? 0) == 0))
            .task(id: revision) {
                if !isClearing { await measure() }
            }
            .alert("listening_history_cache", isPresented: $confirmsClear) {
                Button("clear_cache", role: .destructive) { clear() }
                Button("cancel", role: .cancel) {}
            } message: {
                Text("listening_history_cache_confirm")
            }
    }

    @ViewBuilder private var row: some View {
        #if os(tvOS)
        TVSettingsNavigationRow(
            icon: "clock.arrow.circlepath", title: String(localized: "listening_history_cache"),
            value: size, trailing: failed ? "arrow.clockwise" : "trash", note: nil, kind: .general,
            action: selected
        )
        .accessibilityIdentifier("tv.settings.storage.listeningHistoryCache")
        #elseif os(macOS)
        MacSTRow(String(localized: "listening_history_cache")) {
            sizeLabel
            MacSTButton(title: failed ? String(localized: "retry") : String(localized: "clear_cache"), action: selected)
        }
        #else
        HStack {
            Label("listening_history_cache", systemImage: "clock.arrow.circlepath")
            Spacer()
            sizeLabel
            Button(role: failed ? nil : .destructive, action: selected) {
                Image(systemName: failed ? "arrow.clockwise" : "trash")
                    .font(.caption)
            }
            .accessibilityLabel(failed ? String(localized: "retry") : String(localized: "clear_cache"))
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        #endif
    }

    #if !os(tvOS)
    @ViewBuilder private var sizeLabel: some View {
        if isClearing {
            ProgressView().controlSize(.small)
        } else {
            Text(verbatim: size).foregroundStyle(.secondary).monospacedDigit()
        }
    }
    #endif

    private func selected() {
        if failed {
            Task { await measure() }
        } else {
            confirmsClear = true
        }
    }

    private func measure() async {
        request &+= 1
        let current = request
        do {
            let ledger = try await PlayHistoryStore.shared.historyDatabase()
            var total = try await Task.detached(priority: .utility) { try ledger.cacheBytes() }.value
            #if !os(tvOS)
            total += try await serverStats?.cacheBytes() ?? 0
            #endif
            guard current == request, !Task.isCancelled else { return }
            bytes = total
            failed = false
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
                let ledger = try await PlayHistoryStore.shared.historyDatabase()
                try await Task.detached(priority: .utility) { try ledger.clearCache() }.value
                #if !os(tvOS)
                try await serverStats?.clearCache()
                #endif
                await measure()
            } catch {
                failed = true
            }
        }
    }
}
