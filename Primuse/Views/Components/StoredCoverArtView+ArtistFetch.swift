import SwiftUI
import PrimuseKit

extension LibraryArtworkEditorSheet {
    @ViewBuilder
    var ownerSpecialSection: some View {
        if owner.kind == .album {
            Section {
                AlbumMotionCoverRow(albumID: owner.id)
            }
        } else if owner.kind == .artist {
            let name = songs.first?.artistName ?? owner.id
            ArtistOnlineArtworkFetchSection(artistName: name, owner: owner) { data in
                processUpload(data)
            }
        }
    }
}

/// Manual artist portrait fetch actions exposed inside the Artist artwork editor:
/// enabled custom `"artist"` scrapers, Fanart.tv BYOK (when configured), and Wikimedia Commons.
struct ArtistOnlineArtworkFetchSection: View {
    let artistName: String
    let owner: LibraryArtworkOwner
    let onApplyImageData: (Data) -> Void

    @State private var isFetching = false
    @State private var statusMessage: String?

    private var customScrapers: [ScraperConfig] {
        CustomArtistScraperRunner.enabledArtistScrapers()
    }

    private var showsFanart: Bool {
        FanartCredentialsStore.isConfigured
    }

    var body: some View {
        Section("artist_artwork_fetch_section") {
            ForEach(customScrapers) { config in
                Button {
                    fetchFromCustomScraper(config)
                } label: {
                    Label(config.name, systemImage: "arrow.down.circle")
                }
                .disabled(isFetching)
            }

            if showsFanart {
                Button {
                    fetchFromFanart()
                } label: {
                    Label("fanart_settings_title", systemImage: "photo.on.rectangle.angled")
                }
                .disabled(isFetching)
            }

            Button {
                fetchFromWikimedia()
            } label: {
                Label("artist_artwork_fetch_wikimedia", systemImage: "globe")
            }
            .disabled(isFetching)

            if isFetching {
                ProgressView()
            } else if let statusMessage {
                Text(verbatim: statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func fetchFromCustomScraper(_ config: ScraperConfig) {
        isFetching = true
        statusMessage = nil
        Task { @MainActor in
            defer { isFetching = false }
            let mbid = ArtistMetadataStore.shared.record(forArtistName: artistName)?.musicBrainzID
            let scraper = ConfigurableScraper(config: config)
            guard let result = await scraper.fetchArtistMetadata(
                artistName: artistName,
                mbid: mbid,
                album: nil,
                languageCode: LibraryInsightStore.languageCode
            ), let url = result.portraitURL,
                  let data = await ArtistFanartAssetLoader.shared.downloadPortraitData(from: url) else {
                statusMessage = String(localized: "no_results")
                return
            }
            onApplyImageData(data)
        }
    }

    private func fetchFromFanart() {
        isFetching = true
        statusMessage = nil
        Task { @MainActor in
            defer { isFetching = false }
            var mbid = ArtistMetadataStore.shared.record(forArtistName: artistName)?.musicBrainzID
            if mbid == nil {
                _ = await ArtistMetadataStore.shared.fetchProfile(
                    artistName: artistName, albums: [], forceRefresh: false, gate: .allowed
                )
                mbid = ArtistMetadataStore.shared.record(forArtistName: artistName)?.musicBrainzID
            }
            guard let mbid,
                  let assets = await ArtistFanartAssetLoader.shared.fetchFanartAssets(
                      mbid: mbid, languageCode: LibraryInsightStore.languageCode
                  ),
                  let url = assets.portraitURL,
                  let data = await ArtistFanartAssetLoader.shared.downloadPortraitData(from: url) else {
                statusMessage = String(localized: "no_results")
                return
            }
            onApplyImageData(data)
        }
    }

    private func fetchFromWikimedia() {
        isFetching = true
        statusMessage = nil
        Task { @MainActor in
            defer { isFetching = false }
            _ = await ArtistMetadataStore.shared.fetchProfile(
                artistName: artistName, albums: [], forceRefresh: true, gate: .allowed
            )
            guard let portrait = ArtistMetadataStore.shared.record(forArtistName: artistName)?.portrait,
                  let data = await ArtistFanartAssetLoader.shared.downloadPortraitData(from: portrait.imageURL) else {
                statusMessage = String(localized: "no_results")
                return
            }
            onApplyImageData(data)
        }
    }
}
