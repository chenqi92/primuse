import Foundation
import PrimuseKit

enum ServerListeningStatsStaleReason: String, Hashable, Sendable {
    case expired
    case clockChanged
    case recoveredBackup
    case refreshFailed
}

actor ServerListeningStatsSnapshotStore {
    struct LoadResult: Sendable {
        let snapshot: ServerListeningStatsSnapshot
        let recoveredFromBackup: Bool
    }

    private struct Envelope: Codable {
        let version: Int
        var snapshots: [ServerListeningStatsSnapshot]
    }

    static let currentVersion = 2
    static let fileName = "server-listening-stats.json"
    static let backupFileName = "server-listening-stats.backup.json"

    private let directoryURL: URL
    private let fileManager: FileManager

    init(
        directoryURL: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            #if os(tvOS)
            let base = fileManager.primuseDirectoryURL(for: .cachesDirectory)
            #else
            let base = fileManager.primuseDirectoryURL(for: .applicationSupportDirectory)
            #endif
            self.directoryURL = base
                .appendingPathComponent("Primuse", isDirectory: true)
                .appendingPathComponent("ListeningStats", isDirectory: true)
        }
    }

    func load(for source: MusicSource) -> LoadResult? {
        guard let read = readLatestEnvelope() else { return nil }
        guard let snapshot = read.envelope.snapshots.last(where: {
            $0.isValid(for: source)
        }) else { return nil }
        return LoadResult(
            snapshot: snapshot,
            recoveredFromBackup: read.recoveredFromBackup
        )
    }

    func save(_ snapshot: ServerListeningStatsSnapshot) throws {
        try Task.checkCancellation()
        guard snapshot.payload.isStructurallyValid else {
            throw ServerListeningStatsServiceError.invalidPayload
        }

        let primaryEnvelope = decodeEnvelope(at: primaryURL)
        let backupEnvelope = decodeEnvelope(at: backupURL)
        var envelope = primaryEnvelope
            ?? backupEnvelope
            ?? Envelope(version: Self.currentVersion, snapshots: [])

        // One source keeps only its latest account/configuration snapshot. This
        // prevents a credential edit from resurrecting data from the old account.
        envelope.snapshots.removeAll { $0.sourceID == snapshot.sourceID }
        envelope.snapshots.append(snapshot)
        if envelope.snapshots.count > 100 {
            envelope.snapshots.removeFirst(envelope.snapshots.count - 100)
        }

        try fileManager.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(envelope)
        try AtomicBackupFileWriter.write(
            data,
            to: primaryURL,
            backupURL: backupURL,
            preserveExistingAsBackup: primaryEnvelope != nil
        )
    }

    private var primaryURL: URL {
        directoryURL.appendingPathComponent(Self.fileName)
    }

    private var backupURL: URL {
        directoryURL.appendingPathComponent(Self.backupFileName)
    }

    private func cacheFiles() throws -> [(url: URL, bytes: Int64)] {
        try [backupURL, primaryURL].compactMap { url in
            guard fileManager.fileExists(atPath: url.path) else { return nil }
            let info = try fileManager.attributesOfItem(atPath: url.path)
            guard info[.type] as? FileAttributeType == .typeRegular,
                  let size = info[.size] as? NSNumber else { throw CocoaError(.fileReadUnknown) }
            return (url, size.int64Value)
        }
    }

    func cacheBytes() throws -> Int64 {
        try cacheFiles().reduce(0) { $0 + $1.bytes }
    }

    func clearCache() throws {
        // Remove the recovery copy first so it cannot restore a cleared snapshot.
        for file in try cacheFiles() { try fileManager.removeItem(at: file.url) }
    }

    private func readLatestEnvelope() -> (
        envelope: Envelope,
        recoveredFromBackup: Bool
    )? {
        if let primary = decodeEnvelope(at: primaryURL) {
            return (primary, false)
        }
        if let backup = decodeEnvelope(at: backupURL) {
            return (backup, true)
        }
        return nil
    }

    private func decodeEnvelope(at url: URL) -> Envelope? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let envelope = try? decoder.decode(Envelope.self, from: data),
              envelope.version == Self.currentVersion else { return nil }
        return envelope
    }
}

