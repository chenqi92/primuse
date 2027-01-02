import CryptoKit
import Foundation

public enum AudiobookshelfServiceError: Error, LocalizedError, Sendable, Equatable {
    case missingCredential
    case invalidURL
    case authenticationFailed
    case badServerResponse(Int)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .missingCredential:
            return PMString("error.audiobookshelf.missingCredential")
        case .invalidURL:
            return PMString("error.audiobookshelf.invalidURL")
        case .authenticationFailed:
            return PMString("error.audiobookshelf.authenticationFailed")
        case .badServerResponse(let status):
            return PMString("error.audiobookshelf.http", String(status))
        case .invalidResponse(let detail):
            return PMString("error.audiobookshelf.invalidResponse", detail)
        }
    }
}

// MARK: - Models

/// 服务端的一个资料库。Audiobookshelf 只有书库和播客库,没有音乐库。
public struct AudiobookshelfLibrary: Sendable, Equatable, Identifiable {
    public enum MediaType: String, Sendable, Equatable {
        case book
        case podcast
        case other
    }

    public let id: String
    public let name: String
    public let mediaType: MediaType
    public let displayOrder: Int

    public init(id: String, name: String, mediaType: MediaType, displayOrder: Int = 0) {
        self.id = id
        self.name = name
        self.mediaType = mediaType
        self.displayOrder = displayOrder
    }

    public init?(json: [String: Any]) {
        guard let id = absNonemptyString(json["id"]) else { return nil }
        self.id = id
        self.name = absNonemptyString(json["name"]) ?? id
        self.mediaType = MediaType(rawValue: absNonemptyString(json["mediaType"])?.lowercased() ?? "") ?? .other
        self.displayOrder = absInt(json["displayOrder"]) ?? 0
    }

    public var descriptor: ServerLibraryDescriptor {
        let kind: ServerLibraryContentKind
        switch mediaType {
        case .book: kind = .audiobooks
        case .podcast: kind = .podcasts
        case .other: kind = .other
        }
        return ServerLibraryDescriptor(id: id, name: name, kind: kind)
    }
}

/// 书里的一个音频文件。
public struct AudiobookshelfAudioFile: Sendable, Equatable {
    public let ino: String
    public let index: Int
    public let duration: TimeInterval
    public let size: Int64
    public let fileExtension: String
    public let fileName: String?
    /// 相对条目文件夹的路径(书分了 `CD1/`、`CD2/` 这类子文件夹时带着它);旧版本不给。
    public let relPath: String?
    public let serverFilePath: String?
    public let tagTitle: String?
    public let trackNumber: Int?
    public let discNumber: Int?
    public let bitRate: Int?
    public let excluded: Bool

    public init?(json: [String: Any]) {
        guard let ino = absIDString(json["ino"]) else { return nil }
        self.ino = ino
        self.index = absInt(json["index"]) ?? 0
        self.duration = absDouble(json["duration"]) ?? 0
        self.size = absInt64((json["metadata"] as? [String: Any])?["size"]) ?? 0
        let metadata = json["metadata"] as? [String: Any]
        let filename = absNonemptyString(metadata?["filename"])
        self.fileName = filename
        self.relPath = absNonemptyString(metadata?["relPath"])
        self.serverFilePath = SongPathPresentationPolicy.providerPath(absNonemptyString(metadata?["path"]))
            ?? SongPathPresentationPolicy.providerPath(relPath)
            ?? filename
        let ext = absNonemptyString(metadata?["ext"])
            ?? filename.map { "." + ($0 as NSString).pathExtension }
            ?? ""
        self.fileExtension = ext.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let tags = json["metaTags"] as? [String: Any]
        self.tagTitle = absNonemptyString(tags?["tagTitle"])
        self.trackNumber = absInt(json["trackNumFromMeta"]) ?? absInt(json["trackNumFromFilename"])
        self.discNumber = absInt(json["discNumFromMeta"]) ?? absInt(json["discNumFromFilename"])
        let bits = absInt(json["bitRate"])
        self.bitRate = bits.map { $0 > 10_000 ? $0 / 1_000 : $0 }
        self.excluded = (json["exclude"] as? Bool) ?? false
    }

    public init(ino: String, index: Int, duration: TimeInterval, size: Int64 = 0, fileExtension: String,
                fileName: String? = nil, relPath: String? = nil, tagTitle: String? = nil, trackNumber: Int? = nil,
                discNumber: Int? = nil, bitRate: Int? = nil, excluded: Bool = false) {
        self.ino = ino
        self.index = index
        self.duration = duration
        self.size = size
        self.fileExtension = fileExtension
        self.fileName = fileName
        self.relPath = relPath
        self.serverFilePath = SongPathPresentationPolicy.providerPath(relPath) ?? fileName
        self.tagTitle = tagTitle
        self.trackNumber = trackNumber
        self.discNumber = discNumber
        self.bitRate = bitRate
        self.excluded = excluded
    }
}

/// 条目文件夹里的一个文件。服务端把文件夹里的文件都登记在 `libraryFiles` 里(音频、封面、
/// 旁边放的字幕和文字稿……),经 `/api/items/{id}/file/{ino}` 鉴权后能读原始内容。
/// 新放进文件夹的文件要等服务端扫描过这一本才会出现在这里。
public struct AudiobookshelfLibraryFile: Sendable, Equatable {
    public let ino: String
    public let fileName: String
    /// 相对条目文件夹的路径;没给时当作就在条目文件夹里。
    public let relPath: String
    public let size: Int64

    public init(ino: String, fileName: String, relPath: String? = nil, size: Int64 = 0) {
        self.ino = ino
        self.fileName = fileName
        self.relPath = relPath ?? fileName
        self.size = size
    }

    public init?(json: [String: Any]) {
        let metadata = json["metadata"] as? [String: Any]
        guard let ino = absIDString(json["ino"]),
              let fileName = absNonemptyString(metadata?["filename"]) else { return nil }
        self.init(
            ino: ino,
            fileName: fileName,
            relPath: absNonemptyString(metadata?["relPath"]),
            size: absInt64(metadata?["size"]) ?? 0
        )
    }

    /// 所在的子文件夹(相对条目文件夹),就在条目文件夹里时为空串。
    public var directory: String { Self.directory(ofRelativePath: relPath) }

    static func directory(ofRelativePath path: String) -> String {
        let trimmed = path.replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let slash = trimmed.lastIndex(of: "/") else { return "" }
        return String(trimmed[..<slash])
    }
}

/// 整本书时间轴上的一个章节(服务端的章节跨文件连续计时)。
public struct AudiobookshelfChapter: Sendable, Equatable {
    public let start: TimeInterval
    public let end: TimeInterval
    public let title: String

    public init(start: TimeInterval, end: TimeInterval, title: String) {
        self.start = start
        self.end = end
        self.title = title
    }

    public init?(json: [String: Any]) {
        guard let start = absDouble(json["start"]) else { return nil }
        self.start = start
        self.end = absDouble(json["end"]) ?? start
        self.title = absNonemptyString(json["title"]) ?? ""
    }
}

/// 播客的一集。
public struct AudiobookshelfEpisode: Sendable, Equatable {
    public let id: String
    public let index: Int
    public let title: String
    public let season: Int?
    public let episodeNumber: Int?
    public let publishedAt: Date?
    public let showNotes: String?
    public let chapters: [AudiobookshelfChapter]
    public let audioFile: AudiobookshelfAudioFile

    public init?(json: [String: Any]) {
        guard let id = absNonemptyString(json["id"]),
              let fileJSON = json["audioFile"] as? [String: Any],
              let audioFile = AudiobookshelfAudioFile(json: fileJSON) else { return nil }
        self.id = id
        self.index = absInt(json["index"]) ?? 0
        self.title = absNonemptyString(json["title"]) ?? audioFile.tagTitle ?? audioFile.fileName ?? id
        self.season = absInt(json["season"])
        self.episodeNumber = absInt(json["episode"])
        self.publishedAt = absDate(json["publishedAt"]) ?? absDate(json["pubDate"])
        self.showNotes = absNonemptyString(json["description"])
        let chapters = json["chapters"] as? [[String: Any]] ?? fileJSON["chapters"] as? [[String: Any]] ?? []
        self.chapters = chapters.compactMap(AudiobookshelfChapter.init(json:)).sorted { $0.start < $1.start }
        self.audioFile = audioFile
    }
}

