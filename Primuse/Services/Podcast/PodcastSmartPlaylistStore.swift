import Foundation
import Observation
import PrimuseKit

extension CloudKVSKey {
    static let podcastSmartPlaylists = "primuse_podcast_smart_playlists_v1"
}

extension Notification.Name {
    static let primusePodcastSmartPlaylistsDidChange = Notification.Name("primusePodcastSmartPlaylistsDidChange")
}

struct PodcastSmartPlaylistResolvedEntry: Identifiable, Equatable, Sendable {
    let episode: PodcastEpisode
    let show: PodcastShow?
    let isFinished: Bool

    var id: String { episode.id }
}

struct PodcastSmartPlaylistLibrarySnapshot: Sendable {
    let shows: [PodcastShow]
    let episodesByShow: [String: [PodcastEpisode]]
    let finishedIDs: Set<String>
    let positions: [String: TimeInterval]
    let downloadedIDs: Set<String>
}

/// Persists smart playlists and publishes cached summaries for the library and CarPlay.
@MainActor
@Observable
final class PodcastSmartPlaylistStore {
    private(set) var document: PodcastSmartPlaylistDocument
    private(set) var summaries: [String: PodcastSmartPlaylistSummary] = [:]
    private(set) var resolvedEntriesByPlaylistID: [String: [PodcastSmartPlaylistResolvedEntry]] = [:]

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let cloud: CloudKVSSync?
    @ObservationIgnored private let cloudByteBudget: Int
    @ObservationIgnored private let observesLiveStores: Bool
    @ObservationIgnored private let clock: @Sendable () -> Date
    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored private let readLibrary: @MainActor () -> PodcastSmartPlaylistLibrarySnapshot?
    @ObservationIgnored private var summaryCache = PodcastSmartPlaylistSummaryCache()
    @ObservationIgnored private var summaryRevision = 0
    @ObservationIgnored private var summaryRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var pendingFullRefresh: Bool?
    @ObservationIgnored private(set) var summaryPublishCount = 0
    @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init(
        defaults: UserDefaults = .standard,
        cloud: CloudKVSSync? = nil,
        syncsWithCloud: Bool? = nil,
        observesLiveStores: Bool? = nil,
        cloudByteBudget: Int = PodcastSmartPlaylistDocument.cloudByteBudget,
        clock: @escaping @Sendable () -> Date = Date.init,
        notificationCenter: NotificationCenter = .default,
        readLibrary: (@MainActor () -> PodcastSmartPlaylistLibrarySnapshot?)? = nil
    ) {
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        self.readLibrary = readLibrary ?? Self.liveLibrarySnapshot
        let shouldSync = syncsWithCloud ?? (cloud != nil || defaults === UserDefaults.standard)
        let resolvedCloud = shouldSync ? (cloud ?? CloudKVSSync.shared) : nil
        self.cloud = resolvedCloud
        self.cloudByteBudget = cloudByteBudget
        self.observesLiveStores = observesLiveStores ?? (defaults === UserDefaults.standard)
        self.clock = clock

        let localDoc = PodcastSmartPlaylistDocument.decode(
            defaults.string(forKey: Self.localStorageKey)
        )
        let cloudDoc = PodcastSmartPlaylistDocument.decode(
            defaults.string(forKey: CloudKVSKey.podcastSmartPlaylists)
        )
        let initial: PodcastSmartPlaylistDocument
        switch (localDoc, cloudDoc) {
        case let (local?, remote?):
            initial = local.merged(with: remote)
        case let (local?, nil):
            initial = local
        case let (nil, remote?):
            initial = remote
        case (nil, nil):
            initial = PodcastSmartPlaylistDocument()
        }
        self.document = initial.retained(now: clock())

        if let resolvedCloud {
            resolvedCloud.registerMerging(key: CloudKVSKey.podcastSmartPlaylists) { [weak self] in
                self?.mergeFromCloud()
            }
        }
        if self.observesLiveStores {
            attachLiveStoreObservers()
            scheduleSummaryRefresh(forceFullRecompute: true)
        }
    }

    deinit {
        for observer in observers {
            notificationCenter.removeObserver(observer)
        }
    }
}

extension PodcastSmartPlaylistStore {
    static let shared = PodcastSmartPlaylistStore()
    static let localStorageKey = "primuse_podcast_smart_playlists_local_v1"

    var playlists: [PodcastSmartPlaylist] {
        document.activePlaylists
    }

    func playlist(id: String) -> PodcastSmartPlaylist? {
        playlists.first { $0.id == id }
    }

