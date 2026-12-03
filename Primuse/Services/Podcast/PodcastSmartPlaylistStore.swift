import Foundation
import Observation
import PrimuseKit

extension CloudKVSKey {
    static let podcastSmartPlaylists = "primuse_podcast_smart_playlists_v1"
}

extension Notification.Name {
    static let primusePodcastSmartPlaylistsDidChange = Notification.Name("primusePodcastSmartPlaylistsDidChange")
}

/// Podcast smart playlist store with local persistence and tombstone-based CloudKVS merge sync.
@MainActor
@Observable
final class PodcastSmartPlaylistStore {
    private(set) var document: PodcastSmartPlaylistDocument
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let cloud: CloudKVSSync?

    init(
        defaults: UserDefaults = .standard,
        cloud: CloudKVSSync? = nil,
        syncsWithCloud: Bool? = nil
    ) {
        self.defaults = defaults
        let shouldSync = syncsWithCloud ?? (cloud != nil || defaults === UserDefaults.standard)
        let resolvedCloud = shouldSync ? (cloud ?? CloudKVSSync.shared) : nil
        self.cloud = resolvedCloud
        let localDoc = PodcastSmartPlaylistDocument.decode(
            defaults.string(forKey: Self.localStorageKey)
        )
        let cloudDoc = PodcastSmartPlaylistDocument.decode(
            defaults.string(forKey: CloudKVSKey.podcastSmartPlaylists)
        )
        switch (localDoc, cloudDoc) {
        case let (local?, remote?):
            self.document = local.merged(with: remote)
        case let (local?, nil):
            self.document = local
        case let (nil, remote?):
            self.document = remote
        case (nil, nil):
            self.document = PodcastSmartPlaylistDocument()
        }
        if let resolvedCloud {
            resolvedCloud.registerMerging(key: CloudKVSKey.podcastSmartPlaylists) { [weak self] in
                self?.mergeFromCloud()
            }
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

    func save(_ playlist: PodcastSmartPlaylist, now: Date = Date()) {
        var next = playlist
        next.name = playlist.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.name.isEmpty else { return }
        next.isDeleted = false
        next.updatedAt = now
        if let index = document.items.firstIndex(where: { $0.id == next.id }) {
            document.items[index] = next
        } else {
            next.sortOrderIndex = (playlists.map(\.sortOrderIndex).max() ?? -1) + 1
            document.items.append(next)
        }
        persistAndNotify()
    }

    func delete(id: String, now: Date = Date()) {
        guard let index = document.items.firstIndex(where: { $0.id == id }) else { return }
        document.items[index].isDeleted = true
        document.items[index].updatedAt = now
        persistAndNotify()
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int, now: Date = Date()) {
        var ordered = playlists
        let moving = source.sorted().compactMap { ordered.indices.contains($0) ? ordered[$0] : nil }
        guard !moving.isEmpty else { return }
        let insertAt = destination - source.filter { $0 < destination }.count
        for idx in source.sorted(by: >) where ordered.indices.contains(idx) {
            ordered.remove(at: idx)
        }
        ordered.insert(contentsOf: moving, at: min(max(0, insertAt), ordered.count))
        for (newIndex, playlist) in ordered.enumerated() {
            if let idx = document.items.firstIndex(where: { $0.id == playlist.id }),
               document.items[idx].sortOrderIndex != newIndex {
                document.items[idx].sortOrderIndex = newIndex
                document.items[idx].updatedAt = now
            }
        }
        persistAndNotify()
    }

    func episodes(
        for playlist: PodcastSmartPlaylist,
        in store: PodcastStore = .shared,
        limit: Int = PodcastSmartPlaylistPolicy.defaultEpisodeLimit
    ) -> [PodcastEpisode] {
        let allEpisodes = store.shows.flatMap { store.episodes(forShowID: $0.id) }
        return PodcastSmartPlaylistPolicy.episodes(
            for: playlist,
            from: allEpisodes,
            state: store.state(for:),
            limit: limit
        )
    }

    func mergeFromCloud() {
        guard let remote = PodcastSmartPlaylistDocument.decode(
            defaults.string(forKey: CloudKVSKey.podcastSmartPlaylists)
        ) else { return }
        let merged = document.merged(with: remote)
        let localChanged = merged != document
        let needsCloudPush = merged != remote
        if localChanged {
            document = merged
            if let encoded = merged.encoded() {
                defaults.set(encoded, forKey: Self.localStorageKey)
            }
        }
        if needsCloudPush, let encoded = merged.encoded() {
            defaults.set(encoded, forKey: CloudKVSKey.podcastSmartPlaylists)
            cloud?.markChanged(key: CloudKVSKey.podcastSmartPlaylists)
        }
        if localChanged {
            NotificationCenter.default.post(name: .primusePodcastSmartPlaylistsDidChange, object: nil)
        }
    }

    private func persistAndNotify() {
        if let encoded = document.encoded() {
            defaults.set(encoded, forKey: Self.localStorageKey)
            defaults.set(encoded, forKey: CloudKVSKey.podcastSmartPlaylists)
            cloud?.markChanged(key: CloudKVSKey.podcastSmartPlaylists)
        }
        NotificationCenter.default.post(name: .primusePodcastSmartPlaylistsDidChange, object: nil)
    }
}