/// 一个文件在整本书时间轴上的位置。
public struct AudiobookshelfTrack: Sendable, Equatable {
    public let ino: String
    public let startOffset: TimeInterval
    public let duration: TimeInterval

    public init(ino: String, startOffset: TimeInterval, duration: TimeInterval) {
        self.ino = ino
        self.startOffset = startOffset
        self.duration = duration
    }
}

/// 一本书或一个播客(服务端的 library item)。
public struct AudiobookshelfCatalogItem: Sendable, Equatable {
    public enum MediaType: String, Sendable, Equatable {
        case book
        case podcast
    }

    public let id: String
    public let libraryID: String
    public let mediaType: MediaType
    public let title: String
    public let subtitle: String?
    public let description: String?
    public let authors: [String]
    public let authorIDs: [String]
    public let narrators: [String]
    public let seriesNames: [String]
    public let genres: [String]
    public let publishedYear: Int?
    public let addedAt: Date?
    public let updatedAt: Date?
    public let hasCover: Bool
    /// 服务端算好的全书时长;文件列表齐全时与各文件之和一致。
    public let duration: TimeInterval
    public let audioFiles: [AudiobookshelfAudioFile]
    public let chapters: [AudiobookshelfChapter]
    public let episodes: [AudiobookshelfEpisode]
    /// 列表接口可能只给了精简的 media,没有文件;这时要单独取一次条目。
    public let mediaIsComplete: Bool
    /// 精简形态里报的音频文件数,用来判断是不是真的没有文件。
    public let reportedAudioFileCount: Int?
    let reportedPlayableCount: Int?
    /// 条目文件夹里登记过的全部文件,找音频旁边的文字稿用。
    public let libraryFiles: [AudiobookshelfLibraryFile]
    /// 这份 JSON 里有没有 `libraryFiles`。精简形态没有,这时看不出旁边有没有文字稿。
    public let listsLibraryFiles: Bool
    /// 资料库根目录下单个音频文件成的一本(`isFile`):没有自己的文件夹,旁边的文件不归它。
    public let isSingleFileItem: Bool

    public init?(json: [String: Any]) {
        guard let id = absNonemptyString(json["id"]) else { return nil }
        let media = json["media"] as? [String: Any] ?? [:]
        let metadata = media["metadata"] as? [String: Any] ?? [:]
        self.id = id
        self.libraryID = absNonemptyString(json["libraryId"]) ?? ""
        let declared = absNonemptyString(json["mediaType"])?.lowercased()
        let episodeCount = absInt(media["numEpisodes"])
        self.mediaType = declared == "podcast" || (declared == nil && (media["episodes"] is [Any] || episodeCount != nil)) ? .podcast : .book
        self.title = absNonemptyString(metadata["title"]) ?? id
        self.subtitle = absNonemptyString(metadata["subtitle"])
        self.description = absNonemptyString(metadata["description"]) ?? absNonemptyString(metadata["descriptionPlain"])
        if let names = metadata["authors"] as? [[String: Any]] {
            self.authors = names.compactMap { absNonemptyString($0["name"]) }
            self.authorIDs = names.compactMap { absNonemptyString($0["id"]) }
        } else {
            let joined = absNonemptyString(metadata["authorName"]) ?? absNonemptyString(metadata["author"])
            self.authors = joined.map { [$0] } ?? []
            self.authorIDs = []
        }
        self.narrators = (metadata["narrators"] as? [String])?.compactMap(absNonemptyString)
            ?? absNonemptyString(metadata["narratorName"]).map { [$0] } ?? []
        self.seriesNames = (metadata["series"] as? [[String: Any]])?.compactMap { absNonemptyString($0["name"]) }
            ?? absNonemptyString(metadata["seriesName"]).map { [$0] } ?? []
        self.genres = (metadata["genres"] as? [String])?.compactMap(absNonemptyString) ?? []
        self.publishedYear = absInt(metadata["publishedYear"])
            ?? absNonemptyString(metadata["publishedYear"]).flatMap { Int($0.prefix(4)) }
            ?? absNonemptyString(metadata["releaseDate"]).flatMap { Int($0.prefix(4)) }
        self.addedAt = absDate(json["addedAt"])
        self.updatedAt = absDate(json["updatedAt"]) ?? absDate(media["updatedAt"])
        self.hasCover = absNonemptyString(media["coverPath"]) != nil
        self.duration = absDouble(media["duration"]) ?? 0
        self.reportedPlayableCount = mediaType == .book ? absInt(media["numTracks"]) : episodeCount
        let listing = Self.catalogMedia(media, type: mediaType, expected: reportedPlayableCount)
        self.audioFiles = listing.files
        self.episodes = listing.episodes
        self.mediaIsComplete = listing.complete
        self.reportedAudioFileCount = listing.reported
        self.chapters = (media["chapters"] as? [[String: Any]])?
            .compactMap(AudiobookshelfChapter.init(json:))
            .sorted { $0.start < $1.start } ?? []
        let listedFiles = json["libraryFiles"] as? [[String: Any]]
        self.listsLibraryFiles = listedFiles != nil
        self.libraryFiles = listedFiles?.compactMap(AudiobookshelfLibraryFile.init(json:)) ?? []
        self.isSingleFileItem = (json["isFile"] as? Bool) ?? false
    }

    /// 是不是精简形态里报了文件、展开形态却还没拿到。
    public var needsExpandedFetch: Bool {
        guard !mediaIsComplete else { return false }
        return reportedAudioFileCount != 0
    }

    /// 书里各文件在整本书时间轴上的起点,按服务端的文件顺序累加。
    public var tracks: [AudiobookshelfTrack] {
        var offset: TimeInterval = 0
        return audioFiles.map { file in
            defer { offset += max(0, file.duration) }
            return AudiobookshelfTrack(ino: file.ino, startOffset: offset, duration: max(0, file.duration))
        }
    }

    public func track(forIno ino: String) -> AudiobookshelfTrack? {
        tracks.first { $0.ino == ino }
    }

    /// 服务端的章节是整本书的时间轴;Primuse 按文件记章节,所以切到文件自己的时间轴上。
    public func chapters(forIno ino: String) -> [MediaChapter] {
        guard let track = chapterTracks.first(where: { $0.ino == ino }) else { return [] }
        return Self.fileChapters(chapters, track: track)
    }

    public func chapters(for kind: AudiobookshelfAPIProtocol.TrackKind) -> [MediaChapter] {
        switch kind {
        case .file(let ino):
            return chapters(forIno: ino)
        case .episode(let id):
            guard let episode = episodes.first(where: { $0.id == id }) else { return [] }
            return episode.chapters.map { MediaChapter(startTime: $0.start, title: $0.title) }
        }
    }

    public static func fileChapters(_ chapters: [AudiobookshelfChapter], track: AudiobookshelfTrack) -> [MediaChapter] {
        guard track.duration > 0 else { return [] }
        let tolerance = chapterBoundaryTolerance
        let start = track.startOffset
        let end = track.startOffset + track.duration
        var result: [MediaChapter] = []
        for chapter in chapters where chapter.start >= start - tolerance && chapter.start < end - tolerance {
            let local = max(0, chapter.start - start)
            result.append(MediaChapter(startTime: local, title: chapter.title))
        }
        // 文件开头之前就开始、一直延续进来的那一章,从 0 算起。
        if let spanning = chapters.last(where: { $0.start < start - tolerance && $0.end > start + tolerance }),
           result.first.map({ $0.startTime > tolerance }) ?? true {
            result.insert(MediaChapter(startTime: 0, title: spanning.title), at: 0)
        }
        return result
    }

    /// 文件内的位置换成整本书的位置(服务端的进度按整本书计)。
    public func bookPosition(ino: String, localPosition: TimeInterval) -> TimeInterval? {
        guard let track = track(forIno: ino) else { return nil }
        return track.startOffset + max(0, min(localPosition, track.duration))
    }

    /// 整本书的位置换成文件与文件内的位置。
    public func filePosition(bookPosition: TimeInterval) -> (ino: String, localPosition: TimeInterval)? {
        let all = tracks
        guard !all.isEmpty else { return nil }
        for track in all where bookPosition < track.startOffset + track.duration {
            return (track.ino, max(0, bookPosition - track.startOffset))
        }
        let last = all[all.count - 1]
        return (last.ino, last.duration)
    }