enum ServerListeningStatsServiceError: LocalizedError, Equatable {
    case unsupportedSource
    case invalidPayload

    var errorDescription: String? {
        switch self {
        case .unsupportedSource:
            return String(localized: "stats_server_error_unsupported")
        case .invalidPayload:
            return String(localized: "stats_server_error_invalid_payload")
        }
    }
}

@MainActor
@Observable
final class ServerListeningStatsService {

    private(set) var sourceID: String?
    private(set) var snapshot: ServerListeningStatsSnapshot?
    @ObservationIgnored private var perSourceMusicPayloadCache: [String: MusicPayloadWork] = [:]
    @ObservationIgnored private var sourceStatesByID: [String: SourceSnapshotState] = [:]
    @ObservationIgnored private var inFlightSourceTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastBackgroundAttemptBySourceID: [String: Date] = [:]
    @ObservationIgnored private var cacheGeneration = 0
    @ObservationIgnored private var clearingCache = false
    private(set) var snapshotsRevision = 0
    private(set) var isRefreshing = false
    private(set) var staleReasons: Set<ServerListeningStatsStaleReason> = []
    private(set) var errorMessage: String?

    private let snapshotStore: ServerListeningStatsSnapshotStore
    private let fetchPayload: PayloadFetcher
    private let now: @Sendable () -> Date
    private var generation = 0

    init(
        snapshotStore: ServerListeningStatsSnapshotStore,
        now: @escaping @Sendable () -> Date = Date.init,
        fetchPayload: @escaping PayloadFetcher
    ) {
        self.snapshotStore = snapshotStore
        self.now = now
        self.fetchPayload = fetchPayload
    }
}

extension ServerListeningStatsService {
    typealias PayloadFetcher = @MainActor @Sendable (
        MusicSource
    ) async throws -> ServerListeningStatsPayload?

    struct SourceSnapshotState: Equatable, Sendable {
        var snapshot: ServerListeningStatsSnapshot?
        var isRefreshing = false
        var staleReasons: Set<ServerListeningStatsStaleReason> = []
        var errorMessage: String?

        var isStale: Bool { !staleReasons.isEmpty }
    }

    private struct MusicPayloadWork {
        let snapshotID: String
        let account: String
        let fetchedAt: Date
        let history: ObjectIdentifier
        let classificationRevision: Int
        let catalog: ObjectIdentifier?
        let task: Task<ServerListeningStatsPayload, Never>
    }

    static let freshnessInterval: TimeInterval = 24 * 60 * 60
    static let futureClockTolerance: TimeInterval = 5 * 60
    static let backgroundRetryCooldown: TimeInterval = 5 * 60

    convenience init(sourceManager: SourceManager) {
        self.init(
            snapshotStore: ServerListeningStatsSnapshotStore(),
            fetchPayload: { source in
                try await sourceManager.fetchServerListeningStats(for: source)
            }
        )
    }

    var isStale: Bool { !staleReasons.isEmpty }

    func cacheBytes() async throws -> Int64 {
        try await snapshotStore.cacheBytes()
    }

    func clearCache() async throws {
        guard !clearingCache else { return }
        clearingCache = true
        let changed = snapshot != nil || !sourceStatesByID.isEmpty
        defer {
            clearingCache = false
            if changed { snapshotsRevision &+= 1 }
        }
        cacheGeneration &+= 1
        reset()
        for task in inFlightSourceTasks.values { task.cancel() }
        inFlightSourceTasks.removeAll()
        lastBackgroundAttemptBySourceID.removeAll()
        sourceStatesByID.removeAll()
        perSourceMusicPayloadCache.removeAll()
        await ListeningStatistics.dropCachedProjections()
        try await snapshotStore.clearCache()
    }

