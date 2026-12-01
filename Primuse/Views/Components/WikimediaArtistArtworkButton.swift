#if os(iOS) || os(macOS)
import SwiftUI
import PrimuseKit

/// 艺人封面编辑器里从 Fanart.tv（已配置用户密钥时）与 Wikimedia Commons 获取艺人肖像的按钮。
struct WikimediaArtistArtworkButton: View {
    let owner: LibraryArtworkOwner
    let songs: [PrimuseKit.Song] // crash-pattern: allow library-array-property bounded songs of the single artist in artwork editor
    @Binding var isProcessing: Bool
    @Binding var errorMessage: String?
    let onSuccess: () -> Void

    @Environment(MusicLibrary.self) private var library

    var body: some View {
        Group {
            if !ScraperSettings.load().enabledArtistSources.isEmpty {
                actionButton(
                    icon: "puzzlepiece.extension",
                    titleKey: "artwork_artist_from_custom_scraper",
                    identifier: "artwork.artist.customScraper",
                    action: fetchCustomScraperPortrait
                )
            }
            if FanartTvSettingsStore.shared.isActive {
                actionButton(
                    icon: "sparkles.rectangle.stack",
                    titleKey: "artwork_artist_from_fanart",
                    identifier: "artwork.artist.fanart",
                    action: fetchFanartPortrait
                )
            }
            actionButton(
                icon: "photo.on.rectangle.angled",
                titleKey: "artwork_artist_from_wikimedia",
                identifier: "artwork.artist.wikimedia",
                action: fetchWikimediaPortrait
            )
        }
    }

    private func actionButton(
        icon: String,
        titleKey: LocalizedStringKey,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .frame(width: 28)
                Text(titleKey)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        #if os(macOS)
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(PMColor.card.opacity(0.6), in: RoundedRectangle(cornerRadius: PMRadius.s, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: PMRadius.s, style: .continuous)
                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
        }
        #endif
        .disabled(isProcessing)
        .accessibilityIdentifier(identifier)
    }

    private var albumReferences: [LibraryInsightSubject.AlbumReference] {
        var seen: Set<String> = []
        return songs.compactMap { song -> LibraryInsightSubject.AlbumReference? in
            let title = song.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty, seen.insert(title.lowercased()).inserted else { return nil }
            return .init(title: title, year: song.year)
        }
    }

    private func fetchCustomScraperPortrait() {
        guard owner.kind == .artist, !isProcessing else { return }
        guard let artistName = library.scopedVisibleArtist(id: owner.id)?.name else {
            errorMessage = String(localized: "artwork_artist_custom_scraper_unavailable")
            return
        }
        let albums = albumReferences
        isProcessing = true
        Task {
            defer { isProcessing = false }
            let fetched = await ArtistMetadataStore.shared.fetchCustomScraperPortrait(
                artistID: owner.id,
                artistName: artistName,
                albums: albums
            )
            guard fetched else {
                errorMessage = String(localized: "artwork_artist_custom_scraper_unavailable")
                return
            }
            if library.setAutomaticArtwork(for: owner) {
                onSuccess()
            }
        }
    }

    private func fetchFanartPortrait() {
        guard owner.kind == .artist, !isProcessing else { return }
        guard let artistName = library.scopedVisibleArtist(id: owner.id)?.name else {
            errorMessage = String(localized: "artwork_artist_fanart_unavailable")
            return
        }
        let albums = albumReferences
        isProcessing = true
        Task {
            defer { isProcessing = false }
            let fetched = await ArtistMetadataStore.shared.fetchFanartPortrait(
                artistID: owner.id,
                artistName: artistName,
                albums: albums
            )
            guard fetched else {
                errorMessage = String(localized: "artwork_artist_fanart_unavailable")
                return
            }
            if library.setAutomaticArtwork(for: owner) {
                onSuccess()
            }
        }
    }

    private func fetchWikimediaPortrait() {
        guard owner.kind == .artist, !isProcessing else { return }
        guard let artistName = library.scopedVisibleArtist(id: owner.id)?.name else {
            errorMessage = String(localized: "artwork_artist_wikimedia_unavailable")
            return
        }
        let albums = albumReferences
        isProcessing = true
        Task {
            defer { isProcessing = false }
            let fetched = await ArtistMetadataStore.shared.fetchPortrait(
                artistID: owner.id,
                artistName: artistName,
                albums: albums
            )
            guard fetched else {
                errorMessage = String(localized: "artwork_artist_wikimedia_unavailable")
                return
            }
            if library.setAutomaticArtwork(for: owner) {
                onSuccess()
            }
        }
    }
}
#endif
