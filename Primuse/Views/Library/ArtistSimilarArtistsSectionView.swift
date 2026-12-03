import SwiftUI
import PrimuseKit

private struct ArtistSimilarArtistsTaskKey: Hashable {
    let artistID: String
    let artistName: String
    let isEnabled: Bool
    let wifiOnlyOnCellular: Bool
    let catalogReadable: Bool
    let artistsRevision: UInt64
    let membershipRevision: UInt64
    let everythingRevision: UInt64
    let pathGeneration: UInt64
    let allowsAutomaticInternetRequests: Bool
    let isConstrained: Bool
    let isMeteredNetwork: Bool
}

/// 挂在非空父容器上驱动相似艺人加载，避免 `.task(id:)` 挂在空 `Group` 上不触发。
struct ArtistSimilarArtistsLoader: ViewModifier {
    let artist: Artist
    @Binding var similarArtists: [Artist]
    let service: SimilarArtistsService
    let networkConditions: (@MainActor (_ isFeatureEnabled: Bool, _ wifiOnlyOnCellular: Bool) -> SimilarArtistsNetworkConditions)?

    @Environment(MusicLibrary.self) private var library
    @AppStorage(SimilarArtistsPreferences.enabledKey)
    private var isEnabled = SimilarArtistsPreferences.defaultEnabled
    @AppStorage(MetadataBackfillService.wifiOnlyDefaultsKey)
    private var wifiOnlyOnCellular = true
    @State private var loadedArtistID: String?

    init(
        artist: Artist,
        similarArtists: Binding<[Artist]>,
        service: SimilarArtistsService = .shared,
        defaults: UserDefaults = .standard,
        networkConditions: (@MainActor (_ isFeatureEnabled: Bool, _ wifiOnlyOnCellular: Bool) -> SimilarArtistsNetworkConditions)? = nil
    ) {
        self.artist = artist
        self._similarArtists = similarArtists
        self.service = service
        self.networkConditions = networkConditions
        _isEnabled = AppStorage(
            wrappedValue: SimilarArtistsPreferences.defaultEnabled,
            SimilarArtistsPreferences.enabledKey,
            store: defaults
        )
        _wifiOnlyOnCellular = AppStorage(
            wrappedValue: true,
            MetadataBackfillService.wifiOnlyDefaultsKey,
            store: defaults
        )
    }

    private var taskKey: ArtistSimilarArtistsTaskKey {
        let revisions = library.catalogHost?.revisions
        let monitor = NetworkMonitor.shared
        let conditions = effectiveConditions(monitor: monitor)
        return ArtistSimilarArtistsTaskKey(
            artistID: artist.id,
            artistName: artist.name,
            isEnabled: conditions.isFeatureEnabled,
            wifiOnlyOnCellular: conditions.wifiOnlyOnCellular,
            catalogReadable: revisions?.isReadable ?? false,
            artistsRevision: revisions?.artists ?? 0,
            membershipRevision: revisions?.membership ?? 0,
            everythingRevision: revisions?.everything ?? 0,
            pathGeneration: monitor.pathGeneration,
            allowsAutomaticInternetRequests: conditions.allowsAutomaticInternetRequests,
            isConstrained: conditions.isConstrained,
            isMeteredNetwork: conditions.isMeteredNetwork
        )
    }

    private func effectiveConditions(monitor: NetworkMonitor) -> SimilarArtistsNetworkConditions {
        let enabled = isEnabled
        let wifiOnly = wifiOnlyOnCellular
        if let networkConditions {
            return networkConditions(enabled, wifiOnly)
        }
        return SimilarArtistsNetworkConditions(
            isFeatureEnabled: enabled,
            allowsAutomaticInternetRequests: monitor.allowsAutomaticInternetRequests,
            isConstrained: monitor.isConstrained,
            isMeteredNetwork: monitor.isOnMeteredNetwork || monitor.isExpensive,
            wifiOnlyOnCellular: wifiOnly
        )
    }

