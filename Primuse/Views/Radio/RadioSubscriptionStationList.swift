import PrimuseKit
import SwiftUI

/// 订阅详情里的电台：页面里只列前几个，其余点「查看全部」进单独一页。
/// 几百个电台全铺在详情页里时，排在最后的「取消订阅」要一直滑到底才看得到。
struct RadioSubscriptionStationsSection: View {
    let subscriptionID: String
    let stations: [RadioStation]
    let onToggle: (RadioStation) -> Void

    static let previewCount = 5

    var body: some View {
        Section {
            if stations.isEmpty {
                Text("radio_subscription_no_stations")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(stations.prefix(Self.previewCount)) { station in
                    RadioSubscriptionStationRow(station: station, onToggle: onToggle)
                }
                if stations.count > Self.previewCount {
                    NavigationLink {
                        RadioSubscriptionStationListPage(subscriptionID: subscriptionID)
                    } label: {
                        Text("see_all")
                    }
                }
            }
        } header: {
            Text(String(format: String(localized: "radio_subscription_station_count %lld"), stations.count))
        }
    }
}

/// 一份订阅带进电台库的全部电台。
struct RadioSubscriptionStationListPage: View {
    let subscriptionID: String

    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    @Environment(\.macSheetDismiss) private var sheetDismiss
    #endif
    @Environment(RadioStationsStore.self) private var stationsStore
    @Environment(AudioPlayerService.self) private var player
    @State private var trustRequest: TrustRequest?

    /// 明文 http 的电台，点播放前先问一句信不信任这个主机。
    private struct TrustRequest {
        let station: RadioStation
        let host: String
    }

    var body: some View {
        let stations = stationsStore.stations(inSubscription: subscriptionID)
        let title = String(format: String(localized: "radio_subscription_station_count %lld"), stations.count)
        List(stations) { station in
            RadioSubscriptionStationRow(station: station) { toggle($0) }
        }
        #if os(macOS)
        .listStyle(.inset)
        .macSheetPage(title: Text(verbatim: title), onBack: { dismiss() }, onClose: sheetDismiss.macCloseAction)
        #else
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #endif
        .alert("insecure_http_warning_title", isPresented: Binding(
            get: { trustRequest != nil },
            set: { if !$0 { trustRequest = nil } }
        )) {
            Button("cancel", role: .cancel) { trustRequest = nil }
            Button("insecure_http_continue", role: .destructive) {
                guard let request = trustRequest else { return }
                trustRequest = nil
                SSLTrustStore.shared.allowInsecureHTTP(domain: request.host)
                RadioSubscriptionStationPlayback.toggle(request.station, player: player, within: stationsStore.stations)
            }
        } message: {
            Text(String(format: String(localized: "insecure_http_warning_message %@"), trustRequest?.host ?? ""))
        }
    }

    private func toggle(_ station: RadioStation) {
        if let host = RadioSubscriptionStationPlayback.hostNeedingTrust(station) {
            trustRequest = TrustRequest(station: station, host: host)
        } else {
            RadioSubscriptionStationPlayback.toggle(station, player: player, within: stationsStore.stations)
        }
    }
}

/// 订阅里的一个电台：点一下播放，正在放的再点一下停下。
struct RadioSubscriptionStationRow: View {
    let station: RadioStation
    let onToggle: (RadioStation) -> Void

    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        let isCurrent = player.currentRadioStation?.id == station.id
        let isPlaying = isCurrent && (player.isPlaying || player.isLoading)
        Button {
            onToggle(station)
        } label: {
            HStack(spacing: 10) {
                RadioStationArtworkView(station: station, size: 36, cornerRadius: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(station.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(isCurrent ? RadioSpacePalette.accent : .primary)
                        .lineLimit(1)
                    Text(station.playbackSubtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: isPlaying ? "stop.fill" : "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isPlaying ? Color.red : RadioSpacePalette.accent)
                    .contentTransition(.symbolEffect(.replace))
                    .pmAnimation(.control, value: isPlaying)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 订阅详情和「全部电台」页共用的播放切换。
@MainActor
enum RadioSubscriptionStationPlayback {
    /// 明文 http 的主机还没被信任时返回主机名，由页面先问一句再放。
    static func hostNeedingTrust(_ station: RadioStation) -> String? {
        guard let url = station.url,
              TrustedHTTPTransport.requiresPlainSocket(for: url),
              let host = TrustedHTTPTransport.trustTarget(for: url),
              !SSLTrustStore.allowsInsecureHTTPHostSync(domain: host) else { return nil }
        return host
    }

    static func toggle(_ station: RadioStation, player: AudioPlayerService, within stations: [RadioStation]) {
        if player.currentRadioStation?.id == station.id, player.isPlaying || player.isLoading {
            player.pause()
        } else {
            SiriMediaInteractionDonor.donate(station: station)
            Task { await player.play(station: station, within: stations) }
        }
    }
}
