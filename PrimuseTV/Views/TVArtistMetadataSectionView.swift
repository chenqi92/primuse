#if os(tvOS)
import Combine
import SwiftUI
import PrimuseKit

/// Apple TV 艺人详情页的按需结构化档案（MusicBrainz + Wikidata），排在专辑排之后。
/// 页面打开时只加载本地缓存；必须等专辑排加载完成且由用户主动点击后才联网获取，离开页面时自动取消在途请求。
struct TVArtistMetadataSectionView: View {
    @Environment(TVStore.self) private var store

    let artist: TVArtist
    let albumTitles: [String]?
    var focusBinding: FocusState<String?>.Binding? = nil
    var onSelectArtist: (String, TVArtist) -> Void = { _, _ in }

    static let relationMatchLimit = 12

    private struct FetchRequest: Equatable {
        let id: UUID
        let forceRefresh: Bool
    }

    private struct PortraitTaskKey: Equatable {
        let artistName: String
        let commonsKey: ArtistCommonsPortraitTaskKey
        let cacheRevision: Int
    }

    private struct RelationTaskKey: Equatable {
        let artistID: String
        let artistName: String
        let relationNames: [String]
        let catalogReadable: Bool
        let artistsRevision: UInt64
        let membershipRevision: UInt64
        let everythingRevision: UInt64
    }

    private struct MatchedRelationItem: Identifiable {
        let id: String
        let relationName: String
        let artist: TVArtist
        let focusID: String
    }

    @State private var fetchRequest: FetchRequest?
    @State private var portraitImage: ArtistCommonsPortraitImage?
    @State private var portraitCacheRevision = 0
    @State private var matchedRelationArtists: [String: TVArtist] = [:]
    @State private var matchedRelationsArtistID = ""
    @State private var presentedExternalLink: ArtistExternalLink?

    private var metadataStore: ArtistMetadataStore { .shared }

    private var metadataRecordID: String {
        metadataStore.recordID(forArtistName: artist.name)
    }

    private var record: ArtistMetadataRecord? {
        metadataStore.record(forArtistName: artist.name)
    }

    private var portraitTaskKey: PortraitTaskKey {
        PortraitTaskKey(
            artistName: artist.name,
            commonsKey: ArtistCommonsPortraitTaskKey(record: record),
            cacheRevision: portraitCacheRevision
        )
    }

