import CoreFoundation
import Foundation
import GRDB

public struct Song: Codable, Identifiable, Hashable, Sendable {
    // Array snapshots share the common fields until a song is edited. Numeric
    // fields stay packed inline; rare fields use their existing immutable box.
    // Both layers preserve value semantics and the persisted Codable shape.
    private var core: SongCoreFields

    public var id: String {
        get { core.values.id }
        set { updateCore { $0.id = newValue } }
    }
    public var title: String {
        get { core.values.title }
        set { updateCore { $0.title = newValue } }
    }
    public var albumID: String? {
        get { core.values.albumID }
        set { updateCore { $0.albumID = newValue } }
    }
    public var artistID: String? {
        get { core.values.artistID }
        set { updateCore { $0.artistID = newValue } }
    }
    public var albumTitle: String? {
        get { core.values.albumTitle }
        set { updateCore { $0.albumTitle = newValue } }
    }
    public var artistName: String? {
        get { core.values.artistName }
        set { updateCore { $0.artistName = newValue } }
    }
    /// Distinct track artists supplied by a source that exposes a real
    /// multi-value field (for example repeated Vorbis comments or a media
    /// server `artists` array). Nil keeps legacy rows and joined text tags
    /// distinguishable from authoritative source boundaries.
    public var sourceArtistNames: [String]? {
        get { core.values.sourceArtistNames }
        set { updateCore { $0.sourceArtistNames = newValue } }
    }
    /// Effective album artist used for album grouping. Full metadata readers
    /// store the embedded album artist when available and otherwise fall back
    /// to the track artist, so a nil value also identifies legacy rows that
    /// have not yet inspected this field.
    public var albumArtistName: String? {
        get { core.values.albumArtistName }
        set { updateCore { $0.albumArtistName = newValue } }
    }
    /// Distinct album artists supplied by a source that exposes a real
    /// multi-value field (such as OpenSubsonic `albumArtists` / `album.artists`
    /// or multi-valued embedded tags). Stored in the shared album-level rare box.
    public var sourceAlbumArtistNames: [String]? {
        get { rare.values.sourceAlbumArtistNames }
        set { updateRare { $0.sourceAlbumArtistNames = newValue } }
    }
    public var duration: TimeInterval {
        get { core.values.duration }
        set { updateCore { $0.duration = SongFiniteNumbers.duration(newValue) } }
    }
    public var fileFormat: AudioFormat {
        get { core.values.fileFormat }
        set { updateCore { $0.fileFormat = newValue } }
    }
    /// 容器里实际的编码。只对装得下多种编码的容器有意义：同一个 `.m4a` 可能是
    /// AAC，也可能是 ALAC，扩展名说明不了音质。读过音轨或服务端报过才有值，
    /// nil 是不知道。与 `fileFormat` 一起存储。
    public var audioCodec: AudioFormat? {
        get { core.values.audioCodec }
        set { updateCore { $0.audioCodec = newValue } }
    }
    public var filePath: String {
        get { core.values.filePath }
        set { updateCore { $0.filePath = newValue } }
    }
    /// The server's displayable file location. Playback still uses the connector's `filePath`.
    public var serverFilePath: String? {
        get { core.serverFilePath }
        set {
            guard newValue != core.serverFilePath else { return }
            let path = SongPathPresentationPolicy.providerPath(newValue)
            guard path != core.serverFilePath else { return }
            core = SongCoreFields.make(core.values, replayGain: core.replayGain, serverFilePath: path)
        }
    }
    public var sourceID: String {
        get { core.values.sourceID }
        set { updateCore { $0.sourceID = newValue } }
    }
    public var fileSize: Int64 {
        get { core.values.fileSize }
        set { updateCore { $0.fileSize = newValue } }
    }
    /// Multiple embedded genres are joined with "; "; use `GenreTagValues`
    /// to recover individual labels without splitting punctuation in names.
    public var genre: String? {
        get { core.values.genre }
        set { updateCore { $0.genre = newValue } }
    }
    public var dateAdded: Date {
        get { core.values.dateAdded }
        set { updateCore { $0.dateAdded = SongFiniteNumbers.dateAdded(newValue) } }
    }
    /// Authoritative catalogue dates, separate from device import time and
    /// file modification time. Albums may predate tracks added to them later.
    /// Every media-server song carries its own date, so it is stored inline:
    /// in the rare box it cost each such song a box of its own.
    public var serverDateAdded: Date? {
        get { SongOptionalDouble.value(serverDateAddedBits).map(Date.init(timeIntervalSinceReferenceDate:)) }
        set { serverDateAddedBits = SongOptionalDouble.bits(newValue?.timeIntervalSinceReferenceDate) }
    }
    public var serverAlbumDateAdded: Date? {
        get { rare.values.serverAlbumDateAdded }
        set { updateRare { $0.serverAlbumDateAdded = SongFiniteNumbers.date(newValue) } }
    }
    public var serverCatalogAlbum: ServerCatalogAlbumReference? {
        get { rare.values.serverCatalogAlbum }
        set { updateRare { $0.serverCatalogAlbum = newValue } }
    }
    /// Source-declared external content; nil means the source did not classify it.
    public var isExternal: Bool? {
        get { rare.values.isExternal }
        set { updateRare { $0.isExternal = newValue } }
    }
    public var coverArtFileName: String? {
        get { core.values.coverArtFileName }
        set { updateCore { $0.coverArtFileName = newValue } }
    }
    /// Source-owned artist artwork reference captured from a server catalogue.
    /// Unlike `artistID`, which is replaced with Primuse's name-derived ID,
    /// this stays in the connector's native namespace so artist views can ask
    /// the originating source for its dedicated image.
    public var artistArtworkFileName: String? {
        get { core.values.artistArtworkFileName }
        set { updateCore { $0.artistArtworkFileName = newValue } }
    }
    public var lyricsFileName: String? {
        get { core.values.lyricsFileName }
        set { updateCore { $0.lyricsFileName = newValue } }
    }
    /// Provider-supplied content identifier — etag, md5, content_hash,
    /// `fs_id` + `local_mtime`, etc. Used by re-scan to detect remote
    /// replacement on cloud drives that don't report a usable
    /// modifiedDate (Baidu, Aliyun, Dropbox, OneDrive). When non-nil on
    /// both sides and different, the file is treated as replaced even
    /// when path and size are identical.
    public var revision: String? {
        get { core.values.revision }
        set { updateCore { $0.revision = newValue } }
    }
    /// FTS5 拼音搜索用的预生成 latin transliteration. nil 表示标题没有
    /// 中文 / 全 ASCII (不需要拼音索引)。只在旧版资料库库表(LibraryDatabase,
    /// 已删除)里填过, 现在没有写入方, 曲库里的歌都不带, 所以放在罕见字段盒里。
    public var titlePinyin: String? {
        get { rare.values.titlePinyin }
        set { updateRare { $0.titlePinyin = newValue } }
    }
    public var artistPinyin: String? {
        get { rare.values.artistPinyin }
        set { updateRare { $0.artistPinyin = newValue } }
    }
    public var albumPinyin: String? {
        get { rare.values.albumPinyin }
        set { updateRare { $0.albumPinyin = newValue } }
    }

    private var numbers = SongNumberFields()
    private var lastModifiedBits = SongOptionalDouble.absent
    private var serverDateAddedBits = SongOptionalDouble.absent
    private var rare = SongRareFields.empty

