#if os(tvOS)
import SwiftUI
import PrimuseKit

extension TVSearchView {
    static let enableServerSearchFocusID = "serverSearch:enable"
    static let retryServerSearchFocusID = "serverSearch:retry"

    static func serverSearchAlbumFocusID(_ hit: ServerSearchAlbumHit) -> String {
        "serverAlbum:" + hit.id
    }

    var hasSearchableServerSource: Bool {
        ServerSearchAvailabilityPolicy.hasSearchableSource(in: store.sourcesStore.sources)
    }

    var serverSearchActive: Bool {
        ServerSearchAvailabilityPolicy.isEnabled(
            featureEnabled: serverSearchEnabled,
            sourceOverridesRawValue: serverSearchSourceOverrides,
            sources: store.sourcesStore.sources
        )
    }

    var serverSearchResults: [ServerSearchHit] {
        serverSearchActive ? serverSearch.hits : []
    }

    var serverSearchAlbumResults: [ServerSearchAlbumHit] {
        serverSearchActive ? serverSearch.albumHits : []
    }

    func performTVServerSearch(_ query: String) {
        guard serverSearchActive else {
            serverSearch.clear()
            return
        }
        serverSearch.search(
            query,
            store: store,
            featureEnabled: serverSearchEnabled,
            sourceOverridesRawValue: serverSearchSourceOverrides
        )
    }

    var serverSearchShowsFailure: Bool {
        serverSearchActive
            && serverSearch.hasCompletedQuery
            && !serverSearch.isSearching
            && serverSearchResults.isEmpty
            && serverSearchAlbumResults.isEmpty
            && serverSearch.failedSourceCount > 0
    }

    var enableServerSearchPrompt: some View {
        TVFocusButton(
            radius: 16,
            scale: 1.0,
            lift: 0,
            action: {
                let nextOverrides = ServerSearchFeatureSettings.enablingAllSearchableSources(
                    for: store.sourcesStore.sources,
                    in: serverSearchSourceOverrides
                )
                serverSearchSourceOverrides = nextOverrides
                serverSearchEnabled = true
                serverSearch.search(
                    trimmed,
                    store: store,
                    featureEnabled: true,
                    sourceOverridesRawValue: nextOverrides
                )
            }
        ) { focused in
            HStack(spacing: 18) {
                Image(systemName: "server.rack")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(focused ? TVColor.text : TVColor.brand)
                Text(PMString("search_enable_server_search"))
                    .tvFont(.cardTitle, weight: focused ? .bold : .medium)
                    .foregroundStyle(TVColor.text)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                focused ? TVColor.surfaceStrong : TVColor.surface,
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
        }
        .focused($focusedResultID, equals: Self.enableServerSearchFocusID)
        .padding(.horizontal, 14)
    }

    var retryServerSearchCard: some View {
        TVFocusButton(
            radius: 16,
            scale: 1.0,
            lift: 0,
            action: {
                serverSearch.search(
                    trimmed,
                    store: store,
                    featureEnabled: serverSearchEnabled,
                    sourceOverridesRawValue: serverSearchSourceOverrides
                )
            }
        ) { focused in
            HStack(spacing: 18) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(focused ? TVColor.text : Color.red)
                Text(verbatim: serverSearch.lastErrorMessage ?? "")
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textFaint)
                    .lineLimit(1)
                Spacer(minLength: 12)
                Text(String(localized: "retry"))
                    .tvFont(.cardTitle, weight: focused ? .bold : .medium)
                    .foregroundStyle(TVColor.text)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                focused ? TVColor.surfaceStrong : TVColor.surface,
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
        }
        .focused($focusedResultID, equals: Self.retryServerSearchFocusID)
        .padding(.horizontal, 14)
    }

    func cancelServerAlbum() {
        pendingServerAlbum?.task.cancel()
        pendingServerAlbum = nil
    }

    func openTrackPlayer() {
        cancelServerAlbum()
        openPlayer()
    }

    private func playServerAlbum(_ album: ServerSearchAlbumHit) {
        let focusID = Self.serverSearchAlbumFocusID(album)
        guard pendingServerAlbum?.focusID != focusID else { return }
        cancelServerAlbum()
        let task = Task { @MainActor in
            guard !Task.isCancelled else { return }
            let started = await store.playServerSearchAlbumHit(album)
            guard !Task.isCancelled, pendingServerAlbum?.focusID == focusID else { return }
            pendingServerAlbum = nil
            if started { openPlayer() }
        }
        pendingServerAlbum = (focusID, task)
    }

