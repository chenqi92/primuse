#if os(tvOS)
import Foundation
import PrimuseKit

// 撤销电视上对一首歌的刮削。电视从不改音乐源，所以只用放回本机的曲库、封面和歌词，
// 再把本机改动台账改成刮削之前的样子：不改的话手机快照一来又按台账补回来。

extension TVMetadataScrapeService {
    /// 放回刮削之前；刮削之后又改过的部分保持不变。返回 false：没有可撤的，或者什么都没能改回。
    func undoScrape(songID: String, undoStore: ScrapeUndoStore? = nil) async -> Bool {
        let undoStore = undoStore ?? ScrapeUndoStore.shared
        await undoStore.prepare()
        guard let store, let record = undoStore.records[songID], let current = store.library.song(id: songID) else { return false }
        let assets = MetadataAssetStore.shared
        let plan = ScrapeUndoPolicy.plan(record, fields: current.scrapeFields, coverReference: current.coverArtFileName,
                                         editedAt: current.userMetadataEditedAt)
        var restored = current
        restored.applyScrapeFields(plan.fields)
        if plan.restoredTags.contains(.albumArtist) { restored.sourceAlbumArtistNames = record.sourceAlbumArtistNamesBefore }

        var image: Data?
        if plan.restoresCover, let cover = record.cover {
            image = await undoStore.data(named: cover.imageBefore)
            restored.coverArtFileName = await assets.restoreCoverBeforeScrape(cover, image: image, songID: songID).reference
        }
        var previousLyrics: [LyricLine]?
        var restoredLyrics = false
        if let lyrics = record.lyrics {
            let cached = await assets.cachedLyrics(forSongID: songID) ?? []
            let fingerprint = cached.isEmpty ? nil : LyricsDocumentFingerprint(lines: cached).rawValue
            if fingerprint == lyrics.fingerprintAfter {
                previousLyrics = await undoStore.lyrics(named: lyrics.documentBefore)
                restoredLyrics = await assets.restoreLyricsBeforeScrape(lyrics, lines: previousLyrics, songID: songID)
                if restoredLyrics { restored.lyricsFileName = lyrics.referenceBefore }
            }
        }
        undoStore.replace(nil, forSongID: songID)
        guard !plan.restoredTags.isEmpty || plan.restoresCover || restoredLyrics else { return false }
        if !plan.restoredTags.isEmpty || plan.restoresCover {
            switch plan.marker {
            case .restore(let marker): restored.userMetadataEditedAt = marker
            case .edited: restored.userMetadataEditedAt = Self.editTimestamp()
            }
        }
        store.library.replaceSong(restored)
        await rewriteLedger(for: restored, image: image, lyrics: restoredLyrics ? previousLyrics : nil)
        store.refreshNowPlayingAfterMetadataEdit(restored, lyrics: previousLyrics)
        if restoredLyrics, previousLyrics?.isEmpty != false { store.applyLyrics([], forSongID: songID) }
        Self.postArtworkChanged(songs: [restored])
        plog("TV scrape undone song=\(songID.prefix(12)) tags=\(plan.restoredTags.count)/\(record.tags.count) cover=\(plan.restoresCover) lyrics=\(restoredLyrics)")
        return true
    }

    /// 台账里只留刮削之前就有的本机改动：手动改过的标签、本机挑的封面、在线来的歌词。
    private func rewriteLedger(for song: Song, image: Data?, lyrics: [LyricLine]?) async {
        await overrides.remove(songID: song.id)
        let editedAt = song.userMetadataEditedAt
        let origin = StoredArtworkOrigin.resolve(song.coverArtFileName)
        let localCover = origin == .selected || origin == .scraped ? image : nil
        let localLyrics = lyrics.flatMap { LyricsDocumentSource.of($0)?.kind == .online ? $0 : nil }
        guard editedAt != nil || localCover != nil || localLyrics != nil else { return }
        await overrides.record(
            songID: song.id, kind: editedAt == nil ? .filledMissing : .chosen, editedAt: editedAt ?? Self.editTimestamp(),
            fields: editedAt == nil ? nil : song.scrapeFields, cover: localCover, lyrics: localLyrics
        )
    }
}
#endif