    public var trackNumber: Int? {
        get { unpackNumber(numbers.trackNumber, .trackNumber) }
        set { numbers.trackNumber = packNumber(newValue, replacing: numbers.trackNumber, .trackNumber) }
    }
    public var discNumber: Int? {
        get { unpackNumber(numbers.discNumber, .discNumber) }
        set { numbers.discNumber = packNumber(newValue, replacing: numbers.discNumber, .discNumber) }
    }
    /// Bit rate in kbps. Source adapters must normalize APIs that report bps.
    public var bitRate: Int? {
        get { unpackNumber(numbers.bitRate, .bitRate) }
        set { numbers.bitRate = packNumber(newValue, replacing: numbers.bitRate, .bitRate) }
    }
    public var sampleRate: Int? {
        get { unpackNumber(numbers.sampleRate, .sampleRate) }
        set { numbers.sampleRate = packNumber(newValue, replacing: numbers.sampleRate, .sampleRate) }
    }
    public var bitDepth: Int? {
        get { unpackNumber(numbers.bitDepth, .bitDepth) }
        set { numbers.bitDepth = packNumber(newValue, replacing: numbers.bitDepth, .bitDepth) }
    }
    /// 读音频帧查出的实际位深:24 bit 的 FLAC 是 16 bit 补零出来的就记 16。
    /// 等于 `bitDepth` 表示查过、没补零(或查不出);nil 是还没查。
    public var effectiveBitDepth: Int? {
        get { unpackNumber(numbers.effectiveBitDepth, .effectiveBitDepth) }
        set {
            numbers.effectiveBitDepth = packNumber(
                newValue, replacing: numbers.effectiveBitDepth, .effectiveBitDepth
            )
        }
    }
    public var year: Int? {
        get { unpackNumber(numbers.year, .year) }
        set { numbers.year = packNumber(newValue, replacing: numbers.year, .year) }
    }
    /// Play count reported by the authenticated media-server account during
    /// the latest catalogue refresh. This is intentionally separate from the
    /// on-device history maintained by Primuse's `PlayHistoryStore`.
    public var serverPlayCount: Int? {
        get { unpackNumber(numbers.serverPlayCount, .serverPlayCount) }
        set { numbers.serverPlayCount = packNumber(newValue, replacing: numbers.serverPlayCount, .serverPlayCount) }
    }
    public var lastModified: Date? {
        get { SongOptionalDouble.value(lastModifiedBits).map(Date.init(timeIntervalSinceReferenceDate:)) }
        set { lastModifiedBits = SongOptionalDouble.bits(newValue?.timeIntervalSinceReferenceDate) }
    }
    public var replayGainTrackGain: Double? {
        get { SongOptionalDouble.value(core.replayGain.trackGain) }
        set { updateReplayGain(\.trackGain, newValue) }
    }
    public var replayGainTrackPeak: Double? {
        get { SongOptionalDouble.value(core.replayGain.trackPeak) }
        set { updateReplayGain(\.trackPeak, newValue) }
    }
    public var replayGainAlbumGain: Double? {
        get { SongOptionalDouble.value(core.replayGain.albumGain) }
        set { updateReplayGain(\.albumGain, newValue) }
    }
    public var replayGainAlbumPeak: Double? {
        get { SongOptionalDouble.value(core.replayGain.albumPeak) }
        set { updateReplayGain(\.albumPeak, newValue) }
    }
    public var contentMetadata: SongContentMetadata? {
        get { rare.values.contentMetadata }
        set { updateRare { $0.contentMetadata = newValue } }
    }
    public var embeddedMediaTracks: EmbeddedMediaTrackInventory? {
        get { contentMetadata?.embeddedMediaTracks }
        set {
            guard newValue != contentMetadata?.embeddedMediaTracks else { return }
            var content = contentMetadata ?? SongContentMetadata()
            content.embeddedMediaTracks = newValue
            contentMetadata = content
        }
    }
    public var mvPath: String? {
        get {
            if let externalMusicVideoPath { return externalMusicVideoPath }
            if let inventory = embeddedMediaTracks { return inventory.hasVideo && !filePath.isEmpty ? filePath : nil }
            guard let path = rare.values.mvPath, !EmbeddedMediaTrackInventory.isStemFileName(path) else { return nil }
            return path
        }
        set { updateRare { $0.mvPath = newValue } }
    }
    /// Original catalogue or directory reference. An embedded video follows the media file across renames.
    public var referencedMusicVideoPath: String? { rare.values.mvPath }
    public var externalMusicVideoPath: String? {
        guard let path = rare.values.mvPath, !path.isEmpty, path != filePath,
              !EmbeddedMediaTrackInventory.isStemFileName(path) else { return nil }
        return path
    }
    public var usesEmbeddedMusicVideo: Bool {
        embeddedMediaTracks?.hasVideo == true && externalMusicVideoPath == nil && !isStandaloneMusicVideo
    }
    /// Source-relative path of the CUE sheet or SACD ISO that defines this virtual track.
    /// Nil for ordinary one-file-per-track songs.
    public var cueSheetPath: String? {
        get { rare.values.cueSheetPath }
        set { updateRare { $0.cueSheetPath = newValue } }
    }
    /// Immutable track ordinal in the SACD area, independent of editable display tags.
    public var sacdTrackNumber: Int? {
        get { rare.values.sacdTrackNumber }
        set { updateRare { $0.sacdTrackNumber = newValue } }
    }
    public var isoAudioTrack: ISOAudioTrack? {
        get { rare.values.isoAudioTrack }
        set { updateRare { $0.isoAudioTrack = SongFiniteNumbers.isoAudioTrack(newValue) } }
    }
    /// Track boundaries inside `filePath`, expressed on the decoded PCM
    /// timeline. INDEX 01 is used for the start; the next INDEX 01 in the same
    /// FILE block is used for the end.
    public var cueStartTime: TimeInterval? {
        get { rare.values.cueStartTime }
        set { updateRare { $0.cueStartTime = SongFiniteNumbers.number(newValue) } }
    }
    public var cueEndTime: TimeInterval? {
        get { rare.values.cueEndTime }
        set { updateRare { $0.cueEndTime = SongFiniteNumbers.number(newValue) } }
    }
    /// 整曲歌词的纯文本 dump (去时间戳), 给 FTS5 全文搜索用。nil 表示
    /// 这首歌没有歌词或还没 backfill 完, MetadataBackfillService 异步读
    /// .lrc 文件填回。
    public var lyricsText: String? {
        get { rare.values.lyricsText }
        set { updateRare { $0.lyricsText = newValue } }
    }
    /// Set only after the user explicitly saves editable metadata. Background
    /// scans and metadata backfill may still refresh technical fields, but must
    /// preserve the user-controlled identity fields while this marker exists.
    public var userMetadataEditedAt: Date? {
        get { rare.values.userMetadataEditedAt }
        set { updateRare { $0.userMetadataEditedAt = SongFiniteNumbers.date(newValue) } }
    }
    /// Apple Music 目录曲目提供的音质版本（无损 / 高解析度无损 / 杜比全景声…）。
    /// nil = 不是 Apple Music 曲目，或者还没查到。标的是「提供哪些版本」而不是
    /// 「正在播什么」，详见 [AudioVariant]。
    public var audioVariants: [AudioVariant]? {
        get { rare.values.audioVariants }
        set { updateRare { $0.audioVariants = newValue } }
    }
    /// The listener's playback range applied to this playing copy (see
    /// `SongPlaybackRangePolicy`). Only the players set it, on the copy they
    /// play; library rows never carry it. Not encoded — `encode(to:)` writes
    /// the whole song's length back — so a copy that reaches a snapshot is
    /// stored as the whole song.
    public var appliedPlaybackRange: AppliedSongPlaybackRange? {
        get { rare.values.appliedPlaybackRange }
        set { updateRare { $0.appliedPlaybackRange = newValue } }
    }
    /// 服务端资料库的 id（Jellyfin/Emby 的库、Plex 的分区、Audiobookshelf 的 library）。
    /// 只有按库组织的服务器源才填；按库声明「音乐 / 有声」的规则靠它认出一首歌属于哪个库，
    /// 条目路径里没有这一层。按库组织的源每首都有，但同一个库的歌值都一样：放在罕见字段盒里，
    /// 装载与扫描入库时按值共用盒子（`SongRareFieldPool`），整个库只占一份。
    public var serverLibraryID: String? {
        get { rare.values.serverLibraryID }
        set { updateRare { $0.serverLibraryID = newValue } }
    }

    public init(
        id: String,
        title: String,
        albumID: String? = nil,
        artistID: String? = nil,
        albumTitle: String? = nil,
        artistName: String? = nil,
        sourceArtistNames: [String]? = nil,
        albumArtistName: String? = nil,
        trackNumber: Int? = nil,
        discNumber: Int? = nil,
        duration: TimeInterval = 0,
        fileFormat: AudioFormat,
        filePath: String,
        sourceID: String,
        fileSize: Int64 = 0,
        bitRate: Int? = nil,
        sampleRate: Int? = nil,
        bitDepth: Int? = nil,
        genre: String? = nil,
        year: Int? = nil,
        lastModified: Date? = nil,
        dateAdded: Date = Date(),
        serverPlayCount: Int? = nil,
        coverArtFileName: String? = nil,
        artistArtworkFileName: String? = nil,
        lyricsFileName: String? = nil,
        mvPath: String? = nil,
        replayGainTrackGain: Double? = nil,
        replayGainTrackPeak: Double? = nil,
        replayGainAlbumGain: Double? = nil,
        replayGainAlbumPeak: Double? = nil,
        cueSheetPath: String? = nil,
        cueStartTime: TimeInterval? = nil,
        cueEndTime: TimeInterval? = nil,
        sacdTrackNumber: Int? = nil,
        isoAudioTrack: ISOAudioTrack? = nil,
        revision: String? = nil,
        titlePinyin: String? = nil,
        artistPinyin: String? = nil,
        albumPinyin: String? = nil,
        lyricsText: String? = nil,
        userMetadataEditedAt: Date? = nil,
        audioVariants: [AudioVariant]? = nil,
        serverLibraryID: String? = nil,
        audioCodec: AudioFormat? = nil,
        effectiveBitDepth: Int? = nil,
        serverDateAdded: Date? = nil,
        serverAlbumDateAdded: Date? = nil,
        contentMetadata: SongContentMetadata? = nil,
        serverCatalogAlbum: ServerCatalogAlbumReference? = nil,
        isExternal: Bool? = nil,
        serverFilePath: String? = nil,
        sourceAlbumArtistNames: [String]? = nil
    ) {
        core = SongCoreFields.make(.init(
            id: id,
            title: title,
            albumID: albumID,
            artistID: artistID,
            albumTitle: albumTitle,
            artistName: artistName,
            sourceArtistNames: sourceArtistNames,
            albumArtistName: albumArtistName,
            duration: SongFiniteNumbers.duration(duration),
            fileFormat: fileFormat,
            audioCodec: audioCodec,
            filePath: filePath,
            sourceID: sourceID,
            fileSize: fileSize,
            genre: genre,
            dateAdded: SongFiniteNumbers.dateAdded(dateAdded),
            coverArtFileName: coverArtFileName,
            artistArtworkFileName: artistArtworkFileName,
            lyricsFileName: lyricsFileName,
            revision: revision
        ), replayGain: SongReplayGainFields(
            trackGain: SongOptionalDouble.bits(replayGainTrackGain), trackPeak: SongOptionalDouble.bits(replayGainTrackPeak),
            albumGain: SongOptionalDouble.bits(replayGainAlbumGain), albumPeak: SongOptionalDouble.bits(replayGainAlbumPeak)
        ), serverFilePath: SongPathPresentationPolicy.providerPath(serverFilePath))
        self.trackNumber = trackNumber
        self.discNumber = discNumber
        self.bitRate = bitRate
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.effectiveBitDepth = effectiveBitDepth
        self.year = year
        self.serverPlayCount = serverPlayCount
        self.lastModified = lastModified
        self.serverDateAdded = serverDateAdded
        if mvPath != nil || cueSheetPath != nil || cueStartTime != nil || cueEndTime != nil || sacdTrackNumber != nil || isoAudioTrack != nil
            || lyricsText != nil || userMetadataEditedAt != nil || audioVariants != nil
            || serverAlbumDateAdded != nil || contentMetadata != nil || serverCatalogAlbum != nil || isExternal != nil
            || titlePinyin != nil || artistPinyin != nil || albumPinyin != nil || serverLibraryID != nil
            || sourceAlbumArtistNames != nil {
            var values = SongRareFields.Values()
            values.sourceAlbumArtistNames = sourceAlbumArtistNames
            values.contentMetadata = contentMetadata
            values.mvPath = mvPath
            values.cueSheetPath = cueSheetPath
            values.cueStartTime = SongFiniteNumbers.number(cueStartTime)
            values.cueEndTime = SongFiniteNumbers.number(cueEndTime)
            values.sacdTrackNumber = sacdTrackNumber
            values.isoAudioTrack = SongFiniteNumbers.isoAudioTrack(isoAudioTrack)
            values.lyricsText = lyricsText
            values.userMetadataEditedAt = SongFiniteNumbers.date(userMetadataEditedAt)
            values.audioVariants = audioVariants
            values.serverAlbumDateAdded = SongFiniteNumbers.date(serverAlbumDateAdded)
            values.serverCatalogAlbum = serverCatalogAlbum
            values.isExternal = isExternal
            values.titlePinyin = titlePinyin
            values.artistPinyin = artistPinyin
            values.albumPinyin = albumPinyin
            values.serverLibraryID = serverLibraryID
            values.overflowNumbers = rare.values.overflowNumbers
            rare = SongRareFields.make(values)
        }
    }

