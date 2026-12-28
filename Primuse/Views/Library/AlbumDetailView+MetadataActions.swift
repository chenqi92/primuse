import SwiftUI
import PrimuseKit

extension AlbumDetailView {
    /// 这张专辑里有手动编辑或刮削改过、不再跟随文件标签的歌。
    var hasUserEditedSongs: Bool {
        songs.contains { $0.userMetadataEditedAt != nil }
    }

    func restoreFileTags() {
        let songIDs = songs.map(\.id)
        plog("🔁 restore file tags album=\(album.id.prefix(12)) songs=\(songIDs.count)")
        Task { await backfill.restoreFileTags(songIDs: songIDs) }
    }

    func scrapeAlbum(parts: ScrapeParts, replacing: Bool = false) {
        guard scraperSettings.hasEnabledSource(for: parts) else { return scrapeNotice = .noSource }
        if replacing { return scrapeNotice = .replaceCovers(CoverReplacementRequest(selected: songs, in: sourcesStore)) }
        ScrapeStartFeedback.began(scraperService.scrapeMissingMetadata(songs: songs, in: library, parts: parts))
    }

    @ViewBuilder
    func albumMetadataMenuItems(
        openBatchTagEditor: @escaping () -> Void,
        openAlbumMetadataSearch: @escaping () -> Void
    ) -> some View {
        Button(action: openBatchTagEditor) {
            Label("batch_edit_title", systemImage: "square.and.pencil")
        }
        Button(action: openAlbumMetadataSearch) {
            Label("album_metadata_search", systemImage: "square.stack")
        }
        ScrapePartsMenu { scrapeAlbum(parts: $0, replacing: $1) }
        TagRereadMenuButton(target: .album(album))
    }

    func playAll(shuffled: Bool = false) {
        guard NavigationTransitionPlaybackGate.allowsPlayback(for: .album, id: album.id) else { return }
        let playable = albumSongs.filteredPlayable().skippingDisliked(library.dislikedSongIDs)
        let queue = shuffled ? player.shufflePlayOrder(playable) : playable
        guard !queue.isEmpty else { return }
        if shuffled { player.shuffleEnabled = true }
        if !isCatalogAlbum {
            SiriMediaInteractionDonor.donate(.album(id: album.id), shuffled: shuffled)
        }
        Task { await player.play(queue: queue, startingAt: 0, recentItem: .init(kind: .album, entityID: album.id)) }
    }

    func shuffleAll() {
        playAll(shuffled: true)
    }

    func playSong(_ song: Song) {
        guard NavigationTransitionPlaybackGate.allowsPlayback(for: .album, id: album.id) else { return }
        let queue = albumSongs.filteredPlayable().skippingDisliked(library.dislikedSongIDs, keeping: song.id)
        guard let index = queue.firstIndex(where: { $0.id == song.id }) else { return }
        // 目录补上的那几首不在曲库里,Siri 之后按 ID 也找不回来,不捐。
        if !isCatalogOnly(song) { SiriMediaInteractionDonor.donate(song: song) }
        Task { await player.play(queue: queue, startingAt: index, startsAtChosenSong: true, recentItem: .init(kind: .album, entityID: album.id)) }
    }
}