    public func makeSongs(sourceID: String) -> [Song] {
        guard mediaIsComplete else { return [] }
        switch mediaType {
        case .book: return bookSongs(sourceID: sourceID)
        case .podcast: return episodeSongs(sourceID: sourceID)
        }
    }

    /// 全书时长:服务端算好的优先,没有就按文件之和。
    public var bookDuration: TimeInterval {
        duration > 0 ? duration : audioFiles.reduce(0) { $0 + max(0, $1.duration) }
    }

    /// 文件在书里的后缀,拼歌曲路径用。
    public func fileExtension(forIno ino: String) -> String? {
        audioFiles.first { $0.ino == ino }?.fileExtension
    }

    // MARK: 外部文字稿(#461)

    /// 一首对应的音频文件:书里的一个文件,或播客一集的音频。
    public func audioFile(for kind: AudiobookshelfAPIProtocol.TrackKind) -> AudiobookshelfAudioFile? {
        switch kind {
        case .file(let ino):
            return audioFiles.first { $0.ino == ino }
        case .episode(let id):
            return episodes.first { $0.id == id }?.audioFile
        }
    }

    /// 和这首的音频在同一个文件夹、同名(不算扩展名)的文字稿文件,按读取顺序排:
    /// 同名的在前、`<名>.<语言>.vtt` 这类带语言的在后(`LyricsSidecarSelectionPolicy.documents`)。
    /// `.vtt`、`.srt`、`.lrc`、`.ttml` 等能读的歌词格式都算。
    public func transcriptFiles(for kind: AudiobookshelfAPIProtocol.TrackKind) -> [AudiobookshelfLibraryFile] {
        guard let audio = audioFile(for: kind), let audioName = audio.fileName else { return [] }
        let directory = AudiobookshelfLibraryFile.directory(ofRelativePath: audio.relPath ?? audioName)
        let siblings = libraryFiles.filter {
            $0.directory.compare(directory, options: [.caseInsensitive]) == .orderedSame
        }
        guard !siblings.isEmpty else { return [] }
        let baseName = (audioName as NSString).deletingPathExtension
        return LyricsSidecarSelectionPolicy.documents(baseName: baseName, names: siblings.map(\.fileName))
            .map { siblings[$0] }
    }

    /// 多文件有声书里一个文件在整本书时间轴上的时间窗:按整本书时间写的文字稿据此换成这个文件
    /// 自己的时间,不把前面几个文件的时长加进来。单文件的书和播客单集没有,为 nil。
    public func transcriptSegment(for kind: AudiobookshelfAPIProtocol.TrackKind) -> CueTrackLyricsTimelinePolicy.Segment? {
        guard mediaType == .book, audioFiles.count > 1,
              case .file(let ino) = kind,
              let track = track(forIno: ino), track.duration > 0 else { return nil }
        let isLast = tracks.last?.ino == ino
        return CueTrackLyricsTimelinePolicy.Segment(
            start: track.startOffset,
            end: isLast ? nil : track.startOffset + track.duration,
            duration: track.duration
        )
    }

    /// 服务端的一条进度展开到本机的条目上。书:所在文件得到文件内的位置,它之前的文件算听完,
    /// 之后的不动(播放到那里时自然会写);整本听完则每个文件都算听完。播客:只关系到那一集。
    public func trackProgress(from progress: AudiobookshelfMediaProgress, episodeIndex: [String: Int]? = nil) -> [AudiobookshelfTrackProgress] {
        guard progress.libraryItemID == id, progress.currentTime.isFinite, progress.currentTime >= 0 else { return [] }
        switch mediaType {
        case .podcast:
            guard let episodeID = progress.episodeID,
                  let i = episodeIndex.map({ $0[episodeID] }) ?? episodes.firstIndex(where: { $0.id == episodeID }),
                  episodes.indices.contains(i), episodes[i].id == episodeID else { return [] }
            let episode = episodes[i]
            let duration = episode.audioFile.duration > 0 ? episode.audioFile.duration : progress.duration
            return [AudiobookshelfTrackProgress(
                kind: .episode(id: episodeID),
                fileExtension: episode.audioFile.fileExtension,
                position: progress.isFinished ? duration : (duration > 0 ? min(progress.currentTime, duration) : progress.currentTime),
                duration: duration,
                isFinished: progress.isFinished
            )]
        case .book:
            // 利用文件本身的后缀。按 inode 逐章回查在大书上会把一次展开变成平方次比较。
            var result: [AudiobookshelfTrackProgress] = []
            var offset: TimeInterval = 0
            for (index, file) in audioFiles.enumerated() {
                let duration = max(0, file.duration)
                let finished = progress.isFinished || (index + 1 < audioFiles.count && progress.currentTime >= offset + duration)
                result.append(AudiobookshelfTrackProgress(
                    kind: .file(ino: file.ino), fileExtension: file.fileExtension,
                    position: finished ? duration : min(max(0, progress.currentTime - offset), duration),
                    duration: duration, isFinished: finished
                ))
                if !finished { break }
                offset += duration
            }
            return result
        }
    }

    /// 反过来:本机一个文件 / 一集的位置换成报给服务端的整条进度。
    /// 书里某个文件听完了但不是最后一个,整本书还没完,位置落在下一个文件开头。
    public func serverProgress(
        for kind: AudiobookshelfAPIProtocol.TrackKind,
        position: TimeInterval,
        isFinished: Bool
    ) -> (episodeID: String?, currentTime: TimeInterval, duration: TimeInterval, isFinished: Bool)? {
        switch kind {
        case .episode(let episodeID):
            guard let episode = episodes.first(where: { $0.id == episodeID }) else { return nil }
            let duration = episode.audioFile.duration
            return (episodeID, isFinished ? duration : max(0, min(position, duration)), duration, isFinished)
        case .file(let ino):
            guard let track = track(forIno: ino) else { return nil }
            let isLast = tracks.last?.ino == ino
            let local = isFinished ? track.duration : max(0, min(position, track.duration))
            return (nil, track.startOffset + local, bookDuration, isFinished && isLast)
        }
    }

    var authorName: String? { authors.isEmpty ? nil : authors.joined(separator: ", ") }
    var narratorName: String? { narrators.isEmpty ? nil : narrators.joined(separator: ", ") }
    var genreValue: String? { GenreTagValues.joined(genres) }

    private func bookSongs(sourceID: String) -> [Song] {
        let files = audioFiles, numbers = AudiobookshelfTrackOrder.numbers(for: audioFiles)
        let titles = alignedChapterTitles()
        let coverReference = hasCover
            ? AudiobookshelfAPIProtocol.coverReference(itemID: id, updatedAt: updatedAt)
            : nil
        return files.enumerated().map { position, file in
            let title = files.count == 1 ? self.title : titles[file.ino] ?? file.tagTitle
                ?? file.fileName.map { ($0 as NSString).deletingPathExtension }
                ?? "\(self.title) \(position + 1)"
            return Song(
                id: AudiobookshelfAPIProtocol.songID(sourceID: sourceID, itemID: id, kind: .file(ino: file.ino)),
                title: title,
                albumID: id,
                artistID: authorIDs.first,
                albumTitle: self.title,
                artistName: narratorName ?? authorName,
                albumArtistName: authorName,
                trackNumber: numbers[position].track,
                discNumber: numbers[position].disc,
                duration: file.duration,
                fileFormat: AudioFormat.from(fileExtension: file.fileExtension) ?? .mp3,
                filePath: AudiobookshelfAPIProtocol.trackPath(itemID: id, kind: .file(ino: file.ino), fileExtension: file.fileExtension),
                sourceID: sourceID,
                fileSize: file.size,
                bitRate: file.bitRate,
                genre: genreValue,
                year: publishedYear,
                lastModified: updatedAt,
                dateAdded: addedAt ?? Date(),
                coverArtFileName: coverReference,
                revision: "audiobookshelf:\(Self.revisionValue(updatedAt)):\(file.size)",
                serverLibraryID: libraryID.isEmpty ? nil : libraryID,
                serverFilePath: file.serverFilePath
            )
        }
    }

