import Foundation

extension AudiobookshelfCatalogItem {
    /// 扫描与增量同步只把每本书 / 每档播客节目存成一条目录代表行，不展开全书单集。
    /// 打开详情页或起播时再按需通过 `chapterPage` 分页读取单集。
    public func catalogBookEntrySong(
        sourceID: String,
        libraryID: String,
        signature: String? = nil
    ) -> Song {
        let entryKind: AudiobookshelfAPIProtocol.CatalogEntryKind = mediaType == .podcast ? .podcast : .book
        let effectiveLibraryID = libraryID.isEmpty ? self.libraryID : libraryID
        let coverReference = hasCover
            ? AudiobookshelfAPIProtocol.coverReference(itemID: id, updatedAt: updatedAt)
            : nil
        let reportedChapters = reportedSongCount.flatMap { $0 > 0 ? $0 : nil }
        let stamp = updatedAt.map { Int64($0.timeIntervalSince1970 * 1_000) } ?? 0
        var revision = "audiobookshelf-book:\(stamp):\(reportedSongCount ?? -1)"
        if let signature, !signature.isEmpty {
            revision += ":\(signature)"
        }
        var song = Song(
            id: AudiobookshelfAPIProtocol.catalogEntrySongID(sourceID: sourceID, itemID: id, kind: entryKind),
            title: title,
            albumID: id,
            artistID: authorIDs.first,
            albumTitle: title,
            artistName: mediaType == .podcast ? authorName : (narratorName ?? authorName),
            albumArtistName: authorName,
            trackNumber: 1,
            duration: max(0, duration),
            fileFormat: entryKind == .podcast ? .mp3 : .m4a,
            filePath: AudiobookshelfAPIProtocol.catalogEntryPath(itemID: id, kind: entryKind),
            sourceID: sourceID,
            genre: genreValue,
            year: publishedYear,
            lastModified: updatedAt,
            dateAdded: addedAt ?? Date(),
            coverArtFileName: coverReference,
            revision: revision,
            serverLibraryID: effectiveLibraryID.isEmpty ? nil : effectiveLibraryID
        )
        song.contentMetadata = SongContentMetadata(
            isFileInspectionComplete: true,
            embeddedChapterCount: reportedChapters
        )
        return song
    }

    /// 按页（`offset ..< offset + limit`）生成这一本书或这一档播客节目的章节 / 单集，避免一次性物化整本书所有单集模型。
    public func chapterPage(
        sourceID: String,
        libraryID: String? = nil,
        offset: Int,
        limit: Int = ServerBookChapterPage.defaultPageSize,
        progressRecords: [AudiobookshelfMediaProgress] = []
    ) -> ServerBookChapterPage {
        let clampedOffset = max(0, offset)
        let clampedLimit = max(1, limit)
        let effectiveLibraryID = (libraryID?.isEmpty == false ? libraryID : nil)
            ?? (self.libraryID.isEmpty ? nil : self.libraryID)
        let coverReference = hasCover
            ? AudiobookshelfAPIProtocol.coverReference(itemID: id, updatedAt: updatedAt)
            : nil
        let stamp = updatedAt.map { Int64($0.timeIntervalSince1970 * 1_000) } ?? 0

        let mappedProgress = mappedProgressRecords(from: progressRecords, sourceID: sourceID)

        switch mediaType {
        case .book:
            let total = audioFiles.count
            let end = min(total, clampedOffset + clampedLimit)
            let numbers = AudiobookshelfTrackOrder.numbers(for: audioFiles)
            let titles = alignedChapterTitles()
            var pageSongs: [Song] = []
            if clampedOffset < end {
                pageSongs.reserveCapacity(end - clampedOffset)
                for position in clampedOffset..<end {
                    let file = audioFiles[position]
                    let chapterTitle = total == 1
                        ? self.title
                        : (titles[file.ino]
                            ?? file.tagTitle
                            ?? file.fileName.map { ($0 as NSString).deletingPathExtension }
                            ?? "\(self.title) \(position + 1)")
                    pageSongs.append(
                        Song(
                            id: AudiobookshelfAPIProtocol.songID(sourceID: sourceID, itemID: id, kind: .file(ino: file.ino)),
                            title: chapterTitle,
                            albumID: id,
                            artistID: authorIDs.first,
                            albumTitle: self.title,
                            artistName: narratorName ?? authorName,
                            albumArtistName: authorName,
                            trackNumber: numbers[position].track,
                            discNumber: numbers[position].disc,
                            duration: file.duration,
                            fileFormat: AudioFormat.from(fileExtension: file.fileExtension) ?? .mp3,
                            filePath: AudiobookshelfAPIProtocol.trackPath(
                                itemID: id,
                                kind: .file(ino: file.ino),
                                fileExtension: file.fileExtension
                            ),
                            sourceID: sourceID,
                            fileSize: file.size,
                            bitRate: file.bitRate,
                            genre: genreValue,
                            year: publishedYear,
                            lastModified: updatedAt,
                            dateAdded: addedAt ?? Date(),
                            coverArtFileName: coverReference,
                            revision: "audiobookshelf:\(stamp):\(file.size)",
                            serverLibraryID: effectiveLibraryID,
                            serverFilePath: file.serverFilePath
                        )
                    )
                }
            }
            let singleFileChapters: [MediaChapter] = if total == 1, let only = audioFiles.first {
                chapters(forIno: only.ino)
            } else {
                []
            }
            let resume = bookResumeTarget(from: progressRecords, sourceID: sourceID)
            return ServerBookChapterPage(
                offset: clampedOffset,
                limit: clampedLimit,
                totalCount: total,
                totalDuration: bookDuration,
                songs: pageSongs,
                embeddedChapters: singleFileChapters,
                progressRecords: mappedProgress,
                resumeSongID: resume?.songID,
                resumeChapterIndex: resume?.index
            )

        case .podcast:
            // 播客单集在详情页通常从最新到最旧或按服务端排好的顺序分页取。`catalogMedia` 已按发布时间升序排列，保持原序号连续。
            let total = episodes.count
            let end = min(total, clampedOffset + clampedLimit)
            var pageSongs: [Song] = []
            if clampedOffset < end {
                pageSongs.reserveCapacity(end - clampedOffset)
                for position in clampedOffset..<end {
                    let episode = episodes[position]
                    let file = episode.audioFile
                    let year = episode.publishedAt.map { Calendar(identifier: .gregorian).component(.year, from: $0) }
                    pageSongs.append(
                        Song(
                            id: AudiobookshelfAPIProtocol.songID(sourceID: sourceID, itemID: id, kind: .episode(id: episode.id)),
                            title: episode.title,
                            albumID: id,
                            albumTitle: self.title,
                            artistName: authorName,
                            albumArtistName: authorName,
                            trackNumber: episode.episodeNumber ?? (position + 1),
                            discNumber: episode.season,
                            duration: file.duration,
                            fileFormat: AudioFormat.from(fileExtension: file.fileExtension) ?? .mp3,
                            filePath: AudiobookshelfAPIProtocol.trackPath(
                                itemID: id,
                                kind: .episode(id: episode.id),
                                fileExtension: file.fileExtension
                            ),
                            sourceID: sourceID,
                            fileSize: file.size,
                            bitRate: file.bitRate,
                            genre: genreValue,
                            year: year ?? publishedYear,
                            lastModified: updatedAt,
                            dateAdded: episode.publishedAt ?? addedAt ?? Date(),
                            coverArtFileName: coverReference,
                            revision: "audiobookshelf:\(stamp):\(file.size)",
                            serverLibraryID: effectiveLibraryID,
                            serverFilePath: file.serverFilePath
                        )
                    )
                }
            }
            let totalDuration = duration > 0 ? duration : episodes.reduce(0) { $0 + max(0, $1.audioFile.duration) }
            let resume = podcastResumeTarget(from: progressRecords, sourceID: sourceID)
            return ServerBookChapterPage(
                offset: clampedOffset,
                limit: clampedLimit,
                totalCount: total,
                totalDuration: totalDuration,
                songs: pageSongs,
                embeddedChapters: [],
                progressRecords: mappedProgress,
                resumeSongID: resume?.songID,
                resumeChapterIndex: resume?.index
            )
        }
    }

