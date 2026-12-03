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

/// Podcast smart playlist store with local persistence, compact tombstone CloudKVS merge sync,
/// and precomputed summaries updated off SwiftUI `body`.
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
    @ObservationIgnored private var cachedEpisodesByPlaylistID: [String: [PodcastEpisode]] = [:]
    @ObservationIgnored private var cachedFinishedIDs: Set<String> = []
    @ObservationIgnored private var cachedInProgressIDs: Set<String> = []
    @ObservationIgnored private var cachedDownloadedIDs: Set<String> = []
    @ObservationIgnored private var cachedActivePositions: [String: TimeInterval] = [:]
    @ObservationIgnored private var summariesPrimed = false
    @ObservationIgnored private(set) var membershipEvaluationCount = 0
    @ObservationIgnored private(set) var summaryPublishCount = 0
    @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init(
        defaults: UserDefaults = .standard,
        cloud: CloudKVSSync? = nil,
        syncsWithCloud: Bool? = nil,
        observesLiveStores: Bool? = nil,
        cloudByteBudget: Int = PodcastSmartPlaylistDocument.cloudByteBudget,
        clock: @escaping @Sendable () -> Date = Date.init
    ) {
        self.defaults = defaults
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
            if PodcastStore.shared.isLoaded {
                refreshSummaries(forceFullRecompute: true)
            }
        }
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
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

    func resolvedEpisodes(for playlistID: String) -> [PodcastEpisode] {
        if let cached = cachedEpisodesByPlaylistID[playlistID] {
            return cached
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
        persistAndNotify(now: currentNow)
        if observesLiveStores {
            refreshSummaries(forceFullRecompute: true)
        }
    }

    func delete(id: String, now: Date? = nil) {
        let currentNow = now ?? clock()
        guard let index = document.items.firstIndex(where: { $0.id == id }) else { return }
        let previousStamp = document.latestStamp(for: id)
        let deletedAt = PodcastSmartPlaylistDocument.nextStamp(after: previousStamp, now: currentNow)
        document.items.remove(at: index)
        document.tombstones[id] = deletedAt
        document = document.retained(now: currentNow)
        persistAndNotify(now: currentNow)
        if observesLiveStores {
            refreshSummaries(forceFullRecompute: true)
        }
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

    func refreshSummariesIfNeeded(
        from podcastStore: PodcastStore = .shared,
        spokenWord: SpokenWordStore = .shared,
        downloads: PodcastDownloadStore = .shared
    ) {
        guard !summariesPrimed else { return }
        guard podcastStore.isLoaded || !podcastStore.shows.isEmpty else { return }
        refreshSummaries(
            from: podcastStore,
            spokenWord: spokenWord,
            downloads: downloads,
            forceFullRecompute: true
        )
    }

    func refreshSummaries(
        from podcastStore: PodcastStore = .shared,
        spokenWord: SpokenWordStore = .shared,
        downloads: PodcastDownloadStore = .shared,
        forceFullRecompute: Bool = false
    ) {
        refreshSummaries(
            shows: podcastStore.shows,
            episodesByShow: podcastStore.episodesByShow,
            finishedIDs: Self.podcastFinishedIDs(from: spokenWord),
            positions: Self.podcastPositions(from: spokenWord),
            downloadedIDs: Set(downloads.records.keys),
            forceFullRecompute: forceFullRecompute
        )
    }

    func refreshSummaries(
        shows: [PodcastShow],
        episodesByShow: [String: [PodcastEpisode]],
        finishedIDs: Set<String>,
        positions: [String: TimeInterval],
        downloadedIDs: Set<String>,
        forceFullRecompute: Bool = false
    ) {
        let activePlaylists = playlists
        let inProgressIDs = Set(positions.compactMap { id, position -> String? in
            guard position > 0, !finishedIDs.contains(id) else { return nil }
            return id
        })

        guard !activePlaylists.isEmpty else {
            cachedEpisodesByPlaylistID.removeAll()
            cachedActivePositions.removeAll()
            cachedFinishedIDs = finishedIDs
            cachedInProgressIDs = inProgressIDs
            cachedDownloadedIDs = downloadedIDs
            summariesPrimed = true
            if !summaries.isEmpty {
                summaries = [:]
                summaryPublishCount += 1
            }
            if !resolvedEntriesByPlaylistID.isEmpty {
                resolvedEntriesByPlaylistID = [:]
            }
            return
        }

        let showsByID = Dictionary(shows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let stateFor = PodcastSmartPlaylistPolicy.stateLookup(
            showsByID: showsByID,
            finishedIDs: finishedIDs,
            positions: positions,
            downloadedIDs: downloadedIDs
        )

        let needsAllFull = forceFullRecompute
            || !summariesPrimed
            || finishedIDs != cachedFinishedIDs
            || downloadedIDs != cachedDownloadedIDs
        let inProgressChanged = inProgressIDs != cachedInProgressIDs

        var playlistsNeedingFull = Set<String>()
        if needsAllFull {
            playlistsNeedingFull = Set(activePlaylists.map(\.id))
        } else {
            for playlist in activePlaylists {
                if cachedEpisodesByPlaylistID[playlist.id] == nil
                    || (inProgressChanged && playlist.filter == .inProgress) {
                    playlistsNeedingFull.insert(playlist.id)
                }
            }
        }

        let allEpisodes: [PodcastEpisode]
        if playlistsNeedingFull.isEmpty {
            allEpisodes = []
        } else {
            var flattened: [PodcastEpisode] = []
            for show in shows {
                if let showEpisodes = episodesByShow[show.id] {
                    flattened.append(contentsOf: showEpisodes)
                }
            }
            allEpisodes = flattened
        }

        var nextEpisodesByPlaylist: [String: [PodcastEpisode]] = [:]
        var nextSummaries: [String: PodcastSmartPlaylistSummary] = [:]
        var nextEntries: [String: [PodcastSmartPlaylistResolvedEntry]] = [:]

        for playlist in activePlaylists {
            if playlistsNeedingFull.contains(playlist.id) {
                membershipEvaluationCount += 1
                let evaluation = PodcastSmartPlaylistPolicy.evaluate(
                    playlist: playlist,
                    from: allEpisodes,
                    showsByID: showsByID,
                    state: stateFor
                )
                nextEpisodesByPlaylist[playlist.id] = evaluation.episodes
                nextSummaries[playlist.id] = evaluation.summary
                nextEntries[playlist.id] = evaluation.episodes.map { episode in
                    PodcastSmartPlaylistResolvedEntry(
                        episode: episode,
                        show: showsByID[episode.showID],
                        isFinished: stateFor(episode).isFinished
                    )
                }
            } else {
                let cachedEpisodes = cachedEpisodesByPlaylistID[playlist.id] ?? []
                let existingSummary = summaries[playlist.id] ?? .empty
                nextEpisodesByPlaylist[playlist.id] = cachedEpisodes
                nextEntries[playlist.id] = resolvedEntriesByPlaylistID[playlist.id] ?? []

                let anyPositionChanged = cachedEpisodes.contains { episode in
                    let previous = cachedActivePositions[episode.id] ?? 0
                    let current = positions[episode.id] ?? 0
                    return previous != current
                }
                if anyPositionChanged {
                    let updated = PodcastSmartPlaylistPolicy.summaryUpdatingRemaining(
                        for: existingSummary,
                        episodes: cachedEpisodes,
                        state: stateFor
                    )
                    if updated.displayedRemainingMinutes != existingSummary.displayedRemainingMinutes {
                        nextSummaries[playlist.id] = updated
                    } else {
                        nextSummaries[playlist.id] = existingSummary
                    }
                } else {
                    nextSummaries[playlist.id] = existingSummary
                }
            }
        }

        var nextActivePositions: [String: TimeInterval] = [:]
        for episodes in nextEpisodesByPlaylist.values {
            for episode in episodes {
                if let position = positions[episode.id], position > 0 {
                    nextActivePositions[episode.id] = position
                }
            }
        }

        cachedEpisodesByPlaylistID = nextEpisodesByPlaylist
        cachedFinishedIDs = finishedIDs
        cachedInProgressIDs = inProgressIDs
        cachedDownloadedIDs = downloadedIDs
        cachedActivePositions = nextActivePositions
        summariesPrimed = true

        if nextSummaries != summaries {
            summaries = nextSummaries
            summaryPublishCount += 1
        }
        if nextEntries != resolvedEntriesByPlaylistID {
            resolvedEntriesByPlaylistID = nextEntries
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
            if observesLiveStores {
                refreshSummaries(forceFullRecompute: true)
            }
        }
        if let upload = merged.cloudUpload(over: remote, now: currentNow, byteBudget: cloudByteBudget) {
            defaults.set(upload.encoded, forKey: CloudKVSKey.podcastSmartPlaylists)
            cloud?.markChanged(key: CloudKVSKey.podcastSmartPlaylists)
        } else if merged.fittingCloudBudget(cloudByteBudget, now: currentNow) == nil {
            plog("⚠️ Podcast smart playlists exceed KVS budget (\(cloudByteBudget) bytes); skipping cloud push")
        }
        if localChanged {
            NotificationCenter.default.post(name: .primusePodcastSmartPlaylistsDidChange, object: nil)
        }
    }

    private func persistAndNotify(now: Date) {
        if let encoded = document.encoded() {
            defaults.set(encoded, forKey: Self.localStorageKey)
        }
        if let upload = document.fittingCloudBudget(cloudByteBudget, now: now) {
            defaults.set(upload.encoded, forKey: CloudKVSKey.podcastSmartPlaylists)
            cloud?.markChanged(key: CloudKVSKey.podcastSmartPlaylists)
        } else {
            plog("⚠️ Podcast smart playlists exceed KVS budget (\(cloudByteBudget) bytes); skipping cloud push")
        }
        NotificationCenter.default.post(name: .primusePodcastSmartPlaylistsDidChange, object: nil)
    }

    private func attachLiveStoreObservers() {
        let podcastsObserver = NotificationCenter.default.addObserver(
            forName: .primusePodcastsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshSummaries(forceFullRecompute: true)
            }
        }
        let downloadsObserver = NotificationCenter.default.addObserver(
            forName: .primusePodcastDownloadsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshSummaries(forceFullRecompute: true)
            }
        }
        let spokenWordObserver = NotificationCenter.default.addObserver(
            forName: .primuseSpokenWordDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.playlists.isEmpty else { return }
                self.refreshSummaries(forceFullRecompute: false)
            }
        }
        observers = [podcastsObserver, downloadsObserver, spokenWordObserver]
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
