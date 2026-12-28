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
}