    func state(for source: MusicSource) -> SourceSnapshotState {
        _ = snapshotsRevision
        guard var entry = sourceStatesByID[source.id] else { return SourceSnapshotState() }
        if let cached = entry.snapshot, !cached.isValid(for: source) {
            entry.snapshot = nil
            entry.staleReasons = []
        }
        return entry
    }

    func musicPayload(for source: MusicSource) async -> ServerListeningStatsPayload? {
        guard let task = musicPayloadTask(for: source, history: .shared) else { return nil }
        let payload = await task.value
        // 刷新、换账号或清缓存后，旧扫描不能再把结果放回去。
        guard perSourceMusicPayloadCache[source.id]?.task == task else { return nil }
        return payload
    }

    func musicPayloadTask(for source: MusicSource, history: PlayHistoryStore) -> Task<ServerListeningStatsPayload, Never>? {
        guard let snapshot = state(for: source).snapshot else { return nil }
        // 服务器快照只按曲库和分类规则筛选。本机新增收听记录不改变歌曲类型。
        let revision = history.classificationRevision
        let catalog = history.catalogSongLookup.map { ObjectIdentifier($0.catalog) }
        if let cached = perSourceMusicPayloadCache[source.id],
           cached.snapshotID == snapshot.id,
           cached.account == snapshot.payload.accountFingerprint,
           cached.fetchedAt == snapshot.fetchedAt,
           cached.history == ObjectIdentifier(history),
           cached.classificationRevision == revision,
           cached.catalog == catalog {
            return cached.task
        }
        // 在第一次挂起前登记任务，首页和统计页同时读取时只遍历一次来源。
        let payload = snapshot.payload
        let sourceID = snapshot.sourceID
        let classification = history.classification
        let task = Task.detached(priority: .userInitiated) {
            Self.musicPayload(payload, sourceID: sourceID, classification: classification)
        }
        perSourceMusicPayloadCache[source.id] = MusicPayloadWork(
            snapshotID: snapshot.id, account: payload.accountFingerprint, fetchedAt: snapshot.fetchedAt,
            history: ObjectIdentifier(history), classificationRevision: revision, catalog: catalog, task: task
        )
        return task
    }

    /// Loads the persisted snapshot from disk if not yet in memory, without starting a network request.
    @discardableResult
    func loadCachedIfNeeded(for source: MusicSource) async -> SourceSnapshotState {
        guard !clearingCache else { return SourceSnapshotState() }
        let epoch = cacheGeneration
        guard source.isEnabled,
              !source.isDeleted,
              source.type.serverListeningStatsCapability != .unavailable else {
            sourceStatesByID.removeValue(forKey: source.id)
            perSourceMusicPayloadCache.removeValue(forKey: source.id)
            snapshotsRevision &+= 1
            return SourceSnapshotState()
        }

        var entry = sourceStatesByID[source.id] ?? SourceSnapshotState()
        if let existing = entry.snapshot, !existing.isValid(for: source) {
            entry.snapshot = nil
            entry.staleReasons = []
            entry.errorMessage = nil
            sourceStatesByID[source.id] = entry
            perSourceMusicPayloadCache.removeValue(forKey: source.id)
            snapshotsRevision &+= 1
        }

        if entry.snapshot == nil {
            if let cached = await snapshotStore.load(for: source) {
                guard !Task.isCancelled, epoch == cacheGeneration else { return state(for: source) }
                var updated = sourceStatesByID[source.id] ?? SourceSnapshotState()
                if updated.snapshot == nil || updated.snapshot?.isValid(for: source) == false {
                    updated.snapshot = cached.snapshot
                    updated.staleReasons = staleReasons(
                        for: cached.snapshot,
                        recoveredFromBackup: cached.recoveredFromBackup
                    )
                    sourceStatesByID[source.id] = updated
                    snapshotsRevision &+= 1
                }
                entry = updated
            }
        } else if let existing = entry.snapshot {
            let updatedStale = staleReasons(
                for: existing,
                recoveredFromBackup: entry.staleReasons.contains(.recoveredBackup)
            ).union(entry.staleReasons.intersection([.refreshFailed]))
            if updatedStale != entry.staleReasons {
                entry.staleReasons = updatedStale
                sourceStatesByID[source.id] = entry
                snapshotsRevision &+= 1
            }
        }
        return entry
    }

