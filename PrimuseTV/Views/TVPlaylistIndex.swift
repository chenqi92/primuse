#if os(tvOS)
import SwiftUI
import PrimuseKit

@MainActor
struct TVPlaylistIndex {
    nonisolated static let previewLimit = 5
    let liked: TVPlaylist
    let ratings: [TVPlaylist]
    let preview: [TVPlaylist]

    init(ordered: [TVPlaylist], rated: [TVPlaylist], ratingsEnabled: Bool, limit: Int = TVPlaylistIndex.previewLimit) {
        liked = ordered.first { $0.kind == .liked } ?? Self.empty(
            id: MusicLibrary.likedSongsPlaylistID, name: String(localized: "playlist_liked_name"), kind: .liked
        )
        ratings = ratingsEnabled ? TVStore.ratingPlaylistRatings.map { value in
            let id = "rating:\(value)"
            if let existing = rated.first(where: { $0.id == id }) { return existing }
            let format = value == 5 ? String(localized: "library_review_star_format")
                : String(localized: "library_review_star_at_least_format")
            return Self.empty(id: id, name: String(format: format, value), kind: .rated)
        } : []
        preview = Array(ordered.lazy.filter { $0.kind == .normal || $0.kind == .smart }.prefix(max(0, limit)))
    }

    private static func empty(id: String, name: String, kind: TVPlaylistKind) -> TVPlaylist {
        TVPlaylist(id: id, name: name, kind: kind, count: 0, artworkSignature: id, artworkCandidates: [])
    }
}

struct TVPlaylistsView: View {
    @Environment(TVStore.self) private var store
    var focusRequest = 0
    var openPlayer: () -> Void = {}
    var onModalPresentationChanged: (Bool) -> Void = { _ in }
    @AppStorage(LibraryReviewPreferences.enabledKey) private var ratingsEnabled = false
    @AppStorage(PlaylistListOrder.storageKey) private var order = PlaylistListOrder.custom.rawValue
    @State private var selected: TVPlaylist?
    @State private var showsAll = false
    @State private var showsCreate = false
    @FocusState private var focusedID: String?
    @State private var returnID: String?
    @State private var appliedFocusRequest = 0

    var body: some View {
        let index = TVPlaylistIndex(
            ordered: store.playlists(ordered: .resolved(order), previewLimit: TVPlaylistIndex.previewLimit),
            rated: ratingsEnabled ? store.ratingPlaylists : [],
            ratingsEnabled: ratingsEnabled
        )
        ZStack {
            TVColor.bg.ignoresSafeArea()
            GeometryReader { geometry in
                let width = geometry.size.width - 2 * TVSpace.pageH
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 32) {
                        Text("tab_playlists").tvFont(.pageTitle)
                        summaryCard(index.liked, favorite: true)
                            .focusSection()
                        VStack(alignment: .leading, spacing: 18) {
                            Text(PMString("ext.tv.playlists.rated")).tvFont(.sectionTitle)
                            if ratingsEnabled {
                                HStack(spacing: 26) {
                                    ForEach(index.ratings) { item in summaryCard(item, favorite: false) }
                                }
                            } else {
                                Toggle(isOn: $ratingsEnabled) {
                                    Label("library_review_feature_title", systemImage: "star")
                                }
                                .padding(.horizontal, 12)
                            }
                        }
                        .focusSection()
                        VStack(alignment: .leading, spacing: 18) {
                            HStack(spacing: 20) {
                                Text(PMString("ext.tv.playlists.collection")).tvFont(.sectionTitle)
                                Spacer()
                                TVPillButton(title: String(localized: "new_playlist"), systemImage: "plus") {
                                    showsCreate = true
                                }
                                .accessibilityIdentifier("tv.playlists.create")
                                TVPillButton(title: String(localized: "see_all"), systemImage: "square.grid.2x2") {
                                    showsAll = true
                                }
                                .accessibilityIdentifier("tv.playlists.all")
                            }
                            HStack(alignment: .top, spacing: 28) {
                                ForEach(index.preview) { item in
                                    TVPlaylistCard(playlist: item, width: max(1, (width - 112) / 5),
                                                   compact: true, action: openPlayer,
                                                   onModalPresentationChanged: onModalPresentationChanged)
                                }
                            }
                        }
                        .focusSection()
                    }
                    .foregroundStyle(TVColor.text)
                    .tvPage()
                }
            }
        }
        .task(id: focusRequest) {
            guard focusRequest > 0, appliedFocusRequest != focusRequest else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            appliedFocusRequest = focusRequest
            focusedID = index.liked.id
        }
        .tvFullScreenCover(item: $selected, onDismiss: { focusedID = returnID }) { playlist in
            TVPlaylistDetailView(playlist: playlist, openPlayer: openPlayer)
        }
        .tvFullScreenCover(isPresented: $showsAll) {
            TVPrivatePlaylistsView(openPlayer: openPlayer)
        }
        .tvFullScreenCover(isPresented: $showsCreate) { TVPlaylistNameView(mode: .create) }
        .onChange(of: selected != nil || showsAll || showsCreate) { _, active in
            onModalPresentationChanged(active)
        }
        .onDisappear {
            if selected != nil || showsAll || showsCreate { onModalPresentationChanged(false) }
        }
    }

    private func summaryCard(_ item: TVPlaylist, favorite: Bool) -> some View {
        let tint = favorite ? Color.pink : Color.orange
        return TVFocusButton(radius: 24, scale: favorite ? 1.014 : 1.035, lift: 3, action: {
            returnID = item.id
            selected = item
        }, focusBinding: $focusedID, focusID: item.id) { focused in
            HStack(spacing: 24) {
                Image(systemName: favorite ? LikeSymbolStyle.current.filled : "star.fill")
                    .font(.system(size: favorite ? 54 : 38, weight: .medium))
                    .foregroundStyle(tint.gradient)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.name).tvFont(favorite ? .sectionTitle : .cardTitle).lineLimit(1)
                    Text(PMString("ext.tv.songsCount", item.count))
                        .tvFont(.caption).monospacedDigit().foregroundStyle(TVColor.textMuted)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(focused ? TVColor.text : TVColor.textFaint)
            }
            .padding(.horizontal, favorite ? 40 : 30)
            .frame(maxWidth: .infinity, minHeight: favorite ? 146 : 124)
            .background {
                LinearGradient(colors: [tint.opacity(focused ? 0.29 : 0.15), TVColor.surfaceStrong],
                               startPoint: .leading, endPoint: .trailing)
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            }
            .background(TVColor.card, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(TVColor.cardBorder, lineWidth: 1)
            }
        }
        .accessibilityIdentifier("tv.playlists.index.\(item.id)")
    }
}
#endif
