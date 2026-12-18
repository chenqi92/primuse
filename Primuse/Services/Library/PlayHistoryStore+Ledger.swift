import Foundation
import PrimuseKit

extension PlayHistoryStore.Entry {
    nonisolated var ledgerPlay: ListeningLedger.Play {
        ListeningLedger.Play(
            songID: songID, title: songTitle, artist: artistName, album: albumTitle, playedAt: playedAt,
            listenedSec: listenedSec, sourceID: sourceID,
            kind: content?.kind
                ?? ListeningHistorySpacePolicy.space(songID: songID, sourceID: sourceID, spokenWordSongIDs: []),
            filePath: content?.filePath, serverLibraryID: content?.serverLibraryID, duration: content?.duration,
            genre: content?.genre, year: content?.year, artworkKey: content?.artworkKey
        )
    }

    nonisolated init(play: ListeningLedger.Play) {
        self.init(
            songID: play.songID, songTitle: play.title, artistName: play.artist, albumTitle: play.album,
            playedAt: play.playedAt, listenedSec: play.listenedSec, sourceID: play.sourceID,
            content: .init(
                kind: play.kind, filePath: play.filePath, genre: play.genre,
                serverLibraryID: play.serverLibraryID, sourceID: play.sourceID,
                duration: play.duration, year: play.year, artworkKey: play.artworkKey))
    }
}

