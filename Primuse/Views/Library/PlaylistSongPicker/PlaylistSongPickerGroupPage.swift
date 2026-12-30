import PrimuseKit
import SwiftUI

/// 点开的那一组眼下列着的歌。「全选」只管列着的这些:在组里查找过就只有查到的几首。
struct PlaylistSongPickerListing {
    enum Action: Equatable {
        case select, deselect
        /// 列着的还没读出来,或者都已经在歌单里。
        case unavailable
    }

    private(set) var rows: ArtistSelectionListedRows?
    private var picks: [LibrarySongPick]?

    /// 换了列着的行,上一份马上作废:不能拿查找之前的整组去全选。
    mutating func show(_ rows: ArtistSelectionListedRows) {
        guard rows != self.rows else { return }
        self.rows = rows
        picks = nil
    }

    mutating func fill(_ picks: [LibrarySongPick], for rows: ArtistSelectionListedRows) {
        guard rows == self.rows else { return }
        self.picks = picks
    }

    var fitsGroupSelection: Bool {
        guard let rows else { return false }
        return (1...PlaylistSongAdditionDraft.groupSelectionLimit).contains(rows.rowids.count)
    }

    /// 此刻能做的。`search`:输入框里的字;列表还没换成按它查到的之前不给点。nil:没有歌,或多过一次全选的上限,不放按钮。
    func action(search: String, draft: PlaylistSongAdditionDraft) -> Action? {
        guard fitsGroupSelection else { return nil }
        guard let picks, rows?.search == search else { return .unavailable }
        return switch draft.groupState(picks) {
        case .nothingToAdd: .unavailable
        case .someLeft: .select
        case .allChosen: .deselect
        }
    }

    func apply(_ action: Action, to draft: inout PlaylistSongAdditionDraft) {
        guard let picks else { return }
        switch action {
        case .select: draft.select(picks)
        case .deselect: draft.deselect(picks)
        case .unavailable: break
        }
    }
}

extension PlaylistSongPickerListing {
    /// 列着的每一行各是哪首。nil:目录此刻答不了。
    @MainActor
    static func picks(for rows: ArtistSelectionListedRows, library: MusicLibrary) async -> [LibrarySongPick]? {
        guard let reader = library.readableCatalogReader else { return nil }
        return try? await reader.readCancellable { catalog, cancellation in
            try catalog.songPicks(rowids: rows.rowids, check: cancellation.check)
        }
    }

    /// 歌单、智能歌单的成员换成行号,先后同歌单页(「我喜欢」最近加的在前)。整列 id 换完就放掉:智能歌单可以命中整个曲库。
    /// nil:目录此刻答不了。
    @MainActor
    static func memberRows(
        of group: PlaylistSongPickerGroup, scope: LibrarySongScope, library: MusicLibrary
    ) async -> ContiguousArray<Int32>? {
        guard let target = group.membersTarget else { return [] }
        let members = SearchCollectionResult(target: target, title: group.title, detail: "")
        guard let ids = await members.resolvedSongIDs(in: library), let reader = library.readableCatalogReader else { return nil }
        let order = group.kind == .playlist ? library.playlistDisplayOrder(group.entityID) : .playlist
        let pinned = library.pinnedSongIDs(forPlaylist: group.entityID)
        return try? await reader.readCancellable { catalog, cancellation in
            try catalog.songPickerRows(
                forIDs: order.memberIDs(ids, pinned: pinned) ?? ids, inScope: scope, check: cancellation.check
            )
        }
    }
}

/// 一张歌单、一张专辑或一位艺人里的歌:逐首勾,或者整组全选。
struct PlaylistSongPickerGroupPage: View {
    let library: MusicLibrary
    let group: PlaylistSongPickerGroup
    let scope: LibrarySongScope
    @Binding var draft: PlaylistSongAdditionDraft
    let ready: Bool
    @State private var search = ""
    private struct ListingID: Hashable {
        let library: ObjectIdentifier
        let kind: PlaylistSongPickerGroup.Kind
        let entityID: String
        let scope: LibrarySongScope
        let membership: UInt64?
        let rebuild: UInt64?
    }

    private var identity: ListingID {
        let usesMembers = group.membersTarget != nil
        if usesMembers { _ = library.playlistSongIDs }
        return ListingID(
            library: ObjectIdentifier(library), kind: group.kind, entityID: group.entityID, scope: scope,
            membership: usesMembers ? library.playlistMembershipRevision : nil,
            rebuild: library.catalogHost?.revisions.everything
        )
    }

    var body: some View {
        PlaylistSongPickerGroupContent(
            library: library, group: group, scope: scope, draft: $draft, ready: ready, search: $search
        )
        .id(identity)
    }
}

private struct PlaylistSongPickerGroupContent: View {
    let library: MusicLibrary
    let group: PlaylistSongPickerGroup
    let scope: LibrarySongScope
    @Binding var draft: PlaylistSongAdditionDraft
    let ready: Bool
    @Binding var search: String
    @State private var listing = PlaylistSongPickerListing()
    @State private var members: ContiguousArray<Int32>?

    private var catalogGroup: LibrarySongPickerGroup? {
        switch group.kind {
        case .album: .album(group.entityID)
        case .artist: .artist(group.entityID)
        case .playlist, .smartPlaylist: members.map(LibrarySongPickerGroup.rows)
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            header
            if let catalogGroup {
                ArtistSelectionSongBrowser(
                    library: library, artistID: nil, search: $search, libraryScope: scope, group: catalogGroup,
                    selected: { draft.isSelected($0) }, alreadyIncluded: { draft.existing.contains($0) },
                    onRows: { listing.show($0) }
                ) { draft.toggle($0) }
                .disabled(!ready)
            } else {
                Spacer()
                ProgressView()
                Spacer()
            }
        }
        .task {
            guard group.membersTarget != nil else { return }
            let rows = await library.untilTheCatalogAnswers {
                await PlaylistSongPickerListing.memberRows(of: group, scope: scope, library: library)
            }
            if let rows, !Task.isCancelled { members = rows }
        }
        .task(id: listing.rows) {
            guard let rows = listing.rows, listing.fitsGroupSelection else { return }
            let picks = await library.untilTheCatalogAnswers {
                await PlaylistSongPickerListing.picks(for: rows, library: library)
            }
            if let picks, !Task.isCancelled { listing.fill(picks, for: rows) }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text(verbatim: listing.rows.map { LibraryCountText.songs($0.rowids.count) } ?? "")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer(minLength: 12)
            if let rows = listing.rows, let action = listing.action(search: search, draft: draft) {
                Button(action == .deselect ? "deselect_all_short" : "select_all") {
                    guard ready, listing.rows == rows, listing.action(search: search, draft: draft) == action else { return }
                    listing.apply(action, to: &draft)
                }
                .disabled(action == .unavailable || !ready)
                .accessibilityIdentifier("playlistDetail.addSongs.selectAll")
            }
        }
        .frame(minHeight: 32)
        .padding(.horizontal)
    }
}
