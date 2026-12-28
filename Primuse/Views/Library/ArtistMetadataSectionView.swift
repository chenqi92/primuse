import SwiftUI
import PrimuseKit

/// 艺人详情页的按需结构化档案（MusicBrainz 类型 / 出身地 / 年代 / 乐队成员 / 所属组合 / 外链 + Wikidata 维基百科链接）。
/// 仅在设置中开启「艺人档案」后显示，且仅在用户手动点击后联网请求；页面打开时只异步加载本地缓存。
struct ArtistMetadataSectionView: View {
    let artist: Artist
    let albums: [Album]?
    #if os(iOS)
    let tint: LibraryDetailTintStyle
    #endif

    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @Environment(ScraperSettingsStore.self) private var scraperSettings: ScraperSettingsStore?

    private struct FetchRequest: Equatable {
        let id: UUID
        let forceRefresh: Bool
    }

    private struct RelationMatchTaskKey: Equatable {
        let artistID: String
        let relationNames: [String]
        let catalogReadable: Bool
        let artistsRevision: UInt64
        let membershipRevision: UInt64
        let everythingRevision: UInt64
    }

    private struct ResolvedRelationArtists: Equatable {
        var artistID: String = ""
        var byKey: [String: Artist] = [:]
    }

    @State private var fetchRequest: FetchRequest?
    @State private var resolvedRelations = ResolvedRelationArtists()
    @State private var portraitImage: ArtistCommonsPortraitImage?

    private var store: ArtistMetadataStore { .shared }

    private var isFeatureEnabled: Bool {
        scraperSettings?.artistProfilesEnabled ?? false
    }

    private var record: ArtistMetadataRecord? {
        store.record(forArtistName: artist.name)
    }

    private var currentFetchGate: ArtistProfileFetchGate {
        ArtistMetadataPolicy.fetchGate(
            isFeatureEnabled: isFeatureEnabled,
            isOfflineMode: sourceManager.offlineModeState.isGlobalOffline,
            isNetworkUnavailable: !NetworkMonitor.shared.allowsAutomaticInternetRequests
                || NetworkPathState.isUnavailable
        )
    }

    private var relationMatchTaskKey: RelationMatchTaskKey {
        let names = record?.relations.map(\.name) ?? []
        guard !names.isEmpty else {
            return RelationMatchTaskKey(
                artistID: artist.id,
                relationNames: [],
                catalogReadable: false,
                artistsRevision: 0,
                membershipRevision: 0,
                everythingRevision: 0
            )
        }
        let revisions = library.catalogHost?.revisions
        return RelationMatchTaskKey(
            artistID: artist.id,
            relationNames: names,
            catalogReadable: revisions?.isReadable ?? false,
            artistsRevision: revisions?.artists ?? 0,
            membershipRevision: revisions?.membership ?? 0,
            everythingRevision: revisions?.everything ?? 0
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerRow
            cardContent
                .padding(cardPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(cardStyle)
        }
        #if os(iOS)
        .padding(.horizontal, 20)
        #endif
        .accessibilityIdentifier("artistDetail.profileSection")
        .task(id: artist.id) {
            await store.ensureLoaded()
        }
        .task(id: fetchRequest) {
            guard let request = fetchRequest, let loadedAlbums = albums else { return }
            defer { if fetchRequest == request { fetchRequest = nil } }
            let references = loadedAlbums.map { LibraryInsightSubject.AlbumReference(title: $0.title, year: $0.year) }
            _ = await store.fetchProfile(
                artistName: artist.name,
                albums: references,
                forceRefresh: request.forceRefresh,
                gate: currentFetchGate
            )
        }
        .task(id: relationMatchTaskKey) {
            let currentArtistID = artist.id
            let names = relationMatchTaskKey.relationNames
            guard !names.isEmpty, let reader = library.readableCatalogReader else {
                if resolvedRelations.artistID != currentArtistID || !resolvedRelations.byKey.isEmpty {
                    resolvedRelations = ResolvedRelationArtists(artistID: currentArtistID, byKey: [:])
                }
                return
            }
            let matched = await Self.resolveRelationArtists(
                names: names,
                excludingArtistID: currentArtistID,
                excludingArtistName: artist.name,
                reader: reader
            )
            guard !Task.isCancelled else { return }
            resolvedRelations = ResolvedRelationArtists(artistID: currentArtistID, byKey: matched)
        }
        .task(id: ArtistCommonsPortraitTaskKey(record: record)) {
            let hasHigherPrecedence = await ArtistFanartAssetLoader.shared.hasCachedPortrait(forArtistKey: artist.name)
            guard !hasHigherPrecedence else {
                portraitImage = nil
                return
            }
            let image = await ArtistCommonsPortraitView.cachedImage(for: ArtistCommonsPortraitTaskKey(record: record))
            guard !Task.isCancelled else { return }
            portraitImage = image
        }
    }

    @ViewBuilder
    private var cardContent: some View {
        if !store.hasLoadedDiskCache {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("artist_profile_loading")
                    .font(bodyFont)
                    .foregroundStyle(secondaryTextColor)
            }
        } else if let record, record.hasVisibleProfile {
            profileBody(record)
        } else {
            onDemandPlaceholder
        }
    }

