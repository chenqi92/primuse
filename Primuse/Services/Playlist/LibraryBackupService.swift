import Foundation
import Observation
import PrimuseKit

/// 评分、评论、「我喜欢」和自建歌单的整份备份(看板 PRIM-38)。文件格式在 Kit
/// `LibraryUserDataBackup`, 恢复时每一项落到哪里在 `LibraryUserDataRestorePolicy`;
/// 这里只管从曲库取数、把备份里的歌对到曲库、照计划写回去。
///
/// 对歌和换了 id 的歌找回标记是同一套规则(`CarriedSongMarksPolicy.select`): 先认导出那台
/// 设备上的歌曲 id, 再按标题、歌手、专辑、时长认唯一的一首; 拿不准的不认, 评分和喜欢交给
/// 待找回的账本, 歌单里留置灰占位, 以后扫到了自动补上。
@MainActor
enum LibraryBackupService {
    enum BackupError: LocalizedError, Equatable {
        /// 资料库仍在准备中：拒绝导出残缺备份或执行恢复。
        case libraryNotReady
        /// 目录查询不可用或失败：不回落成空候选把现有曲目错判为占位。
        case catalogUnavailable(String?)

        var errorDescription: String? {
            switch self {
            case .libraryNotReady:
                return String(localized: "library_preparing")
            case .catalogUnavailable(let detail):
                if let detail, !detail.isEmpty { return detail }
                return String(localized: "library_preparing")
            }
        }
    }

    struct CatalogQueries: Sendable {
        let existingSongIDs: @Sendable ([String]) async throws -> Set<String>
        let matchingCoreTitles: @Sendable (Set<String>) async throws -> [Song]
    }

    struct Restore: Sendable {
        let backup: LibraryUserDataBackup
        let plan: LibraryUserDataRestorePolicy.Plan
    }

    struct Outcome: Sendable {
        var ratings = 0
        var liked = 0
        var playlists = 0
        var waiting = 0
    }

    private struct ReviewRecord: Sendable {
        let songID: String
        let rating: Int?
        let comment: String?
        let updatedAt: Date
    }

    private struct PlaylistSnapshot: Sendable {
        let id: String
        let name: String
        let createdAt: Date
        let updatedAt: Date
        let rawMemberIDs: [String]
    }

    private struct PendingSnapshot: Sendable {
        let title: String
        let artists: [String]
        let album: String?
        let duration: TimeInterval?
    }

    private struct TrackSnapshot: Sendable {
        let id: String
        let title: String
        let artists: [String]
        let album: String?
        let duration: TimeInterval?
        let trackNumber: Int?
        let discNumber: Int?
        let fileName: String?
        let fileSize: Int64?
        let sourceName: String?
    }

    // MARK: - 导出