    // MARK: - Codable (same keys and shape as the former synthesized form)

    private enum CodingKeys: String, CodingKey {
        case id, title, albumID, artistID, albumTitle, artistName, sourceArtistNames, albumArtistName, sourceAlbumArtistNames
        case trackNumber, discNumber, duration, fileFormat, filePath, serverFilePath, sourceID, fileSize
        case bitRate, sampleRate, bitDepth, genre, year, lastModified, dateAdded, serverPlayCount
        case coverArtFileName, artistArtworkFileName, lyricsFileName, mvPath
        case replayGainTrackGain, replayGainTrackPeak, replayGainAlbumGain, replayGainAlbumPeak
        case cueSheetPath, cueStartTime, cueEndTime, sacdTrackNumber, isoAudioTrack, revision, titlePinyin, artistPinyin, albumPinyin
        case lyricsText, userMetadataEditedAt, audioVariants, serverLibraryID, audioCodec
        case effectiveBitDepth
        case serverDateAdded, serverAlbumDateAdded, contentMetadata, serverCatalogAlbum, isExternal
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(String.self, forKey: .id),
            title: try container.decode(String.self, forKey: .title),
            albumID: try container.decodeIfPresent(String.self, forKey: .albumID),
            artistID: try container.decodeIfPresent(String.self, forKey: .artistID),
            albumTitle: try container.decodeIfPresent(String.self, forKey: .albumTitle),
            artistName: try container.decodeIfPresent(String.self, forKey: .artistName),
            sourceArtistNames: try container.decodeIfPresent([String].self, forKey: .sourceArtistNames),
            albumArtistName: try container.decodeIfPresent(String.self, forKey: .albumArtistName),
            trackNumber: try container.decodeIfPresent(Int.self, forKey: .trackNumber),
            discNumber: try container.decodeIfPresent(Int.self, forKey: .discNumber),
            duration: try container.decode(TimeInterval.self, forKey: .duration),
            fileFormat: try container.decode(AudioFormat.self, forKey: .fileFormat),
            filePath: try container.decode(String.self, forKey: .filePath),
            sourceID: try container.decode(String.self, forKey: .sourceID),
            fileSize: try container.decode(Int64.self, forKey: .fileSize),
            bitRate: try container.decodeIfPresent(Int.self, forKey: .bitRate),
            sampleRate: try container.decodeIfPresent(Int.self, forKey: .sampleRate),
            bitDepth: try container.decodeIfPresent(Int.self, forKey: .bitDepth),
            genre: try container.decodeIfPresent(String.self, forKey: .genre),
            year: try container.decodeIfPresent(Int.self, forKey: .year),
            lastModified: try container.decodeIfPresent(Date.self, forKey: .lastModified),
            dateAdded: try container.decode(Date.self, forKey: .dateAdded),
            serverPlayCount: try container.decodeIfPresent(Int.self, forKey: .serverPlayCount),
            coverArtFileName: try container.decodeIfPresent(String.self, forKey: .coverArtFileName),
            artistArtworkFileName: try container.decodeIfPresent(String.self, forKey: .artistArtworkFileName),
            lyricsFileName: try container.decodeIfPresent(String.self, forKey: .lyricsFileName),
            mvPath: try container.decodeIfPresent(String.self, forKey: .mvPath),
            replayGainTrackGain: try container.decodeIfPresent(Double.self, forKey: .replayGainTrackGain),
            replayGainTrackPeak: try container.decodeIfPresent(Double.self, forKey: .replayGainTrackPeak),
            replayGainAlbumGain: try container.decodeIfPresent(Double.self, forKey: .replayGainAlbumGain),
            replayGainAlbumPeak: try container.decodeIfPresent(Double.self, forKey: .replayGainAlbumPeak),
            cueSheetPath: try container.decodeIfPresent(String.self, forKey: .cueSheetPath),
            cueStartTime: try container.decodeIfPresent(TimeInterval.self, forKey: .cueStartTime),
            cueEndTime: try container.decodeIfPresent(TimeInterval.self, forKey: .cueEndTime),
            sacdTrackNumber: try container.decodeIfPresent(Int.self, forKey: .sacdTrackNumber),
            isoAudioTrack: try container.decodeIfPresent(ISOAudioTrack.self, forKey: .isoAudioTrack),
            revision: try container.decodeIfPresent(String.self, forKey: .revision),
            titlePinyin: try container.decodeIfPresent(String.self, forKey: .titlePinyin),
            artistPinyin: try container.decodeIfPresent(String.self, forKey: .artistPinyin),
            albumPinyin: try container.decodeIfPresent(String.self, forKey: .albumPinyin),
            lyricsText: try container.decodeIfPresent(String.self, forKey: .lyricsText),
            userMetadataEditedAt: try container.decodeIfPresent(Date.self, forKey: .userMetadataEditedAt),
            audioVariants: try container.decodeIfPresent([AudioVariant].self, forKey: .audioVariants),
            serverLibraryID: try container.decodeIfPresent(String.self, forKey: .serverLibraryID),
            // 不认识的值（更新版本加的编码）当作不知道，别让整首歌解不出来。
            audioCodec: try? container.decodeIfPresent(AudioFormat.self, forKey: .audioCodec),
            effectiveBitDepth: try container.decodeIfPresent(Int.self, forKey: .effectiveBitDepth),
            serverDateAdded: try container.decodeIfPresent(Date.self, forKey: .serverDateAdded),
            serverAlbumDateAdded: try container.decodeIfPresent(Date.self, forKey: .serverAlbumDateAdded),
            contentMetadata: try container.decodeIfPresent(SongContentMetadata.self, forKey: .contentMetadata),
            serverCatalogAlbum: try container.decodeIfPresent(ServerCatalogAlbumReference.self, forKey: .serverCatalogAlbum),
            isExternal: try container.decodeIfPresent(Bool.self, forKey: .isExternal),
            serverFilePath: try container.decodeIfPresent(String.self, forKey: .serverFilePath),
            sourceAlbumArtistNames: try container.decodeIfPresent([String].self, forKey: .sourceAlbumArtistNames)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(albumID, forKey: .albumID)
        try container.encodeIfPresent(artistID, forKey: .artistID)
        try container.encodeIfPresent(albumTitle, forKey: .albumTitle)
        try container.encodeIfPresent(artistName, forKey: .artistName)
        try container.encodeIfPresent(sourceArtistNames, forKey: .sourceArtistNames)
        try container.encodeIfPresent(albumArtistName, forKey: .albumArtistName)
        try container.encodeIfPresent(sourceAlbumArtistNames, forKey: .sourceAlbumArtistNames)
        try container.encodeIfPresent(trackNumber, forKey: .trackNumber)
        try container.encodeIfPresent(discNumber, forKey: .discNumber)
        try container.encode(SongFiniteNumbers.duration(appliedPlaybackRange?.songDuration ?? duration), forKey: .duration)
        try container.encode(fileFormat, forKey: .fileFormat)
        try container.encode(filePath, forKey: .filePath)
        try container.encodeIfPresent(serverFilePath, forKey: .serverFilePath)
        try container.encode(sourceID, forKey: .sourceID)
        try container.encode(fileSize, forKey: .fileSize)
        try container.encodeIfPresent(bitRate, forKey: .bitRate)
        try container.encodeIfPresent(sampleRate, forKey: .sampleRate)
        try container.encodeIfPresent(bitDepth, forKey: .bitDepth)
        try container.encodeIfPresent(genre, forKey: .genre)
        try container.encodeIfPresent(year, forKey: .year)
        try container.encodeIfPresent(lastModified, forKey: .lastModified)
        try container.encode(dateAdded, forKey: .dateAdded)
        try container.encodeIfPresent(serverDateAdded, forKey: .serverDateAdded)
        try container.encodeIfPresent(serverAlbumDateAdded, forKey: .serverAlbumDateAdded)
        try container.encodeIfPresent(serverCatalogAlbum, forKey: .serverCatalogAlbum)
        try container.encodeIfPresent(isExternal, forKey: .isExternal)
        try container.encodeIfPresent(serverPlayCount, forKey: .serverPlayCount)
        try container.encodeIfPresent(coverArtFileName, forKey: .coverArtFileName)
        try container.encodeIfPresent(artistArtworkFileName, forKey: .artistArtworkFileName)
        try container.encodeIfPresent(lyricsFileName, forKey: .lyricsFileName)
        try container.encodeIfPresent(contentMetadata, forKey: .contentMetadata)
        try container.encodeIfPresent(rare.values.mvPath, forKey: .mvPath)
        try container.encodeIfPresent(replayGainTrackGain, forKey: .replayGainTrackGain)
        try container.encodeIfPresent(replayGainTrackPeak, forKey: .replayGainTrackPeak)
        try container.encodeIfPresent(replayGainAlbumGain, forKey: .replayGainAlbumGain)
        try container.encodeIfPresent(replayGainAlbumPeak, forKey: .replayGainAlbumPeak)
        try container.encodeIfPresent(cueSheetPath, forKey: .cueSheetPath)
        try container.encodeIfPresent(cueStartTime, forKey: .cueStartTime)
        try container.encodeIfPresent(cueEndTime, forKey: .cueEndTime)
        try container.encodeIfPresent(sacdTrackNumber, forKey: .sacdTrackNumber)
        try container.encodeIfPresent(isoAudioTrack, forKey: .isoAudioTrack)
        try container.encodeIfPresent(revision, forKey: .revision)
        try container.encodeIfPresent(titlePinyin, forKey: .titlePinyin)
        try container.encodeIfPresent(artistPinyin, forKey: .artistPinyin)
        try container.encodeIfPresent(albumPinyin, forKey: .albumPinyin)
        try container.encodeIfPresent(lyricsText, forKey: .lyricsText)
        try container.encodeIfPresent(userMetadataEditedAt, forKey: .userMetadataEditedAt)
        try container.encodeIfPresent(audioVariants, forKey: .audioVariants)
        try container.encodeIfPresent(serverLibraryID, forKey: .serverLibraryID)
        try container.encodeIfPresent(audioCodec, forKey: .audioCodec)
        try container.encodeIfPresent(effectiveBitDepth, forKey: .effectiveBitDepth)
    }

    // MARK: - Packed storage