    private func episodeSongs(sourceID: String) -> [Song] {
        let coverReference = hasCover
            ? AudiobookshelfAPIProtocol.coverReference(itemID: id, updatedAt: updatedAt)
            : nil
        return episodes.enumerated().map { position, episode in
            let file = episode.audioFile
            let year = episode.publishedAt.map { Calendar(identifier: .gregorian).component(.year, from: $0) }
            return Song(
                id: AudiobookshelfAPIProtocol.songID(sourceID: sourceID, itemID: id, kind: .episode(id: episode.id)),
                title: episode.title,
                albumID: id,
                albumTitle: self.title,
                artistName: authorName,
                albumArtistName: authorName,
                trackNumber: episode.episodeNumber ?? position + 1,
                discNumber: episode.season,
                duration: file.duration,
                fileFormat: AudioFormat.from(fileExtension: file.fileExtension) ?? .mp3,
                filePath: AudiobookshelfAPIProtocol.trackPath(itemID: id, kind: .episode(id: episode.id), fileExtension: file.fileExtension),
                sourceID: sourceID,
                fileSize: file.size,
                bitRate: file.bitRate,
                genre: genreValue,
                year: year ?? publishedYear,
                lastModified: updatedAt,
                dateAdded: episode.publishedAt ?? addedAt ?? Date(),
                coverArtFileName: coverReference,
                revision: "audiobookshelf:\(Self.revisionValue(updatedAt)):\(file.size)",
                serverLibraryID: libraryID.isEmpty ? nil : libraryID,
                serverFilePath: file.serverFilePath
            )
        }
    }

    private static func revisionValue(_ date: Date?) -> Int64 {
        guard let date else { return 0 }
        return Int64(date.timeIntervalSince1970 * 1_000)
    }
}

/// 服务端一条进度落到本机一个条目(书里的一个文件 / 播客的一集)上的样子。
public struct AudiobookshelfTrackProgress: Sendable, Equatable {
    public let kind: AudiobookshelfAPIProtocol.TrackKind
    public let fileExtension: String
    public let position: TimeInterval
    public let duration: TimeInterval
    public let isFinished: Bool

    public init(kind: AudiobookshelfAPIProtocol.TrackKind, fileExtension: String, position: TimeInterval,
                duration: TimeInterval, isFinished: Bool) {
        self.kind = kind
        self.fileExtension = fileExtension
        self.position = position
        self.duration = duration
        self.isFinished = isFinished
    }
}

/// 服务端记的收听进度(按书 / 按集,整本书时间轴)。
public struct AudiobookshelfMediaProgress: Sendable, Equatable {
    public let libraryItemID: String
    public let episodeID: String?
    public let currentTime: TimeInterval
    public let duration: TimeInterval
    public let isFinished: Bool
    public let lastUpdate: Date?

    public init(libraryItemID: String, episodeID: String?, currentTime: TimeInterval, duration: TimeInterval,
                isFinished: Bool, lastUpdate: Date?) {
        self.libraryItemID = libraryItemID
        self.episodeID = episodeID
        self.currentTime = currentTime
        self.duration = duration
        self.isFinished = isFinished
        self.lastUpdate = lastUpdate
    }

    public init?(json: [String: Any]) {
        guard let itemID = absNonemptyString(json["libraryItemId"]) else { return nil }
        self.libraryItemID = itemID
        self.episodeID = absNonemptyString(json["episodeId"])
        guard let seconds = absDouble(json["currentTime"]) ?? ((json["isFinished"] as? Bool) == true ? 0 : nil),
              seconds.isFinite, seconds >= 0 else { return nil }
        self.currentTime = seconds
        self.duration = absDouble(json["duration"]) ?? 0
        self.isFinished = (json["isFinished"] as? Bool) ?? false
        self.lastUpdate = absDate(json["lastUpdate"])
    }
}

/// 读一首的外部文字稿的结果。
public enum AudiobookshelfTranscriptRead: Sendable, Equatable {
    case document(fileName: String, text: String)
    /// 音频旁边没有登记同名的文字稿。
    case absent
    /// 条目里登记着,服务端却一份都取不到了(改名、删除、重新扫描后换了 ino)。
    case stale
}

/// 请服务端重新扫描一本的结果。
public enum AudiobookshelfItemScanOutcome: Sendable, Equatable {
    case scanned
    /// 账号不是管理员,服务端不让扫描。
    case notPermitted
    case failed(Int)
}

public struct AudiobookshelfCatalogPage: Sendable {
    public let items: [AudiobookshelfCatalogItem]
    public let total: Int?
    public let page: Int
    public let rawCount: Int
    /// 这一页里展开形态没取回来、被跳过的条目数。大于 0 时这一轮走查不完整,调用方不能
    /// 拿它判定哪些书已从服务端消失。
    public let unexpandedItemCount: Int

    public init(
        items: [AudiobookshelfCatalogItem],
        total: Int?,
        page: Int,
        rawCount: Int,
        unexpandedItemCount: Int = 0
    ) {
        self.items = items
        self.total = total
        self.page = page
        self.rawCount = rawCount
        self.unexpandedItemCount = unexpandedItemCount
    }
}

// MARK: - Transport

/// 可注入的请求通道,让 App 端套自己的证书与明文策略。
public struct AudiobookshelfRequestTransport: Sendable {
    public typealias DataLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    public typealias DownloadLoader = @Sendable (URLRequest) async throws -> (URL, URLResponse)

    private let dataLoader: DataLoader
    private let downloadLoader: DownloadLoader
    let restartPatience: [Duration]

    public init(data: @escaping DataLoader, download: @escaping DownloadLoader, restartPatience: [Duration] = []) {
        (dataLoader, downloadLoader, self.restartPatience) = (data, download, restartPatience)
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) { try await dataLoader(request) }
    func download(for request: URLRequest) async throws -> (URL, URLResponse) { try await downloadLoader(request) }

    static func urlSession(_ session: URLSession) -> Self {
        Self(data: { try await StreamResolverHTTPTransport.data(for: $0, session: session) },
             download: { try await StreamResolverHTTPTransport.download(for: $0, session: session) },
             restartPatience: usualRestart)
    }
}

// MARK: - Client

