import Foundation
import Observation
import PrimuseKit
#if canImport(UIKit)
import UIKit
#endif

/// Tag edits kept only in Primuse that may still reach their files: kept
/// across launches, written again on their own once the source looks
/// reachable, and listed in Settings until they are.
///
/// Every batch write and every retry goes through `BatchTagEditService`,
/// which records the retryable local-only songs here and removes the ones a
/// retry wrote. The single-song editor records a save the source did not
/// take the same way.
/// An entry keeps the tags the file still holds, so a later edit of the same
/// song goes along when it is written.
@MainActor
@Observable
final class PendingTagWritebackStore {

    private(set) var entries: [Entry] = []
    private(set) var isRetrying = false
    /// Songs written to their files by retries from the list since launch.
    private(set) var rewrittenCount = 0

    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored var context: Context?
    @ObservationIgnored private var persistTask: Task<Void, Never>?
    @ObservationIgnored private var automaticTask: Task<Void, Never>?
    @ObservationIgnored private var automaticFollowUp = false
    @ObservationIgnored private var reachableSourceIDs: Set<String> = []
    @ObservationIgnored private var isRunningAutomaticRetry = false

    init(fileURL: URL? = PendingTagWritebackStore.defaultFileURL()) {
        self.fileURL = fileURL
        // A few hundred bytes per song; read once, before anything records.
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let storage = try? JSONDecoder().decode(Storage.self, from: data) {
            entries = storage.entries
        }
    }
}

extension PendingTagWritebackStore {
    static let shared = PendingTagWritebackStore()

    /// The text tags as the file holds them.
    struct FileTags: Codable, Sendable, Equatable {
        var title: String
        var artistName: String?
        var sourceArtistNames: [String]?
        var albumTitle: String?
        var albumArtistName: String?
        var sourceAlbumArtistNames: [String]?
        var genre: String?
        var year: Int?
        var releaseDateTag: Int?
        var trackNumber: Int?
        var discNumber: Int?

        init(_ song: Song) {
            title = song.title
            artistName = song.artistName
            sourceArtistNames = song.sourceArtistNames
            albumTitle = song.albumTitle
            albumArtistName = song.albumArtistName
            sourceAlbumArtistNames = song.sourceAlbumArtistNames
            genre = song.genre
            year = song.year
            releaseDateTag = song.releaseDateTag
            trackNumber = song.trackNumber
            discNumber = song.discNumber
        }

        func applied(to song: Song) -> Song {
            var song = song
            song.title = title
            song.artistName = artistName
            song.sourceArtistNames = sourceArtistNames
            song.albumTitle = albumTitle
            song.albumArtistName = albumArtistName
            song.sourceAlbumArtistNames = sourceAlbumArtistNames
            song.genre = genre
            song.year = year
            song.releaseDateTag = releaseDateTag
            song.trackNumber = trackNumber
            song.discNumber = discNumber
            return song
        }
    }

    struct Entry: Codable, Sendable, Identifiable, Equatable {
        let songID: String
        var sourceID: String
        var filePath: String
        var title: String
        var artist: String?
        var reason: String?
        var refused: Bool
        var fileTags: FileTags
        var recordedAt: Date
        var lastAttemptAt: Date?
        /// 自动重试又被拒了几次;手动重试或再次编辑后从头算。
        var refusedAutomaticAttempts: Int?

        var id: String { songID }
    }

    private struct Storage: Codable {
        var entries: [Entry]
    }

    struct Context {
        let library: MusicLibrary
        let sourceManager: SourceManager
        let player: AudioPlayerService
    }
    private static let writeQueue = DispatchQueue(label: "primuse.pendingTagWritebacks.write", qos: .utility)

    nonisolated static func defaultFileURL() -> URL {
        FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
            .appendingPathComponent("Primuse", isDirectory: true)
            .appendingPathComponent("pending-tag-writebacks.json")
    }

    func attach(library: MusicLibrary, sourceManager: SourceManager, player: AudioPlayerService) {
        context = Context(library: library, sourceManager: sourceManager, player: player)
    }

    // MARK: Recording