    private var relationTaskKey: RelationTaskKey {
        let revisions = store.library.catalogHost?.revisions
        return RelationTaskKey(
            artistID: artist.id,
            artistName: artist.name,
            relationNames: Self.boundedRelationNames(for: record),
            catalogReadable: revisions?.isReadable ?? false,
            artistsRevision: revisions?.artists ?? 0,
            membershipRevision: revisions?.membership ?? 0,
            everythingRevision: revisions?.everything ?? 0
        )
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
            presentedExternalLink = nil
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
        .task(id: portraitTaskKey) {
            let image = await Self.cachedCommonsPortrait(
                artistName: portraitTaskKey.artistName,
                commonsKey: portraitTaskKey.commonsKey
            )
            guard !Task.isCancelled else { return }
            portraitImage = image
        }
        .task(id: relationTaskKey) {
            await loadMatchedRelations(for: relationTaskKey)
        }
        .sheet(item: $presentedExternalLink) { link in
            externalLinkQRCodeSheet(link)
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidCache)
            .merge(with: NotificationCenter.default.publisher(for: .primuseArtworkDidInvalidate))
            .receive(on: DispatchQueue.main)
        ) { note in
            if TVArtistArtworkView.matchesArtworkNotification(
                note, artistID: artist.id, reference: nil,
                fallbackSongID: nil, resolution: .automatic,
                metadataRecordID: metadataRecordID
            ) {
                portraitCacheRevision &+= 1
            }
        }
    }

    static func shouldShowCommonsPortrait(
        artistName: String,
        hasCommonsPortrait: Bool,
        fanartLoader: ArtistFanartAssetLoader = .shared
    ) async -> Bool {
        guard hasCommonsPortrait else { return false }
        return await !fanartLoader.hasCachedPortrait(forArtistKey: artistName)
    }

    static func cachedCommonsPortrait(
        artistName: String,
        commonsKey: ArtistCommonsPortraitTaskKey,
        fanartLoader: ArtistFanartAssetLoader = .shared,
        commonsLoader: ArtistCommonsPortraitLoader = .shared
    ) async -> ArtistCommonsPortraitImage? {
        guard let portrait = commonsKey.portrait,
              await shouldShowCommonsPortrait(
                artistName: artistName,
                hasCommonsPortrait: true,
                fanartLoader: fanartLoader
              ) else { return nil }
        return await commonsLoader.cachedImage(for: portrait)
    }

    static func boundedRelationNames(for record: ArtistMetadataRecord?) -> [String] {
        guard let record, record.hasVisibleProfile else { return [] }
        var names: [String] = []
        var seenKeys = Set<String>()
        for relation in record.members.prefix(6) + record.memberOf.prefix(6) {
            let key = ArtistIdentityPolicy.groupingKey(relation.name)
            guard !key.isEmpty, seenKeys.insert(key).inserted else { continue }
            names.append(relation.name)
        }
        return names
    }

    static func relationFocusID(group: String, relationID: String) -> String {
        "artistProfile:\(group):\(relationID)"
    }

    static func externalLinkTitle(_ kind: ArtistExternalLinkKind) -> String {
        switch kind {
        case .officialHomepage: String(localized: "artist_link_official_website")
        case .wikipedia: "Wikipedia"
        case .wikidata: "Wikidata"
        case .musicBrainz: "MusicBrainz"
        case .discogs: "Discogs"
        }
    }

    static func validatedExternalLinks(from links: [ArtistExternalLink]) -> [ArtistExternalLink] {
        var seenURLs = Set<URL>()
        return links.filter { link in
            guard let url = ArtistMetadataPolicy.validatedExternalURL(link.url.absoluteString) else { return false }
            return seenURLs.insert(url).inserted
        }
    }

    private func loadMatchedRelations(for taskKey: RelationTaskKey) async {
        if matchedRelationsArtistID != taskKey.artistID {
            matchedRelationArtists = [:]
            matchedRelationsArtistID = taskKey.artistID
        }
        guard !taskKey.relationNames.isEmpty,
              let reader = store.library.readableCatalogReader else {
            matchedRelationArtists = [:]
            return
        }
        let resolved = await Self.resolveRelations(
            names: taskKey.relationNames, artistID: taskKey.artistID, artistName: taskKey.artistName,
            reader: reader
        )
        guard !Task.isCancelled else { return }
        matchedRelationsArtistID = taskKey.artistID
        matchedRelationArtists = resolved
    }

    static func resolveRelations(
        names: [String], artistID: String, artistName: String, reader: LibraryCatalogReader
    ) async -> [String: TVArtist] {
        let names = Array(names.prefix(relationMatchLimit))
        guard !names.isEmpty else { return [:] }
        do {
            let matched = try await reader.read { catalog in
                try catalog.matchingVisibleArtists(
                    candidateNames: names, excludingArtistID: artistID,
                    excludingArtistName: artistName, limit: names.count
                )
            }
            guard !Task.isCancelled else { return [:] }
            let mapper = TVArtistMapper()
            var resolved: [String: TVArtist] = [:]
            for matchedArtist in matched {
                let key = ArtistIdentityPolicy.groupingKey(matchedArtist.name)
                guard !key.isEmpty, resolved[key] == nil else { continue }
                resolved[key] = mapper.map(matchedArtist)
            }
            return resolved
        } catch {
            return [:]
        }
    }

    private func matchedArtist(for relation: ArtistRelation) -> TVArtist? {
        guard matchedRelationsArtistID == artist.id else { return nil }
        let key = ArtistIdentityPolicy.groupingKey(relation.name)
        guard !key.isEmpty else { return nil }
        return matchedRelationArtists[key]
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
        let members = Array(record.members.prefix(6))
        let memberOf = Array(record.memberOf.prefix(6))
        let externalLinks = Self.validatedExternalLinks(from: record.links)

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
            if !members.isEmpty {
                relationGroup(
                    title: String(localized: "artist_profile_members"),
                    relations: members,
                    groupKey: "member",
                    systemImage: "person"
                )
            }
            if !memberOf.isEmpty {
                relationGroup(
                    title: String(localized: "artist_profile_member_of"),
                    relations: memberOf,
                    groupKey: "memberOf",
                    systemImage: "person.2"
                )
            }
            if !externalLinks.isEmpty {
                externalLinksRow(externalLinks)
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

    private func partitionRelations(
        _ relations: [ArtistRelation],
        groupKey: String
    ) -> (matched: [MatchedRelationItem], unmatchedNames: [String]) {
        var matchedItems: [MatchedRelationItem] = []
        var unmatchedNames: [String] = []
        var seenFocusIDs = Set<String>()
        for (offset, relation) in relations.enumerated() {
            if let localArtist = matchedArtist(for: relation) {
                let baseFocusID = Self.relationFocusID(
                    group: groupKey,
                    relationID: relation.id
                )
                let focusID = seenFocusIDs.insert(baseFocusID).inserted
                    ? baseFocusID
                    : "\(baseFocusID):\(offset)"
                matchedItems.append(
                    MatchedRelationItem(
                        id: focusID,
                        relationName: relation.name,
                        artist: localArtist,
                        focusID: focusID
                    )
                )
            } else {
                unmatchedNames.append(relation.name)
            }
        }
        return (matchedItems, unmatchedNames)
    }

    @ViewBuilder
    private func relationGroup(
        title: String,
        relations: [ArtistRelation],
        groupKey: String,
        systemImage: String
    ) -> some View {
        let partitioned = partitionRelations(relations, groupKey: groupKey)
        if partitioned.matched.isEmpty {
            Text(verbatim: "\(title): \(partitioned.unmatchedNames.joined(separator: ", "))")
                .tvFont(.caption)
                .foregroundStyle(TVColor.textMuted)
                .lineLimit(2)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: title)
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textMuted)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(partitioned.matched) { item in
                            TVPillButton(
                                title: item.relationName,
                                systemImage: systemImage,
                                focusBinding: focusBinding,
                                focusID: item.focusID
                            ) {
                                onSelectArtist(item.focusID, item.artist)
                            }
                            .id(item.focusID)
                        }
                    }
                    .padding(.vertical, 8)
                    .padding(.horizontal, 4)
                }
                .focusSection()
                if !partitioned.unmatchedNames.isEmpty {
                    Text(verbatim: partitioned.unmatchedNames.joined(separator: ", "))
                        .tvFont(.caption)
                        .foregroundStyle(TVColor.textMuted)
                        .lineLimit(2)
                }
            }
        }
    }

    private func externalLinksRow(_ links: [ArtistExternalLink]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(links) { link in
                    TVPillButton(
                        title: Self.externalLinkTitle(link.kind),
                        systemImage: "qrcode"
                    ) {
                        presentedExternalLink = link
                    }
                }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 4)
        }
        .focusSection()
    }

    private func externalLinkQRCodeSheet(_ link: ArtistExternalLink) -> some View {
        VStack(spacing: 24) {
            VStack(spacing: 8) {
                Text(verbatim: Self.externalLinkTitle(link.kind))
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(TVColor.text)
                if let host = link.url.host(percentEncoded: false), !host.isEmpty {
                    Text(verbatim: host)
                        .tvFont(.caption)
                        .foregroundStyle(TVColor.textMuted)
                        .lineLimit(1)
                }
            }
            TVQRCode(content: link.url.absoluteString, size: 300)
            TVPillButton(
                title: String(localized: "done"),
                systemImage: "checkmark"
            ) {
                presentedExternalLink = nil
            }
        }
        .padding(48)
        .onExitCommand {
            presentedExternalLink = nil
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

/// 艺人详情页的附加区块：结构化档案与独立的相似艺人横排。
struct TVArtistDetailExtraSections: View {
    @Environment(TVStore.self) private var store
    let artist: TVArtist
    let albumTitles: [String]?
    var focusBinding: FocusState<String?>.Binding? = nil
    var onSelectArtist: (String, TVArtist) -> Void = { _, _ in }

    var body: some View {
        if store.scraperSettings.artistProfilesEnabled,
           ArtistMetadataStore.isEligibleArtist(artist.name) {
            TVArtistMetadataSectionView(
                artist: artist,
                albumTitles: albumTitles,
                focusBinding: focusBinding,
                onSelectArtist: onSelectArtist
            )
        }
        TVSimilarArtistsSectionView(
            artist: artist,
            focusBinding: focusBinding,
            onSelectArtist: onSelectArtist
        )
    }
}

/// Apple TV 艺人详情页的相似艺人横排：默认关闭，与「艺人档案」开关独立；
/// 开启后复用有界的 `SimilarArtistsService.matchingLibraryArtists`，并在禁用/离线/省流时避免联网。
struct TVSimilarArtistsSectionView: View {
    @Environment(TVStore.self) private var store
    @AppStorage(SimilarArtistsPreferences.enabledKey)
    private var isEnabled = SimilarArtistsPreferences.defaultEnabled

    let artist: TVArtist
    var focusBinding: FocusState<String?>.Binding? = nil
    var onSelectArtist: (String, TVArtist) -> Void = { _, _ in }
    var service: SimilarArtistsService = .shared
    var conditionsProvider: (@MainActor (Bool) -> SimilarArtistsNetworkConditions)? = nil

    private struct LoadTaskKey: Equatable {
        let artistID: String
        let artistName: String
        let conditions: SimilarArtistsNetworkConditions
        let catalogReadable: Bool
        let artistsRevision: UInt64
        let membershipRevision: UInt64
        let everythingRevision: UInt64
    }

    @State private var matchedArtists: [TVArtist] = []
    @State private var loadedArtistID = ""

    private var isEligible: Bool {
        SimilarArtistsPolicy.normalizedArtistName(artist.name) != nil
    }

    private var effectiveConditions: SimilarArtistsNetworkConditions {
        if let conditionsProvider {
            return conditionsProvider(isEnabled)
        }
        return SimilarArtistsService.currentNetworkConditions(isFeatureEnabled: isEnabled)
    }

    private var loadTaskKey: LoadTaskKey {
        let revisions = store.library.catalogHost?.revisions
        return LoadTaskKey(
            artistID: artist.id,
            artistName: artist.name,
            conditions: effectiveConditions,
            catalogReadable: revisions?.isReadable ?? false,
            artistsRevision: revisions?.artists ?? 0,
            membershipRevision: revisions?.membership ?? 0,
            everythingRevision: revisions?.everything ?? 0
        )
    }

    static func focusID(for artistID: String) -> String {
        "similarArtist:\(artistID)"
    }

    var body: some View {
        if isEnabled, isEligible {
            VStack(alignment: .leading, spacing: 0) {
                if loadedArtistID == artist.id, !matchedArtists.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        TVEyebrow(text: String(localized: "artist_similar_artists"))
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 24) {
                                ForEach(matchedArtists) { similar in
                                    let focusID = Self.focusID(for: similar.id)
                                    TVArtistCard(
                                        artist: similar,
                                        size: 168,
                                        action: { onSelectArtist(focusID, similar) },
                                        focusBinding: focusBinding,
                                        focusID: focusID,
                                        nameLineLimit: 2
                                    )
                                    .id(focusID)
                                    .accessibilityIdentifier("tv.artist.similar.\(similar.id)")
                                }
                            }
                            .padding(24)
                        }
                        .focusSection()
                    }
                    .padding(.bottom, 8)
                    .accessibilityIdentifier("tv.artist.similarSection")
                }
            }
            .task(id: loadTaskKey) {
                await loadSimilarArtists(for: loadTaskKey)
            }
        }
    }

    private func loadSimilarArtists(for taskKey: LoadTaskKey) async {
        if loadedArtistID != taskKey.artistID {
            matchedArtists = []
            loadedArtistID = taskKey.artistID
        }
        guard taskKey.conditions.isFeatureEnabled,
              let reader = store.library.readableCatalogReader else {
            matchedArtists = []
            return
        }
        let queryArtist = PrimuseKit.Artist(id: taskKey.artistID, name: taskKey.artistName)
        let matched = await service.matchingLibraryArtists(
            for: queryArtist,
            reader: reader,
            conditions: taskKey.conditions
        )
        guard !Task.isCancelled else { return }
        let mapper = TVArtistMapper()
        loadedArtistID = taskKey.artistID
        matchedArtists = matched.map { mapper.map($0) }
    }
}
#endif
