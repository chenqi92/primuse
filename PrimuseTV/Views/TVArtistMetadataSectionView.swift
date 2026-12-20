#if os(tvOS)
import SwiftUI
import PrimuseKit

/// Apple TV 艺人详情页的按需结构化档案（MusicBrainz + Wikidata），排在专辑排之后。
/// 页面打开时只加载本地缓存；必须等专辑排加载完成且由用户主动点击后才联网获取，离开页面时自动取消在途请求。
struct TVArtistMetadataSectionView: View {
    @Environment(TVStore.self) private var store

    let artist: TVArtist
    let albumTitles: [String]?

    private struct FetchRequest: Equatable {
        let id: UUID
        let forceRefresh: Bool
    }

    @State private var fetchRequest: FetchRequest?
    @State private var portraitImage: ArtistCommonsPortraitImage?

    private var metadataStore: ArtistMetadataStore { .shared }

    private var record: ArtistMetadataRecord? {
        metadataStore.record(forArtistName: artist.name)
    }

    private var currentFetchGate: ArtistProfileFetchGate {
        ArtistMetadataPolicy.fetchGate(
            isFeatureEnabled: store.scraperSettings.artistProfilesEnabled,
            isOfflineMode: false,
            isNetworkUnavailable: NetworkPathState.isUnavailable
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            TVEyebrow(text: String(localized: "artist_profile_section"))
            contentBlock
        }
        .padding(.bottom, 16)
        .focusSection()
        .accessibilityIdentifier("tv.artist.profileSection")
        .task(id: artist.id) {
            await metadataStore.ensureLoaded()
        }
        .task(id: fetchRequest) {
            guard let request = fetchRequest, let loadedAlbumTitles = albumTitles else { return }
            defer { if fetchRequest == request { fetchRequest = nil } }
            let refs = loadedAlbumTitles.map { LibraryInsightSubject.AlbumReference(title: $0) }
            _ = await metadataStore.fetchProfile(
                artistName: artist.name,
                albums: refs,
                forceRefresh: request.forceRefresh,
                gate: currentFetchGate
            )
        }
        .task(id: ArtistCommonsPortraitTaskKey(record: record)) {
            let image = await ArtistCommonsPortraitView.cachedImage(for: ArtistCommonsPortraitTaskKey(record: record))
            guard !Task.isCancelled else { return }
            portraitImage = image
        }
    }

    @ViewBuilder
    private var contentBlock: some View {
        if !metadataStore.hasLoadedDiskCache || metadataStore.isLoading(artistName: artist.name) {
            HStack(spacing: 14) {
                ProgressView()
                Text(String(localized: "artist_profile_loading"))
                    .tvFont(.body)
                    .foregroundStyle(TVColor.textMuted)
            }
        } else if let record, record.hasVisibleProfile {
            factsBlock(record)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                if let failure = metadataStore.failure(forArtistName: artist.name) {
                    Text(verbatim: failure)
                        .tvFont(.body)
                        .foregroundStyle(TVColor.textMuted)
                } else if metadataStore.hasNotFoundResult(forArtistName: artist.name) {
                    Text(String(localized: "artist_profile_not_found"))
                        .tvFont(.body)
                        .foregroundStyle(TVColor.textMuted)
                }
                TVPillButton(
                    title: String(localized: "artist_profile_fetch"),
                    systemImage: "person.text.rectangle"
                ) {
                    let force = metadataStore.failure(forArtistName: artist.name) != nil
                        || metadataStore.hasNotFoundResult(forArtistName: artist.name)
                    fetchRequest = FetchRequest(id: UUID(), forceRefresh: force)
                }
                .disabled(albumTitles == nil)
            }
        }
    }

    private func factsBlock(_ record: ArtistMetadataRecord) -> some View {
        let facts = formattedFacts(record)
        let memberNames = record.members.prefix(6).map(\.name)
        let memberOfNames = record.memberOf.prefix(6).map(\.name)

        return VStack(alignment: .leading, spacing: 12) {
            if let shown = ArtistCommonsPortraitView.displayable(record.portrait, image: portraitImage) {
                ArtistCommonsPortraitView(
                    portrait: shown.portrait,
                    image: shown.image,
                    side: 140,
                    font: .caption,
                    color: TVColor.textMuted
                )
            }
            if !facts.isEmpty {
                Text(verbatim: facts.joined(separator: " \u{00B7} "))
                    .tvFont(.body)
                    .foregroundStyle(TVColor.text)
            }
            if !memberNames.isEmpty {
                Text(verbatim: "\(String(localized: "artist_profile_members")): \(memberNames.joined(separator: ", "))")
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textMuted)
                    .lineLimit(2)
            }
            if !memberOfNames.isEmpty {
                Text(verbatim: "\(String(localized: "artist_profile_member_of")): \(memberOfNames.joined(separator: ", "))")
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textMuted)
                    .lineLimit(2)
            }
            if let failure = metadataStore.failure(forArtistName: artist.name) {
                Text(verbatim: failure)
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textFaint)
            }
            TVPillButton(
                title: String(localized: "artist_profile_refresh"),
                systemImage: "arrow.clockwise"
            ) {
                fetchRequest = FetchRequest(id: UUID(), forceRefresh: true)
            }
            .disabled(albumTitles == nil)
        }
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