/// Audiobookshelf 的曲库、封面、媒体流与收听进度共用的客户端。
///
/// 鉴权两种:API 密钥(服务端「设置 › API Keys」里建,长期有效,直接当 Bearer);
/// 账号密码(2.26 起换回短期 accessToken + refreshToken,旧版本给不过期的 `user.token`,
/// 两种都认)。token 只留在内存里,被拒一次就刷新或重新登录。
public actor AudiobookshelfServiceClient {
    private enum Session {
        case apiKey(String)
        case legacy(token: String)
        case jwt(accessToken: String, refreshToken: String?)

        var bearer: String {
            switch self {
            case .apiKey(let key): return key
            case .legacy(let token): return token
            case .jwt(let accessToken, _): return accessToken
            }
        }
    }

    /// API 允许 limit=0 一次返回整库；客户端分成 500 条，约束展开条目的内存占用。
    public static let pageSize = 500
    /// 列表只给精简形态时(2.x 起列表接口一律精简),展开形态按批取:一次请求 50 条。
    static let expandedBatchSize = 50
    static let expandedFetchConcurrency = 6
    var batchExpandUnavailable = false

    private let sourceID: String
    public let baseURL: URL?
    private let username: String
    private let secret: String?
    private let usesAPIKey: Bool
    let transport: AudiobookshelfRequestTransport
    private let ownedSession: URLSession?
    private var session: Session?
    private var didAttemptPersistenceLoad = false
    private var authTask: Task<Session, Error>?
    private var progressWrites: [String: (id: UUID, task: Task<Void, Error>)] = [:]
    private let sessionPersistence: SourceLoginSessionStore.Persistence

    private var persistenceAccount: SourceLoginSessionStore.Account? {
        guard !usesAPIKey, let secret, !secret.isEmpty else { return nil }
        return .init(sourceID: sourceID, username: username, secret: secret,
                     qualifiers: ["audiobookshelf", baseURL?.absoluteString ?? ""])
    }

    public init(source: MusicSource, credential: SourceCredential?, transport: AudiobookshelfRequestTransport? = nil,
                sessionPersistence: SourceLoginSessionStore.Persistence? = nil) {
        let cred = credential ?? SourceCredential()
        self.init(sourceID: source.id, host: source.host ?? "", port: source.port, useSSL: source.useSsl,
                  basePath: source.basePath, username: cred.username ?? source.username ?? "",
                  secret: cred.token ?? cred.password ?? "", authType: source.authType,
                  transport: transport, sessionPersistence: sessionPersistence)
    }

    public init(sourceID: String, host: String, port: Int?, useSSL: Bool, basePath: String?,
                username: String, secret: String, authType: SourceAuthType,
                transport: AudiobookshelfRequestTransport? = nil,
                sessionPersistence: SourceLoginSessionStore.Persistence? = nil) {
        self.sourceID = sourceID
        self.baseURL = AudiobookshelfAPIProtocol.serverBaseURL(host: host, port: port, useSSL: useSSL, basePath: basePath)
        self.usesAPIKey = authType == .apiKey
        self.username = username
        self.secret = secret
        self.sessionPersistence = sessionPersistence ?? (transport == nil ? .localKeychain : .none)
        if let transport {
            self.transport = transport; self.ownedSession = nil
        } else {
            let session = Self.makeSession()
            self.transport = .urlSession(session); self.ownedSession = session
        }
    }

    deinit { ownedSession?.invalidateAndCancel() }

    public func invalidateSession(purgePersisted: Bool = false) {
        session = nil
        didAttemptPersistenceLoad = false
        if purgePersisted, let account = persistenceAccount { sessionPersistence.clearRecord(for: account) }
        for write in progressWrites.values { write.task.cancel() }
        progressWrites.removeAll()
        authTask?.cancel()
        authTask = nil
    }

    // MARK: Catalogue

    /// 登录并列出资料库;空列表也算连上了(账号可能还没分到库)。
    public func validateConnection() async throws -> [AudiobookshelfLibrary] {
        try await libraries()
    }

    public func libraries() async throws -> [AudiobookshelfLibrary] {
        let payload = try await authorizedJSON(path: "/api/libraries")
        guard let dictionary = payload as? [String: Any],
              let list = dictionary["libraries"] as? [[String: Any]] else {
            throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.responseNotJSON"))
        }
        let libraries = list.compactMap(AudiobookshelfLibrary.init(json:))
        guard libraries.count == list.count, Set(libraries.map(\.id)).count == libraries.count else {
            throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.invalidPageCount"))
        }
        return libraries.sorted { $0.displayOrder < $1.displayOrder }
    }

    /// 一页条目。列表给的是完整条目时直接用;只给了精简 media 的,逐条取展开形态。
    public func libraryItemsPage(libraryID: String, page: Int, limit: Int = pageSize) async throws -> AudiobookshelfCatalogPage {
        guard page >= 0, limit > 0, limit <= Self.pageSize else {
            throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.invalidPagination"))
        }
        let payload = try await authorizedJSON(
            path: "/api/libraries/\(AudiobookshelfAPIProtocol.encodedPathComponent(libraryID))/items",
            queryItems: [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "sort", value: "addedAt"),
                URLQueryItem(name: "minified", value: "0"),
            ]
        )
        guard let dictionary = payload as? [String: Any],
              let results = dictionary["results"] as? [[String: Any]] else {
            throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.responseNotJSON"))
        }
        let listed = results.compactMap(AudiobookshelfCatalogItem.init(json:))
        let expansion = try await expandedCatalogItems(for: listed)
        let items = listed.compactMap { $0.needsExpandedFetch ? expansion.items[$0.id] : $0 }
        return AudiobookshelfCatalogPage(
            items: items,
            total: absInt(dictionary["total"]),
            page: absInt(dictionary["page"]) ?? page,
            rawCount: results.count,
            unexpandedItemCount: results.count - items.count
        )
    }

    /// 批量缺失的条目限并发补取，鉴权失败和取消立即终止。
    func expandedItems(ids: [String], expected: [String: ExpectedMedia], usesBatch: Bool = true) async throws -> ExpansionOutcome {
        func complete(_ item: AudiobookshelfCatalogItem) -> Bool {
            guard !item.needsExpandedFetch else { return false }
            guard let listing = expected[item.id] else { return true }
            return item.mediaType == listing.type && (item.reportedSongCount ?? 0) >= listing.minimum
        }
        var outcome = ExpansionOutcome()
        var remaining = ids
        if usesBatch, !batchExpandUnavailable {
            var missed: [String] = []
            var start = 0
            while start < ids.count {
                try Task.checkCancellation()
                let end = min(start + Self.expandedBatchSize, ids.count), chunk = Array(ids[start..<end])
                do {
                    var seen = Set<String>()
                    for item in try await batchItems(ids: chunk) where chunk.contains(item.id) {
                        // 同一条目的多个版本不能按返回顺序选一个，交给单条接口确认。
                        outcome.items[item.id] = seen.insert(item.id).inserted && complete(item) ? item : nil
                    }
                    missed += chunk.filter { outcome.items[$0] == nil }
                } catch {
                    if Self.isFatalExpansionError(error) { throw error }
                    outcome.note(error)
                    if Self.meansBatchExpandUnavailable(error) {
                        batchExpandUnavailable = true
                        missed += ids[start...]
                        break
                    }
                    guard Self.isAnswerAboutItem(error) else { return outcome } // 断在半路:先看服务端还在不在,不马上逐本再问。
                    missed += chunk
                }
                start = end
            }
            remaining = missed
        }
        guard !remaining.isEmpty else { return outcome }

        try await withThrowingTaskGroup(of: (String, Result<AudiobookshelfCatalogItem?, Error>).self) { group in
            var iterator = remaining.makeIterator()
            for _ in 0..<Self.expandedFetchConcurrency {
                guard let id = iterator.next() else { break }
                group.addTask { (id, await self.expandedItemResult(id: id)) }
            }
            while let finished = try await group.next() {
                try Task.checkCancellation()
                let (id, result) = finished
                switch result {
                case .success(let item):
                    if let item, item.id == id, complete(item) { outcome.items[id] = item }
                case .failure(let error):
                    if Self.isFatalExpansionError(error) { throw error }
                    outcome.note(error)
                }
                if let next = iterator.next() {
                    group.addTask { (next, await self.expandedItemResult(id: next)) }
                }
            }
        }
        return outcome
    }

    /// `POST /api/items/batch/get`:一次取一批条目的展开形态,服务端照单条接口检查访问权限。
    private func batchItems(ids: [String]) async throws -> [AudiobookshelfCatalogItem] {
        let payload = try await authorizedJSON(
            path: "/api/items/batch/get",
            method: "POST",
            body: ["libraryItemIds": ids]
        )
        guard let dictionary = payload as? [String: Any],
              let list = dictionary["libraryItems"] as? [[String: Any]] else {
            throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.responseNotJSON"))
        }
        return list.compactMap(AudiobookshelfCatalogItem.init(json:))
    }

    /// 逐条取一个展开形态。网络出错时再试一次;条目已不存在(404)、鉴权失败、取消不重试。
    private func expandedItemResult(id: String) async -> Result<AudiobookshelfCatalogItem?, Error> {
        // 两次都失败时报第一次的错:头一问就让服务端退出的,第二次只会看到「连不上」。
        var first: Error?
        for _ in 0..<2 {
            do {
                return .success(try await item(id: id))
            } catch {
                if Self.isFatalExpansionError(error) { return .failure(error) }
                first = first ?? error
                if case let .badServerResponse(status) = error as? AudiobookshelfServiceError,
                   status == 403 || status == 404 { break }
            }
        }
        return .failure(first ?? CancellationError())
    }

    private static func isFatalExpansionError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return (error as? AudiobookshelfServiceError) == .authenticationFailed
    }

    /// 旧服务端没有批量接口(404/405)、不认请求体(400)、拒绝了它(403),或回的不是预期的
    /// JSON:换逐条取,之后也不再试批量接口。超时、断网只影响这一批。
    private static func meansBatchExpandUnavailable(_ error: Error) -> Bool {
        guard let serviceError = error as? AudiobookshelfServiceError else { return false }
        switch serviceError {
        case .badServerResponse(let status):
            return [400, 403, 404, 405, 501].contains(status)
        case .invalidResponse:
            return true
        case .missingCredential, .invalidURL, .authenticationFailed:
            return false
        }
    }

    public func item(id: String) async throws -> AudiobookshelfCatalogItem? {
        let payload = try await authorizedJSON(
            path: "/api/items/\(AudiobookshelfAPIProtocol.encodedPathComponent(id))",
            queryItems: [URLQueryItem(name: "expanded", value: "1")]
        )
        guard let dictionary = payload as? [String: Any] else { return nil }
        return AudiobookshelfCatalogItem(json: dictionary)
    }

    public func catalogSnapshot(libraries: [AudiobookshelfLibrary]) async throws -> (itemCount: Int, contentRevision: String?) {
        var total = 0
        var podcastRevisions: [String] = []
        for library in libraries {
            let path = "/api/libraries/\(AudiobookshelfAPIProtocol.encodedPathComponent(library.id))"
            let libraryCount: Int
            if library.mediaType == .podcast, let stats = try await podcastCatalogStats(path: path) {
                libraryCount = stats.itemCount
                podcastRevisions.append("\(library.id):\(stats.revision)")
            } else {
                let payload = try await authorizedJSON(
                    path: "\(path)/items",
                    queryItems: [
                        URLQueryItem(name: "limit", value: "1"),
                        URLQueryItem(name: "page", value: "0"),
                        URLQueryItem(name: "minified", value: "1"),
                    ]
                )
                guard let dictionary = payload as? [String: Any], let count = absInt(dictionary["total"]) else {
                    throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.responseNotJSON"))
                }
                libraryCount = count
            }
            guard libraryCount >= 0, libraryCount <= Int.max - total else {
                throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.invalidPageCount"))
            }
            total += libraryCount
        }
        return (total, podcastRevisions.isEmpty ? nil : podcastRevisions.sorted().joined(separator: "|"))
    }

    private func podcastCatalogStats(path: String) async throws -> (itemCount: Int, revision: String)? {
        let payload: Any
        do {
            payload = try await authorizedJSON(path: "\(path)/stats")
        } catch AudiobookshelfServiceError.badServerResponse(let status) where [403, 404, 405, 501].contains(status) {
            // 统计权限独立于列表权限；401 仍交给会话层处理。
            return nil
        } catch AudiobookshelfServiceError.invalidResponse {
            return nil
        }
        guard let stats = payload as? [String: Any],
              let shows = absInt(stats["totalItems"]), shows >= 0,
              let episodes = absInt(stats["numAudioTracks"]), episodes >= 0,
              episodes <= Int.max - shows else { return nil }
        // Automatic retention may replace one episode with another without changing the count.
        let duration = absDouble(stats["totalDuration"]) ?? 0
        let size = absInt64(stats["totalSize"]) ?? 0
        return (shows + episodes, "\(shows):\(episodes):\(duration):\(size)")
    }

    // MARK: Media

    public func fetchRange(trackPath: String, offset: Int64, length: Int64) async throws -> Data {
        guard length > 0, length <= Int64(Int.max),
              let reference = AudiobookshelfAPIProtocol.trackReference(from: trackPath) else { return Data() }
        let ino = try await fileIno(for: reference)
        let rangeValue: String
        if offset < 0 {
            rangeValue = "bytes=-\(length)"
        } else {
            guard let exclusiveEnd = SafeByteRange.exclusiveEnd(offset: offset, length: length) else {
                return Data()
            }
            rangeValue = "bytes=\(offset)-\(exclusiveEnd - 1)"
        }
        let path = "/api/items/\(AudiobookshelfAPIProtocol.encodedPathComponent(reference.itemID))/file/\(AudiobookshelfAPIProtocol.encodedPathComponent(ino))"
        for attempt in 0...1 {
            let request = try await authenticatedRequest(
                path: path,
                headers: ["Range": rangeValue, "Accept-Encoding": "identity"]
            )
            let (data, response) = try await transport.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.missingHTTPResponse"))
            }
            if Self.isAuthenticationFailure(http.statusCode) {
                if attempt == 0, try await recoverSession(after: request) { continue }
                throw AudiobookshelfServiceError.authenticationFailed
            }
            guard http.statusCode == 206 else {
                throw AudiobookshelfServiceError.badServerResponse(http.statusCode)
            }
            guard HTTPByteRangeResponsePolicy.validatedTotalLength(
                contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                contentLength: http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init),
                bodyLength: data.count,
                requestedOffset: offset,
                requestedLength: length
            ) != nil else {
                throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.invalidRangeResponse"))
            }
            return data
        }
        throw AudiobookshelfServiceError.authenticationFailed
    }

    public func downloadTrack(trackPath: String) async throws -> URL {
        guard let reference = AudiobookshelfAPIProtocol.trackReference(from: trackPath) else {
            throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.invalidTrackReference"))
        }
        let ino = try await fileIno(for: reference)
        let path = "/api/items/\(AudiobookshelfAPIProtocol.encodedPathComponent(reference.itemID))/file/\(AudiobookshelfAPIProtocol.encodedPathComponent(ino))"
        for attempt in 0...1 {
            let request = try await authenticatedRequest(path: path)
            let (temporaryURL, response) = try await transport.download(for: request)
            guard let http = response as? HTTPURLResponse else {
                try? FileManager.default.removeItem(at: temporaryURL)
                throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.missingHTTPResponse"))
            }
            if Self.isAuthenticationFailure(http.statusCode) {
                try? FileManager.default.removeItem(at: temporaryURL)
                if attempt == 0, try await recoverSession(after: request) { continue }
                throw AudiobookshelfServiceError.authenticationFailed
            }
            guard (200...299).contains(http.statusCode) else {
                try? FileManager.default.removeItem(at: temporaryURL)
                throw AudiobookshelfServiceError.badServerResponse(http.statusCode)
            }
            return temporaryURL
        }
        throw AudiobookshelfServiceError.authenticationFailed
    }

    /// 给 Apple TV 的直连地址与播放头,先用两字节 Range 探一下文件真的能取。
    public func resolvedStream(trackPath: String) async throws -> ResolvedStream {
        _ = try await fetchRange(trackPath: trackPath, offset: 0, length: 2)
        guard let baseURL,
              let reference = AudiobookshelfAPIProtocol.trackReference(from: trackPath) else {
            throw AudiobookshelfServiceError.invalidURL
        }
        let ino = try await fileIno(for: reference)
        guard let url = AudiobookshelfAPIProtocol.fileURL(serverBaseURL: baseURL, itemID: reference.itemID, ino: ino),
              let session else {
            throw AudiobookshelfServiceError.invalidURL
        }
        return ResolvedStream(url: url, headers: ["Authorization": "Bearer \(session.bearer)"])
    }

    public func coverData(reference: String, maximumBytes: Int) async throws -> Data? {
        guard let itemID = AudiobookshelfAPIProtocol.coverItemID(fromReference: reference), maximumBytes > 0 else {
            return nil
        }
        let path = "/api/items/\(AudiobookshelfAPIProtocol.encodedPathComponent(itemID))/cover"
        for attempt in 0...1 {
            let request = try await authenticatedRequest(
                path: path,
                queryItems: [URLQueryItem(name: "format", value: "jpeg"), URLQueryItem(name: "width", value: "800")]
            )
            let (data, response) = try await transport.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.missingHTTPResponse"))
            }
            if Self.isAuthenticationFailure(http.statusCode) {
                if attempt == 0, try await recoverSession(after: request) { continue }
                throw AudiobookshelfServiceError.authenticationFailed
            }
            if http.statusCode == 404 { return nil }
            guard (200...299).contains(http.statusCode) else {
                throw AudiobookshelfServiceError.badServerResponse(http.statusCode)
            }
            guard data.count <= maximumBytes else { return nil }
            return data
        }
        throw AudiobookshelfServiceError.authenticationFailed
    }

    // MARK: Transcripts (#461)

    /// 条目文件夹里一个文件的原始内容(文字稿、字幕这类小文件)。文件已不在服务端(404)时为 nil;
    /// 比 `maximumBytes` 大的不要,也为 nil。
    public func libraryFileData(itemID: String, ino: String, maximumBytes: Int) async throws -> Data? {
        guard maximumBytes > 0 else { return nil }
        let path = "/api/items/\(AudiobookshelfAPIProtocol.encodedPathComponent(itemID))/file/\(AudiobookshelfAPIProtocol.encodedPathComponent(ino))"
        for attempt in 0...1 {
            let request = try await authenticatedRequest(path: path, headers: ["Accept": "*/*"])
            let (data, response) = try await transport.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.missingHTTPResponse"))
            }
            if Self.isAuthenticationFailure(http.statusCode) {
                if attempt == 0, try await recoverSession(after: request) { continue }
                throw AudiobookshelfServiceError.authenticationFailed
            }
            if http.statusCode == 404 { return nil }
            guard (200...299).contains(http.statusCode) else {
                throw AudiobookshelfServiceError.badServerResponse(http.statusCode)
            }
            return data.count <= maximumBytes ? data : nil
        }
        throw AudiobookshelfServiceError.authenticationFailed
    }

    /// 一首的外部文字稿:音频旁边同名的几份(`AudiobookshelfCatalogItem.transcriptFiles`)
    /// 都读回来,按时间轴精度挑一份,多文件有声书再换成这个文件自己的时间
    /// (`AudiobookshelfTranscriptPolicy`)。登记着的文件一份都取不到时回 `.stale`,
    /// 调用方重新取一次条目再来。
    public func transcriptDocument(
        for reference: AudiobookshelfAPIProtocol.TrackReference,
        in item: AudiobookshelfCatalogItem,
        maximumBytes: Int
    ) async throws -> AudiobookshelfTranscriptRead {
        let files = item.transcriptFiles(for: reference.kind)
            .filter { $0.size <= Int64(maximumBytes) }
            .prefix(AudiobookshelfTranscriptPolicy.maximumComparedDocuments)
        guard !files.isEmpty else { return .absent }
        var documents: [AudiobookshelfTranscriptPolicy.Document] = []
        var missing = 0
        for file in files {
            try Task.checkCancellation()
            guard let data = try await libraryFileData(itemID: item.id, ino: file.ino, maximumBytes: maximumBytes) else {
                missing += 1
                continue
            }
            guard let text = TextEncodingRepair.decodeTextFile(data)?.text,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            documents.append(.init(fileName: file.fileName, text: text))
        }
        if documents.isEmpty { return missing == files.count ? .stale : .absent }
        guard let picked = AudiobookshelfTranscriptPolicy.pick(
            documents,
            segment: item.transcriptSegment(for: reference.kind)
        ) else { return .absent }
        return .document(fileName: picked.fileName, text: picked.text)
    }

    /// 请服务端重新扫描这一本:新放进文件夹的字幕、文字稿要扫描后才登记进 `libraryFiles`。
    /// 只有管理员账号能扫描,别的账号服务端回 403。
    public func scanItem(id: String) async throws -> AudiobookshelfItemScanOutcome {
        let path = "/api/items/\(AudiobookshelfAPIProtocol.encodedPathComponent(id))/scan"
        for attempt in 0...1 {
            var request = try await authenticatedRequest(path: path)
            request.httpMethod = "POST"
            let (_, response) = try await transport.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.missingHTTPResponse"))
            }
            if http.statusCode == 401 {
                if attempt == 0, try await recoverSession(after: request) { continue }
                throw AudiobookshelfServiceError.authenticationFailed
            }
            if http.statusCode == 403 { return .notPermitted }
            guard (200...299).contains(http.statusCode) else { return .failed(http.statusCode) }
            return .scanned
        }
        throw AudiobookshelfServiceError.authenticationFailed
    }

    /// 播客一集的文件 ino 不在路径里(路径记的是集 id,进度接口认它),播放前查一次条目。
    private var episodeInos: [String: String] = [:]

    private func fileIno(for reference: AudiobookshelfAPIProtocol.TrackReference) async throws -> String {
        switch reference.kind {
        case .file(let ino):
            return ino
        case .episode(let episodeID):
            if let cached = episodeInos[episodeID] { return cached }
            guard let item = try await item(id: reference.itemID),
                  let episode = item.episodes.first(where: { $0.id == episodeID }) else {
                throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.invalidTrackReference"))
            }
            for episode in item.episodes { episodeInos[episode.id] = episode.audioFile.ino }
            return episode.audioFile.ino
        }
    }

    // MARK: Deletion

    public enum TrackDeletionOutcome: Sendable, Equatable {
        case deleted
        /// 403：账号没有删除权限（或看不到这本书）。换 token 也没用，不当成会话失效。
        case notPermitted
    }

    /// 删掉一首连同服务器上的文件（`AudiobookshelfAPIProtocol.deletionEndpoint`）。
    /// 401 才是会话过期，换一次 token 再发；404 照常抛错，不当成「已经不在了」，
    /// 以免地址或反向代理配错时把库里的行当成删掉了。
    public func deleteTrack(reference: AudiobookshelfAPIProtocol.TrackReference) async throws -> TrackDeletionOutcome {
        let endpoint = AudiobookshelfAPIProtocol.deletionEndpoint(for: reference)
        for attempt in 0...1 {
            var request = try await authenticatedRequest(path: endpoint.path, queryItems: endpoint.queryItems)
            request.httpMethod = "DELETE"
            let (_, response) = try await transport.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.missingHTTPResponse"))
            }
            if http.statusCode == 401 {
                if attempt == 0, try await recoverSession(after: request) { continue }
                throw AudiobookshelfServiceError.authenticationFailed
            }
            if http.statusCode == 403 { return .notPermitted }
            guard (200...299).contains(http.statusCode) else {
                throw AudiobookshelfServiceError.badServerResponse(http.statusCode)
            }
            return .deleted
        }
        throw AudiobookshelfServiceError.authenticationFailed
    }

    // MARK: Listening progress

    public func mediaProgress() async throws -> [AudiobookshelfMediaProgress] {
        let payload = try await authorizedJSON(path: "/api/me")
        guard let dictionary = payload as? [String: Any] else {
            throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.responseNotJSON"))
        }
        let list = dictionary["mediaProgress"] as? [[String: Any]] ?? []
        return list.compactMap(AudiobookshelfMediaProgress.init(json:))
    }

    /// 整本书 / 一集的进度;`currentTime` 是整本书时间轴上的位置。
    public func updateMediaProgress(
        itemID: String,
        episodeID: String?,
        currentTime: TimeInterval,
        duration: TimeInterval,
        isFinished: Bool
    ) async throws {
        var path = "/api/me/progress/\(AudiobookshelfAPIProtocol.encodedPathComponent(itemID))"
        if let episodeID {
            path += "/\(AudiobookshelfAPIProtocol.encodedPathComponent(episodeID))"
        }
        // 换章前后的文件共用整本书的进度，先等上一条 PATCH 完成，失败也不能阻塞后续更新。
        let previous = progressWrites[path]?.task
        let id = UUID()
        let task = Task { [path] in
            _ = await previous?.result
            try Task.checkCancellation()
            try await writeProgress(path: path, currentTime: currentTime, duration: duration, isFinished: isFinished)
        }
        progressWrites[path] = (id, task)
        defer { if progressWrites[path]?.id == id { progressWrites[path] = nil } }
        try await task.value
    }

    private func writeProgress(path: String, currentTime: Double, duration: Double, isFinished: Bool) async throws {
        // ABS 把显式 false 当成取消听完，会清零重听位置，也会跳过百分比更新。
        // 由播放器在曲终明确上报完成，避免服务端把最后十秒或整条短音频提前算完。
        var body: [String: Any] = ["currentTime": currentTime]
        if isFinished { body["isFinished"] = true } else { body["markAsFinishedTimeRemaining"] = 0 }
        if duration > 0 {
            body["duration"] = duration
            body["progress"] = isFinished ? 1 : min(1, max(0, currentTime / duration))
        }
        _ = try await authorizedJSON(path: path, method: "PATCH", body: body, allowsEmptyBody: true)
    }

    // MARK: Requests

    func authorizedJSON(
        path: String,
        queryItems: [URLQueryItem] = [],
        method: String = "GET",
        body: [String: Any]? = nil,
        allowsEmptyBody: Bool = false
    ) async throws -> Any {
        for attempt in 0...1 {
            var request = try await authenticatedRequest(path: path, queryItems: queryItems)
            request.httpMethod = method
            if let body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            }
            let (data, response) = try await transport.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.missingHTTPResponse"))
            }
            if Self.isAuthenticationFailure(http.statusCode) {
                if attempt == 0, try await recoverSession(after: request) { continue }
                throw AudiobookshelfServiceError.authenticationFailed
            }
            guard (200...299).contains(http.statusCode) else {
                throw AudiobookshelfServiceError.badServerResponse(http.statusCode)
            }
            if data.isEmpty, allowsEmptyBody { return [String: Any]() }
            do {
                return try JSONSerialization.jsonObject(with: data)
            } catch {
                if allowsEmptyBody { return [String: Any]() }
                throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.responseNotJSON"))
            }
        }
        throw AudiobookshelfServiceError.authenticationFailed
    }

    private func authenticatedRequest(
        path: String,
        queryItems: [URLQueryItem] = [],
        headers: [String: String] = [:]
    ) async throws -> URLRequest {
        let session = try await currentSession()
        guard let baseURL,
              let url = AudiobookshelfAPIProtocol.endpointURL(
                serverBaseURL: baseURL,
                path: path,
                queryItems: queryItems
              ) else {
            throw AudiobookshelfServiceError.invalidURL
        }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(session.bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("Primuse", forHTTPHeaderField: "User-Agent")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    func socketBearer() async throws -> String { try await currentSession().bearer }

    private func currentSession() async throws -> Session {
        if let session { return session }
        if !didAttemptPersistenceLoad {
            didAttemptPersistenceLoad = true
            if let account = persistenceAccount, let record = sessionPersistence.readRecord(for: account) {
                let restored: Session = record.refreshToken != nil
                    ? .jwt(accessToken: record.token, refreshToken: record.refreshToken)
                    : .legacy(token: record.token)
                session = restored
                return restored
            }
        }
        return try await establishSession(refreshToken: nil)
    }

    /// 服务端拒了这个 token:刷新或重新登录一次;API 密钥没得刷新,直接报鉴权失败。
    /// 只有被拒的 token 还是当前这一个时才动会话,免得迟到的 401 作废刚换好的新会话。
    private func recoverSession(after request: URLRequest) async throws -> Bool {
        guard let session else { return true }
        let rejected = request.value(forHTTPHeaderField: "Authorization")
        guard rejected == nil || rejected == "Bearer \(session.bearer)" else { return true }
        if let account = persistenceAccount { sessionPersistence.clearRecord(for: account, matchingToken: session.bearer) }
        switch session {
        case .apiKey:
            self.session = nil
            return false
        case .legacy:
            self.session = nil
            _ = try await establishSession(refreshToken: nil)
            return true
        case .jwt(_, let refreshToken):
            self.session = nil
            _ = try await establishSession(refreshToken: refreshToken)
            return true
        }
    }

    private func establishSession(refreshToken: String?) async throws -> Session {
        if let authTask { return try await authTask.value }
        let task = Task { try await self.authenticate(refreshToken: refreshToken) }
        authTask = task
        defer { authTask = nil }
        let value = try await task.value
        session = value
        if let account = persistenceAccount {
            switch value {
            case .apiKey: break
            case .legacy(let token): sessionPersistence.writeRecord(.init(token: token), for: account)
            case .jwt(let access, let refresh): sessionPersistence.writeRecord(.init(token: access, refreshToken: refresh), for: account)
            }
        }
        return value
    }

    private func authenticate(refreshToken: String?) async throws -> Session {
        if usesAPIKey {
            guard let secret, !secret.isEmpty else { throw AudiobookshelfServiceError.missingCredential }
            return .apiKey(secret)
        }
        if let refreshToken, !refreshToken.isEmpty {
            do {
                return try await exchangeTokens(path: "/auth/refresh", body: nil, headers: ["x-refresh-token": refreshToken])
            } catch AudiobookshelfServiceError.authenticationFailed {
                // 刷新令牌过期或被吊销:用账号密码重新登录。
            }
        }
        guard !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let secret, !secret.isEmpty else {
            throw AudiobookshelfServiceError.missingCredential
        }
        return try await exchangeTokens(path: "/login", body: ["username": username, "password": secret], headers: [:])
    }

    private func exchangeTokens(path: String, body: [String: Any]?, headers: [String: String]) async throws -> Session {
        guard let baseURL,
              let url = AudiobookshelfAPIProtocol.endpointURL(serverBaseURL: baseURL, path: path) else {
            throw AudiobookshelfServiceError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // 没有 cookie jar 的客户端要刷新令牌写进响应体,否则它只在 cookie 里。
        request.setValue("true", forHTTPHeaderField: "x-return-tokens")
        request.setValue("Primuse", forHTTPHeaderField: "User-Agent")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        } else {
            request.httpBody = Data("{}".utf8)
        }
        let (data, response) = try await transport.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.loginMissingHTTPResponse"))
        }
        if Self.isAuthenticationFailure(http.statusCode) {
            throw AudiobookshelfServiceError.authenticationFailed
        }
        guard (200...299).contains(http.statusCode) else {
            throw AudiobookshelfServiceError.badServerResponse(http.statusCode)
        }
        guard let dictionary = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.loginMissingToken"))
        }
        return try Self.session(fromLoginPayload: dictionary)
    }

    /// 登录 / 刷新响应里的 token。2.26 起是 `user.accessToken`(+ `user.refreshToken`),
    /// 旧版本只有 `user.token`;两种都在时用新式的。
    private static func session(fromLoginPayload payload: [String: Any]) throws -> Session {
        let user = payload["user"] as? [String: Any] ?? payload
        if let access = absNonemptyString(user["accessToken"]) {
            return .jwt(accessToken: access, refreshToken: absNonemptyString(user["refreshToken"]))
        }
        if let token = absNonemptyString(user["token"]) {
            return .legacy(token: token)
        }
        throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.loginMissingToken"))
    }

    /// 测试用:登录响应能不能解出 token,以及解出的是哪一类。
    public static func bearerToken(fromLoginPayload payload: [String: Any]) -> (token: String, refreshToken: String?, isLegacy: Bool)? {
        guard let session = try? session(fromLoginPayload: payload) else { return nil }
        switch session {
        case .apiKey(let key): return (key, nil, false)
        case .legacy(let token): return (token, nil, true)
        case .jwt(let access, let refresh): return (access, refresh, false)
        }
    }

    private static func isAuthenticationFailure(_ statusCode: Int) -> Bool {
        statusCode == 401
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        configuration.httpMaximumConnectionsPerHost = expandedFetchConcurrency
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration)
    }
}

