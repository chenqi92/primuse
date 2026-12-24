import PrimuseKit
import SwiftUI

/// 「添加歌曲」里能点开挑歌的一项:歌单、智能歌单、专辑、艺人。
struct PlaylistSongPickerGroup: Hashable {
    enum Kind: Hashable {
        case playlist, smartPlaylist, album, artist
    }

    let kind: Kind
    let entityID: String
    let title: String

    /// 成员要另外取的那两种(歌单、智能歌单);专辑、艺人直接从曲库目录列。
    var membersTarget: SearchCollectionResult.Target? {
        switch kind {
        case .playlist: .playlist(entityID)
        case .smartPlaylist: .smartPlaylist(entityID)
        case .album, .artist: nil
        }
    }
}

/// 「歌单」一段列哪些、按什么先后。
enum PlaylistSongPickerEntry: Identifiable, Equatable {
    case playlist(Playlist)
    case smart(SmartPlaylist)

    var id: PlaylistSongPickerGroup { group }

    var group: PlaylistSongPickerGroup {
        switch self {
        case .playlist(let playlist): .init(kind: .playlist, entityID: playlist.id, title: playlist.name)
        case .smart(let smart): .init(kind: .smartPlaylist, entityID: smart.id, title: smart.name)
        }
    }

    /// 行上第二行的字。智能歌单同歌单列表,只写规则数、AI 挑了几首:数规则命中多少要匹配整库,AI 歌单要在主线程上逐首对回
    /// 曲库,而查找框每打一个字这些行都会重画。
    @MainActor
    func subtitle(in library: MusicLibrary) -> String {
        switch self {
        case .playlist(let playlist):
            LibraryCountText.songs(library.playlistCountForDisplay(playlist.id))
        case .smart(let smart) where smart.effectiveKind == .ai:
            LibraryCountText.songs(smart.aiConfiguration?.selections.count ?? 0)
        case .smart(let smart):
            LibraryCountText.rules(smart.ruleCount)
        }
    }

    /// 不列正在加歌的这一张。加到服务器歌单时(`sourceID`),那台服务器自己的歌单排在前面,别的服务器和 Apple Music
    /// 的歌单里不会有它的歌,不列;本机歌单、智能歌单可能混着几个源,照列。
    static func entries(
        playlists: [Playlist], smartPlaylists: [SmartPlaylist], excluding targetID: String, sourceID: String?, query: String
    ) -> [Self] {
        var own: [Self] = []
        var others: [Self] = []
        let prefix = sourceID.map { ServerPlaylistIdentity.playlistIDPrefix(sourceID: $0) }
        for playlist in playlists where playlist.id != targetID
            && QuickAccessCandidatePolicy.matches(query: query, fields: [playlist.name]) {
            if let prefix, playlist.id.hasPrefix(prefix) {
                own.append(.playlist(playlist))
            } else if prefix == nil || !MirrorPlaylistIdentity.isMirrorPlaylist(playlist.id) {
                others.append(.playlist(playlist))
            }
        }
        let smart = smartPlaylists.filter { QuickAccessCandidatePolicy.matches(query: query, fields: [$0.name]) }
        return own + others + smart.map(Self.smart)
    }
}

enum PlaylistSongPickerMetrics {
    static let artwork: CGFloat = 42
    static let row: CGFloat = 50
}

/// 「歌单」一段。藏起来的歌单不列,同搜索和系统搜索。
struct PlaylistSongPickerPlaylistList: View {
    let library: MusicLibrary
    let targetID: String
    let sourceID: String?
    let open: (PlaylistSongPickerGroup) -> Void
    @State private var search = ""

    var body: some View {
        let hidden = PlaylistHiddenState.shared
        let entries = PlaylistSongPickerEntry.entries(
            playlists: hidden.visible(library.playlistsForDisplay), smartPlaylists: hidden.visible(library.smartPlaylists),
            excluding: targetID, sourceID: sourceID, query: search
        )
        VStack(spacing: 8) {
            PlaylistSongPickerSearchField(text: $search)
            if entries.isEmpty {
                Spacer()
                Text("no_results").foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(entries) { entry in
                            // 首数连着别的源一起数,加到服务器歌单时对不上能加的首数,不写。
                            PlaylistSongPickerPlaylistRow(entry: entry, library: library, showsCount: sourceID == nil, open: open)
                        }
                    }
                    .padding()
                }
            }
        }
    }
}

private struct PlaylistSongPickerPlaylistRow: View {
    let entry: PlaylistSongPickerEntry
    let library: MusicLibrary
    let showsCount: Bool
    let open: (PlaylistSongPickerGroup) -> Void