    @inline(__always)
    private func unpackNumber(_ raw: Int32, _ slot: SongNumberFields.Slot) -> Int? {
        switch raw {
        case SongNumberFields.absent: return nil
        case SongNumberFields.overflow: return rare.values.overflowNumbers[slot.rawValue]
        default: return Int(raw)
        }
    }

    private mutating func packNumber(_ value: Int?, replacing previous: Int32, _ slot: SongNumberFields.Slot) -> Int32 {
        if let value, let packed = Int32(exactly: value),
           packed != SongNumberFields.absent, packed != SongNumberFields.overflow {
            if previous == SongNumberFields.overflow { updateRare { $0.overflowNumbers[slot.rawValue] = nil } }
            return packed
        }
        guard let value else {
            if previous == SongNumberFields.overflow { updateRare { $0.overflowNumbers[slot.rawValue] = nil } }
            return SongNumberFields.absent
        }
        updateRare { $0.overflowNumbers[slot.rawValue] = value }
        return SongNumberFields.overflow
    }

    private mutating func updateCore(_ change: (inout SongCoreFields.Values) -> Void) {
        if !isKnownUniquelyReferenced(&core) {
            core = SongCoreFields.make(core.values, replayGain: core.replayGain, serverFilePath: core.serverFilePath)
        }
        change(&core.values)
    }

    private mutating func updateReplayGain(_ key: WritableKeyPath<SongReplayGainFields, UInt64>, _ value: Double?) {
        var gain = core.replayGain
        let bits = SongOptionalDouble.bits(value)
        guard gain[keyPath: key] != bits else { return }
        gain[keyPath: key] = bits
        core = SongCoreFields.make(core.values, replayGain: gain, serverFilePath: core.serverFilePath)
    }

    private mutating func updateRare(_ change: (inout SongRareFields.Values) -> Void) {
        var values = rare.values
        change(&values)
        guard values != rare.values else { return }
        rare = SongRareFields.make(values)
    }
}

/// `Int?` fields of `Song` as `Int32`. Values that don't fit are kept in
/// `SongRareFields.overflowNumbers`.
private struct SongNumberFields: Hashable, Sendable {
    static let absent = Int32.min
    static let overflow = Int32.min + 1

    enum Slot: UInt8 {
        case trackNumber, discNumber, bitRate, sampleRate, bitDepth, year, serverPlayCount
        case effectiveBitDepth
    }

    var trackNumber = absent
    var discNumber = absent
    var bitRate = absent
    var sampleRate = absent
    var bitDepth = absent
    var year = absent
    var serverPlayCount = absent
    var effectiveBitDepth = absent
}

/// `Double?` as its bit pattern, so a missing value costs 8 bytes instead of
/// 9 padded to 16, and equality stays exact (nil equals nil).
private enum SongOptionalDouble {
    /// A NaN payload no decoder or arithmetic produces.
    static let absent: UInt64 = 0x7FF8_0000_5052_494D

    static func bits(_ value: Double?) -> UInt64 {
        SongFiniteNumbers.number(value).map(\.bitPattern) ?? absent
    }

    static func value(_ bits: UInt64) -> Double? {
        bits == absent ? nil : Double(bitPattern: bits)
    }
}

/// Mutable only through Song's uniqueness-checked setter. Separate Song values
/// may cross executors; a write first detaches their shared storage.
private class SongCoreFields: Hashable, @unchecked Sendable {
    struct Values: Hashable, Sendable {
        var id: String
        var title: String
        var albumID: String?
        var artistID: String?
        var albumTitle: String?
        var artistName: String?
        var sourceArtistNames: [String]?
        var albumArtistName: String?
        var duration: TimeInterval
        var fileFormat: AudioFormat
        var audioCodec: AudioFormat?
        var filePath: String
        var sourceID: String
        var fileSize: Int64
        var genre: String?
        var dateAdded: Date
        var coverArtFileName: String?
        var artistArtworkFileName: String?
        // `lyricsFileName` and `revision` stay here: file and cloud-drive
        // scanners set them on most songs of those sources, and moving them
        // would give each of those songs a rare box of its own.
        var lyricsFileName: String?
        var revision: String?
    }

    final var values: Values
    var replayGain: SongReplayGainFields { .empty }
    var serverFilePath: String? { nil }

    init(_ values: Values) { self.values = values }

    static func make(_ values: Values, replayGain: SongReplayGainFields, serverFilePath: String?) -> SongCoreFields {
        if let serverFilePath {
            if replayGain == .empty { return SongCoreWithFilePath(values, serverFilePath) }
            return SongCoreWithFilePathAndReplayGain(values, serverFilePath, replayGain)
        }
        if replayGain == .empty { return SongCoreFields(values) }
        return SongCoreWithReplayGain(values, replayGain)
    }

    static func == (lhs: SongCoreFields, rhs: SongCoreFields) -> Bool {
        lhs.values == rhs.values && lhs.replayGain == rhs.replayGain && lhs.serverFilePath == rhs.serverFilePath
    }

    final func hash(into hasher: inout Hasher) {
        hasher.combine(values)
        hasher.combine(replayGain)
        hasher.combine(serverFilePath)
    }
}

private struct SongReplayGainFields: Hashable {
    var trackGain = SongOptionalDouble.absent
    var trackPeak = SongOptionalDouble.absent
    var albumGain = SongOptionalDouble.absent
    var albumPeak = SongOptionalDouble.absent
    static let empty = Self()
}

/// A tagged track extends its existing core allocation. Untagged tracks pay neither
/// the four values nor an extra pointer; album-level rare fields can still be shared.
private final class SongCoreWithReplayGain: SongCoreFields, @unchecked Sendable {
    private let gain: SongReplayGainFields
    override var replayGain: SongReplayGainFields { gain }

    init(_ values: Values, _ gain: SongReplayGainFields) {
        self.gain = gain
        super.init(values)
    }
}

/// A file path is unique to the track. Keep it out of the pooled album fields and
/// allocate it only for tracks whose server actually supplied one.
private class SongCoreWithFilePath: SongCoreFields, @unchecked Sendable {
    private let path: String
    final override var serverFilePath: String? { path }

    init(_ values: Values, _ path: String) {
        self.path = path
        super.init(values)
    }
}

private final class SongCoreWithFilePathAndReplayGain: SongCoreWithFilePath, @unchecked Sendable {
    private let gain: SongReplayGainFields
    override var replayGain: SongReplayGainFields { gain }

    init(_ values: Values, _ path: String, _ gain: SongReplayGainFields) {
        self.gain = gain
        super.init(values, path)
    }
}

/// Fields almost every song leaves empty, boxed so they cost one pointer.
/// Immutable: a change makes a new box, and all-empty values share `empty`.
/// Album- or library-level values (server catalogue album, album date, library
/// id) are the same on every song of the album, so loading and scan ingest
/// share one box between them (`SongRareFieldPool`).
private final class SongRareFields: Hashable, Sendable {
    struct Values: Hashable, Sendable {
        var sourceAlbumArtistNames: [String]?
        // `Date?` 占 9 字节、后面按 8 字节对齐留出 7 字节空隙:一字节的 `isExternal` 紧跟在它后面
        // 正好填进去,整个盒子(含 16 字节头)才留在 512 字节那一档(`SongCompactStorageTests`)。
        var serverAlbumDateAdded: Date?
        var isExternal: Bool?
        var serverCatalogAlbum: ServerCatalogAlbumReference?
        var serverLibraryID: String?
        var titlePinyin: String?
        var artistPinyin: String?
        var albumPinyin: String?
        var contentMetadata: SongContentMetadata?
        var mvPath: String?
        var cueSheetPath: String?
        var cueStartTime: TimeInterval?
        var cueEndTime: TimeInterval?
        var sacdTrackNumber: Int?
        var isoAudioTrack: ISOAudioTrack?
        var lyricsText: String?
        var userMetadataEditedAt: Date?
        var audioVariants: [AudioVariant]?
        var overflowNumbers: [UInt8: Int] = [:]
        /// Transient: see `Song.appliedPlaybackRange`.
        var appliedPlaybackRange: AppliedSongPlaybackRange?

        /// No value that is specific to one song: such a box can stand in for
        /// every song with the same values.
        var isShareable: Bool {
            mvPath == nil && cueSheetPath == nil && cueStartTime == nil && cueEndTime == nil
                && sacdTrackNumber == nil && isoAudioTrack == nil && lyricsText == nil
                && userMetadataEditedAt == nil && overflowNumbers.isEmpty
                && appliedPlaybackRange == nil && titlePinyin == nil
        }
    }

    static let empty = SongRareFields(Values())

    let values: Values

    private init(_ values: Values) {
        self.values = values
    }

    static func make(_ values: Values) -> SongRareFields {
        values == empty.values ? empty : SongRareFields(values)
    }

    static func == (lhs: SongRareFields, rhs: SongRareFields) -> Bool {
        lhs === rhs || lhs.values == rhs.values
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(values)
    }
}

/// Rare-field boxes seen while loading or ingesting a library, keyed by value.
/// A Subsonic/Navidrome song has its server catalogue album and album date in
/// the rare box, a Jellyfin/Emby/Plex song its library id: without sharing,
/// every song of a 450K-song server library held a box of its own (~512 B
/// each). Only boxes without per-song values are kept (`isShareable`), so the
/// pool grows with albums and libraries, not with songs.
struct SongRareFieldPool {
    fileprivate var boxes = Set<SongRareFields>()
    /// Rows arrive album by album (store order, scan batches): comparing with
    /// the previous box first skips most hash lookups.
    fileprivate var previous: SongRareFields?

    init() {}

    var count: Int { boxes.count }
}

extension Song {
    /// Points this song at the pooled box with the same rare values. Values,
    /// equality and hashing are unchanged; the box is immutable, so a later
    /// edit of either song makes that song a box of its own.
    mutating func shareRareFields(in pool: inout SongRareFieldPool) {
        let box = rare
        guard box !== SongRareFields.empty, box.values.isShareable else { return }
        if let previous = pool.previous, previous === box || previous.values == box.values {
            rare = previous
            return
        }
        let (inserted, member) = pool.boxes.insert(box)
        if !inserted, member !== box { rare = member }
        pool.previous = member
    }

    /// Restores a server file path exactly as the library row stored it. The
    /// public setter re-normalizes, which is not idempotent for every input;
    /// the catalog row codec must give back the value it was handed.
    mutating func restoreStoredServerFilePath(_ path: String?) {
        guard path != core.serverFilePath else { return }
        core = SongCoreFields.make(core.values, replayGain: core.replayGain, serverFilePath: path)
    }

