import SwiftUI
import PrimuseKit

extension SearchView {
    var hasSearchableServerSource: Bool {
        ServerSearchAvailabilityPolicy.hasSearchableSource(
            in: sourcesStore.sources,
            disabledSourceIDs: library.disabledSourceIDs
        )
    }

    var serverSearchActive: Bool {
        isUnscopedSearch && ServerSearchAvailabilityPolicy.isEnabled(
            featureEnabled: serverSearchEnabled,
            sourceOverridesRawValue: serverSearchSourceOverrides,
            sources: sourcesStore.sources,
            disabledSourceIDs: library.disabledSourceIDs
        )
    }

    var visibleServerSearchHits: [ServerSearchHit] {
        serverSearchActive ? serverSearch.hits : []
    }

    var visibleServerSearchAlbumHits: [ServerSearchAlbumHit] {
        serverSearchActive ? serverSearch.albumHits : []
    }

    var visibleServerSearchTotalCount: Int {
        visibleServerSearchHits.count + visibleServerSearchAlbumHits.count
    }

    var canOfferInlineServerSearch: Bool {
        isUnscopedSearch
            && hasSearchableServerSource
            && !serverSearchActive
            && !ServerSearchFeatureSettings.hasExplicitDisableDecision(
                overridesRawValue: serverSearchSourceOverrides
            )
            && !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var serverSearchShowsFailure: Bool {
        serverSearchActive
            && serverSearch.hasCompletedQuery
            && !serverSearch.isSearching
            && visibleServerSearchTotalCount == 0
            && serverSearch.failedSourceCount > 0
    }

    var showsServerSearchSection: Bool {
        serverSearchActive || canOfferInlineServerSearch
    }

    var serverSearchHasActiveStatusContent: Bool {
        (serverSearchActive && serverSearch.isSearching) || serverSearchShowsFailure
    }

    var serverSearchShowsStatusCard: Bool {
        serverSearchHasActiveStatusContent || canOfferInlineServerSearch
    }

    var serverSearchHasVisibleSectionContent: Bool {
        visibleServerSearchTotalCount > 0 || serverSearchShowsStatusCard
    }

    func performServerSearch(query: String) {
        guard serverSearchActive else {
            serverSearch.clear()
            return
        }
        serverSearch.search(
            query: query,
            sources: sourcesStore.sources,
            disabledSourceIDs: library.disabledSourceIDs,
            featureEnabled: serverSearchEnabled,
            sourceOverridesRawValue: serverSearchSourceOverrides,
            library: library,
            sourceManager: sourceManager
        )
    }

    func retryServerSearch() {
        noteTappedRowBecomesServerHits()
        performServerSearch(query: searchText)
    }

    /// 点过的「打开服务器搜索」「重试」这一行先变成转圈，再原地换成服务器搜到的歌，一点就播；多久搜到不一定，到了再说一次。
    private func noteTappedRowBecomesServerHits() {
        TapTargetReplacement.note(reusesTappedView: true)
        serverSearch.onNextHits = { TapTargetReplacement.note() }
    }

    func enableAndRunServerSearch() {
        let nextOverrides = ServerSearchFeatureSettings.enablingAllSearchableSources(
            for: sourcesStore.sources,
            in: serverSearchSourceOverrides
        )
        serverSearchSourceOverrides = nextOverrides
        serverSearchEnabled = true
        noteTappedRowBecomesServerHits()
        guard isUnscopedSearch, hasSearchableServerSource else { return }
        serverSearch.search(
            query: searchText,
            sources: sourcesStore.sources,
            disabledSourceIDs: library.disabledSourceIDs,
            featureEnabled: true,
            sourceOverridesRawValue: nextOverrides,
            library: library,
            sourceManager: sourceManager
        )
    }

    @ViewBuilder
    var serverSearchSection: some View {
        let hits = visibleServerSearchHits
        let albums = visibleServerSearchAlbumHits
        if !hits.isEmpty || !albums.isEmpty || serverSearchShowsStatusCard {
            Section {
                if !serverSearchActive, canOfferInlineServerSearch {
                    Button(action: enableAndRunServerSearch) {
                        HStack(spacing: 10) {
                            Image(systemName: "server.rack")
                                .foregroundStyle(Color.accentColor)
                            Text("search_enable_server_search")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else if hits.isEmpty, albums.isEmpty, serverSearch.isSearching {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("search_server_searching")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                } else if serverSearchShowsFailure {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                        Text(verbatim: serverSearch.lastErrorMessage ?? "")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 8)
                        Button("retry", action: retryServerSearch)
                            .font(.caption.weight(.medium))
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    .padding(.vertical, 4)
                } else {
                    if !albums.isEmpty {
                        serverSearchAlbumStrip(albums)
                            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    }
                    ForEach(EnumeratedRows(hits), id: \.element.id) { index, hit in
                        serverSearchRow(hit, number: index + 1)
                    }
                }
            } header: {
                if focusedResultSection != .serverSearch {
                    Label("search_section_server", systemImage: "server.rack")
                }
            }
        }
    }

    private func serverSearchAlbumStrip(_ albums: [ServerSearchAlbumHit]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(albums) { album in
                    NavigationLink(value: ServerAlbumCompletionService.catalogAlbum(for: album)) {
                        VStack(alignment: .leading, spacing: 6) {
                            CachedArtworkView(
                                coverRef: album.coverArtReference,
                                songID: album.id,
                                size: 112,
                                cornerRadius: 8,
                                sourceID: album.sourceID
                            )
                            Text(verbatim: album.title)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(verbatim: serverSearchAlbumSubtitle(for: album))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .frame(width: 112, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu { serverSearchAlbumMenu(album) }
                }
            }
        }
    }

    func serverSearchRow(_ hit: ServerSearchHit, number: Int) -> some View {
        let song = hit.song
        let isCurrent = player.currentSong?.id == song.id
        let subtitle = serverSearchSubtitle(for: hit)
        return HStack(spacing: 8) {
            Button {
                playServerSearchHit(hit)
            } label: {
                HStack(spacing: 12) {
                    CachedArtworkView(
                        coverRef: song.coverArtFileName,
                        songID: song.id,
                        size: 44,
                        cornerRadius: 6,
                        sourceID: song.sourceID,
                        filePath: song.filePath,
                        fileFormat: song.fileFormat
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            SongRowTrackNumber(number: number, largestNumber: visibleServerSearchHits.count)
                            Text(verbatim: song.title)
                                .font(.subheadline)
                                .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                                .lineLimit(1)
                        }
                        if !subtitle.isEmpty {
                            Text(verbatim: subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    if song.duration > 0 {
                        Text(verbatim: song.duration.formattedDuration)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                serverSearchHitMenu(hit)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("a11y_more_actions")
        }
        .contextMenu { serverSearchHitMenu(hit) }
    }

    @ViewBuilder
    func serverSearchHitMenu(_ hit: ServerSearchHit) -> some View {
        Button {
            insertServerSearchHitNext(hit)
        } label: {
            Label(String(localized: "insert_next"), systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        Button {
            appendServerSearchHitToQueue(hit)
        } label: {
            Label(String(localized: "add_to_queue"), systemImage: "text.line.last.and.arrowtriangle.forward")
        }
    }

    @ViewBuilder
    func serverSearchAlbumMenu(_ album: ServerSearchAlbumHit) -> some View {
        Button {
            playServerSearchAlbum(album)
        } label: {
            Label(String(localized: "play"), systemImage: "play")
        }
        Button {
            appendServerSearchAlbumToQueue(album)
        } label: {
            Label(String(localized: "add_to_queue"), systemImage: "text.line.last.and.arrowtriangle.forward")
        }
    }

    func serverSearchSubtitle(for hit: ServerSearchHit) -> String {
        [
            hit.song.artistName,
            hit.song.albumTitle,
            hit.sourceName,
        ]
        .compactMap { value -> String? in
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        .joined(separator: " · ")
    }

    func serverSearchAlbumSubtitle(for album: ServerSearchAlbumHit) -> String {
        [
            album.artistName,
            album.sourceName,
        ]
        .compactMap { value -> String? in
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        .joined(separator: " · ")
    }

    func playServerSearchHit(_ hit: ServerSearchHit) {
        let index = visibleServerSearchHits.firstIndex(where: { $0.id == hit.id })
        let queue = index == nil ? [hit.song] : visibleServerSearchHits.map(\.song)
        library.searchFavorites.register(queue, sources: sourcesStore)
        addRecentSearch(searchText)
        Task { await player.play(queue: queue, startingAt: index ?? 0, startsAtChosenSong: true) }
    }

    func playServerSearchAlbum(_ album: ServerSearchAlbumHit) {
        addRecentSearch(searchText)
        Task {
            let songs = await serverSearch.fetchAlbumSongs(
                for: album,
                sources: sourcesStore.sources,
                sourceManager: sourceManager
            )
            guard !songs.isEmpty else { return }
            library.searchFavorites.register(songs, sources: sourcesStore)
            await player.play(queue: songs, startingAt: 0, startsAtChosenSong: true)
        }
    }

    func appendServerSearchAlbumToQueue(_ album: ServerSearchAlbumHit) {
        Task {
            let songs = await serverSearch.fetchAlbumSongs(
                for: album,
                sources: sourcesStore.sources,
                sourceManager: sourceManager
            )
            guard !songs.isEmpty else { return }
            library.searchFavorites.register(songs, sources: sourcesStore)
            player.appendToQueue(songs)
            QueueReceipt.announce(.last, systemImage: "text.line.last.and.arrowtriangle.forward")
        }
    }

    func insertServerSearchHitNext(_ hit: ServerSearchHit) {
        guard player.insertNextInQueue([hit.song]) != nil else { return }
        library.searchFavorites.register([hit.song], sources: sourcesStore)
        QueueReceipt.announce(.next, systemImage: "text.line.first.and.arrowtriangle.forward")
    }

    func appendServerSearchHitToQueue(_ hit: ServerSearchHit) {
        library.searchFavorites.register([hit.song], sources: sourcesStore)
        player.appendToQueue([hit.song])
        QueueReceipt.announce(.last, systemImage: "text.line.last.and.arrowtriangle.forward")
    }

    #if os(macOS)
    nonisolated static let serverAlbumCardWidth: CGFloat = 132
    nonisolated static let serverAlbumCardSpacing: CGFloat = 14

    nonisolated static func serverAlbumFitCount(forWidth width: CGFloat) -> Int {
        max(1, Int((max(0, width) + serverAlbumCardSpacing) / (serverAlbumCardWidth + serverAlbumCardSpacing)))
    }

    @ViewBuilder
    func macServerSearchBlock(width: CGFloat, besideTopMatch: Bool) -> some View {
        let hits = visibleServerSearchHits
        let albums = visibleServerSearchAlbumHits
        let columns = SearchResultPageLayout.columnCount(for: Double(width))
        let limit = SearchResultPageLayout.previewCount(
            for: .serverSearch,
            innerColumns: columns,
            besideTopMatch: besideTopMatch
        )
        let shown = Array(hits.prefix(limit))
        let albumFits = Self.serverAlbumFitCount(forWidth: width)
        VStack(alignment: .leading, spacing: 10) {
            macBlockHeader(
                "search_section_server",
                systemImage: "server.rack",
                seeAll: (hits.count > shown.count || albums.count > albumFits) ? .serverSearch : nil
            )
            if !serverSearchActive, canOfferInlineServerSearch {
                macServerSearchEnableCard
            } else if shown.isEmpty, albums.isEmpty, serverSearch.isSearching {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("search_server_searching")
                        .font(.system(size: 11.5))
                        .foregroundStyle(PMColor.textMuted)
                }
                .padding(.vertical, 6)
            } else if serverSearchShowsFailure {
                macServerSearchFailureCard
            } else {
                if !albums.isEmpty {
                    macServerSearchAlbumRow(albums, width: width, showsAll: false)
                }
                if !shown.isEmpty {
                    macColumns(shown, columns: columns, spacing: 18, rowSpacing: 2) { index, hit in
                        macServerSearchRow(hit, ordinal: index + 1, largestOrdinal: hits.count)
                    }
                }
            }
        }
    }

    func macServerSearchSection(showsAllResults: Bool = false) -> some View {
        let hits = showsAllResults ? visibleServerSearchHits : Array(visibleServerSearchHits.prefix(6))
        let albums = visibleServerSearchAlbumHits
        return VStack(alignment: .leading, spacing: 10) {
            macSectionLabel("search_section_server")
            if !serverSearchActive, canOfferInlineServerSearch {
                macServerSearchEnableCard
            } else if hits.isEmpty, albums.isEmpty, serverSearch.isSearching {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("search_server_searching")
                        .font(.system(size: 11.5))
                        .foregroundStyle(PMColor.textMuted)
                }
                .padding(.vertical, 6)
            } else if serverSearchShowsFailure {
                macServerSearchFailureCard
            } else {
                if !albums.isEmpty {
                    macServerSearchAlbumRow(albums, width: 720, showsAll: showsAllResults)
                }
                if !hits.isEmpty {
                    LazyVStack(spacing: 2) {
                        ForEach(EnumeratedRows(hits), id: \.element.id) { index, hit in
                            macServerSearchRow(hit, ordinal: index + 1, largestOrdinal: hits.count)
                        }
                    }
                }
            }
        }
    }

    private var macServerSearchEnableCard: some View {
        Button(action: enableAndRunServerSearch) {
            HStack(spacing: 10) {
                Image(systemName: "server.rack")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(PMColor.brand)
                Text("search_enable_server_search")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(PMColor.text)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(PMColor.textFaint)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .pmCard(cornerRadius: 8)
            .frame(maxWidth: 480, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var macServerSearchFailureCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(PMColor.bad)
            Text(verbatim: serverSearch.lastErrorMessage ?? "")
                .font(.system(size: 11.5))
                .foregroundStyle(PMColor.textMuted)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button("retry", action: retryServerSearch)
                .font(.system(size: 11.5, weight: .medium))
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .pmCard(cornerRadius: 8)
        .frame(maxWidth: 680, alignment: .leading)
    }

    private func macServerSearchAlbumRow(_ albums: [ServerSearchAlbumHit], width: CGFloat, showsAll: Bool) -> some View {
        let cardWidth = Self.serverAlbumCardWidth
        let spacing = Self.serverAlbumCardSpacing
        let fits = Self.serverAlbumFitCount(forWidth: width)
        let shown = showsAll ? albums : Array(albums.prefix(fits))
        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: spacing) {
                ForEach(shown) { @Sendable album in LazyItemCell {
                    NavigationLink(value: ServerAlbumCompletionService.catalogAlbum(for: album)) {
                        VStack(alignment: .leading, spacing: 6) {
                            CachedArtworkView(
                                coverRef: album.coverArtReference,
                                songID: album.id,
                                size: cardWidth,
                                cornerRadius: 8,
                                sourceID: album.sourceID
                            )
                            Text(verbatim: album.title)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(PMColor.text)
                                .lineLimit(1)
                            Text(verbatim: serverSearchAlbumSubtitle(for: album))
                                .font(.system(size: 10.5))
                                .foregroundStyle(PMColor.textFaint)
                                .lineLimit(1)
                        }
                        .frame(width: cardWidth, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu { serverSearchAlbumMenu(album) }
                } }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
        }
    }

    func macServerSearchRow(_ hit: ServerSearchHit, ordinal: Int, largestOrdinal: Int) -> some View {
        let song = hit.song
        let isCurrent = player.currentSong?.id == song.id
        let subtitle = serverSearchSubtitle(for: hit)
        return Button {
            playServerSearchHit(hit)
        } label: {
            HStack(spacing: 10) {
                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: 36,
                    cornerRadius: 6,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat
                )
                VStack(alignment: .leading, spacing: 2) {
                    SongRowNumberedTitle(number: ordinal, title: song.title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(isCurrent ? PMColor.brand : PMColor.text)
                        .lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(verbatim: subtitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(PMColor.textFaint)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if song.duration > 0 {
                    Text(verbatim: song.duration.formattedDuration)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(PMColor.textFaint)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .pmRowBackground(cornerRadius: 6)
        }
        .buttonStyle(.plain)
        .contextMenu { serverSearchHitMenu(hit) }
    }
    #endif
}
