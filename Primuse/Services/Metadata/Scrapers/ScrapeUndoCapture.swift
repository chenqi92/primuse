import Foundation
import PrimuseKit

/// 一次单曲刮削保存期间用：先记下这首歌现在的样子，写音乐源的各处顺手报上「原来是什么」，
/// 保存完再对一遍，真的改了的才留进 `ScrapeUndoStore`。
actor ScrapeUndoCapture {
    /// 音乐源里一个文件写之前的样子。
    enum SourceBefore: Sendable {
        case absent
        case content(Data)
        /// 没读到：可能有，可能没有。
        case unknown
    }

    private let song: Song
    private var files: [String: Data] = [:]
    private var image: String?
    private var onlyInApp = false
    private var lyrics = ScrapeUndoRecord.Lyrics(fingerprintAfter: nil)
    private var coverFile = ScrapeUndoRecord.SourceCopy.untouched
    private var audioFile: ScrapeUndoRecord.AudioFile?
    private var wroteServerCover = false
    private var wroteServerTags = false
    /// 这次刮削之前就有的存档；外层 nil 表示还没问过。
    private var earlier: ScrapeUndoRecord??

    private init(song: Song) {
        self.song = song
    }

    /// 要在动封面缓存、歌词缓存之前调：按歌曲存的那张图换掉之后就读不回来了。
    static func begin(for song: Song) async -> ScrapeUndoCapture {
        let capture = ScrapeUndoCapture(song: song)
        await capture.readLocalState()
        return capture
    }

    private func readLocalState() async {
        let assets = MetadataAssetStore.shared
        if let current = await Self.currentCover(of: song) { image = keep(current) }
        onlyInApp = assets.coverLivesOnlyInApp(song)
        let cached = await assets.cachedLyrics(forSongID: song.id)
        lyrics.referenceBefore = song.lyricsFileName
        if let cached, !cached.isEmpty {
            lyrics.fingerprintBefore = LyricsDocumentFingerprint(lines: cached).rawValue
            if let data = try? JSONEncoder().encode(cached) { lyrics.documentBefore = keep(data) }
        }
        lyrics.choiceBefore = await assets.userLyricsChoice(forSongID: song.id)
        lyrics.clearedBefore = await assets.hasUserClearedLyrics(forSongID: song.id)
    }

    /// 引用指着本机缓存里的图就读那张；指着音乐源里的图、服务端的封面时，用按歌曲缓存的那份。
    private nonisolated static func currentCover(of song: Song) async -> Data? {
        let assets = MetadataAssetStore.shared
        if let reference = song.coverArtFileName, !reference.isEmpty, !reference.contains("/"),
           let data = assets.readCoverData(named: reference) { return data }
        return await assets.cachedCoverData(forSongID: song.id)
    }

    private func keep(_ data: Data) -> String? {
        guard !data.isEmpty, data.count <= ScrapeUndoStore.maximumFileBytes else { return nil }
        let name = MetadataAssetStore.sha256Hex(data)
        files[name] = data
        return name
    }

    private func sourceCopy(_ before: SourceBefore, written: String) -> ScrapeUndoRecord.SourceCopy {
        switch before {
        case .absent: return .created(written: written)
        case .content(let data): return keep(data).map { .replaced(previous: $0, written: written) } ?? .unknown
        case .unknown: return .unknown
        }
    }

    // MARK: - 写音乐源的各处报上来

    /// 歌旁边的封面文件写出去了（读回来核对没过的也算，可能已经换掉了）。
    func noteCoverFile(_ before: SourceBefore, written: Data) {
        coverFile = sourceCopy(before, written: MetadataAssetStore.sha256Hex(written))
    }

    /// 歌词写进了歌词文件或服务器。写出去的格式由目标文件定，不按哈希核对。
    func noteLyrics(_ before: SourceBefore, embedded: Bool) {
        lyrics.source = sourceCopy(before, written: "")
        lyrics.embedded = embedded
    }

    /// 音频文件换成了带新标签或新封面的一份。`previous` 是写之前从文件里读到的，没读到为 nil。
    func noteAudioFile(previous: EmbeddedMetadataVerification?, fields: Set<ScrapeField>, wroteCover: Bool) {
        guard audioFile == nil, !fields.isEmpty || wroteCover else { return }
        let tags = ScrapeUndoRecord.Fields(
            title: previous?.title ?? "", artist: previous?.artist, albumTitle: previous?.albumTitle,
            albumArtist: previous?.albumArtist, year: previous?.year, releaseDateTag: previous?.releaseDateTag,
            genre: previous?.genre, trackNumber: previous?.trackNumber, discNumber: previous?.discNumber
        )
        audioFile = ScrapeUndoRecord.AudioFile(
            tagsBefore: tags, fields: previous == nil ? [] : fields, wroteCover: wroteCover,
            coverBefore: previous?.coverData.flatMap { keep($0) }
        )
    }

    func noteServer(tags: Bool, cover: Bool) {
        wroteServerTags = wroteServerTags || tags
        wroteServerCover = wroteServerCover || cover
    }

    // MARK: - 保存完

    /// 第一次留底时已有的那条（没有为 nil）。之后再留底，并的还是它，不是自己刚存的那条。
    func earlierRecord(_ current: ScrapeUndoRecord?) -> ScrapeUndoRecord? {
        if let earlier { return earlier }
        earlier = .some(current)
        return current
    }

    /// `after`：写完之后资料库里的这一行。什么都没改返回 nil。
    func finish(after: Song) async -> (record: ScrapeUndoRecord, files: [String: Data])? {
        var changedLyrics: ScrapeUndoRecord.Lyrics? = lyrics
        let cached = await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id)
        if let cached, !cached.isEmpty { changedLyrics?.fingerprintAfter = LyricsDocumentFingerprint(lines: cached).rawValue }
        if changedLyrics?.fingerprintAfter == lyrics.fingerprintBefore { changedLyrics = nil }

        var cover: ScrapeUndoRecord.Cover?
        if after.coverArtFileName != song.coverArtFileName {
            cover = ScrapeUndoRecord.Cover(
                referenceBefore: song.coverArtFileName, referenceAfter: after.coverArtFileName, imageBefore: image,
                onlyInAppBefore: onlyInApp, file: coverFile, wroteServer: wroteServerCover
            )
        }
        let record = ScrapeUndoRecord(
            songID: song.id, sourceID: song.sourceID, savedAt: Date(),
            before: song.scrapeFields, after: after.scrapeFields,
            sourceAlbumArtistNamesBefore: song.sourceAlbumArtistNames,
            editedAtBefore: song.userMetadataEditedAt, editedAtAfter: after.userMetadataEditedAt,
            coverReferenceAtSave: song.coverArtFileName, cover: cover, lyrics: changedLyrics,
            audioFile: audioFile, wroteServerTags: wroteServerTags
        )
        guard !record.isEmpty else { return nil }
        let used = record.storedFiles
        return (record, files.filter { used.contains($0.key) })
    }
}