    /// Storage introspection for the size and sharing tests.
    var hasRareFieldBoxForTesting: Bool { rare !== SongRareFields.empty }

    func sharesRareFieldBoxForTesting(with other: Song) -> Bool { rare === other.rare }
}

/// Storage introspection for the size tests.
enum SongStorageLayout {
    /// Bytes of the shared core box's fields; the box adds a 16-byte header.
    static var coreFieldsSize: Int { MemoryLayout<SongCoreFields.Values>.size }
    static var rareFieldsSize: Int { MemoryLayout<SongRareFields.Values>.size }
}

/// Encodes a connector-relative artwork reference together with the source
/// that owns it. `Artist.thumbnailPath` has only one persisted string slot, so
/// the ownership must travel with the reference for adaptive source routing to
/// select the correct credentials and LAN/public endpoint at display time.
public enum SourceOwnedArtworkReference {
    public struct Resolved: Equatable, Sendable {
        public let sourceID: String
        public let reference: String
        /// Changes the local decode/cache identity without mutating the
        /// connector-owned reference that is used for the actual fetch.
        public let cacheDiscriminator: String?

        public init(
            sourceID: String,
            reference: String,
            cacheDiscriminator: String? = nil
        ) {
            self.sourceID = sourceID
            self.reference = reference
            self.cacheDiscriminator = cacheDiscriminator
        }
    }

    private static let prefix = "primuse-source-artwork:"

    public static func make(
        sourceID: String,
        reference: String,
        cacheDiscriminator: String? = nil
    ) -> String? {
        guard !sourceID.isEmpty, !reference.isEmpty,
              !sourceID.contains("\0"), !reference.contains("\0"),
              cacheDiscriminator?.contains("\0") != true else { return nil }
        var components = [sourceID, reference]
        if let cacheDiscriminator, !cacheDiscriminator.isEmpty {
            components.append(cacheDiscriminator)
        }
        let payload = Data(components.joined(separator: "\0").utf8)
        let encoded = payload.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return prefix + encoded
    }

    public static func resolve(_ value: String?) -> Resolved? {
        guard let value, value.hasPrefix(prefix) else { return nil }
        var encoded = String(value.dropFirst(prefix.count))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = (4 - encoded.count % 4) % 4
        if padding > 0 { encoded.append(String(repeating: "=", count: padding)) }
        guard let payload = Data(base64Encoded: encoded) else { return nil }
        let components = payload.split(separator: 0, omittingEmptySubsequences: false)
        guard (2...3).contains(components.count),
              let sourceID = String(data: components[0], encoding: .utf8),
              let reference = String(data: components[1], encoding: .utf8),
              !sourceID.isEmpty, !reference.isEmpty else { return nil }
        let cacheDiscriminator = components.count == 3
            ? String(data: components[2], encoding: .utf8)
            : nil
        return Resolved(
            sourceID: sourceID,
            reference: reference,
            cacheDiscriminator: cacheDiscriminator?.isEmpty == true
                ? nil
                : cacheDiscriminator
        )
    }
}

public struct AlbumGroupingIdentity: Hashable, Sendable {
    public let albumTitle: String
    public let artistName: String
    /// 专辑版本(规范化后的写法,显示用);没有版本为 nil,专辑 id 与原来逐字节相同。比较与哈希只看
    /// `albumVersionKey`:版本只差大小写的是同一张专辑。
    public let albumVersion: String?

    public init(albumTitle: String, artistName: String, albumVersion: String? = nil) {
        self.albumTitle = albumTitle
        self.artistName = artistName
        self.albumVersion = AlbumVersionPolicy.normalized(albumVersion)
    }

    public var albumVersionKey: String? { albumVersion?.lowercased() }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.albumTitle == rhs.albumTitle && lhs.artistName == rhs.artistName && lhs.albumVersionKey == rhs.albumVersionKey
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(albumTitle)
        hasher.combine(artistName)
        hasher.combine(albumVersionKey)
    }
}

public enum AlbumGroupingPolicy {
    /// Returns the album-level artist when supplied by the source, otherwise
    /// the track artist. Call this when a source has completed metadata
    /// inspection so legacy nil values can be distinguished from a known
    /// fallback.
    public static func resolvedAlbumArtistName(
        albumArtistName: String?,
        trackArtistName: String?
    ) -> String? {
        normalized(albumArtistName) ?? normalized(trackArtistName)
    }

    /// Keeps an explicit album artist stable while allowing the track-artist
    /// fallback to follow a deliberate artist change.
    public static func updatedAlbumArtistName(
        existingAlbumArtistName: String?,
        previousTrackArtistName: String?,
        updatedTrackArtistName: String?,
        incomingAlbumArtistName: String? = nil
    ) -> String? {
        if let incoming = normalized(incomingAlbumArtistName) {
            return incoming
        }

        let existing = normalized(existingAlbumArtistName)
        if existing == nil || equivalent(existing, normalized(previousTrackArtistName)) {
            return normalized(updatedTrackArtistName)
        }
        return existing
    }

    /// Whether a stored album artist is only the per-track fallback this type
    /// writes when the source supplied no album artist at all. Such a value
    /// stands for no tag, so a later pass that can read one must be allowed to
    /// replace it; treating it as an answer is what keeps one album split into
    /// one entry per track artist.
    public static func isTrackArtistFallback(
        albumArtistName: String?,
        trackArtistName: String?
    ) -> Bool {
        guard let albumArtist = normalized(albumArtistName),
              let trackArtist = normalized(trackArtistName) else { return false }
        return albumArtist.caseInsensitiveCompare(trackArtist) == .orderedSame
    }

    /// 服务端曲库(Subsonic 一族)里，这首歌所属那张专辑的艺术家怎么用。服务端按专辑名把
    /// 几首歌并成一张(Navidrome 的 `PID.Album`)时，没有专辑艺术家标签的各首只带着各自
    /// 退回的曲目艺术家，按「专辑艺术家 + 专辑名」分组就会每首拆成一张；这种退回值让位给
    /// 服务端专辑的艺术家。歌自己带着别的专辑艺术家(真有标签)时照旧用自己的。
    public static func serverCatalogAlbumArtistName(
        trackAlbumArtistName: String?,
        serverAlbumArtistName: String?,
        trackArtistName: String?
    ) -> String? {
        let own = normalized(trackAlbumArtistName)
        if let own, !isTrackArtistFallback(albumArtistName: own, trackArtistName: trackArtistName) {
            return own
        }
        guard let server = normalized(serverAlbumArtistName), !equivalent(server, own) else {
            return own
        }
        return server
    }

    /// `albumVersion`:专辑版本(`Song.albumVersion`)。有值时同名同艺人的不同版本是不同的专辑(#35)。
    public static func identity(
        albumTitle: String?,
        albumVersion: String?,
        albumArtistName: String?,
        trackArtistName: String?,
        unknownArtistName: String
    ) -> AlbumGroupingIdentity? {
        guard let albumTitle = normalized(albumTitle) else { return nil }
        let artistName = resolvedAlbumArtistName(
            albumArtistName: albumArtistName,
            trackArtistName: trackArtistName
        ) ?? unknownArtistName
        return AlbumGroupingIdentity(albumTitle: albumTitle, artistName: artistName, albumVersion: albumVersion)
    }

    /// Older persisted songs predate albumArtistName. Callers must provide an
    /// independent persisted completion marker: absence is a valid inspected
    /// result and must not force every later scan to reread the same file.
    public static func requiresMetadataRefresh(
        albumTitle: String?,
        albumArtistName: String?,
        metadataInspectionComplete: Bool
    ) -> Bool {
        !metadataInspectionComplete
            && normalized(albumTitle) != nil
            && normalized(albumArtistName) == nil
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func equivalent(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs.caseInsensitiveCompare(rhs) == .orderedSame
    }
}

/// Repairs metadata text that a media server or tagger decoded with the wrong
/// character set. The encoding analysis lives in `TextEncodingRepair`; this
/// type adds the library-specific policy on top of it — which fields are worth
/// re-deriving from a filename once the original bytes are unrecoverable.
public enum MediaMetadataTextRepair {
    /// Use the file's independent identity for ambiguous encodings and lost
    /// tag bytes. IDs and playback paths remain unchanged; grouping is rebuilt
    /// by the library after this correction.
    @discardableResult
    public static func repairFileBackedMetadata(in song: inout Song) -> Bool {
        guard song.userMetadataEditedAt == nil, !song.isCueTrack,
              AudioFormat.from(fileExtension: (song.filePath as NSString).pathExtension) != nil else { return false }
        let originalTitle = song.title
        let originalArtist = song.artistName
        let originalAlbum = song.albumTitle
        let originalAlbumArtist = song.albumArtistName
        let originalSourceArtists = song.sourceArtistNames
        let originalSourceAlbumArtists = song.sourceAlbumArtistNames
        let fileReferences = fileNameReferences(from: song.filePath)
        var titleReference = fileReferences.title
        var artistReference = fileReferences.artist.map { artist in
            startsWithNumber(artist)
                ? artist.replacingOccurrences(
                    of: #"^(?:\d{1,3}[.、-]\s*|\d{1,3}\s+)(?=\D)"#, with: "", options: .regularExpression
                )
                : artist
        }
        if let artist = artistReference, let title = titleReference,
           ArtistIdentityPolicy.groupingKey(repairedTagValue(song.title)) == ArtistIdentityPolicy.groupingKey(artist),
           ArtistIdentityPolicy.groupingKey(artist) != ArtistIdentityPolicy.groupingKey(title) {
            // Some libraries use Title - Artist instead of Artist - Title.
            // An intact title tag identifies the ordering independently.
            titleReference = artist
            artistReference = title
        }
        let folder = ((song.filePath as NSString).deletingLastPathComponent as NSString).lastPathComponent

        song.title = repairedField(song.title, reference: titleReference) ?? song.title
        song.artistName = repairedArtistField(song.artistName, reference: artistReference)
        song.albumArtistName = repairedArtistField(song.albumArtistName, reference: artistReference)
        song.albumTitle = repairedField(song.albumTitle, reference: folder, allowsFallback: false)
        if let names = song.sourceArtistNames {
            let references = ArtistNameParser.names(rawName: artistReference)
            song.sourceArtistNames = names.compactMap { name in
                if name == originalArtist { return song.artistName }
                for reference in references {
                    if let corrected = TextEncodingRepair.repaired(name, corroboratedBy: reference) {
                        return corrected
                    }
                }
                return repairedField(name, reference: nil)
            }
        }
        if let names = song.sourceAlbumArtistNames {
            let references = ArtistNameParser.names(rawName: artistReference)
            let repairedNames = names.compactMap { name -> String? in
                if name == originalAlbumArtist { return song.albumArtistName }
                for reference in references {
                    if let corrected = TextEncodingRepair.repaired(name, corroboratedBy: reference) {
                        return corrected
                    }
                }
                return repairedField(name, reference: nil)
            }
            song.sourceAlbumArtistNames = repairedNames.count > 1 ? repairedNames : nil
        }
        if song.title != originalTitle { song.titlePinyin = nil }
        if song.artistName != originalArtist { song.artistPinyin = nil }
        if song.albumTitle != originalAlbum { song.albumPinyin = nil }
        return song.title != originalTitle || song.artistName != originalArtist
            || song.albumTitle != originalAlbum || song.albumArtistName != originalAlbumArtist
            || song.sourceArtistNames != originalSourceArtists
            || song.sourceAlbumArtistNames != originalSourceAlbumArtists
    }