// MARK: - JSON helpers

func absNonemptyString(_ value: Any?) -> String? {
    guard let string = value as? String else { return nil }
    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

/// ino 在不同版本里是字符串或数字。
func absIDString(_ value: Any?) -> String? {
    if let string = absNonemptyString(value) { return string }
    if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.stringValue }
    return nil
}

func absInt(_ value: Any?) -> Int? {
    if let int = value as? Int { return int }
    if let number = value as? NSNumber { return number.intValue }
    if let string = value as? String { return Int(string.trimmingCharacters(in: .whitespaces)) }
    return nil
}

func absInt64(_ value: Any?) -> Int64? {
    if let int = value as? Int64 { return int }
    if let number = value as? NSNumber { return number.int64Value }
    if let string = value as? String { return Int64(string.trimmingCharacters(in: .whitespaces)) }
    return nil
}

func absDouble(_ value: Any?) -> Double? {
    if let double = value as? Double, double.isFinite { return double }
    if let number = value as? NSNumber, number.doubleValue.isFinite { return number.doubleValue }
    if let string = value as? String, let double = Double(string.trimmingCharacters(in: .whitespaces)), double.isFinite {
        return double
    }
    return nil
}

/// 服务端的时间全是毫秒时间戳;顺便认 ISO 字符串。
func absDate(_ value: Any?) -> Date? {
    if let milliseconds = absDouble(value), milliseconds > 0 {
        let date = Date(timeIntervalSince1970: milliseconds > 10_000_000_000 ? milliseconds / 1_000 : milliseconds)
        return Int64(exactly: (date.timeIntervalSince1970 * 1_000).rounded()) == nil ? nil : date
    }
    guard let string = absNonemptyString(value) else { return nil }
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return fractional.date(from: string) ?? ISO8601DateFormatter().date(from: string)
}