// MARK: - 把本机缓存放回去

extension MetadataAssetStore {
    struct RestoredCover: Sendable, Equatable {
        /// 资料库这一行该指着的封面，没有封面为 nil。
        var reference: String?
        /// 原来那张图本机已经没有了：只能先空着。
        var isMissing = false
    }

    /// 撤销刮削：把封面缓存放回刮削之前。
    func restoreCoverBeforeScrape(_ cover: ScrapeUndoRecord.Cover, image: Data?, songID: String) -> RestoredCover {
        artworkSelections[songID] = nil
        noteCoverInSource(songID: songID)
        guard let reference = cover.referenceBefore, !reference.isEmpty else {
            if let image { cacheCover(image, forSongID: songID) } else { invalidateCoverCache(forSongID: songID) }
            return RestoredCover(reference: nil)
        }
        if let origin = StoredArtworkOrigin.resolve(reference) {
            guard let data = image ?? readCoverData(named: reference),
                  let restored = storeAttributedCover(data, songID: songID, origin: origin) else {
                invalidateCoverCache(forSongID: songID)
                return RestoredCover(reference: nil, isMissing: true)
            }
            if cover.onlyInAppBefore { noteCoverOnlyInApp(reference: restored, songID: songID) }
            return RestoredCover(reference: restored)
        }
        // 老格式按歌曲命名的缓存文件、音乐源里的图、服务端的封面：引用放回去，按歌曲缓存的那张也换回来。
        if let image { cacheCover(image, forSongID: songID) } else { invalidateCoverCache(forSongID: songID) }
        let isMissing = Self.isLocalCoverFileName(reference) && readCoverData(named: reference) == nil
        return RestoredCover(reference: isMissing ? nil : reference, isMissing: isMissing)
    }

    /// 撤销刮削：把歌词缓存和用户当时的选择放回刮削之前。没有歌词的回到没有，之后照常自动找。
    func restoreLyricsBeforeScrape(_ record: ScrapeUndoRecord.Lyrics, lines: [LyricLine]?, songID: String) -> Bool {
        liftUserLyricsClear(forSongID: songID)
        if let lines, !lines.isEmpty {
            guard cacheLyrics(lines, forSongID: songID, force: true, origin: .user, previousVersion: .forget) else { return false }
        } else {
            guard invalidateLyricsCache(forSongID: songID) else { return false }
        }
        storeUserLyricsChoice(record.choiceBefore, forSongID: songID)
        if record.clearedBefore { markLyricsCleared(forSongID: songID) } else { publishUserLyricsSyncIfNeeded(forSongID: songID) }
        return true
    }
}