    func summary(for playlistID: String) -> PodcastSmartPlaylistSummary {
        summaries[playlistID] ?? .empty
    }

    func resolvedEntries(for playlistID: String) -> [PodcastSmartPlaylistResolvedEntry] {
        resolvedEntriesByPlaylistID[playlistID] ?? []
    }

    var membershipEvaluationCount: Int { summaryCache.membershipEvaluationCount }

    func resolvedEpisodes(for playlistID: String) -> [PodcastEpisode] {
        if let cached = resolvedEntriesByPlaylistID[playlistID] {
            return cached.map(\.episode)
        }
        if observesLiveStores, let playlist = playlist(id: playlistID) {
            return episodes(for: playlist)
        }
        return []
    }

    func save(_ playlist: PodcastSmartPlaylist, now: Date? = nil) {
        let currentNow = now ?? clock()
        var next = playlist
        next.name = playlist.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.name.isEmpty else { return }

        let previousStamp = document.latestStamp(for: next.id)
        next.updatedAt = PodcastSmartPlaylistDocument.nextStamp(after: previousStamp, now: currentNow)
        document.tombstones.removeValue(forKey: next.id)

        if let index = document.items.firstIndex(where: { $0.id == next.id }) {
            document.items[index] = next
        } else {
            next.sortOrderIndex = (playlists.map(\.sortOrderIndex).max() ?? -1) + 1
            document.items.append(next)
        }
        document = document.retained(now: currentNow)
        persistPlaylistEdit(now: currentNow)
    }

    func delete(id: String, now: Date? = nil) {
        let currentNow = now ?? clock()
        guard let index = document.items.firstIndex(where: { $0.id == id }) else { return }
        let previousStamp = document.latestStamp(for: id)
        let deletedAt = PodcastSmartPlaylistDocument.nextStamp(after: previousStamp, now: currentNow)
        document.items.remove(at: index)
        document.tombstones[id] = deletedAt
        document = document.retained(now: currentNow)
        persistPlaylistEdit(now: currentNow)
    }