    static func makeBackup(library: MusicLibrary, sourcesStore: SourcesStore) -> LibraryUserDataBackup {
        let sourceNames = Dictionary(
            sourcesStore.allSources.map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        var tracks: [LibraryUserDataBackup.Track] = []
        var keyBySongID: [String: String] = [:]
        var keyByPendingID: [String: String] = [:]

        func trackKey(forSongID id: String) -> String? {
            if let key = keyBySongID[id] { return key }
            guard let song = library.storedSong(id: id) else { return nil }
            let key = "t\(tracks.count + 1)"
            tracks.append(LibraryUserDataBackup.Track(
                key: key,
                songID: song.id,
                title: song.title,
                artists: PlaylistEntryMatcher.artists(of: song),
                album: song.albumTitle,
                duration: song.duration > 0 ? song.duration : nil,
                trackNumber: song.trackNumber,
                discNumber: song.discNumber,
                fileName: CarriedSongMarks.fileName(fromPath: song.filePath),
                fileSize: song.fileSize > 0 ? song.fileSize : nil,
                sourceName: sourceNames[song.sourceID]
            ))
            keyBySongID[id] = key
            return key
        }

        func memberTrackKey(_ id: String) -> String? {
            guard PlaylistPendingEntry.isPendingID(id) else { return trackKey(forSongID: id) }
            if let key = keyByPendingID[id] { return key }
            guard let entry = library.pendingEntry(id: id) else { return nil }
            let key = "t\(tracks.count + 1)"
            tracks.append(LibraryUserDataBackup.Track(
                key: key,
                title: entry.title,
                artists: entry.artists,
                album: entry.album,
                duration: entry.duration
            ))
            keyByPendingID[id] = key
            return key
        }

        var ratings: [LibraryUserDataBackup.Rating] = []
        for review in library.allLibraryReviews where review.subject.kind == .song && !review.isDeleted {
            let rating = LibraryReviewPreferences.normalizedRating(review.rating)
            let comment = review.comment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard rating != nil || !comment.isEmpty,
                  let key = trackKey(forSongID: review.subject.entityID) else { continue }
            ratings.append(LibraryUserDataBackup.Rating(
                track: key,
                rating: rating,
                comment: comment.isEmpty ? nil : comment,
                ratedAt: review.updatedAt
            ))
        }

        let liked = library.rawSongIDs(forPlaylist: MusicLibrary.likedSongsPlaylistID).compactMap(memberTrackKey)

        let playlists = library.playlistImportMergeTargets.map { playlist in
            LibraryUserDataBackup.PlaylistRecord(
                id: playlist.id,
                name: playlist.name,
                createdAt: playlist.createdAt,
                updatedAt: playlist.updatedAt,
                tracks: library.rawSongIDs(forPlaylist: playlist.id).compactMap(memberTrackKey)
            )
        }

        // 换了 id、还在等的那些: 曲库里已经没有这首, 只有记下的元数据。一起带上,
        // 重装或换设备以后照样能找回。
        var waitingLiked: [String] = []
        for entry in library.carriedSongMarksList() {
            let key = "t\(tracks.count + 1)"
            tracks.append(LibraryUserDataBackup.Track(
                key: key,
                songID: entry.id.hasPrefix("backup:") ? nil : entry.id,
                title: entry.title,
                artists: entry.artists,
                album: entry.album,
                duration: entry.duration,
                fileName: entry.fileName,
                fileSize: entry.fileSize
            ))
            if entry.rating != nil || !(entry.comment ?? "").isEmpty {
                ratings.append(LibraryUserDataBackup.Rating(
                    track: key, rating: entry.rating, comment: entry.comment, ratedAt: entry.createdAt
                ))
            }
            if entry.liked { waitingLiked.append(key) }
        }

        return LibraryUserDataBackup(
            tracks: tracks,
            ratings: ratings,
            liked: liked + waitingLiked,
            playlists: playlists
        )
    }

    /// 异步构建备份：守卫 `library.isReady`，通过目录在后台批量取曲目并离主线程组装快照。
    static func makeBackupAsync(
        library: MusicLibrary,
        sourcesStore: SourcesStore
    ) async throws -> LibraryUserDataBackup {
        guard library.isReady else { throw BackupError.libraryNotReady }

        let sourceNames = Dictionary(
            sourcesStore.allSources.map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        var reviews: [ReviewRecord] = []
        var referencedSongIDs = Set<String>()
        var referencedPendingIDs = Set<String>()

        for review in library.allLibraryReviews where review.subject.kind == .song && !review.isDeleted {
            let rating = LibraryReviewPreferences.normalizedRating(review.rating)
            let comment = review.comment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard rating != nil || !comment.isEmpty else { continue }
            reviews.append(ReviewRecord(
                songID: review.subject.entityID,
                rating: rating,
                comment: comment.isEmpty ? nil : comment,
                updatedAt: review.updatedAt
            ))
            referencedSongIDs.insert(review.subject.entityID)
        }

        let likedRawIDs = library.rawSongIDs(forPlaylist: MusicLibrary.likedSongsPlaylistID)
        for id in likedRawIDs {
            if PlaylistPendingEntry.isPendingID(id) {
                referencedPendingIDs.insert(id)
            } else {
                referencedSongIDs.insert(id)
            }
        }

        let playlists = library.playlistImportMergeTargets.map { playlist in
            let members = library.rawSongIDs(forPlaylist: playlist.id)
            for id in members {
                if PlaylistPendingEntry.isPendingID(id) {
                    referencedPendingIDs.insert(id)
                } else {
                    referencedSongIDs.insert(id)
                }
            }
            return PlaylistSnapshot(
                id: playlist.id,
                name: playlist.name,
                createdAt: playlist.createdAt,
                updatedAt: playlist.updatedAt,
                rawMemberIDs: members
            )
        }

        var pendingByID: [String: PendingSnapshot] = [:]
        for id in referencedPendingIDs {
            if let entry = library.pendingEntry(id: id) {
                pendingByID[id] = PendingSnapshot(
                    title: entry.title,
                    artists: entry.artists,
                    album: entry.album,
                    duration: entry.duration
                )
            }
        }
        let carriedMarks = library.carriedSongMarksList()

        var trackSnapshots: [String: TrackSnapshot] = [:]
        if !referencedSongIDs.isEmpty {
            let reader = await library.catalogReaderCaughtUp() ?? LibraryCatalogAccess.reader(for: library)
            guard library.isReady else { throw BackupError.libraryNotReady }
            if let reader {
                let songsByID = try await reader.songsByID(referencedSongIDs)
                guard library.isReady else { throw BackupError.libraryNotReady }
                for (id, song) in songsByID {
                    trackSnapshots[id] = makeTrackSnapshot(for: song, sourceNames: sourceNames)
                }
            } else {
                throw BackupError.catalogUnavailable(nil)
            }
            for id in referencedSongIDs where trackSnapshots[id] == nil {
                if let song = library.storedSong(id: id) {
                    trackSnapshots[id] = makeTrackSnapshot(for: song, sourceNames: sourceNames)
                }
            }
        }

        let capturedTracks = trackSnapshots
        let capturedPending = pendingByID
        let capturedReviews = reviews
        let capturedLiked = likedRawIDs
        let capturedPlaylists = playlists
        let capturedCarried = carriedMarks

        return await Task.detached(priority: .userInitiated) {
            assembleBackup(
                reviews: capturedReviews,
                likedRawIDs: capturedLiked,
                playlists: capturedPlaylists,
                carriedMarks: capturedCarried,
                tracksBySongID: capturedTracks,
                pendingByID: capturedPending
            )
        }.value
    }

    private static func makeTrackSnapshot(
        for song: Song,
        sourceNames: [String: String]
    ) -> TrackSnapshot {
        TrackSnapshot(
            id: song.id,
            title: song.title,
            artists: PlaylistEntryMatcher.artists(of: song),
            album: song.albumTitle,
            duration: song.duration > 0 ? song.duration : nil,
            trackNumber: song.trackNumber,
            discNumber: song.discNumber,
            fileName: CarriedSongMarks.fileName(fromPath: song.filePath),
            fileSize: song.fileSize > 0 ? song.fileSize : nil,
            sourceName: sourceNames[song.sourceID]
        )
    }

    private nonisolated static func assembleBackup(
        reviews: [ReviewRecord],
        likedRawIDs: [String],
        playlists: [PlaylistSnapshot],
        carriedMarks: [CarriedSongMarks],
        tracksBySongID: [String: TrackSnapshot],
        pendingByID: [String: PendingSnapshot]
    ) -> LibraryUserDataBackup {
        var tracks: [LibraryUserDataBackup.Track] = []
        var keyBySongID: [String: String] = [:]
        var keyByPendingID: [String: String] = [:]

        func trackKey(forSongID id: String) -> String? {
            if let key = keyBySongID[id] { return key }
            guard let song = tracksBySongID[id] else { return nil }
            let key = "t\(tracks.count + 1)"
            tracks.append(LibraryUserDataBackup.Track(
                key: key,
                songID: song.id,
                title: song.title,
                artists: song.artists,
                album: song.album,
                duration: song.duration,
                trackNumber: song.trackNumber,
                discNumber: song.discNumber,
                fileName: song.fileName,
                fileSize: song.fileSize,
                sourceName: song.sourceName
            ))
            keyBySongID[id] = key
            return key
        }

        func memberTrackKey(_ id: String) -> String? {
            guard PlaylistPendingEntry.isPendingID(id) else { return trackKey(forSongID: id) }
            if let key = keyByPendingID[id] { return key }
            guard let entry = pendingByID[id] else { return nil }
            let key = "t\(tracks.count + 1)"
            tracks.append(LibraryUserDataBackup.Track(
                key: key,
                title: entry.title,
                artists: entry.artists,
                album: entry.album,
                duration: entry.duration
            ))
            keyByPendingID[id] = key
            return key
        }

        var ratings: [LibraryUserDataBackup.Rating] = []
        for review in reviews {
            guard let key = trackKey(forSongID: review.songID) else { continue }
            ratings.append(LibraryUserDataBackup.Rating(
                track: key,
                rating: review.rating,
                comment: review.comment,
                ratedAt: review.updatedAt
            ))
        }

        let liked = likedRawIDs.compactMap(memberTrackKey)

        let playlistRecords = playlists.map { playlist in
            LibraryUserDataBackup.PlaylistRecord(
                id: playlist.id,
                name: playlist.name,
                createdAt: playlist.createdAt,
                updatedAt: playlist.updatedAt,
                tracks: playlist.rawMemberIDs.compactMap(memberTrackKey)
            )
        }

        var waitingLiked: [String] = []
        for entry in carriedMarks {
            let key = "t\(tracks.count + 1)"
            tracks.append(LibraryUserDataBackup.Track(
                key: key,
                songID: entry.id.hasPrefix("backup:") ? nil : entry.id,
                title: entry.title,
                artists: entry.artists,
                album: entry.album,
                duration: entry.duration,
                fileName: entry.fileName,
                fileSize: entry.fileSize
            ))
            if entry.rating != nil || !(entry.comment ?? "").isEmpty {
                ratings.append(LibraryUserDataBackup.Rating(
                    track: key, rating: entry.rating, comment: entry.comment, ratedAt: entry.createdAt
                ))
            }
            if entry.liked { waitingLiked.append(key) }
        }

        return LibraryUserDataBackup(
            tracks: tracks,
            ratings: ratings,
            liked: liked + waitingLiked,
            playlists: playlistRecords
        )
    }

    /// 写到临时目录, 交给系统分享面板(iOS)或存储面板(Mac)。
    static func exportFile(library: MusicLibrary, sourcesStore: SourcesStore) throws -> URL {
        guard library.isReady else { throw BackupError.libraryNotReady }
        let backup = makeBackup(library: library, sourcesStore: sourcesStore)
        return try writeBackupToTemporaryFile(backup)
    }

    /// 异步构建并离主线程编码写入临时备份文件。
    static func exportFileAsync(library: MusicLibrary, sourcesStore: SourcesStore) async throws -> URL {
        let backup = try await makeBackupAsync(library: library, sourcesStore: sourcesStore)
        return try await Task.detached(priority: .userInitiated) {
            try writeBackupToTemporaryFile(backup)
        }.value
    }

    private nonisolated static func writeBackupToTemporaryFile(_ backup: LibraryUserDataBackup) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Primuse-Backup-\(formatter.string(from: Date())).json")
        try? FileManager.default.removeItem(at: url)
        try backup.encoded().write(to: url, options: .atomic)
        return url
    }

    // MARK: - 恢复

    /// 读文件、对曲库, 得出预览用的计划。整库匹配在后台跑；目录查询失败直接抛错，不静默退化为空候选。
    static func prepareRestore(
        data: Data,
        library: MusicLibrary,
        catalogQueries: CatalogQueries? = nil
    ) async throws -> Restore {
        guard library.isReady else { throw BackupError.libraryNotReady }
        let backup = try await Task.detached(priority: .userInitiated) {
            try LibraryUserDataBackup.decode(data)
        }.value
        guard library.isReady else { throw BackupError.libraryNotReady }

        let catalogReader: LibraryCatalogReader?
        if catalogQueries == nil {
            catalogReader = await library.catalogReaderCaughtUp() ?? LibraryCatalogAccess.reader(for: library)
            guard library.isReady else { throw BackupError.libraryNotReady }
            if !backup.tracks.isEmpty, catalogReader == nil {
                throw BackupError.catalogUnavailable(nil)
            }
        } else {
            catalogReader = nil
        }

        let backupSongIDs = backup.tracks.compactMap(\.songID)
        let catalogIDs: Set<String>
        if let catalogQueries {
            catalogIDs = try await catalogQueries.existingSongIDs(backupSongIDs)
        } else if let catalogReader, !backupSongIDs.isEmpty {
            catalogIDs = try await catalogReader.existingSongIDs(backupSongIDs)
        } else {
            catalogIDs = []
        }
        guard library.isReady else { throw BackupError.libraryNotReady }

        var resolutions: [String: String] = [:]
        var unresolved: [CarriedSongMarks] = []
        for track in backup.tracks {
            // 目录跟写内存有一小段滞后:目录里没有的 id 再问内存模型(刚加进来的歌)。
            if let id = track.songID, catalogIDs.contains(id) || library.storedSong(id: id) != nil {
                resolutions[track.key] = id
                continue
            }
            // 匹配只认 id 往回映射, 用 `Track.key` 当条目 id, 和真的歌曲 id 撞不上。
            unresolved.append(CarriedSongMarks(
                id: "backup-key:\(track.key)",
                title: track.title,
                artists: track.artists,
                album: track.album,
                duration: track.duration,
                fileSize: track.fileSize,
                fileName: track.fileName,
                origin: .backup
            ))
        }
        if !unresolved.isEmpty {
            let cache = library.playlistEntryMatchKeyCache
            let titles = Set(unresolved.map { ExternalTrackMatchPolicy.normalizedCoreTitle($0.matchSubject.title) })
            let candidates: [Song]
            if let catalogQueries {
                candidates = try await catalogQueries.matchingCoreTitles(titles)
            } else if let catalogReader {
                candidates = try await catalogReader.songs(matchingCoreTitles: titles, scope: .visible)
            } else {
                throw BackupError.catalogUnavailable(nil)
            }
            guard library.isReady else { throw BackupError.libraryNotReady }
            let matched = await Task.detached(priority: .userInitiated) {
                MusicLibrary.matchCarriedMarks(unresolved, against: candidates, keyCache: cache)
            }.value
            guard library.isReady else { throw BackupError.libraryNotReady }
            for (entryID, songID) in matched {
                resolutions[String(entryID.dropFirst("backup-key:".count))] = songID
            }
        }

        var localRatings: [String: (rating: Int?, comment: String)] = [:]
        for songID in Set(resolutions.values) {
            if let review = library.libraryReview(for: .song(songID)) {
                localRatings[songID] = (review.rating, review.comment)
            }
        }
        let local = LibraryUserDataRestorePolicy.LocalState(
            ratings: localRatings,
            likedSongIDs: Set(library.rawSongIDs(forPlaylist: MusicLibrary.likedSongsPlaylistID)),
            playlists: library.playlistImportMergeTargets.map { (id: $0.id, name: $0.name) }
        )
        return Restore(
            backup: backup,
            plan: LibraryUserDataRestorePolicy.plan(backup, resolutions: resolutions, local: local)
        )
    }

    @discardableResult
    static func apply(
        _ restore: Restore,
        overwritingConflicts: Bool,
        library: MusicLibrary
    ) -> Outcome {
        guard library.isReady else { return Outcome() }
        let plan = restore.plan
        var outcome = Outcome()
        var reviews = plan.reviewWrites
        if overwritingConflicts { reviews += plan.conflictWrites }
        for write in reviews {
            library.updateLibraryReview(for: .song(write.songID), rating: write.rating, comment: write.comment)
        }
        outcome.ratings = Set(reviews.map(\.songID)).count

        if !plan.likedToAdd.isEmpty {
            library.likeSongs(plan.likedToAdd)
            outcome.liked = plan.likedToAdd.count
        }

        let writes = plan.playlistWrites.map { write -> MusicLibrary.PlaylistImportWrite in
            let members = write.members.map { member -> MusicLibrary.PlaylistImportMember in
                switch member {
                case .song(let id):
                    return .song(id)
                case .pending(let track):
                    return .pending(PlaylistPendingEntry(
                        title: track.title,
                        artists: track.artists,
                        album: track.album,
                        duration: track.duration,
                        origin: "backup"
                    ))
                }
            }
            switch write.target {
            case .existing(let id): return .merge(members: members, playlistID: id)
            case .new(let name): return .newPlaylist(name: name, members: members)
            }
        }
        if !writes.isEmpty {
            library.importPlaylists(writes)
            outcome.playlists = writes.count
        }

        if !plan.waiting.isEmpty { library.addCarriedSongMarks(plan.waiting) }
        outcome.waiting = plan.unmatchedTrackCount
        plog("💾 Library backup restored: reviews=\(outcome.ratings) liked=\(outcome.liked) playlists=\(outcome.playlists) waiting=\(plan.waiting.count)")
        return outcome
    }
}

/// 设置页上「备份与恢复」那几颗键的流程: 导出、选文件、预览、执行、结果提示。
/// iPhone/iPad 与 Mac 各自只画界面, 状态都在这里。
@MainActor
@Observable
final class LibraryBackupFlow {
    struct ExportedFile: Identifiable {
        let id = UUID()
        let url: URL
    }