    private func mappedProgressRecords(
        from records: [AudiobookshelfMediaProgress],
        sourceID: String
    ) -> [ServerBookChapterPage.ProgressRecord] {
        let relevant = records.filter { $0.libraryItemID == id && $0.lastUpdate != nil }
        guard !relevant.isEmpty else { return [] }
        let episodeIdx = episodeIndex(forProgressCount: relevant.count)
        var output: [ServerBookChapterPage.ProgressRecord] = []
        for record in relevant {
            guard let stamp = record.lastUpdate else { continue }
            for (index, track) in trackProgress(from: record, episodeIndex: episodeIdx).enumerated() {
                let songID = AudiobookshelfAPIProtocol.songID(sourceID: sourceID, itemID: id, kind: track.kind)
                output.append(
                    ServerBookChapterPage.ProgressRecord(
                        songID: songID,
                        position: track.position,
                        duration: track.duration,
                        isFinished: track.isFinished,
                        updatedAt: stamp,
                        chapterIndex: mediaType == .book ? index : nil
                    )
                )
            }
        }
        return output
    }

    private func bookResumeTarget(
        from records: [AudiobookshelfMediaProgress],
        sourceID: String
    ) -> (songID: String, index: Int)? {
        guard !audioFiles.isEmpty else { return nil }
        let latest = records
            .filter { $0.libraryItemID == id && $0.episodeID == nil }
            .max {
                ($0.lastUpdate?.timeIntervalSinceReferenceDate ?? -.infinity)
                    < ($1.lastUpdate?.timeIntervalSinceReferenceDate ?? -.infinity)
            }
        guard let latest, !latest.isFinished, latest.currentTime > 0,
              let resolved = filePosition(bookPosition: latest.currentTime),
              let idx = audioFiles.firstIndex(where: { $0.ino == resolved.ino }) else {
            return nil
        }
        let songID = AudiobookshelfAPIProtocol.songID(sourceID: sourceID, itemID: id, kind: .file(ino: resolved.ino))
        return (songID, idx)
    }

    private func podcastResumeTarget(
        from records: [AudiobookshelfMediaProgress],
        sourceID: String
    ) -> (songID: String, index: Int)? {
        let latest = records
            .filter { $0.libraryItemID == id && $0.episodeID != nil && !$0.isFinished && $0.currentTime > 0 }
            .max {
                ($0.lastUpdate?.timeIntervalSinceReferenceDate ?? -.infinity)
                    < ($1.lastUpdate?.timeIntervalSinceReferenceDate ?? -.infinity)
            }
        guard let episodeID = latest?.episodeID,
              let idx = episodes.firstIndex(where: { $0.id == episodeID }) else { return nil }
        let songID = AudiobookshelfAPIProtocol.songID(sourceID: sourceID, itemID: id, kind: .episode(id: episodeID))
        return (songID, idx)
    }
}