    var body: some View {
        let group = entry.group
        PlaylistSongPickerRow(title: group.title, subtitle: showsCount ? entry.subtitle(in: library) : nil, action: { open(group) }) {
            switch entry {
            case .playlist(let playlist):
                PlaylistArtworkView(playlist: playlist, size: PlaylistSongPickerMetrics.artwork, cornerRadius: 7)
            case .smart(let smart):
                PlaylistSongPickerSmartTile(isAI: smart.effectiveKind == .ai)
            }
        }
    }
}

/// 智能歌单没有封面,画法同歌单列表里的那一块。
private struct PlaylistSongPickerSmartTile: View {
    let isAI: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(LinearGradient(
                colors: isAI ? [.pink.opacity(0.78), .orange.opacity(0.72)] : [.purple.opacity(0.7), .blue.opacity(0.7)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            ))
            .overlay {
                Image(systemName: isAI ? "sparkles" : "slider.horizontal.3")
                    .font(.body)
                    .foregroundStyle(.white)
            }
            .frame(width: PlaylistSongPickerMetrics.artwork, height: PlaylistSongPickerMetrics.artwork)
    }
}

/// 「专辑」「艺人」一段,从曲库目录分页取。艺人只列曲目里署过名的,同艺人列表。
struct PlaylistSongPickerCatalogList: View {
    let library: MusicLibrary
    let kind: FavoriteCandidateCatalogQuery.Kind
    let sourceID: String?
    /// 上面盖着点开的那一页:列表留在原处(回来还在刚才的位置),但先不跟曲库的变化。
    let isCovered: Bool
    let open: (PlaylistSongPickerGroup) -> Void
    @State private var search = ""
    @State private var list = FavoriteCandidateCatalogList(debounce: .seconds(1))

    var body: some View {
        VStack(spacing: 8) {
            PlaylistSongPickerSearchField(text: $search)
            if let model = list.model {
                if model.count == 0 {
                    Spacer()
                    Text("no_results").foregroundStyle(.secondary)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(0..<model.count, id: \.self) { index in
                                PlaylistSongPickerCatalogRow(model: model, index: index, open: open)
                            }
                        }
                        .padding()
                    }
                    .id(ObjectIdentifier(model))
                }
            } else {
                Spacer()
                ProgressView()
                Spacer()
            }
        }
        .task(id: search) {
            if !search.isEmpty { try? await Task.sleep(for: .milliseconds(180)) }
            guard !Task.isCancelled,
                  let reader = await library.untilTheCatalogAnswers({ library.readableCatalogReader }) else { return }
            list.update(
                FavoriteCandidateCatalogKey(pins: [], query: search), reader: reader, revisions: library.catalogHost?.revisions,
                query: FavoriteCandidateCatalogQuery(kind: kind, pinnedIDs: [], query: search, sourceID: sourceID)
            )
        }
        .onChange(of: isCovered) { _, covered in
            if covered { list.model?.deactivate() } else { list.model?.resumeFromPark() }
        }
        .onAppear { if !isCovered { list.model?.resumeFromPark() } }
        .onDisappear {
            list.pageLeft()
            list.model?.deactivate()
        }
    }
}

private struct PlaylistSongPickerCatalogRow: View {
    let model: LibraryListModel<FavoriteCandidateCatalogQuery>
    let index: Int
    let open: (PlaylistSongPickerGroup) -> Void

    var body: some View {
        // 点开的是哪一种看这一行自己,不看此刻选着哪一段。
        switch model.item(at: index) {
        case .album(let album)?:
            PlaylistSongPickerRow(title: album.title, subtitle: album.artistName, action: {
                open(PlaylistSongPickerGroup(kind: .album, entityID: album.id, title: album.title))
            }) {
                AlbumArtworkView(album: album, size: PlaylistSongPickerMetrics.artwork, cornerRadius: 6)
            }
        case .artist(let artist)?:
            PlaylistSongPickerRow(title: artist.name, subtitle: nil, action: {
                open(PlaylistSongPickerGroup(kind: .artist, entityID: artist.id, title: artist.name))
            }) {
                ArtistArtworkView(
                    artist: artist, size: PlaylistSongPickerMetrics.artwork, cornerRadius: PlaylistSongPickerMetrics.artwork / 2
                )
            }
        case nil:
            Color.clear.frame(height: PlaylistSongPickerMetrics.row)
        }
    }
}

private struct PlaylistSongPickerRow<Artwork: View>: View {
    let title: String
    let subtitle: String?
    let action: () -> Void
    @ViewBuilder let artwork: () -> Artwork

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                artwork()
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title).font(.body.weight(.medium)).lineLimit(1)
                    if let subtitle, !subtitle.isEmpty {
                        Text(verbatim: subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: PlaylistSongPickerMetrics.row)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct PlaylistSongPickerSearchField: View {
    @Binding var text: String

    var body: some View {
        TextField("library_quick_access_search_prompt", text: $text)
            .textFieldStyle(.roundedBorder)
            .padding(.horizontal)
            .accessibilityIdentifier("playlistDetail.addSongs.groupSearch")
    }
}