    struct Notice: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    private(set) var isWorking = false
    /// 非 nil 时弹出恢复前的预览。
    var pendingRestore: LibraryBackupService.Restore?
    /// iOS 交给分享面板的文件。
    var exportedFile: ExportedFile?
    var notice: Notice?

    func export(library: MusicLibrary, sourcesStore: SourcesStore) {
        guard !isWorking else { return }
        guard library.isReady else {
            notice = Notice(
                title: String(localized: "library_backup_export_failed"),
                message: String(localized: "library_preparing")
            )
            return
        }
        isWorking = true
        Task { @MainActor in
            defer { isWorking = false }
            do {
                let url = try await LibraryBackupService.exportFileAsync(
                    library: library,
                    sourcesStore: sourcesStore
                )
                #if os(macOS)
                try await PlaylistExporter.presentSavePanelAsync(for: url)
                #else
                exportedFile = ExportedFile(url: url)
                #endif
            } catch {
                notice = Notice(
                    title: String(localized: "library_backup_export_failed"),
                    message: error.localizedDescription
                )
            }
        }
    }

    func importFile(_ result: Result<[URL], Error>, library: MusicLibrary) {
        guard !isWorking else { return }
        guard library.isReady else {
            notice = Self.readFailure(String(localized: "library_preparing"))
            return
        }
        let url: URL
        switch result {
        case .success(let urls):
            guard let picked = urls.first else { return }
            url = picked
        case .failure(let error):
            notice = Self.readFailure(error.localizedDescription)
            return
        }
        isWorking = true
        Task { @MainActor in
            defer { isWorking = false }
            do {
                let data = try await Self.readSecurityScopedData(from: url)
                let restore = try await LibraryBackupService.prepareRestore(data: data, library: library)
                guard library.isReady else { throw LibraryBackupService.BackupError.libraryNotReady }
                if restore.plan.hasChanges {
                    pendingRestore = restore
                } else {
                    notice = Notice(
                        title: String(localized: "library_backup_restore_title"),
                        message: String(localized: "library_backup_restore_nothing")
                    )
                }
            } catch LibraryUserDataBackup.DecodeError.newerVersion {
                notice = Self.readFailure(String(localized: "library_backup_error_newer"))
            } catch LibraryUserDataBackup.DecodeError.notABackup {
                notice = Self.readFailure(String(localized: "library_backup_error_not_backup"))
            } catch {
                notice = Self.readFailure(error.localizedDescription)
            }
        }
    }