    func episodes(
        for playlist: PodcastSmartPlaylist,
        in store: PodcastStore = .shared,
        spokenWord: SpokenWordStore = .shared,
        downloads: PodcastDownloadStore = .shared,
        limit: Int = PodcastSmartPlaylistPolicy.defaultEpisodeLimit
    ) -> [PodcastEpisode] {
        let shows = store.shows
        let showsByID = Dictionary(shows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var allEpisodes: [PodcastEpisode] = []
        for show in shows {
            if let showEpisodes = store.episodesByShow[show.id] {
                allEpisodes.append(contentsOf: showEpisodes)
            }
        }
        let finishedIDs = Self.podcastFinishedIDs(from: spokenWord)
        let positions = Self.podcastPositions(from: spokenWord)
        let downloadedIDs = Set(downloads.records.keys)
        let stateFor = PodcastSmartPlaylistPolicy.stateLookup(
            showsByID: showsByID,
            finishedIDs: finishedIDs,
            positions: positions,
            downloadedIDs: downloadedIDs
        )
        return PodcastSmartPlaylistPolicy.episodes(
            for: playlist,
            from: allEpisodes,
            state: stateFor,
            limit: limit
        )
    }

    /// 第一次用到条数时(播客页、车机)排一次后台整算,不在主线程上同步算;算好后照常通知。
    func refreshSummariesIfNeeded() {
        guard !summaryCache.isPrimed else { return }
        guard !playlists.isEmpty else { return publish(summaryCache.emptied()) }
        scheduleSummaryRefresh(forceFullRecompute: true)
    }

    func refreshSummaries(
        shows: [PodcastShow],
        episodesByShow: [String: [PodcastEpisode]],
        finishedIDs: Set<String>,
        positions: [String: TimeInterval],
        downloadedIDs: Set<String>,
        forceFullRecompute: Bool = false
    ) {
        let input = PodcastSmartPlaylistLibrarySnapshot(
            shows: shows, episodesByShow: episodesByShow, finishedIDs: finishedIDs,
            positions: positions, downloadedIDs: downloadedIDs
        )
        let next = summaryCache.evaluating(playlists, using: input, forceFullRecompute: forceFullRecompute)
        publish(next)
    }

    private func refreshAfterPlaylistEdit(notify: Bool = false) {
        let activePlaylists = playlists
        guard !activePlaylists.isEmpty else {
            publish(summaryCache.emptied(), notify: notify)
            return
        }
        guard let input = readLibrary() else { return }
        let next = summaryCache.evaluating(activePlaylists, using: input, forceFullRecompute: true)
        publish(next, notify: notify)
    }

    private func scheduleSummaryRefresh(forceFullRecompute: Bool) {
        guard !document.items.isEmpty else { return }
        pendingFullRefresh = (pendingFullRefresh ?? false) || forceFullRecompute
        guard summaryRefreshTask == nil else { return }
        summaryRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, !Task.isCancelled else { return }
                guard let forceFullRecompute = self.pendingFullRefresh else {
                    self.summaryRefreshTask = nil
                    return
                }
                self.pendingFullRefresh = nil
                await self.refreshLiveSummaries(forceFullRecompute: forceFullRecompute)
                if self.pendingFullRefresh == nil {
                    self.summaryRefreshTask = nil
                    return
                }
            }
        }
    }

    private func refreshLiveSummaries(forceFullRecompute: Bool) async {
        let activePlaylists = playlists
        guard !activePlaylists.isEmpty, let input = readLibrary() else { return }
        let cache = summaryCache
        let revision = summaryRevision
        let next = await Task.detached(priority: .utility) {
            cache.evaluating(activePlaylists, using: input, forceFullRecompute: forceFullRecompute)
        }.value
        // An edit or a first-load refresh may have already published a newer snapshot.
        guard summaryRevision == revision else { return }
        publish(next)
    }

    private func publish(_ next: PodcastSmartPlaylistSummaryCache, notify: Bool = true) {
        summaryCache = next
        summaryRevision += 1
        if next.entries != resolvedEntriesByPlaylistID {
            resolvedEntriesByPlaylistID = next.entries
        }
        if next.summaries != summaries {
            summaries = next.summaries
            summaryPublishCount += 1
            if notify { notifyChanged() }
        }
    }

    func mergeFromCloud(now: Date? = nil) {
        let currentNow = now ?? clock()
        guard let remote = PodcastSmartPlaylistDocument.decode(
            defaults.string(forKey: CloudKVSKey.podcastSmartPlaylists)
        ) else { return }
        let merged = document.merged(with: remote).retained(now: currentNow)
        let localChanged = merged != document
        if localChanged {
            document = merged
            if let encoded = merged.encoded() {
                defaults.set(encoded, forKey: Self.localStorageKey)
            }
            if observesLiveStores { refreshAfterPlaylistEdit() }
        }
        if let upload = merged.cloudUpload(over: remote, now: currentNow, byteBudget: cloudByteBudget) {
            defaults.set(upload.encoded, forKey: CloudKVSKey.podcastSmartPlaylists)
            cloud?.markChanged(key: CloudKVSKey.podcastSmartPlaylists)
        } else if merged.fittingCloudBudget(cloudByteBudget, now: currentNow) == nil {
            plog("⚠️ Podcast smart playlists exceed KVS budget (\(cloudByteBudget) bytes); skipping cloud push")
        }
        if localChanged { notifyChanged() }
    }

    private func persistPlaylistEdit(now: Date) {
        if let encoded = document.encoded() {
            defaults.set(encoded, forKey: Self.localStorageKey)
        }
        if let upload = document.fittingCloudBudget(cloudByteBudget, now: now) {
            defaults.set(upload.encoded, forKey: CloudKVSKey.podcastSmartPlaylists)
            cloud?.markChanged(key: CloudKVSKey.podcastSmartPlaylists)
        } else {
            plog("⚠️ Podcast smart playlists exceed KVS budget (\(cloudByteBudget) bytes); skipping cloud push")
        }
        if observesLiveStores { refreshAfterPlaylistEdit() }
        notifyChanged()
    }

    private func notifyChanged() {
        notificationCenter.post(name: .primusePodcastSmartPlaylistsDidChange, object: self)
    }

    private func attachLiveStoreObservers() {
        observers = [
            observeSummaryChanges(.primusePodcastsDidChange, forceFullRecompute: true),
            observeSummaryChanges(.primusePodcastDownloadsDidChange, forceFullRecompute: false),
            observeSummaryChanges(.primuseSpokenWordDidChange, forceFullRecompute: false),
        ]
    }

    private func observeSummaryChanges(
        _ name: Notification.Name,
        forceFullRecompute: Bool
    ) -> NSObjectProtocol {
        notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleSummaryRefresh(forceFullRecompute: forceFullRecompute)
            }
        }
    }

    private static func liveLibrarySnapshot() -> PodcastSmartPlaylistLibrarySnapshot? {
        let store = PodcastStore.shared
        guard store.isLoaded || !store.shows.isEmpty else { return nil }
        let spokenWord = SpokenWordStore.shared
        return PodcastSmartPlaylistLibrarySnapshot(
            shows: store.shows,
            episodesByShow: store.episodesByShow,
            finishedIDs: podcastFinishedIDs(from: spokenWord),
            positions: podcastPositions(from: spokenWord),
            downloadedIDs: Set(PodcastDownloadStore.shared.records.keys)
        )
    }

    private static func podcastFinishedIDs(from spokenWord: SpokenWordStore) -> Set<String> {
        var result = Set<String>()
        for key in spokenWord.finishedAt.keys where PodcastIdentity.isEpisodeID(key) {
            result.insert(key)
        }
        return result
    }

    private static func podcastPositions(from spokenWord: SpokenWordStore) -> [String: TimeInterval] {
        var result: [String: TimeInterval] = [:]
        for (key, stored) in spokenWord.positions where PodcastIdentity.isEpisodeID(key) {
            result[key] = stored.position
        }
        return result
    }
}