    func shouldRefreshInBackground(for source: MusicSource) -> Bool {
        guard !clearingCache, source.isEnabled,
              !source.isDeleted,
              source.type.serverListeningStatsCapability != .unavailable else {
            return false
        }
        let entry = state(for: source)
        if entry.isRefreshing { return false }
        let currentTime = now()
        let recentlyAttempted = lastBackgroundAttemptBySourceID[source.id].map {
            currentTime.timeIntervalSince($0) < Self.backgroundRetryCooldown
        } ?? false
        guard !recentlyAttempted else { return false }
        return entry.snapshot == nil || !entry.staleReasons.isEmpty
    }

    /// Loads the cached server snapshot immediately if available, then refreshes in the
    /// background when missing, stale, or explicitly requested. Isolated per source ID so
    /// Home rankings and the Settings statistics page never overwrite each other's active source.
    func ensureLoaded(for source: MusicSource, forceRefresh: Bool = false) async {
        _ = await loadCachedIfNeeded(for: source)
        guard !Task.isCancelled else { return }
        guard forceRefresh || shouldRefreshInBackground(for: source) else { return }
        await refreshSourceSnapshot(source)
    }

    func refreshSourceSnapshot(_ source: MusicSource) async {
        guard !clearingCache, source.isEnabled,
              !source.isDeleted,
              source.type.serverListeningStatsCapability != .unavailable else {
            return
        }
        if let running = inFlightSourceTasks[source.id] {
            await running.value
            return
        }

        lastBackgroundAttemptBySourceID[source.id] = now()
        var initial = sourceStatesByID[source.id] ?? SourceSnapshotState()
        if let existing = initial.snapshot, !existing.isValid(for: source) {
            initial.snapshot = nil
            initial.staleReasons = []
        }
        initial.isRefreshing = true
        initial.errorMessage = nil
        sourceStatesByID[source.id] = initial
        snapshotsRevision &+= 1

        let expectedFingerprint = ServerListeningStatsFingerprint.configuration(for: source)
        let epoch = cacheGeneration
        let task = Task { @MainActor [weak self] in
            guard let self, epoch == self.cacheGeneration else { return }
            defer {
                if epoch == self.cacheGeneration {
                    self.inFlightSourceTasks.removeValue(forKey: source.id)
                    if var state = self.sourceStatesByID[source.id] {
                        state.isRefreshing = false
                        self.sourceStatesByID[source.id] = state
                        self.snapshotsRevision &+= 1
                    }
                }
            }
            do {
                guard let payload = try await self.fetchPayload(source) else {
                    throw ServerListeningStatsServiceError.unsupportedSource
                }
                try Task.checkCancellation()
                guard payload.isStructurallyValid,
                      ServerListeningStatsFingerprint.configuration(for: source) == expectedFingerprint else {
                    throw ServerListeningStatsServiceError.invalidPayload
                }
                let refreshed = ServerListeningStatsSnapshot(
                    sourceID: source.id,
                    sourceType: source.type,
                    configurationFingerprint: expectedFingerprint,
                    fetchedAt: self.now(),
                    payload: payload
                )
                guard refreshed.isValid(for: source) else {
                    throw ServerListeningStatsServiceError.invalidPayload
                }
                try Task.checkCancellation()
                try await self.snapshotStore.save(refreshed)
                try Task.checkCancellation()

                let reasons = self.staleReasons(for: refreshed, recoveredFromBackup: false)
                self.perSourceMusicPayloadCache.removeValue(forKey: source.id)
                self.sourceStatesByID[source.id] = SourceSnapshotState(
                    snapshot: refreshed,
                    isRefreshing: false,
                    staleReasons: reasons,
                    errorMessage: nil
                )
                if self.sourceID == source.id {
                    self.snapshot = refreshed
                    self.staleReasons = reasons
                    self.errorMessage = nil
                }
                self.snapshotsRevision &+= 1
            } catch is CancellationError {
                guard epoch == self.cacheGeneration else { return }
                self.lastBackgroundAttemptBySourceID.removeValue(forKey: source.id)
                return
            } catch {
                guard epoch == self.cacheGeneration else { return }
                var failed = self.sourceStatesByID[source.id] ?? SourceSnapshotState()
                if failed.snapshot != nil {
                    failed.staleReasons.insert(.refreshFailed)
                }
                failed.errorMessage = error.localizedDescription
                failed.isRefreshing = false
                self.sourceStatesByID[source.id] = failed
                self.snapshotsRevision &+= 1
            }
        }
        inFlightSourceTasks[source.id] = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    nonisolated static func musicPayload(_ payload: ServerListeningStatsPayload, sourceID: String,
                                         classification: PlayHistoryStore.Classification) -> ServerListeningStatsPayload {
        var wantedRemoteIDs = Set(payload.tracks.lazy.map(\.remoteTrackID))
        for event in payload.events { wantedRemoteIDs.insert(event.remoteTrackID) }
        for item in payload.cumulativeTracks ?? [] { wantedRemoteIDs.insert(item.remoteTrackID) }
        var isMusicByRemoteID: [String: Bool] = [:]
        if !wantedRemoteIDs.isEmpty {
            try? classification.library?.forEachSong(inSourceID: sourceID) { song in
                let remoteID = ((song.filePath as NSString).lastPathComponent as NSString).deletingPathExtension
                guard wantedRemoteIDs.contains(remoteID) else { return }
                isMusicByRemoteID[remoteID] = classification.inputs.listeningKind(of: song) == .music
            }
        }
        func isMusic(_ remoteID: String, _ content: ServerListeningContent?) -> Bool {
            if let classified = isMusicByRemoteID[remoteID] {
                return classified
            }
            return classification.inputs.listeningKind(songID: content?.songID ?? remoteID, sourceID: sourceID,
                                                        filePath: content?.filePath ?? "", genre: content?.genre,
                                                        serverLibraryID: content?.serverLibraryID) == .music
        }
        let tracks = payload.tracks.filter { isMusic($0.remoteTrackID, $0.content) }
        let events = payload.events.filter { isMusic($0.remoteTrackID, $0.content) }
        // 旧缓存只有全媒体总数，不能从有限时间内的记录推算音乐累计数。
        let cumulative = payload.cumulativeTracks?.filter { isMusic($0.remoteTrackID, $0.content) }
        return ServerListeningStatsPayload(accountFingerprint: payload.accountFingerprint,
            temporalDetail: payload.temporalDetail, durationAvailability: payload.durationAvailability,
            tracks: tracks, events: events, allTimePlayCount: cumulative.map { $0.reduce(0) { $0 + $1.playCount } },
            cumulativeTracks: cumulative)
    }

    func activate(source: MusicSource) async {
        guard !clearingCache else { return }
        guard source.isEnabled,
              !source.isDeleted,
              source.type.serverListeningStatsCapability != .unavailable else {
            reset()
            return
        }

        let token = begin(source: source, keepSnapshot: false)
        if let cached = await snapshotStore.load(for: source), isCurrent(token, source) {
            snapshot = cached.snapshot
            let reasons = staleReasons(
                for: cached.snapshot,
                recoveredFromBackup: cached.recoveredFromBackup
            )
            staleReasons = reasons
            sourceStatesByID[source.id] = SourceSnapshotState(
                snapshot: cached.snapshot,
                isRefreshing: true,
                staleReasons: reasons,
                errorMessage: nil
            )
            snapshotsRevision &+= 1
        }
        guard isCurrent(token, source), !Task.isCancelled else {
            finishIfCurrent(token)
            return
        }
        await performRefresh(source: source, token: token)
    }

    func refresh(source: MusicSource) async {
        guard !clearingCache else { return }
        guard source.isEnabled,
              !source.isDeleted,
              source.type.serverListeningStatsCapability != .unavailable else {
            reset()
            return
        }
        let keepSnapshot = sourceID == source.id
            && snapshot?.isValid(for: source) == true
        let token = begin(source: source, keepSnapshot: keepSnapshot)
        await performRefresh(source: source, token: token)
    }

    func cancel() {
        generation &+= 1
        isRefreshing = false
    }

    func reset() {
        generation &+= 1
        sourceID = nil
        snapshot = nil
        isRefreshing = false
        staleReasons = []
        errorMessage = nil
    }

    private func begin(source: MusicSource, keepSnapshot: Bool) -> Int {
        generation &+= 1
        let token = generation
        sourceID = source.id
        if !keepSnapshot {
            snapshot = nil
            staleReasons = []
        }
        errorMessage = nil
        isRefreshing = true
        return token
    }

    private func performRefresh(source: MusicSource, token: Int) async {
        defer { finishIfCurrent(token) }
        do {
            guard let payload = try await fetchPayload(source) else {
                throw ServerListeningStatsServiceError.unsupportedSource
            }
            try Task.checkCancellation()
            guard isCurrent(token, source), payload.isStructurallyValid else {
                if isCurrent(token, source) {
                    throw ServerListeningStatsServiceError.invalidPayload
                }
                return
            }

            let refreshed = ServerListeningStatsSnapshot(
                sourceID: source.id,
                sourceType: source.type,
                configurationFingerprint: ServerListeningStatsFingerprint.configuration(for: source),
                fetchedAt: now(),
                payload: payload
            )
            guard refreshed.isValid(for: source) else {
                throw ServerListeningStatsServiceError.invalidPayload
            }
            try Task.checkCancellation()
            guard isCurrent(token, source) else { return }
            try await snapshotStore.save(refreshed)
            try Task.checkCancellation()
            guard isCurrent(token, source) else { return }

            snapshot = refreshed
            let reasons = staleReasons(for: refreshed, recoveredFromBackup: false)
            staleReasons = reasons
            errorMessage = nil
            perSourceMusicPayloadCache.removeValue(forKey: source.id)
            sourceStatesByID[source.id] = SourceSnapshotState(
                snapshot: refreshed,
                isRefreshing: false,
                staleReasons: reasons,
                errorMessage: nil
            )
            lastBackgroundAttemptBySourceID[source.id] = refreshed.fetchedAt
            snapshotsRevision &+= 1
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent(token, source) else { return }
            if snapshot != nil {
                staleReasons.insert(.refreshFailed)
            }
            errorMessage = error.localizedDescription
            sourceStatesByID[source.id] = SourceSnapshotState(
                snapshot: snapshot,
                isRefreshing: false,
                staleReasons: staleReasons,
                errorMessage: errorMessage
            )
            snapshotsRevision &+= 1
        }
    }

    private func isCurrent(_ token: Int, _ source: MusicSource) -> Bool {
        generation == token && sourceID == source.id
    }

    private func finishIfCurrent(_ token: Int) {
        guard generation == token else { return }
        isRefreshing = false
    }

    private func staleReasons(
        for snapshot: ServerListeningStatsSnapshot,
        recoveredFromBackup: Bool
    ) -> Set<ServerListeningStatsStaleReason> {
        var reasons: Set<ServerListeningStatsStaleReason> = []
        let age = now().timeIntervalSince(snapshot.fetchedAt)
        if age > Self.freshnessInterval {
            reasons.insert(.expired)
        } else if age < -Self.futureClockTolerance {
            reasons.insert(.clockChanged)
        }
        if recoveredFromBackup {
            reasons.insert(.recoveredBackup)
        }
        return reasons
    }
}
