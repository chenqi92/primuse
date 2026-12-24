import Foundation
import PrimuseKit

// MARK: - 文件与目录改名、挪位置经曲库目录落地(S7g)

extension MusicLibrary {
    static var folderRelocationRowLimit: Int {
        #if DEBUG
        if let limit = folderRelocationRowLimitForTesting { return limit }
        #endif
        return LibraryScale.maxMaterializedRows
    }

    #if DEBUG
    /// 测试:调小上限验证受控行为。
    static var folderRelocationRowLimitForTesting: Int?
    #endif

    /// 单首文件换了路径或旁挂文件名后更新曲库并落盘。
    func relocateFile(original: Song, updated: Song) async throws {
        if appliesSmallStateWithoutTheModel,
           let token = await settledServerSyncRead(),
           let lookup = rowWritesWithoutTheModel,
           let fetched = try? lookup.song(id: original.id),
           serverSyncReadToken() == token {
            guard let previous = admittedOutsideTheModel(fetched) else { return }
            let relocated = Self.makeRelocatedSong(previous: previous, updated: updated)
            replaceSong(relocated)
            NotificationCenter.default.post(
                name: .primuseSongLocationChanged, object: nil,
                userInfo: ["previousSongs": [previous], "songs": [relocated]]
            )
            try await persistIncrementalWithoutWaitingForTheModel().get()
            plog("🧠 S7g: file relocated source=\(LogRedactionPolicy.digest(original.sourceID))")
            return
        }
        await whenReady()
        guard let previous = storedSong(id: original.id) else { return }
        let relocated = Self.makeRelocatedSong(previous: previous, updated: updated)
        replaceSong(relocated)
        NotificationCenter.default.post(
            name: .primuseSongLocationChanged, object: nil,
            userInfo: ["previousSongs": [previous], "songs": [relocated]]
        )
        try await persistIncrementalNowAndWait().get()
    }

    /// 此刻读得出、也改得了文件夹里的歌。动音乐源上的文件夹之前先问。
    var canRelocateFolders: Bool { appliesSmallStateWithoutTheModel && rowWritesWithoutTheModel != nil }

    /// 整个目录改名或搬家后更新里面全部歌曲的路径并落盘,返回搬过去的歌。曲库此刻读不了、改不了时抛错,不当成里面没有歌:
    /// 那样会接着把扫描索引搬到新路径上,而歌还记着旧的。
    func relocateFolder(sourceID: String, from oldPath: String, to newPath: String) async throws -> [Song] {
        await whenUsable()
        let previous: [Song]
        if let bounded = await relocatableSongsInFolderWithoutTheModel(
            sourceID: sourceID, from: oldPath, to: newPath, limit: Self.folderRelocationRowLimit
        ) {
            previous = bounded
        } else if let unbounded = await relocatableSongsInFolderWithoutTheModel(
            sourceID: sourceID, from: oldPath, to: newPath, limit: .max
        ) {
            previous = unbounded
        } else {
            throw LibraryCatalogReaderError.unavailable
        }
        let moved = Self.makeFolderRelocatedSongs(previous, from: oldPath, to: newPath)
        if !moved.isEmpty {
            replaceSongs(moved)
            NotificationCenter.default.post(
                name: .primuseSongLocationChanged, object: nil,
                userInfo: ["previousSongs": previous, "songs": moved]
            )
            try await persistIncrementalWithoutWaitingForTheModel().get()
        }
        plog("🧠 S7g: folder relocated source=\(LogRedactionPolicy.digest(sourceID)) songs=\(moved.count)")
        return moved
    }

    private func relocatableSongsInFolderWithoutTheModel(
        sourceID: String, from oldPath: String, to newPath: String, limit: Int
    ) async -> [Song]? {
        guard appliesSmallStateWithoutTheModel, rowWritesWithoutTheModel != nil else { return nil }
        for _ in 1...3 {
            guard appliesSmallStateWithoutTheModel,
                  let token = await settledServerSyncRead(),
                  let lookup = rowWritesWithoutTheModel else { return nil }
            let catalog = lookup.catalog
            let exclusions = deviceLocalExcludedSongIdentities
            let prefix = sourceIdentityResolver?(sourceID)
            let admits: @Sendable (Song) -> Bool = { song in
                exclusions.isEmpty || LibrarySongAdmissionPolicy.verdict(
                    for: song, prefix: prefix, tombstones: [], deviceExclusions: exclusions
                ) != .blockedByDeviceExclusion
            }
            let fetched = await Task.detached(priority: .userInitiated) { () -> [Song]?? in
                try? catalog.readingOneVersion { version in
                    try version.relocatableSongs(
                        sourceID: sourceID, from: oldPath, to: newPath, admits: admits, limit: limit
                    )
                }.value
            }.value
            guard let outcome = fetched, let rows = outcome else { return nil }
            guard serverSyncReadToken() == token, appliesSmallStateWithoutTheModel, rowWritesWithoutTheModel != nil else {
                continue
            }
            return rows
        }
        return nil
    }

    nonisolated static func makeRelocatedSong(previous: Song, updated: Song) -> Song {
        var relocated = previous
        relocated.filePath = updated.filePath
        relocated.fileSize = updated.fileSize
        relocated.lastModified = updated.lastModified
        relocated.revision = updated.revision
        relocated.lyricsFileName = updated.lyricsFileName
        relocated.coverArtFileName = updated.coverArtFileName
        relocated.mvPath = updated.referencedMusicVideoPath
        return relocated
    }

    nonisolated static func makeFolderRelocatedSongs(
        _ previous: [Song], from oldPath: String, to newPath: String
    ) -> [Song] {
        func relocated(_ path: String) -> String? {
            SourceFolderRelocationPolicy.relocatedPath(path, from: oldPath, to: newPath)
        }
        return previous.map { song in
            var copy = song
            copy.filePath = relocated(song.filePath) ?? song.filePath
            copy.lyricsFileName = song.lyricsFileName.map { relocated($0) ?? $0 }
            copy.coverArtFileName = song.coverArtFileName.map { relocated($0) ?? $0 }
            copy.mvPath = song.referencedMusicVideoPath.map { relocated($0) ?? $0 }
            copy.cueSheetPath = song.cueSheetPath.map { relocated($0) ?? $0 }
            return copy
        }
    }
}