    func body(content: Content) -> some View {
        content.task(id: taskKey) {
            if loadedArtistID != artist.id {
                if !similarArtists.isEmpty { similarArtists = [] }
                loadedArtistID = artist.id
            }
            let conditions = effectiveConditions(monitor: NetworkMonitor.shared)
            guard conditions.isFeatureEnabled else {
                if !similarArtists.isEmpty { similarArtists = [] }
                return
            }
            let matched = await service.matchingLibraryArtists(
                for: artist,
                reader: library.readableCatalogReader,
                conditions: conditions
            )
            guard !Task.isCancelled else { return }
            similarArtists = matched
        }
    }
}

extension View {
    func artistSimilarArtistsLoader(
        artist: Artist,
        similarArtists: Binding<[Artist]>,
        service: SimilarArtistsService = .shared,
        defaults: UserDefaults = .standard,
        networkConditions: (@MainActor (_ isFeatureEnabled: Bool, _ wifiOnlyOnCellular: Bool) -> SimilarArtistsNetworkConditions)? = nil
    ) -> some View {
        modifier(ArtistSimilarArtistsLoader(
            artist: artist,
            similarArtists: similarArtists,
            service: service,
            defaults: defaults,
            networkConditions: networkConditions
        ))
    }
}

/// 艺人详情页的「曲库中的相似艺人」货架：仅在曲库中至少命中一位相似艺人时由父视图挂载显示。
struct ArtistSimilarArtistsSectionView: View {
    let similarArtists: [Artist]

    var body: some View {
        #if os(macOS)
        macShelf
        #else
        iosShelf
        #endif
    }

    #if os(iOS)
    private var iosShelf: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("artist_similar_artists")
                .font(.title3.weight(.bold))
                .padding(.horizontal, 20)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(similarArtists) { item in
                        NavigationLink(value: item) {
                            VStack(spacing: 8) {
                                ArtistArtworkView(artist: item, size: 108, cornerRadius: 54)
                                    .shadow(color: .black.opacity(0.16), radius: 8, y: 4)

                                Text(verbatim: item.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                Text(verbatim: LibraryCountText.songs(item.songCount))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(width: 108)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
            }
            .pmStopsAtVerticalBar()
            .contentMargins(.horizontal, 0, for: .scrollContent)
        }
        .accessibilityIdentifier("artistDetail.similarArtists")
    }
    #endif

    #if os(macOS)
    private var macShelf: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("artist_similar_artists")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(PMColor.text)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 18) {
                    ForEach(similarArtists) { item in
                        NavigationLink(value: item) {
                            VStack(spacing: 8) {
                                ArtistArtworkView(artist: item, size: 108, cornerRadius: 54)
                                    .shadow(color: .black.opacity(0.20), radius: 8, y: 4)

                                Text(verbatim: item.name)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(PMColor.text)
                                    .lineLimit(1)

                                Text(verbatim: LibraryCountText.songs(item.songCount))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(PMColor.textFaint)
                                    .lineLimit(1)
                            }
                            .frame(width: 108)
                        }
                        .buttonStyle(.plain)
                        .pmHoverLift()
                    }
                }
            }
        }
        .accessibilityIdentifier("artistDetail.similarArtists")
    }
    #endif
}

struct SimilarArtistsSettingsRow: View {
    @AppStorage(SimilarArtistsPreferences.enabledKey) private var similarArtistsEnabled = SimilarArtistsPreferences.defaultEnabled

    var body: some View {
        #if os(macOS)
        MacSTRow(String(localized: "artist_similar_artists_setting"), hint: String(localized: "artist_similar_artists_setting_footer"), hintLineLimit: 3) {
            MacSTToggle(isOn: $similarArtistsEnabled)
        }
        .settingsAnchor("scraping.similarArtists")
        #else
        Toggle(isOn: $similarArtistsEnabled) {
            SettingsInfoLabel("artist_similar_artists_setting") {
                Text("artist_similar_artists_setting_footer")
            }
        }
        .settingsAnchor("scraping.similarArtists")
        #endif
    }
}