private struct PodcastSmartPlaylistSummaryCache: Sendable {
    var summaries: [String: PodcastSmartPlaylistSummary] = [:]
    var entries: [String: [PodcastSmartPlaylistResolvedEntry]] = [:]
    var isPrimed = false
    var membershipEvaluationCount = 0
    private var activePositions: [String: TimeInterval] = [:]
    private var finishedIDs: Set<String> = []
    private var inProgressIDs: Set<String> = []
    private var downloadedIDs: Set<String> = []

    func emptied() -> Self {
        var result = Self()
        result.membershipEvaluationCount = membershipEvaluationCount
        return result
    }

    func evaluating(
        _ playlists: [PodcastSmartPlaylist],
        using input: PodcastSmartPlaylistLibrarySnapshot,
        forceFullRecompute: Bool
    ) -> Self {
        guard !playlists.isEmpty else { return emptied() }

        let inProgress = Set(input.positions.compactMap { id, position in
            position > 0 && !input.finishedIDs.contains(id) ? id : nil
        })
        let refreshAll = forceFullRecompute || !isPrimed || input.finishedIDs != finishedIDs
        let changedDownloads = input.downloadedIDs != downloadedIDs
        let changedProgress = inProgress != inProgressIDs
        let idsNeedingEvaluation = Set(playlists.compactMap { playlist in
            if refreshAll || entries[playlist.id] == nil
                || (changedDownloads && playlist.filter == .downloaded)
                || (changedProgress && playlist.filter == .inProgress) {
                return playlist.id
            }
            return nil
        })
        let allEpisodes = idsNeedingEvaluation.isEmpty ? [] : input.shows.flatMap {
            input.episodesByShow[$0.id] ?? []
        }
        let showsByID = Dictionary(input.shows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let stateFor = PodcastSmartPlaylistPolicy.stateLookup(
            showsByID: showsByID,
            finishedIDs: input.finishedIDs,
            positions: input.positions,
            downloadedIDs: input.downloadedIDs
        )

        var result = Self()
        result.isPrimed = true
        result.membershipEvaluationCount = membershipEvaluationCount + idsNeedingEvaluation.count
        result.finishedIDs = input.finishedIDs
        result.inProgressIDs = inProgress
        result.downloadedIDs = input.downloadedIDs

        for playlist in playlists {
            let resolved: [PodcastSmartPlaylistResolvedEntry]
            if idsNeedingEvaluation.contains(playlist.id) {
                let evaluation = PodcastSmartPlaylistPolicy.evaluate(
                    playlist: playlist, from: allEpisodes, showsByID: showsByID, state: stateFor
                )
                result.summaries[playlist.id] = evaluation.summary
                resolved = evaluation.episodes.map { episode in
                    PodcastSmartPlaylistResolvedEntry(
                        episode: episode, show: showsByID[episode.showID], isFinished: stateFor(episode).isFinished
                    )
                }
            } else {
                resolved = entries[playlist.id] ?? []
                let previous = summaries[playlist.id] ?? .empty
                let positionChanged = resolved.contains { entry in
                    (activePositions[entry.id] ?? 0) != (input.positions[entry.id] ?? 0)
                }
                if positionChanged {
                    let updated = PodcastSmartPlaylistPolicy.summaryUpdatingRemaining(
                        for: previous, episodes: resolved.map(\.episode), state: stateFor
                    )
                    result.summaries[playlist.id] = updated.displayedRemainingMinutes == previous.displayedRemainingMinutes
                        ? previous : updated
                } else {
                    result.summaries[playlist.id] = previous
                }
            }
            result.entries[playlist.id] = resolved
            for entry in resolved {
                if let position = input.positions[entry.id], position > 0 {
                    result.activePositions[entry.id] = position
                }
            }
        }
        return result
    }
}