extension PlayHistoryStore {
    func openHistory(at url: URL, importArchives: Bool, temporaryLedger: Bool) {
        let file =
            importArchives
            ? url.deletingLastPathComponent().appendingPathComponent(ListeningLedger.filename)
            : url.appendingPathExtension("sqlite")
        let snapshot = entries
        let cutoff = clearedAt
        let opening = Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let ledger = try ListeningLedger(path: temporaryLedger && !importArchives ? "" : file.path)
            if let cutoff { try ledger.clear(before: cutoff) }
            if importArchives {
                for input in [url, url.appendingPathExtension("recovery")]
                where FileManager.default.fileExists(atPath: input.path) {
                    do {
                        try PlayHistoryArchiver.importArchive(at: input, into: ledger, live: true)
                    } catch {
                        plog("PlayHistoryStore: incomplete recent history migration: \(error.localizedDescription)")
                    }
                }
            } else if try ledger.checkpoint("live") != "done" {
                for start in stride(from: 0, to: snapshot.count, by: 512) {
                    try ledger.insert(snapshot[start...].prefix(512).map(\.ledgerPlay))
                }
                try ledger.mark("live", "done")
            }
            return ledger
        }
        openingLedger = opening
        let migration = Task.detached(priority: .utility) {
            let ledger = try await opening.value
            if importArchives { try PlayHistoryArchiver.importArchives(into: ledger) }
            return ledger
        }
        historyMigration = migration
        Task { [weak self] in
            do {
                let ledger = try await migration.value
                guard let self else { return }
                self.readyLedger = ledger
                if importArchives {
                    // A play or clear racing this read must appear in the restored window.
                    while true {
                        let version = self.entriesMutation
                        let recent = try await self.historyPage(before: nil, since: nil, limit: Self.maxRetainedEntries)
                        guard version == self.entriesMutation else { continue }
                        if recent != self.entries {
                            self.replaceEntries(recent)
                            self.notifyChanged(origin: "remote")
                        }
                        break
                    }
                    self.scheduleMissingSongResolution()
                    self.refreshLedgerClassification(self.classification)
                }
                self.historyDidCommit()
            } catch {
                self?.ledgerFailure(error)
            }
        }
    }

    func ledgerFailure(_ error: Error) {
        plog("PlayHistoryStore: \(error.localizedDescription)")
        needsHistoryFallback = true
        if !entries.isEmpty { scheduleSave() }
    }

    func historyDidCommit(reset: Bool = true) {
        if reset { ledgerResetRevision &+= 1 }
        ledgerRevision &+= 1
        NotificationCenter.default.post(
            name: .primuseListeningStatsDidChange, object: self,
            userInfo: ["origin": "remote"])
    }

    /// Preserve user action order even when a clear arrives during archive migration.
    func writeHistory(reset: Bool = true, _ write: @escaping @Sendable (ListeningLedger) throws -> Void) {
        guard let openingLedger else { return }
        let previous = historyWrites
        let work = Task.detached(priority: .utility) {
            if case .failure(let error) = await previous?.result {
                await self.rememberWriteFailure(error)
            }
            let ledger = try await openingLedger.value
            try write(ledger)
        }
        historyWrites = work
        Task { [weak self] in
            do {
                try await work.value
                // A burst of plays only needs one refresh after its last ordered write.
                guard reset || self?.historyWrites == work else { return }
                self?.historyDidCommit(reset: reset)
            } catch {
                self?.ledgerFailure(error)
            }
        }
    }

    private func rememberWriteFailure(_ error: Error) {
        historyWriteFailure = error
    }

    func historyDatabase() async throws -> ListeningLedger {
        guard let historyMigration else { throw ListeningLedger.Failure.inconsistentHistory }
        let ledger = try await historyMigration.value
        try await historyWrites?.value
        readyLedger = ledger
        return ledger
    }

    func waitForHistoryWrites() async throws {
        _ = try await historyDatabase()
        if let historyWriteFailure { throw historyWriteFailure }
    }

    func historyPage(before: Entry?, since: Date?, limit: Int) async throws -> [Entry] {
        let ledger = try await historyDatabase()
        return try await Task.detached {
            try ledger.page(before: before.map { ($0.playedAt, $0.id) }, since: since, limit: limit).map(
                Entry.init(play:))
        }.value
    }

    func pendingHistorySync(limit: Int) async throws -> [Entry] {
        let ledger = try await historyDatabase()
        return try await Task.detached(priority: .utility) {
            try ledger.page(limit: limit, pendingOnly: true).map(Entry.init(play:))
        }.value
    }

    func acknowledgeHistorySync(_ entries: [Entry]) async throws {
        let ledger = try await historyDatabase()
        try await Task.detached(priority: .utility) {
            try ledger.acknowledge(entries.map { ($0.songID, $0.playedAt) })
        }.value
    }

    func resetHistorySync() async throws {
        let ledger = try await historyDatabase()
        try await Task.detached(priority: .utility) { try ledger.resetPending() }.value
    }

    nonisolated static func stats(_ total: ListeningLedger.Total) -> SongPlaybackStats {
        SongPlaybackStats(playCount: total.count, lastPlayedAt: total.last)
    }

    func lifetimeStats(for songIDs: [String], since: Date? = nil) async throws -> [String: SongPlaybackStats] {
        let ledger = try await historyDatabase()
        return try await Task.detached {
            try ledger.totals(for: songIDs, since: since).mapValues(Self.stats)
        }.value
    }

    func lifetimeStatsReader() -> (@Sendable ([String]) throws -> [String: SongPlaybackStats])? {
        guard let readyLedger else { return nil }
        return { try readyLedger.totals(for: $0).mapValues(Self.stats) }
    }

    /// 等已经排队的播放记录写进账本,再用 `lifetimeStatsReader()` 读次数。账本还没打开时不等
    /// (那时读的是内存里的记录);写失败也算写完,失败由写入那边处理。
    func waitForQueuedHistoryWrites() async {
        guard readyLedger != nil, let historyWrites else { return }
        _ = await historyWrites.result
    }

    func forEachLifetimeStatsPage(
        _ body: @escaping @Sendable ([String: SongPlaybackStats]) throws -> Void
    ) async throws {
        let ledger = try await historyDatabase()
        let task = Task.detached(priority: .utility) {
            try ledger.forEachTotalsPage { try body($0.mapValues(Self.stats)) }
        }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func refreshLedgerClassification(_ context: Classification) {
        archiveClassificationTask?.cancel()
        guard let ledger = readyLedger else { return }
        let basis = library.flatMap { Self.songResolutionBasis(for: $0) }
        let reconcile = basis != nil && basis != linkedBasis
        archiveClassificationTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(1))
                var cursor: Int64 = 0
                var changed = false
                var didResolve = reconcile
                while !Task.isCancelled {
                    let start = cursor
                    let (page, updated) = try await Task.detached(priority: .utility) {
                        let copies = try ledger.copies(after: start)
                        let entries = copies.map { Entry(play: $0.play) }
                        let resolved = context.resolvingSongsInSlices(for: entries)
                        let candidates = entries.map { entry in
                            var entry = entry
                            if let content = entry.content, content.kind == .music, content.filePath == nil,
                                content.duration == nil, content.genre == nil
                            {
                                entry.content = nil
                            }
                            return entry
                        }
                        let recovered = resolved.recoveringLegacyEntries(candidates)
                        let enriched = candidates.map { recovered.enriching($0) }
                        let updated = try ledger.refreshMetadata(enriched.map(\.ledgerPlay))
                        return ((copies.last?.id, enriched), updated)
                    }.value
                    changed = changed || updated
                    guard let last = page.0 else { break }
                    cursor = last
                    try Task.checkCancellation()
                    guard let self else { return }
                    if reconcile, let library = self.library {
                        guard let matches = await Self.resolveMissingSongIDs(for: page.1, in: library) else {
                            didResolve = false
                            continue
                        }
                        try Task.checkCancellation()
                        let linked = try await Task.detached(priority: .utility) {
                            let links = Dictionary(
                                uniqueKeysWithValues: page.1.map { ($0.songID, matches[$0.songID] ?? []) })
                            return try ledger.link(links)
                        }.value
                        changed = changed || linked
                    }
                }
                try Task.checkCancellation()
                if didResolve { self?.linkedBasis = basis }
                if changed { self?.historyDidCommit() }
            } catch is CancellationError {
            } catch {
                plog("PlayHistoryStore: \(error.localizedDescription)")
            }
        }
    }
}