    func confirmRestore(overwritingConflicts: Bool, library: MusicLibrary) {
        guard let restore = pendingRestore else { return }
        pendingRestore = nil
        guard library.isReady else {
            notice = Notice(
                title: String(localized: "library_backup_restore_title"),
                message: String(localized: "library_preparing")
            )
            return
        }
        let outcome = LibraryBackupService.apply(restore, overwritingConflicts: overwritingConflicts, library: library)
        var message = String(
            format: String(localized: "library_backup_restored_format"),
            outcome.ratings, outcome.liked, outcome.playlists
        )
        if outcome.waiting > 0 {
            message += "\n" + String(format: String(localized: "library_backup_restored_waiting_format"), outcome.waiting)
        }
        notice = Notice(title: String(localized: "library_backup_restored_title"), message: message)
    }

    /// 预览里的几行: 评分能补上几首、几首和本机冲突、红心、歌单、曲库里还没有的。
    func previewMessage(for restore: LibraryBackupService.Restore) -> String {
        let plan = restore.plan
        var lines: [String] = []
        let newPlaylists = plan.playlistWrites.filter {
            if case .new = $0.target { return true }
            return false
        }.count
        if plan.restoresRatingCount > 0 {
            lines.append(String(format: String(localized: "library_backup_preview_ratings_format"), plan.restoresRatingCount))
        }
        if !plan.conflicts.isEmpty {
            lines.append(String(format: String(localized: "library_backup_preview_conflicts_format"), plan.conflicts.count))
        }
        if !plan.likedToAdd.isEmpty {
            lines.append(String(format: String(localized: "library_backup_preview_liked_format"), plan.likedToAdd.count))
        }
        if !plan.playlistWrites.isEmpty {
            lines.append(String(
                format: String(localized: "library_backup_preview_playlists_format"),
                plan.playlistWrites.count, newPlaylists
            ))
        }
        if plan.unmatchedTrackCount > 0 {
            lines.append(String(format: String(localized: "library_backup_preview_waiting_format"), plan.unmatchedTrackCount))
        }
        return lines.joined(separator: "\n")
    }

    private static func readFailure(_ message: String) -> Notice {
        Notice(title: String(localized: "library_backup_error_title"), message: message)
    }
}

private extension LibraryBackupFlow {
    nonisolated static func readSecurityScopedData(from url: URL) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try Data(contentsOf: url)
        }.value
    }
}
