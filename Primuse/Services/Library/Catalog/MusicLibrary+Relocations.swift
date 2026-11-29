import Foundation
import PrimuseKit

// MARK: - 文件与目录改名、挪位置在歌曲模型不在内存里时落地(S7g)

/// 单首改名/搬家(`recordMetadataFileReplacement`)与整目录改名/挪移(`recordFolderRelocation`)原来一碰上路径变化就要装回
/// 歌曲模型(目录搬迁更是直接筛空的 `library.songs`)。歌曲模型不在内存里且小状态可写时:
/// - 先等路上的写都被目录确认(`settledServerSyncRead`),在一个一致的目录版本里取受影响的行(目录搬迁至多物化
///   `folderRelocationRowLimit` 首,默认 `LibraryScale.maxMaterializedRows` = 5,000);
/// - 按原来的规则改写音频与同名歌词/封面/MV/CUE 路径,经 `replaceSong` / `replaceSongs` 按 id 落地(同源搬文件的新目录与
///   目录权威在 `MusicLibrary+RegroupedRows` 里由同一个目录版本给出),歌单引用与喜欢因为歌曲 id 不变原样保留;
/// - 照常发 `.primuseSongLocationChanged`(离线固定与路径缓存跟着改名),并走不等模型的落盘屏障。
/// 目录读不出、等不到确认、前面排着别的突变或目录内歌数超过上限时,占回歌曲模型按原来的整库数组搬 ——「答不了」绝不当成
/// 「这个目录里没有歌」。
/// 在 `Catalog/`:tvOS 编译这个目录(电视端 `isReady` 恒为真,直接走内存分支)。
extension MusicLibrary {
    static var folderRelocationRowLimit: Int {
        #if DEBUG
        if let limit = folderRelocationRowLimitForTesting { return limit }
        #endif
        return LibraryScale.maxMaterializedRows
    }

    #if DEBUG
    /// 测试:调小上限,几首歌就能验证「超过物化上限时占回模型、不丢歌」。
    static var folderRelocationRowLimitForTesting: Int?
    #endif

    /// 单首文件换了路径或旁挂文件名后更新曲库并落盘。模型在内存里时与原来的顺序一字不差;不在时先从已确认的目录版本按 id
    /// 取出当前行,按 id 替换并不等模型落盘;目录此刻答不了时占回模型再做。
    func relocateFile(original: Song, updated: Song) async throws {
        if !isReady {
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
                plog("🧠 S7g: file relocated without the song model source=\(LogRedactionPolicy.digest(original.sourceID))")
                return
            }
            plog("🧠 S7g: file relocation source=\(LogRedactionPolicy.digest(original.sourceID)) takes the song model")
            let hold = await holdSongModel(.scan)
            defer { hold.end() }
        }
        guard let previous = storedSong(id: original.id) else { return }
        let relocated = Self.makeRelocatedSong(previous: previous, updated: updated)
        replaceSong(relocated)
        NotificationCenter.default.post(
            name: .primuseSongLocationChanged, object: nil,
            userInfo: ["previousSongs": [previous], "songs": [relocated]]
        )
        try await persistIncrementalNowAndWait().get()
    }

    /// 整个目录改名或搬家后更新里面全部歌曲的路径并落盘,返回搬过去的歌。模型不在内存里时从一致的目录版本按库内顺序取出
    /// 受影响的行(≤ 上限),按 id 批量替换;超过上限或目录答不了时占回模型按整库数组搬。
    func relocateFolder(sourceID: String, from oldPath: String, to newPath: String) async throws -> [Song] {
        if !isReady {
            if let previous = await relocatableSongsInFolderWithoutTheModel(
                sourceID: sourceID, from: oldPath, to: newPath
            ) {
                let moved = Self.makeFolderRelocatedSongs(previous, from: oldPath, to: newPath)
                if !moved.isEmpty {
                    replaceSongs(moved)
                    NotificationCenter.default.post(
                        name: .primuseSongLocationChanged, object: nil,
                        userInfo: ["previousSongs": previous, "songs": moved]
                    )
                    try await persistIncrementalWithoutWaitingForTheModel().get()
                }
                plog("🧠 S7g: folder relocated without the song model source=\(LogRedactionPolicy.digest(sourceID)) songs=\(moved.count)")
                return moved
            }
            plog("🧠 S7g: folder relocation source=\(LogRedactionPolicy.digest(sourceID)) takes the song model")
            let hold = await holdSongModel(.scan)
            defer { hold.end() }
        }
        let previous = songs.filter {
            $0.sourceID == sourceID && SourceFolderRelocationPolicy.relocatedPath($0.filePath, from: oldPath, to: newPath) != nil
        }
        let moved = Self.makeFolderRelocatedSongs(previous, from: oldPath, to: newPath)
        if !moved.isEmpty {
            replaceSongs(moved)
            NotificationCenter.default.post(
                name: .primuseSongLocationChanged, object: nil,
                userInfo: ["previousSongs": previous, "songs": moved]
            )
            try await persistIncrementalNowAndWait().get()
        }
        return moved
    }

    private func relocatableSongsInFolderWithoutTheModel(
        sourceID: String, from oldPath: String, to newPath: String
    ) async -> [Song]? {
        guard appliesSmallStateWithoutTheModel, rowWritesWithoutTheModel != nil else { return nil }
        let limit = Self.folderRelocationRowLimit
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
            // 外层 nil: 读事务抛错; 内层 nil: 命中超过上限。两者都不重试,直接交回给占模型的后备路径。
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