    var serverSearchAlbumCarousel: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 18) {
                ForEach(serverSearchAlbumResults) { album in
                    TVServerSearchAlbumCard(
                        album: album,
                        focusedResultID: $focusedResultID,
                        focusID: Self.serverSearchAlbumFocusID(album),
                        pending: pendingServerAlbum?.focusID == Self.serverSearchAlbumFocusID(album),
                        action: { playServerAlbum(album) }
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 18)
        }
    }

    var serverSearchList: some View {
        let hits = serverSearchResults
        return LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(EnumeratedRows(hits), id: \.element.id) { index, hit in
                TVServerSearchRow(
                    hit: hit,
                    allHits: hits,
                    ordinal: index + 1,
                    largestOrdinal: hits.count,
                    focusedResultID: $focusedResultID,
                    focusID: Self.serverSearchFocusID(hit),
                    action: openTrackPlayer
                )
            }
        }
    }
}

private struct TVServerSearchAlbumCard: View {
    let album: ServerSearchAlbumHit
    @FocusState.Binding var focusedResultID: String?
    let focusID: String
    let pending: Bool
    let action: () -> Void

    var body: some View {
        let subtitle = [album.artistName, album.sourceName]
            .compactMap { value -> String? in
                let text = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return text.isEmpty ? nil : text
            }
            .joined(separator: " · ")
        VStack(alignment: .leading, spacing: 10) {
            Button(action: action) {
                TVArtworkView(
                    coverKey: "",
                    artist: album.artistName ?? "",
                    album: album.title,
                    songID: album.id,
                    coverRef: album.coverArtReference,
                    tint: TVColor.brand,
                    tint2: .black,
                    glyph: "♪",
                    size: 180,
                    radius: 10
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    if pending {
                        ProgressView().padding(12).background(.regularMaterial, in: Circle())
                            .allowsHitTesting(false)
                    }
                }
            }
            .buttonStyle(.card)
            .focused($focusedResultID, equals: focusID)
            .accessibilityLabel(Text(verbatim: album.title))

            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: album.title)
                    .tvFont(.cardTitle)
                    .foregroundStyle(TVColor.text)
                    .lineLimit(1)
                if !subtitle.isEmpty {
                    Text(verbatim: subtitle)
                        .tvFont(.caption)
                        .foregroundStyle(TVColor.textFaint)
                        .lineLimit(1)
                }
            }
            .frame(width: 180, alignment: .leading)
        }
        .frame(width: 180, alignment: .leading)
    }
}

/// 媒体服务器实时搜索到的未入库曲目行。点击直接流式起播。
struct TVServerSearchRow: View {
    @Environment(TVStore.self) private var store
    let hit: ServerSearchHit
    let allHits: [ServerSearchHit]
    let ordinal: Int
    let largestOrdinal: Int
    @FocusState.Binding var focusedResultID: String?
    let focusID: String
    var action: () -> Void = {}

    var body: some View {
        let song = hit.song
        let subtitle = [song.artistName, song.albumTitle]
            .compactMap { value -> String? in
                let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return trimmed.isEmpty ? nil : trimmed
            }
            .joined(separator: " · ")
        TVFocusButton(radius: 10, scale: 1.0, lift: 0,
                      action: { store.playServerSearchHit(hit, in: allHits); action() }) { focused in
            HStack(spacing: 16) {
                TVArtworkView(
                    coverKey: "",
                    artist: song.artistName ?? "",
                    album: song.albumTitle ?? "",
                    songID: song.id,
                    coverRef: song.coverArtFileName,
                    tint: TVColor.brand,
                    tint2: .black,
                    glyph: "♪",
                    size: 56,
                    radius: 6
                )
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        TVSongOrdinal(number: ordinal, largestNumber: largestOrdinal)
                        Text(verbatim: song.title).tvFont(.cardTitle)
                            .foregroundStyle(TVColor.text).lineLimit(1)
                    }
                    if !subtitle.isEmpty {
                        Text(verbatim: subtitle)
                            .tvFont(.caption).foregroundStyle(TVColor.textFaint).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Text(verbatim: hit.sourceName)
                    .tvFont(.meta, weight: .semibold)
                    .foregroundStyle(TVColor.textMuted)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(TVColor.surface, in: Capsule())
                Image(systemName: "play.fill").tvFont(.caption).foregroundStyle(TVColor.textFaint)
            }
            .padding(14).frame(maxWidth: .infinity)
            .background(focused ? TVColor.surfaceStrong : TVColor.surfaceSubtle)
        }
        .focused($focusedResultID, equals: focusID)
        .accessibilityLabel(Text(subtitle.isEmpty ? song.title : "\(song.title) · \(subtitle)"))
    }
}
#endif