    @ViewBuilder
    private func profileBody(_ record: ArtistMetadataRecord) -> some View {
        let facts = formattedFacts(for: record)
        let members = record.members
        let memberOf = record.memberOf
        let links = record.links

        VStack(alignment: .leading, spacing: 14) {
            if let shown = ArtistCommonsPortraitView.displayable(record.portrait, image: portraitImage) {
                ArtistCommonsPortraitView(
                    portrait: shown.portrait,
                    image: shown.image,
                    side: portraitSide,
                    font: .caption2,
                    color: secondaryTextColor
                )
            }
            if !facts.isEmpty {
                Text(verbatim: facts.joined(separator: " \u{00B7} "))
                    .font(bodyFont)
                    .foregroundStyle(primaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !members.isEmpty {
                relationsBlock(titleKey: "artist_profile_members", relations: members)
            }
            if !memberOf.isEmpty {
                relationsBlock(titleKey: "artist_profile_member_of", relations: memberOf)
            }
            if !links.isEmpty {
                linksRow(links)
            }
            if let failure = store.failure(forArtistName: artist.name) {
                Text(verbatim: failure)
                    .font(.caption)
                    .foregroundStyle(secondaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var onDemandPlaceholder: some View {
        VStack(alignment: .leading, spacing: 10) {
            if store.isLoading(artistName: artist.name) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("artist_profile_loading")
                        .font(bodyFont)
                        .foregroundStyle(secondaryTextColor)
                }
            } else {
                if let failure = store.failure(forArtistName: artist.name) {
                    Text(verbatim: failure)
                        .font(chipFont)
                        .foregroundStyle(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                } else if store.hasNotFoundResult(forArtistName: artist.name) {
                    Text("artist_profile_not_found")
                        .font(chipFont)
                        .foregroundStyle(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(alignment: .center, spacing: 12) {
                    Button {
                        let force = store.failure(forArtistName: artist.name) != nil
                            || store.hasNotFoundResult(forArtistName: artist.name)
                        fetchRequest = FetchRequest(id: UUID(), forceRefresh: force)
                    } label: {
                        Label("artist_profile_fetch", systemImage: "person.text.rectangle")
                            .font(chipFont)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(linkedChipBackground, in: Capsule())
                            .foregroundStyle(primaryTextColor)
                    }
                    .buttonStyle(.plain)
                    .disabled(albums == nil)
                    .accessibilityIdentifier("artistDetail.fetchProfileButton")

                    Text(verbatim: "MusicBrainz \u{00B7} Wikidata")
                        .font(.caption2)
                        .foregroundStyle(secondaryTextColor)
                }
            }
        }
    }

    private var headerRow: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("artist_profile_section")
                #if os(macOS)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(PMColor.text)
                #else
                .font(.title3.weight(.bold))
                #endif
            Spacer()
            if store.isLoading(artistName: artist.name) {
                ProgressView().controlSize(.small)
            } else if record?.hasVisibleProfile == true {
                Button {
                    fetchRequest = FetchRequest(id: UUID(), forceRefresh: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(secondaryTextColor)
                }
                .buttonStyle(.plain)
                .disabled(albums == nil)
                .accessibilityLabel(Text("artist_profile_refresh"))
            }
        }
    }

    private func relationsBlock(titleKey: LocalizedStringKey, relations: [ArtistRelation]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(titleKey)
                .font(labelFont)
                .foregroundStyle(secondaryTextColor)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(relations) { relation in
                        relationChip(relation)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func relationChip(_ relation: ArtistRelation) -> some View {
        let subtitle = relationSubtitle(relation)
        if let matched = matchedRelationArtist(for: relation.name), matched.id != artist.id {
            NavigationLink(value: matched) {
                HStack(spacing: 6) {
                    Image(systemName: relation.kind == .member ? "person.fill" : "person.3.fill")
                        .font(.caption2)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: matched.name)
                            .font(chipFont)
                            .lineLimit(1)
                        if let subtitle {
                            Text(verbatim: subtitle)
                                .font(.caption2)
                                .opacity(0.75)
                                .lineLimit(1)
                        }
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .opacity(0.65)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(linkedChipBackground, in: Capsule())
                .foregroundStyle(primaryTextColor)
            }
            .buttonStyle(.plain)
        } else {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: relation.name)
                    .font(chipFont)
                    .lineLimit(1)
                if let subtitle {
                    Text(verbatim: subtitle)
                        .font(.caption2)
                        .opacity(0.72)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(mutedChipBackground, in: Capsule())
            .foregroundStyle(secondaryTextColor)
        }
    }

    private func matchedRelationArtist(for name: String) -> Artist? {
        guard resolvedRelations.artistID == artist.id else { return nil }
        let key = ArtistIdentityPolicy.groupingKey(name)
        guard !key.isEmpty else { return nil }
        return resolvedRelations.byKey[key]
    }

    nonisolated static func resolveRelationArtists(
        names: [String],
        excludingArtistID: String,
        excludingArtistName: String,
        reader: LibraryCatalogReader
    ) async -> [String: Artist] {
        guard !names.isEmpty else { return [:] }
        let limit = min(names.count, LibraryCatalog.maxMatchingArtistCandidateLimit)
        do {
            let matched = try await reader.read { catalog in
                try catalog.matchingVisibleArtists(
                    candidateNames: names,
                    excludingArtistID: excludingArtistID,
                    excludingArtistName: excludingArtistName,
                    limit: limit
                )
            }
            var byKey: [String: Artist] = [:]
            byKey.reserveCapacity(matched.count)
            for item in matched {
                let key = ArtistIdentityPolicy.groupingKey(item.name)
                if !key.isEmpty, byKey[key] == nil {
                    byKey[key] = item
                }
            }
            return byKey
        } catch {
            return [:]
        }
    }

    private func linksRow(_ links: [ArtistExternalLink]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(links) { link in
                    Link(destination: link.url) {
                        Label(linkTitle(link.kind), systemImage: linkIcon(link.kind))
                            .font(chipFont)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(mutedChipBackground, in: Capsule())
                            .foregroundStyle(secondaryTextColor)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func formattedFacts(for record: ArtistMetadataRecord) -> [String] {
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
        if let span = record.lifeSpan, let formatted = formattedLifeSpan(span, type: record.entityType) {
            items.append(formatted)
        }
        return items
    }

    private func formattedLifeSpan(_ span: ArtistLifeSpan, type: ArtistEntityType?) -> String? {
        switch (span.beginYear, span.endYear) {
        case let (begin?, end?):
            return "\(begin) – \(end)"
        case let (begin?, nil):
            if span.ended { return begin }
            if type == .person {
                return String(format: String(localized: "artist_profile_born_format"), begin)
            }
            return String(format: String(localized: "artist_profile_active_since_format"), begin)
        case let (nil, end?):
            return "– \(end)"
        case (nil, nil):
            return nil
        }
    }

    private func relationSubtitle(_ relation: ArtistRelation) -> String? {
        if let first = relation.attributes.first, !first.isEmpty {
            return first
        }
        let span = ArtistLifeSpan(begin: relation.begin, end: relation.end, ended: relation.ended)
        if let begin = span.beginYear, let end = span.endYear {
            return "\(begin)–\(end)"
        }
        return span.beginYear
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

    private func linkTitle(_ kind: ArtistExternalLinkKind) -> String {
        switch kind {
        case .officialHomepage: String(localized: "artist_link_official_website")
        case .wikipedia: "Wikipedia"
        case .wikidata: "Wikidata"
        case .musicBrainz: "MusicBrainz"
        case .discogs: "Discogs"
        }
    }

    private func linkIcon(_ kind: ArtistExternalLinkKind) -> String {
        switch kind {
        case .officialHomepage: "globe"
        case .wikipedia: "book.closed"
        case .wikidata: "square.grid.2x2"
        case .musicBrainz: "music.note"
        case .discogs: "opticaldisc"
        }
    }

    private var cardStyle: ArtistMetadataCardStyle {
        #if os(iOS)
        ArtistMetadataCardStyle(tint: tint)
        #else
        ArtistMetadataCardStyle()
        #endif
    }

    #if os(macOS)
    private var bodyFont: Font { .system(size: 13, weight: .medium) }
    private var labelFont: Font { .system(size: 11.5, weight: .semibold) }
    private var chipFont: Font { .system(size: 12, weight: .medium) }
    private var cardPadding: CGFloat { 14 }
    private var portraitSide: CGFloat { 56 }
    private var primaryTextColor: Color { PMColor.text }
    private var secondaryTextColor: Color { PMColor.textMuted }
    private var linkedChipBackground: Color { PMColor.brand.opacity(0.16) }
    private var mutedChipBackground: Color { Color.primary.opacity(0.06) }
    #else
    private var bodyFont: Font { .subheadline.weight(.medium) }
    private var labelFont: Font { .caption.weight(.semibold) }
    private var chipFont: Font { .caption.weight(.medium) }
    private var cardPadding: CGFloat { 14 }
    private var portraitSide: CGFloat { 64 }
    private var primaryTextColor: Color { .primary }
    private var secondaryTextColor: Color { .secondary }
    private var linkedChipBackground: Color { .white.opacity(0.18) }
    private var mutedChipBackground: Color { .white.opacity(0.10) }
    #endif
}

private struct ArtistMetadataCardStyle: ViewModifier {
    #if os(iOS)
    let tint: LibraryDetailTintStyle
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        content.libraryDetailSection(tint: tint)
        #else
        content
            .background(PMColor.card.opacity(0.72), in: RoundedRectangle(cornerRadius: PMRadius.m, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: PMRadius.m, style: .continuous)
                    .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
            }
        #endif
    }
}

struct ArtistProfileSectionSlot: View {
    let artist: Artist
    let albums: [Album]?
    #if os(iOS)
    let tint: LibraryDetailTintStyle
    #endif

    @Environment(ScraperSettingsStore.self) private var scraperSettings: ScraperSettingsStore?

    var body: some View {
        if scraperSettings?.artistProfilesEnabled == true, ArtistMetadataStore.isEligibleArtist(artist.name) {
            #if os(iOS)
            ArtistMetadataSectionView(artist: artist, albums: albums, tint: tint)
            #else
            ArtistMetadataSectionView(artist: artist, albums: albums)
            #endif
        }
    }
}

struct ArtistProfilesSettingsRow: View {
    @Bindable var settings: ScraperSettingsStore

    var body: some View {
        #if os(macOS)
        MacSTRow(String(localized: "artist_profile_setting_title"), hint: String(localized: "artist_profile_setting_footer"), hintLineLimit: 4) {
            MacSTToggle(isOn: Binding(snapshot: settings.artistProfilesEnabled, set: { settings.artistProfilesEnabled = $0 }))
        }
        .settingsAnchor("scraping.artistProfiles")
        ArtistFanartSettingsRow()
        #else
        Toggle(isOn: $settings.artistProfilesEnabled) {
            SettingsInfoLabel("artist_profile_setting_title") {
                Text("artist_profile_setting_footer")
            }
        }
        .settingsAnchor("scraping.artistProfiles")
        ArtistFanartSettingsRow()
        #endif
    }
}
