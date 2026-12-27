import PrimuseKit
import SwiftUI

struct PersistedHomeAlbumTile: Codable, Sendable {
    let albumID: String
    let artworkSongID: String?
    var preview: Album? = nil

    func startupAlbum(representedBy song: Song?, showsExternal: Bool) -> Album? {
        guard let song, song.albumID == albumID, showsExternal || song.isExternal != true,
              let preview, preview.id == albumID, preview.sourceID == nil || preview.sourceID == song.sourceID else { return nil }
        return preview
    }
}

enum HomeLibraryPage: Hashable {
    case recentAlbum(String)
    case recentlyAddedAlbums
    case recentlyAddedSongs
    case recentlyPlayed
    case topArtists
    case playlists
    case quickAccess
    case musicVideos
}

struct PersistedHomeRecommendation: Codable, Sendable {
    let songID: String
    let score: Double
    let reasons: [String]
}

struct RecentlyAddedAlbumsView: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(\.pmHeightClass) private var heightClass
    @State private var albums: [Album] = []
    @State private var isPrepared = false
    @State private var query = ""
    @AppStorage(RecentlyAddedAlbumPolicy.showsExternalAlbumsKey) private var showsExternalAlbums = false

    private var filteredAlbums: [Album] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return albums }
        return albums.filter {
            $0.title.localizedCaseInsensitiveContains(text)
                || ($0.artistName?.localizedCaseInsensitiveContains(text) ?? false)
        }
    }

    var body: some View {
        ScrollView {
            if !isPrepared {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 200)
            } else if albums.isEmpty {
                EmptyStateView(titleKey: "no_albums", descriptionKey: "no_albums_desc", systemImage: "square.stack")
            } else if filteredAlbums.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                // 手机横屏与资料库的专辑网格用同一档列宽，一屏能看到一行半以上。
                LazyVGrid(
                    columns: [GridItem(
                        .adaptive(minimum: heightClass.value(150, compact: 100)),
                        spacing: 16,
                        alignment: .top
                    )],
                    spacing: heightClass.value(20, compact: 14)
                ) {
                    // 走首页导航栈上的 Album 目的地,和资料库的专辑网格一样从卡片放大展开。
                    ForEach(filteredAlbums) { album in
                        NavigationLink(value: album) {
                            AlbumCardView(album: album, showsSongCount: true, usesCoverZoomSource: true)
                        }
                        .buttonStyle(.pmPressable)
                        .contextMenu { Toggle("home_show_preview_albums", isOn: $showsExternalAlbums) }
                    }
                }
                .padding(20)
            }
        }
        #if os(iOS)
        .navigationTitle(HomeDiscoveryText.string("recent_albums"))
        .scrollDismissesKeyboard(.immediately)
        .searchable(text: $query, prompt: Text("filter_albums_placeholder"))
        .toolbar {
            Menu {
                Toggle("home_show_preview_albums", isOn: $showsExternalAlbums)
            } label: { Image(systemName: "line.3.horizontal.decrease") }
            .accessibilityLabel(Text("home_show_preview_albums"))
        }
        #endif
        .task(id: "\(library.catalogHost?.revisions.everything ?? 0)-\(library.searchRevision)-\(showsExternalAlbums)") {
            let includesExternal = showsExternalAlbums
            guard let sorted = await library.untilTheCatalogAnswers({
                await Self.read(library, includesExternal: includesExternal)
            }) else { return }
            albums = sorted
            isPrepared = true
        }
    }

    /// 曲库这会儿读不出来时为 nil:不当成没有专辑,也不拿空的换掉已经摆着的。
    static func read(_ library: MusicLibrary, includesExternal: Bool) async -> [Album]? {
        guard let reader = PlaybackCatalogAccess.reader(for: library) else { return nil }
        return try? await reader.read { catalog -> [Album] in
            let keys = try catalog.recentlyAddedAlbumBrowseKeys(
                scope: .gathered, includingExternalSongs: includesExternal
            ).keys
            return try catalog.albums(keys: keys.prefix(LibraryScale.maxMaterializedRows), visibleCounts: true)
        }
    }
}