    private static func repairedArtistField(_ value: String?, reference: String?) -> String? {
        if let value {
            // 整库装载时每首都要过这里：先看有没有正则必需的字面字符，没有就不跑正则。
            let scalars = value.unicodeScalars
            let isPromotion = (scalars.contains(".")
                && value.range(of: #"www\.[a-z0-9-]+\.[a-z]{2,}"#,
                               options: [.regularExpression, .caseInsensitive]) != nil)
                || (scalars.contains("\u{6536}") // 「收」：下面三种写法都含「收藏」
                    && value.range(of: #"^(?:[\[【].*收藏[\]】]|※.*收藏|.*收藏\s*[Qq][Qq]\s*[:：]\s*\d+)$"#,
                                   options: .regularExpression) != nil)
            if isPromotion {
                guard let reference = repaired(reference), !isSuspicious(reference) else { return nil }
                return reference
            }
            let unnumbered = startsWithNumber(value)
                ? value.replacingOccurrences(
                    of: #"^\d{1,3}[.、]\s*(?=\D)"#, with: "", options: .regularExpression
                )
                : value
            for name in ArtistNameParser.names(rawName: reference) {
                if unnumbered != value,
                   ArtistIdentityPolicy.groupingKey(unnumbered) == ArtistIdentityPolicy.groupingKey(name) {
                    return name
                }
                if let confirmed = TextEncodingRepair.repaired(repairedTagValue(value), corroboratedBy: name) {
                    return confirmed
                }
            }
        }
        return repairedField(value, reference: reference)
    }

    private static func repairedField(_ value: String?, reference: String?, allowsFallback: Bool = true) -> String? {
        guard let value else { return nil }
        let cleaned = repairedTagValue(value).trimmingCharacters(in: .whitespacesAndNewlines)
        if let confirmed = TextEncodingRepair.repaired(cleaned, corroboratedBy: reference) { return confirmed }
        let hasBinaryData = cleaned.unicodeScalars.contains {
            ($0.value < 0x20 && ![9, 10, 13].contains($0.value)) || (0x7F...0x9F).contains($0.value)
        }
        let onlyQuestionMarks = cleaned.filter { $0 == "?" }.count >= 2
            && cleaned.allSatisfy { "?&/;、；".contains($0) || $0.isWhitespace }
        let lostBytes = TextEncodingRepair.hasUnrecoverableReplacement(in: cleaned)
        let truncated = TextEncodingRepair.looksCorrupted(cleaned)
            && TextEncodingRepair.hasTruncatedUTF8RewritePrefix(cleaned)
        if hasBinaryData || onlyQuestionMarks || lostBytes || truncated {
            if allowsFallback, let reference = repaired(reference), !isSuspicious(reference),
               reference.range(of: #"^(?=.{16,}$)(?=.*[a-z])(?=.*[A-Z])(?=.*[0-9])[A-Za-z0-9_-]+$"#,
                               options: .regularExpression) == nil {
                return reference
            }
            // A truncated prefix can still be a valid name; only discard tags
            // whose bytes are demonstrably missing or contain binary controls.
            // 丢了字节但还读得出一段的（「大人的情�」「周杰�」）没有文件名可替时留着：
            // 那一段就是全部线索，清掉只会变成未知专辑、未知艺人。
            if hasBinaryData || onlyQuestionMarks || (lostBytes && !hasReadableText(cleaned)) { return nil }
        }
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func hasReadableText(_ value: String) -> Bool {
        value.unicodeScalars.contains {
            $0.value != 0xFFFD && ($0.properties.isAlphabetic || $0.properties.numericType != nil)
        }
    }

    public struct FileNameIdentity: Sendable, Equatable {
        public let artist: String
        public let title: String

        public init(artist: String, title: String) {
            self.artist = artist
            self.title = title
        }
    }

    public static func repaired(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !containsUnrecoverableReplacement(in: trimmed) else { return nil }

        return legacyChineseCandidate(for: trimmed) ?? trimmed
    }

    public static func isSuspicious(_ value: String?) -> Bool {
        guard let value else { return false }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return containsUnrecoverableReplacement(in: trimmed)
            || legacyChineseCandidate(for: trimmed) != nil
            || containsEmbeddedLyricText(trimmed)
    }

    /// 标签值里是否混进了歌词。混进来的标题不能参与候选比较,也不该被当成
    /// 「已经检查过、不必再读文件头」的结果 —— 已有的候选排序、重新检查、
    /// 元数据补全都靠这一条来判定值坏没坏。
    public static func containsEmbeddedLyricText(_ value: String?) -> Bool {
        guard let value, !value.isEmpty else { return false }
        let range = NSRange(value.startIndex..., in: value)
        return embeddedLyricArtifact.firstMatch(in: value, range: range) != nil
    }

    private static let appendedArtistField = try! NSRegularExpression(
        pattern: #"[\x00\r\n?\uFFFD](ARTIST|ALBUMARTIST|ALBUM ARTIST)=(.+)$"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )

    private static func artistField(in text: String) -> (
        prefix: String, key: String, artist: String, nullDelimited: Bool
    )? {
        // 「=」只可能来自它自己或「≠」的分解；两样都没有就不必做子串查找。
        guard text.utf8.contains(UInt8(ascii: "=")) || text.unicodeScalars.contains("\u{2260}"),
              text.contains("="),
              let match = appendedArtistField.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)
              ),
              let boundary = Range(match.range, in: text),
              let key = Range(match.range(at: 1), in: text),
              let artist = Range(match.range(at: 2), in: text) else { return nil }
        return (
            String(text[..<boundary.lowerBound]),
            String(text[key]).uppercased(),
            String(text[artist]),
            text[boundary.lowerBound] == "\0"
        )
    }

    /// Preserve the boundary before removing padding: deleting NUL first can
    /// turn a following serialized Artist field into part of the album name.
    public static func repairedTagValue(_ text: String) -> String {
        let value: String
        if let field = artistField(in: text), field.nullDelimited {
            value = field.prefix
        } else {
            value = text
        }
        let normalized = value.utf8.contains(0) ? value.replacingOccurrences(of: "\0", with: "") : value
        return TextEncodingRepair.repaired(normalized) ?? normalized
    }

    public static func repairedAlbumTitle(
        _ text: String?, artist: String?, albumArtist: String? = nil
    ) -> String? {
        guard let text else { return nil }
        let value = repairedTagValue(text)
        guard let field = artistField(in: value),
              let independentArtist = field.key == "ARTIST" ? artist : albumArtist else {
            return TextEncodingRepair.partiallyRepairedUTF8(value) ?? value
        }
        let expected = repairedTagValue(independentArtist).trimmingCharacters(in: .whitespacesAndNewlines)
        let embedded = repairedTagValue(field.artist).trimmingCharacters(in: .whitespacesAndNewlines)
        let repairedPrefix = repairedTagValue(field.prefix)
        let prefix = (TextEncodingRepair.partiallyRepairedUTF8(repairedPrefix) ?? repairedPrefix)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // A literal question mark is not a field separator. Require the
        // appended value to agree with an independently read artist tag.
        guard !expected.isEmpty, !prefix.isEmpty,
              !TextEncodingRepair.requiresRawByteVerification(expected),
              embedded.caseInsensitiveCompare(expected) == .orderedSame else { return value }
        return prefix
    }

    public static func preferredAlbumTitle(
        current: String?, incoming: String?, artist: String?, albumArtist: String? = nil
    ) -> String? {
        guard let incoming, !incoming.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return current
        }
        // A partial reread can improve damaged cached text, but must not
        // replace a complete album name already known to the library.
        if TextEncodingRepair.hasUnrecoverableReplacement(in: incoming),
           let current = repairedAlbumTitle(current, artist: artist, albumArtist: albumArtist),
           !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !isSuspicious(current),
           !TextEncodingRepair.hasTruncatedUTF8RewritePrefix(current),
           artistField(in: current) == nil {
            return current
        }
        return incoming
    }

    public static func preferredTagValue(current: String?, raw: String?) -> String? {
        guard let raw else { return current }
        let recovered = repairedTagValue(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !recovered.isEmpty else { return current }
        guard let current, !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return recovered
        }
        if current == recovered { return current }
        guard !isSuspicious(recovered), artistField(in: recovered) == nil else { return current }
        // Rare Han characters alone can be legitimate names. Only replace
        // existing text for reversible corruption or an incomplete UTF-8 tail.
        if isSuspicious(current) || TextEncodingRepair.hasTruncatedUTF8RewritePrefix(current) {
            return recovered
        }
        if let field = artistField(in: current),
           repairedTagValue(field.prefix).trimmingCharacters(in: .whitespacesAndNewlines) == recovered {
            return recovered
        }
        return current
    }

    public static func fileNameTitle(from path: String?) -> String? {
        fileNameReferences(from: path).title
    }

    public static func fileNameArtist(from path: String?) -> String? {
        fileNameReferences(from: path).artist
    }

