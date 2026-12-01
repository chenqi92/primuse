#if os(tvOS)
import SwiftUI
import PrimuseKit

/// Apple TV 艺人详情页的 MusicBrainz 结构化档案（类型 / 出身地 / 年代 / 肖像署名）与曲库内相似艺人排。
struct TVArtistMetadataSectionView: View {
    @Environment(TVStore.self) private var store

    let artist: TVArtist
    let albumTitles: [String]
    var openPlayer: () -> Void = {}

    @State private var similarArtists: [TVArtist] = []
    @State private var selectedArtist: TVArtist?
    @State private var hasCachedWikimediaPortrait = false
    @State private var hasCachedFanartPortrait = false
    @State private var hasCachedCustomScraperPortrait = false

    private var metadataStore: ArtistMetadataStore { .shared }

    private var record: ArtistMetadataRecord? {
        metadataStore.record(forArtistName: artist.name)
    }

    private var isEligibleForWikimediaPortrait: Bool {
        let resolution = store.library.artworkPresentation(for: .init(kind: .artist, id: artist.id)).resolution
        guard resolution == .automatic else { return false }
        let current = store.library.scopedVisibleArtist(id: artist.id)
        guard current?.thumbnailPath?.isEmpty ?? true else { return false }
        return !store.library.artistHasAppleMusicSongs(artist.id)
    }

    private var loadTaskID: String {
        let customSources = store.scraperSettings.enabledArtistSources
            .map { "\($0.id):\($0.priority)" }
            .joined(separator: ",")
        return "\(artist.id)#\(albumTitles.count)#\(FanartTvSettingsStore.shared.revision)#\(customSources)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let record, record.hasVisibleProfile {
                factsBlock(record)
            }
            if !similarArtists.isEmpty {
                similarShelf
            }
        }
        .task(id: loadTaskID) {
            let refs = albumTitles.map { LibraryInsightSubject.AlbumReference(title: $0) }
            await metadataStore.loadIfNeeded(
                artistID: artist.id,
                artistName: artist.name,
                albums: refs,
                allowNetwork: true,
                fetchPortraitIfEligible: isEligibleForWikimediaPortrait
            )
            let wikimediaID = ArtistArtworkResolutionPolicy.wikimediaCacheID(artistID: artist.id)
            let fanartID = ArtistArtworkResolutionPolicy.fanartCacheID(artistID: artist.id)
            let customID = ArtistArtworkResolutionPolicy.customScraperCacheID(artistID: artist.id)
            hasCachedWikimediaPortrait = await MetadataAssetStore.shared.cachedArtistImage(forArtistID: wikimediaID) != nil
            hasCachedFanartPortrait = await MetadataAssetStore.shared.cachedArtistImage(forArtistID: fanartID) != nil
            hasCachedCustomScraperPortrait = await MetadataAssetStore.shared.cachedArtistImage(forArtistID: customID) != nil
            guard !Task.isCancelled else { return }
            let candidates = await SimilarArtistsService.shared.similarArtists(for: artist.name)
            guard !Task.isCancelled else { return }
            let matched = SimilarArtistsService.matchingLibraryArtists(
                for: Artist(id: artist.id, name: artist.name),
                candidates: candidates,
                in: store.library,
                limit: 10
            )
            let mapper = TVArtistMapper()
            similarArtists = matched.map { mapper.map($0) }
        }
        .tvFullScreenCover(item: $selectedArtist) { target in
            TVArtistDetailView(artist: target, openPlayer: openPlayer)
        }
    }

    @ViewBuilder
    private func factsBlock(_ record: ArtistMetadataRecord) -> some View {
        let facts = formattedFacts(record)
        let customBio = record.customBiography?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasBio = customBio?.isEmpty == false
        let attribution = isEligibleForWikimediaPortrait
            && hasCachedWikimediaPortrait
            && !hasCachedFanartPortrait
            && !hasCachedCustomScraperPortrait
            ? record.portrait
            : nil
        if !facts.isEmpty || hasBio || attribution != nil {
            VStack(alignment: .leading, spacing: 8) {
                if !facts.isEmpty {
                    Text(verbatim: facts.joined(separator: " \u{00B7} "))
                        .tvFont(.body)
                        .foregroundStyle(TVColor.textMuted)
                }
                if let customBio, !customBio.isEmpty {
                    Text(verbatim: customBio)
                        .tvFont(.caption)
                        .foregroundStyle(TVColor.textMuted)
                        .lineLimit(5)
                }
                if let attribution {
                    let credit: String = if let author = attribution.author, !author.isEmpty {
                        String(
                            format: String(localized: "artist_portrait_attribution_format"),
                            author,
                            attribution.licenseName
                        )
                    } else {
                        String(
                            format: String(localized: "artist_portrait_attribution_license_only_format"),
                            attribution.licenseName
                        )
                    }
                    Text(verbatim: credit)
                        .tvFont(.caption)
                        .foregroundStyle(TVColor.textFaint)
                }
            }
            .padding(.bottom, 8)
        }
    }

    private var similarShelf: some View {
        VStack(alignment: .leading, spacing: 14) {
            TVEyebrow(text: String(localized: "artist_similar_artists"))
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 28) {
                    ForEach(similarArtists) { item in
                        TVArtistCard(artist: item, size: 156) {
                            selectedArtist = item
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 20)
            }
            .focusSection()
        }
        .padding(.bottom, 12)
    }

    private func formattedFacts(_ record: ArtistMetadataRecord) -> [String] {
        var items: [String] = []
        if let type = record.entityType {
            items.append(entityTypeLabel(type))
        }
        if let origin = record.origin, !origin.isEmpty {
            items.append(origin)
        } else if let code = record.countryCode,
                  let localized = Locale.current.localizedString(forRegionCode: code),
                  !localized.isEmpty {
            items.append(localized)
        }
        if let span = record.lifeSpan {
            if let begin = span.beginYear, let end = span.endYear {
                items.append("\(begin) – \(end)")
            } else if let begin = span.beginYear {
                if span.ended {
                    items.append(begin)
                } else if record.entityType == .person {
                    items.append(String(format: String(localized: "artist_profile_born_format"), begin))
                } else {
                    items.append(String(format: String(localized: "artist_profile_active_since_format"), begin))
                }
            }
        }
        return items
    }

    private func entityTypeLabel(_ type: ArtistEntityType) -> String {
        switch type {
        case .person: String(localized: "artist_entity_person")
        case .group: String(localized: "artist_entity_group")
        case .orchestra: String(localized: "artist_entity_orchestra")
        case .choir: String(localized: "artist_entity_choir")
        case .character: String(localized: "artist_entity_character")
        case .other: String(localized: "artist_entity_other")
        }
    }
}
#endif