    /// A song kept only in Primuse. Only retryable ones are kept: a field
    /// the source never takes, or a cover, comes back the same.
    func record(_ write: BatchTagEditService.LocalOnlyWrite, at date: Date = Date()) {
        guard write.canRetry else { return }
        if let index = entries.firstIndex(where: { $0.songID == write.songID }) {
            // The file still holds the tags of the first edit that missed it.
            entries[index].sourceID = write.sourceID
            entries[index].filePath = write.filePath
            entries[index].title = write.title
            entries[index].artist = write.artist
            entries[index].reason = write.reason
            entries[index].refused = write.refused
            entries[index].lastAttemptAt = date
            entries[index].refusedAutomaticAttempts = isRunningAutomaticRetry && write.refused
                ? (entries[index].refusedAutomaticAttempts ?? 0) + 1 : nil
        } else {
            entries.append(Entry(
                songID: write.songID,
                sourceID: write.sourceID,
                filePath: write.filePath,
                title: write.title,
                artist: write.artist,
                reason: write.reason,
                refused: write.refused,
                fileTags: FileTags(write.original),
                recordedAt: date,
                lastAttemptAt: date
            ))
        }
        schedulePersist()
    }

    func remove(songIDs: Set<String>) {
        guard !songIDs.isEmpty else { return }
        let before = entries.count
        entries.removeAll { songIDs.contains($0.songID) }
        if entries.count != before { schedulePersist() }
    }

    /// Stops writing these songs to their files. Their edits stay in Primuse.
    func removeAll() {
        guard !entries.isEmpty else { return }
        plog("Pending tag write-back list cleared songs=\(entries.count)")
        entries.removeAll()
        schedulePersist()
    }

    /// The entries as rows of the write-back list, from the library rows as
    /// they are now. Songs not in the library right now are left out.
    func localOnlyWrites(in library: MusicLibrary) -> [BatchTagEditService.LocalOnlyWrite] {
        entries.compactMap { entry in
            guard let current = library.storedSong(id: entry.songID) ?? library.song(id: entry.songID) else {
                return nil
            }
            return Self.localOnlyWrite(entry, current: current)
        }
    }

    /// Drops the entries that have nothing left to write.
    func dropFinished() {
        guard let context, !isRetrying else { return }
        _ = currentWrites(in: context.library)
        Task { await dropWritesTheSourceNeverTakes(context: context) }
    }

    /// 只读音乐源(Apple Music 资料库也在内)上的歌再写也写不进去,不留在清单里。以前的版本把它们
    /// 也当成能补写的记了进来,这里顺手清掉。用户开了「只读模式」的源不算:关掉以后接着写。
    private func dropWritesTheSourceNeverTakes(context: Context) async {
        let paused = await context.sourceManager.readOnlySourceIDs()
        let songs = entries.compactMap { entry -> Song? in
            paused.contains(entry.sourceID)
                ? nil : context.library.storedSong(id: entry.songID) ?? context.library.song(id: entry.songID)
        }
        guard !songs.isEmpty else { return }
        let modes = await context.sourceManager.tagMetadataPersistenceModes(for: songs)
        let neverWritable = Set(modes.compactMap { $0.value == .localOnly ? $0.key : nil })
        guard !neverWritable.isEmpty else { return }
        plog("Pending tag write-back dropped songs on read-only sources count=\(neverWritable.count)")
        remove(songIDs: neverWritable)
    }

    // MARK: Retrying

    /// Writes the listed songs (all when nil) to their files again, as the
    /// listener asked. Returns how many reached their files.
    @discardableResult
    func retry(songIDs: Set<String>? = nil) async -> Int {
        guard let context else { return 0 }
        let paused = await context.sourceManager.readOnlySourceIDs()
        guard !isRetrying, !ArtistMergeService.shared.isRunning else { return 0 }
        var writes = currentWrites(in: context.library)
        if let songIDs { writes = writes.filter { songIDs.contains($0.songID) } }
        // 开着「只读模式」的源不写:说明原因,留在清单里。
        let kept = Set(writes.lazy.filter { paused.contains($0.sourceID) }.map(\.songID))
        if !kept.isEmpty {
            for index in entries.indices where kept.contains(entries[index].songID) {
                entries[index].reason = SourceFileMutationError.readOnly.localizedDescription
            }
            schedulePersist()
            writes.removeAll { kept.contains($0.songID) }
        }
        guard !writes.isEmpty else { return 0 }
        isRetrying = true
        defer { finishRun() }
        let written = await write(writes, context: context).written
        plog("Pending tag write-back retry songs=\(writes.count) written=\(written)")
        return written
    }