    /// A tag read with the wrong legacy charset can still be valid text —
    /// GBK bytes taken for EUC-KR are Hangul (「灵魂尽头」→「쥣산쐴庫」) — so
    /// `isSuspicious` lets it through. A file name (without extension) that
    /// spells the re-decoded bytes settles it, as `repairFileBackedMetadata`
    /// does for library rows. Either side of "A - B" may hold the title.
    public static func fileNameCorroboratedTitle(_ title: String?, fileStem: String?) -> String? {
        guard let title, let fileStem else { return nil }
        let identity = fileNameIdentity(fromBaseName: fileStem)
        let references = [dotNumberedTrackTitle(fileStem), identity?.title, identity?.artist, fileStem]
        for case let reference? in references {
            if let confirmed = TextEncodingRepair.repaired(title, corroboratedBy: reference) {
                return confirmed
            }
        }
        return nil
    }

    public static func fileNameCorroboratedArtist(_ artist: String?, fileStem: String?) -> String? {
        guard let artist, let identity = fileNameIdentity(fromBaseName: fileStem) else { return nil }
        for reference in ArtistNameParser.names(rawName: identity.artist) {
            if let confirmed = TextEncodingRepair.repaired(artist, corroboratedBy: reference) {
                return confirmed
            }
        }
        return nil
    }

    /// 文件名给出的歌名与艺人，只解析一遍。曲号开头的（「01. 歌名」「01 - 歌名」「03-01 - 歌名」）只有歌名。
    private static func fileNameReferences(from path: String?) -> (title: String?, artist: String?) {
        guard let baseName = fileBaseName(from: path) else { return (nil, nil) }
        if let title = dotNumberedTrackTitle(baseName) { return (title, nil) }
        guard let parsed = fileNameIdentity(fromBaseName: baseName) else { return (baseName, nil) }
        return (parsed.title, isTrackNumberLabel(parsed.artist) ? nil : parsed.artist)
    }

