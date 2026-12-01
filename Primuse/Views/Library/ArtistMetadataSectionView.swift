import SwiftUI
import PrimuseKit

/// 艺人详情页的结构化档案（MusicBrainz 类型 / 出身地 / 年代 / 乐队成员 / 所属乐队 / 外链）
/// 以及 Wikimedia Commons 肖像的许可署名。仅在有数据时占位，支持按需刷新。
struct ArtistMetadataSectionView: View {
    let artist: Artist
    let albums: [Album]
    #if os(iOS)
    let tint: LibraryDetailTintStyle
    #endif

    @Environment(MusicLibrary.self) private var library
    @State private var hasCachedWikimediaPortrait = false
    @State private var hasCachedFanartPortrait = false
    @State private var hasCachedCustomScraperPortrait = false
    @State private var scraperReloadToken: UInt = 0

    private var store: ArtistMetadataStore { .shared }

    private var record: ArtistMetadataRecord? {
        store.record(forArtistName: artist.name)
    }

    private var albumReferences: [LibraryInsightSubject.AlbumReference] {
        albums.map { .init(title: $0.title, year: $0.year) }
    }

    private var isEligibleForWikimediaPortrait: Bool {
        let resolution = library.artworkPresentation(for: .init(kind: .artist, id: artist.id)).resolution
        guard resolution == .automatic else { return false }
        guard artist.thumbnailPath?.isEmpty ?? true else { return false }
        return !library.artistHasAppleMusicSongs(artist.id)
    }

    private var loadTaskID: String {
        let customSources = ScraperSettings.load().enabledArtistSources
            .map { "\($0.id):\($0.priority)" }
            .joined(separator: ",")
        return "\(artist.id)#\(albums.count)#\(NetworkMonitor.shared.pathGeneration)#\(FanartTvSettingsStore.shared.revision)#\(customSources)#\(scraperReloadToken)"
    }

    var body: some View {
        Group {
            if let record, record.hasVisibleProfile {
                sectionBody(record)
            }
        }
        .task(id: loadTaskID) {
            let allowsNetwork = NetworkMonitor.shared.allowsAutomaticInternetRequests
                && !NetworkMonitor.shared.isConstrained
            await store.loadIfNeeded(
                artistID: artist.id,
                artistName: artist.name,
                albums: albumReferences,
                allowNetwork: allowsNetwork,
                fetchPortraitIfEligible: isEligibleForWikimediaPortrait
            )
            await refreshPortraitCacheState()
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidCache)) { _ in
            Task { await refreshPortraitCacheState() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidInvalidate)) { _ in
            Task { await refreshPortraitCacheState() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseScraperConfigDidChange)) { _ in
            scraperReloadToken &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseScraperSettingsDidChange)) { _ in
            scraperReloadToken &+= 1
        }
    }

    private func refreshPortraitCacheState() async {
        let wikimediaID = ArtistArtworkResolutionPolicy.wikimediaCacheID(artistID: artist.id)
        let fanartID = ArtistArtworkResolutionPolicy.fanartCacheID(artistID: artist.id)
        let customID = ArtistArtworkResolutionPolicy.customScraperCacheID(artistID: artist.id)
        hasCachedWikimediaPortrait = await MetadataAssetStore.shared.cachedArtistImage(forArtistID: wikimediaID) != nil
        hasCachedFanartPortrait = await MetadataAssetStore.shared.cachedArtistImage(forArtistID: fanartID) != nil
        hasCachedCustomScraperPortrait = await MetadataAssetStore.shared.cachedArtistImage(forArtistID: customID) != nil
    }

    @ViewBuilder
    private func sectionBody(_ record: ArtistMetadataRecord) -> some View {
        let facts = formattedFacts(for: record)
        let members = record.members
        let memberOf = record.memberOf
        let links = record.links
        let customBio = record.customBiography?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasBio = customBio?.isEmpty == false
        let attribution = isEligibleForWikimediaPortrait
            && hasCachedWikimediaPortrait
            && !hasCachedFanartPortrait
            && !hasCachedCustomScraperPortrait
            ? record.portrait
            : nil

        if !facts.isEmpty || hasBio || !members.isEmpty || !memberOf.isEmpty || !links.isEmpty || attribution != nil {
            VStack(alignment: .leading, spacing: 14) {
                headerRow
                VStack(alignment: .leading, spacing: 14) {
                    if !facts.isEmpty {
                        Text(verbatim: facts.joined(separator: " \u{00B7} "))
                            .font(bodyFont)
                            .foregroundStyle(primaryTextColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let customBio, !customBio.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: customBio)
                                .font(bodyFont)
                                .foregroundStyle(primaryTextColor)
                                .lineLimit(6)
                                .fixedSize(horizontal: false, vertical: true)
                            if let sourceName = record.customBiographySourceName, !sourceName.isEmpty {
                                Text(verbatim: String(format: String(localized: "artist_profile_biography_source_format"), sourceName))
                                    .font(.caption)
                                    .foregroundStyle(secondaryTextColor)
                            }
                        }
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
                    if let attribution {
                        portraitAttributionRow(attribution)
                    }
                }
                .padding(cardPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(cardStyle)
            }
            #if os(iOS)
            .padding(.horizontal, 20)
            #endif
            .accessibilityIdentifier("artistDetail.profileSection")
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
            } else {
                Button {
                    Task {
                        _ = await store.refresh(
                            artistID: artist.id,
                            artistName: artist.name,
                            albums: albumReferences,
                            fetchPortrait: isEligibleForWikimediaPortrait
                        )
                        await refreshPortraitCacheState()
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(secondaryTextColor)
                }
                .buttonStyle(.plain)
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
        if let matched = library.visibleArtist(named: relation.name), matched.id != artist.id {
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

    private func portraitAttributionRow(_ attribution: ArtistPortraitAttribution) -> some View {
        let text: String = if let author = attribution.author, !author.isEmpty {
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
        return Link(destination: attribution.sourcePageURL) {
            Label(text, systemImage: "photo")
                .font(.caption2)
                .foregroundStyle(secondaryTextColor)
                .lineLimit(2)
        }
        .buttonStyle(.plain)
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
        case .bandcamp: "Bandcamp"
        }
    }

    private func linkIcon(_ kind: ArtistExternalLinkKind) -> String {
        switch kind {
        case .officialHomepage: "globe"
        case .wikipedia: "book.closed"
        case .wikidata: "square.grid.2x2"
        case .musicBrainz: "music.note"
        case .discogs: "opticaldisc"
        case .bandcamp: "waveform"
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
    private var primaryTextColor: Color { PMColor.text }
    private var secondaryTextColor: Color { PMColor.textMuted }
    private var linkedChipBackground: Color { PMColor.brand.opacity(0.16) }
    private var mutedChipBackground: Color { Color.primary.opacity(0.06) }
    #else
    private var bodyFont: Font { .subheadline.weight(.medium) }
    private var labelFont: Font { .caption.weight(.semibold) }
    private var chipFont: Font { .caption.weight(.medium) }
    private var cardPadding: CGFloat { 14 }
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