    /// Something suggests a source may be reachable again: launch, back in
    /// the foreground, a network change, or a scan of `reachableSourceID`
    /// that went through.
    func scheduleAutomaticRetry(after delay: Duration, reachableSourceID: String? = nil) {
        if let reachableSourceID { reachableSourceIDs.insert(reachableSourceID) }
        guard !entries.isEmpty else { return }
        guard !isRetrying else {
            automaticFollowUp = true
            return
        }
        automaticTask?.cancel()
        automaticTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.runAutomaticRetry()
        }
    }

    /// 到时候的自动再写一次。时间、刚能连上的源和运行环境可以由测试给。
    @discardableResult
    func runAutomaticRetry(
        now: Date = Date(), reachable: Set<String>? = nil, respectingEnvironment: Bool = true
    ) async -> Int {
        automaticTask = nil
        guard let context, !isRetrying, context.library.isReady, !ArtistMergeService.shared.isRunning,
              !respectingEnvironment || Self.automaticWorkIsAllowed() else { return 0 }
        await dropWritesTheSourceNeverTakes(context: context)
        let paused = await context.sourceManager.readOnlySourceIDs()
        guard !isRetrying, !ArtistMergeService.shared.isRunning else { return 0 }
        let reachable = reachable ?? reachableSourceIDs
        reachableSourceIDs.removeAll()
        let byID = Dictionary(entries.map { ($0.songID, $0) }, uniquingKeysWith: { first, _ in first })
        let due = currentWrites(in: context.library).filter { write in
            guard let entry = byID[write.songID] else { return false }
            return PendingTagWritebackSchedule.isDue(
                lastAttemptAt: entry.lastAttemptAt,
                refused: entry.refused,
                refusedAutomaticAttempts: entry.refusedAutomaticAttempts ?? 0,
                sourceIsReadOnly: paused.contains(entry.sourceID),
                sourceJustReachable: reachable.contains(entry.sourceID),
                now: now
            )
        }
        guard !due.isEmpty else { return 0 }
        isRetrying = true
        isRunningAutomaticRetry = true
        defer {
            isRunningAutomaticRetry = false
            finishRun()
        }
        var written = 0
        let bySource = Dictionary(grouping: due, by: \.sourceID)
        for sourceID in bySource.keys.sorted() {
            var writes = bySource[sourceID] ?? []
            // One song first: a source that is still away costs one try
            // instead of one per song. A refusal only speaks for the shared
            // folder the song is in; the next one gets its own try.
            while let first = writes.first {
                guard !respectingEnvironment || Self.automaticWorkIsAllowed() else { break }
                let probe = await write([first], context: context)
                written += probe.written
                if probe.written > 0 {
                    if writes.count > 1 {
                        written += await write(Array(writes.dropFirst()), context: context).written
                    }
                    break
                }
                let folder = Self.folderKey(first)
                let waiting = probe.refused ? writes.filter { Self.folderKey($0) == folder } : writes
                postpone(waiting, after: first, refused: probe.refused, at: now)
                guard probe.refused else { break }
                writes.removeAll { Self.folderKey($0) == folder }
            }
        }
        plog("Pending tag write-back automatic retry due=\(due.count) written=\(written) remaining=\(entries.count)")
        return written
    }

    /// 这一轮没轮到的,和刚试过的那首算同一次尝试。
    private func postpone(
        _ writes: [BatchTagEditService.LocalOnlyWrite], after tried: BatchTagEditService.LocalOnlyWrite,
        refused: Bool, at date: Date
    ) {
        let waiting = Set(writes.map(\.songID))
        for index in entries.indices where waiting.contains(entries[index].songID) {
            entries[index].lastAttemptAt = date
            guard refused, entries[index].songID != tried.songID else { continue }
            entries[index].refused = true
            entries[index].refusedAutomaticAttempts = (entries[index].refusedAutomaticAttempts ?? 0) + 1
        }
        schedulePersist()
    }

    private static func folderKey(_ write: BatchTagEditService.LocalOnlyWrite) -> String {
        TagWritebackFolderKey.key(sourceID: write.sourceID, filePath: write.filePath)
    }

    private func finishRun() {
        isRetrying = false
        if automaticFollowUp {
            automaticFollowUp = false
            scheduleAutomaticRetry(after: .seconds(5))
        }
    }

    /// Writes these songs again. `BatchTagEditService` drops the written ones
    /// from the list and records the rest with this attempt.
    private func write(
        _ writes: [BatchTagEditService.LocalOnlyWrite], context: Context
    ) async -> (written: Int, refused: Bool) {
        let attemptAt = Date()
        let outcome = await BatchTagEditService.retryLocalOnlyWrites(
            writes,
            sourceManager: context.sourceManager,
            library: context.library,
            player: context.player
        ) { _, _ in }
        let reached = Set(outcome.applied.map(\.id))
        let written = reached.subtracting(outcome.localOnlySongIDs).count
        // A song the retry did not reach still counts this attempt.
        let unreached = Set(writes.map(\.songID)).subtracting(reached)
        if !unreached.isEmpty {
            for index in entries.indices where unreached.contains(entries[index].songID) {
                entries[index].lastAttemptAt = attemptAt
            }
            schedulePersist()
        }
        rewrittenCount += written
        return (written, outcome.localOnlyWrites.contains(where: \.refused))
    }

    /// The entries that still have something to write, as retry input.
    /// Entries of songs that left the library, or whose file already holds
    /// what the library holds (an undo, a restore of the file's tags), are
    /// dropped. Songs of a switched-off source wait.
    private func currentWrites(in library: MusicLibrary) -> [BatchTagEditService.LocalOnlyWrite] {
        guard library.isReady else { return [] }
        var finished: Set<String> = []
        var writes: [BatchTagEditService.LocalOnlyWrite] = []
        for entry in entries {
            if library.disabledSourceIDs.contains(entry.sourceID) { continue }
            guard let current = library.storedSong(id: entry.songID) ?? library.song(id: entry.songID) else {
                finished.insert(entry.songID)
                continue
            }
            let base = BatchTagEditService.retryBase(before: entry.fileTags.applied(to: current), current: current)
            guard SongUserMetadataPolicy.editableFieldsChanged(from: base, to: current) else {
                finished.insert(entry.songID)
                continue
            }
            writes.append(Self.localOnlyWrite(entry, current: current))
        }
        remove(songIDs: finished)
        return writes
    }

    private static func localOnlyWrite(_ entry: Entry, current: Song) -> BatchTagEditService.LocalOnlyWrite {
        BatchTagEditService.LocalOnlyWrite(
            songID: entry.songID,
            title: current.title,
            artist: current.artistName,
            sourceID: current.sourceID,
            filePath: current.filePath,
            reason: entry.reason,
            canRetry: true,
            refused: entry.refused,
            original: entry.fileTags.applied(to: current)
        )
    }

    /// Automatic retries stay out of the way like other automatic work: in
    /// the foreground, off cellular and Low Data Mode, not on low power or a
    /// hot device. Playing music does not hold them back; it is a file or two.
    private static func automaticWorkIsAllowed() -> Bool {
        #if os(iOS)
        guard UIApplication.shared.applicationState == .active else { return false }
        #endif
        let network = NetworkMonitor.shared
        guard network.hasDeterminedPath, network.isReachable, network.isOnUnmeteredNetwork else { return false }
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return false }
        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical: return false
        default: return true
        }
    }

    // MARK: Persistence

    private func schedulePersist() {
        guard persistTask == nil else { return }
        persistTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.persistTask = nil
            self?.writeNow()
        }
    }

    private func writeNow() {
        guard let fileURL else { return }
        let storage = Storage(entries: entries)
        Self.writeQueue.async {
            if storage.entries.isEmpty {
                try? FileManager.default.removeItem(at: fileURL)
                return
            }
            guard let data = try? JSONEncoder().encode(storage) else { return }
            try? FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    /// Writes what is pending now, for tests and before the app goes away.
    func flushPendingWrite() {
        persistTask?.cancel()
        persistTask = nil
        writeNow()
        Self.writeQueue.sync {}
    }
}
