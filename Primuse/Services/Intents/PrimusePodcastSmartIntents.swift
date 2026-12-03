import AppIntents
import Foundation
import PrimuseKit

struct PrimusePodcastSmartPlaylistEntity: AppEntity, Identifiable, Hashable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "podcast_smart_playlists_title")
    static let defaultQuery = PrimusePodcastSmartPlaylistQuery()

    let id: String
    let name: String
    let symbol: String

    init(_ playlist: PodcastSmartPlaylist) {
        id = playlist.id
        name = playlist.name
        symbol = playlist.symbol
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            image: .init(systemName: symbol)
        )
    }
}

struct PrimusePodcastSmartPlaylistQuery: EntityStringQuery {
    private let storeOverride: PodcastSmartPlaylistStore?

    init() {
        storeOverride = nil
    }

    init(store: PodcastSmartPlaylistStore) {
        storeOverride = store
    }

    @MainActor
    private var resolvedStore: PodcastSmartPlaylistStore {
        storeOverride ?? .shared
    }

    @MainActor
    func entities(for identifiers: [String]) async throws -> [PrimusePodcastSmartPlaylistEntity] {
        Self.entities(for: identifiers, in: resolvedStore)
    }

    @MainActor
    func entities(matching string: String) async throws -> [PrimusePodcastSmartPlaylistEntity] {
        Self.entities(matching: string, in: resolvedStore)
    }

    @MainActor
    func suggestedEntities() async throws -> [PrimusePodcastSmartPlaylistEntity] {
        Self.suggestedEntities(in: resolvedStore)
    }

    @MainActor
    static func entities(for identifiers: [String], in store: PodcastSmartPlaylistStore) -> [PrimusePodcastSmartPlaylistEntity] {
        let byID = Dictionary(
            store.playlists.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return identifiers.compactMap { byID[$0].map(PrimusePodcastSmartPlaylistEntity.init) }
    }

    @MainActor
    static func entities(matching string: String, in store: PodcastSmartPlaylistStore) -> [PrimusePodcastSmartPlaylistEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let playlists = store.playlists
        guard !query.isEmpty else { return playlists.map(PrimusePodcastSmartPlaylistEntity.init) }
        return playlists
            .filter { $0.name.localizedCaseInsensitiveContains(query) }
            .map(PrimusePodcastSmartPlaylistEntity.init)
    }

    @MainActor
    static func suggestedEntities(in store: PodcastSmartPlaylistStore) -> [PrimusePodcastSmartPlaylistEntity] {
        store.playlists.map(PrimusePodcastSmartPlaylistEntity.init)
    }
}

struct PrimusePlayPodcastSmartPlaylistIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "intent_podcast_smart_playlist_title"
    static let description = IntentDescription("intent_podcast_smart_playlist_description")

    @Parameter(title: "podcast_smart_playlists_title")
    var playlist: PrimusePodcastSmartPlaylistEntity

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = PodcastStore.shared
        _ = await AppServices.siriPodcastShowsWhenLoaded(store: store)
        guard let resolved = PodcastSmartPlaylistStore.shared.playlist(id: playlist.id) else {
            return .result(dialog: IntentDialog("podcast_smart_playlist_deleted"))
        }
        let episodes = PodcastSmartPlaylistStore.shared.episodes(for: resolved, in: store)
        guard let first = episodes.first else {
            return .result(dialog: IntentDialog("podcast_no_matching_episodes"))
        }
        let continuing = Array(episodes.dropFirst().prefix(50))
        let plan = PodcastIntentPlan(
            playback: .subscription(first, continuing: continuing),
            episodeTitle: first.title,
            showTitle: store.show(id: first.showID)?.title ?? ""
        )
        let start = await AppServices.shared.startPodcastForIntent(plan)
        switch start {
        case .started, .stillStarting:
            let message = String(format: String(localized: "intent_podcast_smart_playlist_playing_format"), resolved.name)
            return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: message)))
        case .needsApp:
            let message = String(format: String(localized: "intent_podcast_needs_app_format"), first.title)
            return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: message)))
        case .failed:
            return .result(dialog: IntentDialog("podcast_no_matching_episodes"))
        }
    }
}