    /// 曲号或「碟号-曲号」：「01」「03-01」「1.05」「CD1-01」。文件名分隔符左边是它时没有艺人可拆。
    public static func isTrackNumberLabel(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.unicodeScalars.first else { return false }
        if trimmed.allSatisfy(\.isNumber) { return true }
        // 整库装载时每首都要过这里：首字不是数字、也不是 CD/Disc 的首字母就不跑正则。
        guard first.properties.numericType != nil || "cCdD".unicodeScalars.contains(first) else { return false }
        return trackNumberLabel.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) != nil
    }

    /// Parses common NAS base names without treating a bare underscore inside a
    /// legitimate artist or title as a separator. At least one side of an
    /// underscore must contain whitespace, so both `Artist _ Title` and the
    /// inconsistent `Artist _Title_ 20240101` form remain supported.
    public static func fileNameIdentity(fromBaseName value: String?) -> FileNameIdentity? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let scalars = trimmed.unicodeScalars
        let normalizedSeparators = scalars.contains("_")
            ? underscoreSeparator.stringByReplacingMatches(
                in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed), withTemplate: " _ "
            )
            : trimmed
        let underscoreParts = normalizedSeparators
            .components(separatedBy: " _ ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if underscoreParts.count >= 2 {
            return FileNameIdentity(artist: underscoreParts[0], title: underscoreParts[1])
        }

        guard scalars.contains(where: { $0 == "-" || $0 == "–" || $0 == "—" }),
              let range = trimmed.range(of: "\\s*[–—-]\\s+", options: .regularExpression) else {
            return nil
        }
        let artist = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let title = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !artist.isEmpty, !title.isEmpty else { return nil }
        return FileNameIdentity(artist: artist, title: title)
    }

    // 整库装载时每首歌都要解析文件名，正则预先编译好。
    private static let underscoreSeparator = try! NSRegularExpression(pattern: "\\s+_\\s*|\\s*_\\s+")
    private static let trackNumberLabel = try! NSRegularExpression(
        pattern: #"^(?:(?:cd|dis[ck])\s*)?\d+(?:\s*[-._/]\s*\d+)*$"#, options: [.caseInsensitive]
    )

    /// 以 `\d` 开头的正则只可能在首个字符是数字时匹配。
    private static func startsWithNumber(_ value: String) -> Bool {
        value.unicodeScalars.first?.properties.numericType != nil
    }

    private static func fileBaseName(from path: String?) -> String? {
        guard let path else { return nil }
        let lastComponent = (path as NSString).lastPathComponent
        let baseName = (lastComponent as NSString)
            .deletingPathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return baseName.isEmpty ? nil : baseName
    }

    private static func dotNumberedTrackTitle(_ value: String) -> String? {
        guard let dot = value.range(of: ". ") else { return nil }
        let prefix = value[..<dot.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let title = value[dot.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard isTrackNumberLabel(prefix), !title.isEmpty else { return nil }
        return title
    }

    /// 在文件内嵌标签与文件名之间挑更可信的一个。
    ///
    /// 这是两条完全独立的来源: 标签是文件内部的裸字节, 没有可靠的编码声明,
    /// 解码全靠猜; 文件名来自目录列表 —— 网盘 API 给的是 UTF-8 JSON, 本地
    /// 是文件系统 —— 基本不会错。所以标签解坏时, 文件名往往还是好的。
    ///
    /// 两边都可疑时保留标签值: 至少让用户看见原文, 也还能用手动编码修正去救。
    /// LRC 的时间轴与头部标签。歌词行 `[00:03.696]词:石栋颖`、头部 `[ti:...]`
    /// 都长这样;真正的歌名里不会出现「数字:数字」形式的方括号,而 `[Live]`、
    /// `[Remix]`、`[2020]` 这类正常写法都不匹配。
    private static let embeddedLyricArtifact = try! NSRegularExpression(
        pattern: #"\[(?:\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?|(?:ti|ar|al|au|by|re|ve|offset|length|kana|total)\s*:[^\]]*)\]"#,
        options: [.caseInsensitive]
    )

    /// 去掉标签值里混进来的歌词。有些打标签工具会把整份 LRC 追加进标题,
    /// 于是歌名变成「简单的鱼(Live)-小石头和孩子们 / 韩甜甜 [00:03.696]词:石栋颖」。
    /// 服务端(Navidrome 这类)只是如实转发这个标签,所以三端看到的都是它。
    /// 这里从第一处歌词痕迹截断,并清掉尾部悬空的分隔符。
    ///
    /// 只能用在标题 / 专辑 / 艺术家这类短字段上 —— 歌词字段本身当然满是时间轴。
    public static func withoutEmbeddedLyricText(_ value: String?) -> String? {
        guard let value else { return nil }
        let range = NSRange(value.startIndex..., in: value)
        guard let match = embeddedLyricArtifact.firstMatch(in: value, range: range),
              let boundary = Range(match.range, in: value) else { return value }
        let head = String(value[..<boundary.lowerBound])
        // 全角分隔符也要清:中文标签里「－」「／」「　」比半角常见得多。
        let trimmed = head.trimmingCharacters(
            in: CharacterSet(charactersIn: " \t\r\n\u{3000}-–—－/／·,、|｜~～")
        )
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func preferred(embedded: String?, fromFileName: String?) -> String? {
        let tag = embedded?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = fromFileName?.trimmingCharacters(in: .whitespacesAndNewlines)

        // Repair only reversible mojibake. `repaired` returns nil for U+FFFD /
        // lossy question-mark input, so those values can never be invented
        // back into text and instead fall through to the independent filename.
        if let repairedTag = repaired(tag), !isSuspicious(repairedTag) {
            return repairedTag
        }
        if let repairedName = repaired(name), !isSuspicious(repairedName) {
            return repairedName
        }
        // 标签坏了、文件名也顶不上时才退而求其次:混进歌词的标题至少把歌词切掉,
        // 剩下的部分通常就是真正的歌名。
        if let tag, !tag.isEmpty { return withoutEmbeddedLyricText(embedded) ?? embedded }
        return fromFileName
    }

    private static func legacyChineseCandidate(for value: String) -> String? {
        TextEncodingRepair.repaired(value)
    }

    private static func containsUnrecoverableReplacement(in value: String) -> Bool {
        TextEncodingRepair.hasUnrecoverableReplacement(in: value)
    }
}

/// Keeps explicit user edits authoritative when a fresh source record or a
/// background metadata result is merged into the library.
public enum SongUserMetadataPolicy {
    public static func preservingUserEdits(from existing: Song, in incoming: Song) -> Song {
        var result = incoming
        if StoredArtworkOrigin.preservesLocalChoice(existing.coverArtFileName)
            || SourceArtworkPolicy.refersToSameMusicKitAsset(existing.coverArtFileName, incoming.coverArtFileName) {
            result.coverArtFileName = existing.coverArtFileName
        }
        guard existing.userMetadataEditedAt != nil else { return result }
        result.title = existing.title
        result.albumID = existing.albumID
        result.artistID = existing.artistID
        result.albumTitle = existing.albumTitle
        result.albumVersion = existing.albumVersion
        result.artistName = existing.artistName
        result.sourceArtistNames = existing.sourceArtistNames
        if let albumArtist = existing.albumArtistName {
            result.albumArtistName = albumArtist
            result.sourceAlbumArtistNames = existing.sourceAlbumArtistNames
        } else {
            result.albumArtistName = incoming.albumArtistName
            result.sourceAlbumArtistNames = incoming.sourceAlbumArtistNames
        }
        result.trackNumber = existing.trackNumber
        result.discNumber = existing.discNumber
        result.genre = existing.genre
        result.year = existing.year
        result.titlePinyin = existing.titlePinyin
        result.artistPinyin = existing.artistPinyin
        result.albumPinyin = existing.albumPinyin
        result.userMetadataEditedAt = existing.userMetadataEditedAt
        return result
    }

    /// 用户发起的刮削改了资料库里看得见的字段,就记一笔「用户编辑」。
    ///
    /// 文件型音乐源(本机、NAS、网盘)刮到的标题、年份、封面等只存在资料库里,不写回
    /// 音频文件;不记的话,下一次回填读文件标签、或目录变化触发的重扫,会把文件里的旧值
    /// 换回来(#173)。服务端曲库源不走这里:它的补空缺刮削和后台补全一样,之后仍跟随
    /// 服务端目录,只有手动换掉文字才记。
    public static func stampingUserEdit(original: Song, updated: Song, at date: Date = Date()) -> Song {
        guard editableFieldsChanged(from: original, to: updated) else { return updated }
        var stamped = updated
        stamped.userMetadataEditedAt = date
        return stamped
    }

    public static func editableFieldsChanged(from original: Song, to updated: Song) -> Bool {
        original.title != updated.title
            || original.artistName != updated.artistName
            || original.sourceArtistNames != updated.sourceArtistNames
            || original.albumArtistName != updated.albumArtistName
            || original.sourceAlbumArtistNames != updated.sourceAlbumArtistNames
            || original.albumTitle != updated.albumTitle || original.albumVersion != updated.albumVersion
            || original.trackNumber != updated.trackNumber
            || original.discNumber != updated.discNumber
            || original.genre != updated.genre
            || original.year != updated.year
            || original.coverArtFileName != updated.coverArtFileName
    }
}

extension Song: FetchableRecord, PersistableRecord {
    public static var databaseTableName: String { "songs" }
}

public extension Song {
    /// The path stored in this row is a small runtime-resolved stream
    /// descriptor, not the media object itself.
    var isStreamDescriptor: Bool { Self.isStreamDescriptor(filePath: filePath) }

    var isDiscImageTrack: Bool { isSACDTrack || isoAudioTrack != nil }

    var isSACDTrack: Bool { fileFormat == .sacdISO && isCueTrack && sacdTrackNumber != nil }

    var isCueTrack: Bool {
        guard let cueSheetPath, !cueSheetPath.isEmpty else { return false }
        return cueStartTime != nil || cueSheetPath.hasPrefix("/fnmusic/cue/")
    }

    var cueSegmentDuration: TimeInterval? {
        guard let start = cueStartTime, let end = cueEndTime, end > start else { return nil }
        return end - start
    }

    /// This song playing only `applied`: the copy keeps the song's timeline
    /// and ends at the range end, which becomes its length. Nil gives the
    /// whole song back.
    func playing(_ applied: AppliedSongPlaybackRange?) -> Song {
        var copy = withoutAppliedPlaybackRange
        guard let applied else { return copy }
        copy.appliedPlaybackRange = applied
        copy.duration = applied.end
        return copy
    }

    /// The whole song this copy was made from.
    var withoutAppliedPlaybackRange: Song {
        guard let applied = appliedPlaybackRange else { return self }
        var copy = self
        copy.appliedPlaybackRange = nil
        copy.duration = applied.songDuration
        return copy
    }

    /// Where in the media file playback starts and stops: the CUE window,
    /// narrowed to the applied playback range when there is one.
    var playbackMediaWindow: (start: TimeInterval?, end: TimeInterval?) {
        guard let applied = appliedPlaybackRange else { return (cueStartTime, cueEndTime) }
        let base = cueStartTime ?? 0
        let end = base + applied.end
        return (base + applied.start, cueEndTime.map { min($0, end) } ?? end)
    }

    /// True when the song can be handed to the player. A non-empty `filePath`
    /// means there is a location to stream/decode — the player resolves the
    /// real `duration` on play and rewrites it into the library, so cloud
    /// Phase-A songs whose `duration` hasn't been backfilled yet are still
    /// playable (previously they were stuck "unplayable" until backfill, which
    /// is slow/unreliable on large cloud libraries). The `duration > 0` clause
    /// keeps provider songs that have no file path (e.g. Apple Music) playable.
    /// To detect "metadata still pending" for the bare-row UI, test
    /// `duration <= 0` directly, not `!isPlayable`.
    var isPlayable: Bool { duration > 0 || !filePath.isEmpty }

    /// 独立 MV 曲目 —— 媒体本体就是视频文件, 扫描时把 `mvPath` 指向自身
    /// (`mvPath == filePath`)。这类歌曲不受全局 MV 模式开关影响, 始终走
    /// AVPlayer 视频管线。普通音频容器附带的视频轨仍由 MV 开关控制。
    var isStandaloneMusicVideo: Bool {
        guard let path = rare.values.mvPath, !path.isEmpty, path == filePath,
              !EmbeddedMediaTrackInventory.isStemFileName(path), embeddedMediaTracks?.hasVideo != false else { return false }
        if let inventory = embeddedMediaTracks {
            if fileFormat == .m4a || fileFormat == .alac || !inventory.stemTracks.isEmpty { return false }
            if fileFormat == .mka, path.lowercased().hasSuffix(".mka") { return false }
        }
        return true
    }

    /// 资料库 MV 分类收录独立视频、同名视频及带可播放画面轨的音频。
    var hasMusicVideo: Bool {
        guard let mvPath else { return false }
        return !mvPath.isEmpty
    }
}

public extension Sequence where Element == Song {
    /// Drop only songs with nothing to play (no file path and no duration).
    /// Cloud Phase-A songs without a backfilled duration are kept — the player
    /// resolves their duration on play — so the queue no longer skips them.
    func filteredPlayable() -> [Song] { filter(\.isPlayable) }
}

/// A completed file inspection can carry no tags; partial reads remain eligible for backfill.
public struct SongContentMetadata: Codable, Hashable, Sendable {
    // 存储字段的先后按内存布局排:整段内联在 Song 的少用字段盒子里,多出一截就会把盒子撑出
    // 512 字节那一档(见 SongCompactStorageTests)。内嵌音轨清单只占一个指针,排在两个字符串
    // 后面;布尔值落在 `iTunesAdvisory` 标记位后面的空隙里。
    public var releaseType: String?
    public var copyright: String?
    private var mediaTracksStorage: MediaTracksStorage?
    public var iTunesAdvisory: Int?
    public var isFileInspectionComplete: Bool
    var artistCreditsInspected = false
    /// 文件里内嵌的章节数(m4b/m4a 的章节轨或 Nero 章节表、长 MP3 的 CHAP 帧),读标签时顺手数的。
    /// nil 是还没数过;读完整个 moov 没找到章节记 0。资料库「有声书」那一行的章数按它算,
    /// 见 `SpokenWordChapterTally`。
    public var embeddedChapterCount: Int?

    public var embeddedMediaTracks: EmbeddedMediaTrackInventory? {
        get { mediaTracksStorage?.payload.embeddedMediaTracks }
        set {
            var next = mediaTracksStorage?.payload ?? SongAuxiliaryTags()
            next.embeddedMediaTracks = newValue
            mediaTracksStorage = next.isEmpty ? nil : MediaTracksStorage(next)
        }
    }
    internal var auxiliaryTags: SongAuxiliaryTags? {
        get { mediaTracksStorage?.payload }
        set { mediaTracksStorage = newValue.flatMap { $0.isEmpty ? nil : MediaTracksStorage($0) } }
    }

    private indirect enum MediaTracksStorage: Hashable, Sendable {
        case value(SongAuxiliaryTags)
        init(_ payload: SongAuxiliaryTags) { self = .value(payload) }
        var payload: SongAuxiliaryTags { switch self { case .value(let p): p } }
    }

    private enum CodingKeys: String, CodingKey {
        case releaseType, iTunesAdvisory, copyright, isFileInspectionComplete
        case embeddedChapterCount = "chapters"
        case embeddedMediaTracks = "mediaTracks"
        case comment, mood, language, composer, bpm, albumVersion, artistCredits
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        releaseType = try container.decodeIfPresent(String.self, forKey: .releaseType)
        copyright = try container.decodeIfPresent(String.self, forKey: .copyright)
        iTunesAdvisory = try container.decodeIfPresent(Int.self, forKey: .iTunesAdvisory)
        isFileInspectionComplete = try container.decode(Bool.self, forKey: .isFileInspectionComplete)
        embeddedChapterCount = try container.decodeIfPresent(Int.self, forKey: .embeddedChapterCount)
        let tracks = try container.decodeIfPresent(EmbeddedMediaTrackInventory.self, forKey: .embeddedMediaTracks)
        let artistCredits = try container.decodeIfPresent([TrackArtistCredit].self, forKey: .artistCredits)
        let aux = SongAuxiliaryTags(
            embeddedMediaTracks: tracks,
            comment: try container.decodeIfPresent(String.self, forKey: .comment),
            mood: try container.decodeIfPresent(String.self, forKey: .mood),
            language: try container.decodeIfPresent(String.self, forKey: .language),
            composer: try container.decodeIfPresent(String.self, forKey: .composer),
            bpm: try container.decodeIfPresent(Int.self, forKey: .bpm),
            albumVersion: try container.decodeIfPresent(String.self, forKey: .albumVersion),
            artistCredits: artistCredits
        )
        auxiliaryTags = aux
        artistCreditsInspected = artistCredits != nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(releaseType, forKey: .releaseType)
        try container.encodeIfPresent(iTunesAdvisory, forKey: .iTunesAdvisory)
        try container.encodeIfPresent(copyright, forKey: .copyright)
        try container.encode(isFileInspectionComplete, forKey: .isFileInspectionComplete)
        try container.encodeIfPresent(embeddedChapterCount, forKey: .embeddedChapterCount)
        try container.encodeIfPresent(embeddedMediaTracks, forKey: .embeddedMediaTracks)
        try container.encodeIfPresent(comment, forKey: .comment)
        try container.encodeIfPresent(mood, forKey: .mood)
        try container.encodeIfPresent(language, forKey: .language)
        try container.encodeIfPresent(composer, forKey: .composer)
        try container.encodeIfPresent(bpm, forKey: .bpm)
        try container.encodeIfPresent(albumVersion, forKey: .albumVersion)
        try container.encodeIfPresent(artistCredits, forKey: .artistCredits)
    }

    public init(
        iTunesAdvisory: Int? = nil,
        copyright: String? = nil,
        isFileInspectionComplete: Bool = false,
        releaseType: String? = nil,
        embeddedChapterCount: Int? = nil,
        embeddedMediaTracks: EmbeddedMediaTrackInventory? = nil,
        comment: String? = nil,
        mood: String? = nil,
        language: String? = nil,
        composer: String? = nil,
        bpm: Int? = nil,
        albumVersion: String? = nil,
        artistCredits: [TrackArtistCredit]? = nil
    ) {
        self.releaseType = releaseType
        self.isFileInspectionComplete = isFileInspectionComplete
        self.iTunesAdvisory = iTunesAdvisory
        let text = copyright?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.copyright = text?.isEmpty == false ? text : nil
        self.embeddedChapterCount = embeddedChapterCount.map { max(0, $0) }
        self.artistCreditsInspected = artistCredits != nil
        self.auxiliaryTags = SongAuxiliaryTags(
            embeddedMediaTracks: embeddedMediaTracks, comment: comment, mood: mood,
            language: language, composer: composer, bpm: bpm, albumVersion: albumVersion, artistCredits: artistCredits
        )
    }

    public var isExplicit: Bool { iTunesAdvisory == 1 || iTunesAdvisory == 4 }
    public var hasValues: Bool {
        iTunesAdvisory != nil || copyright != nil || releaseType != nil || auxiliaryTags?.hasTagValues == true
    }
}
