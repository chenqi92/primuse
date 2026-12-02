import AppIntents
import Foundation
import PrimuseKit

// MARK: - Podcast Smart Playlists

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
    @MainActor
    func entities(for identifiers: [String]) async throws -> [PrimusePodcastSmartPlaylistEntity] {
        let byID = Dictionary(
            PodcastSmartPlaylistStore.shared.playlists.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return identifiers.compactMap { byID[$0].map(PrimusePodcastSmartPlaylistEntity.init) }
    }

    @MainActor
    func entities(matching string: String) async throws -> [PrimusePodcastSmartPlaylistEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let playlists = PodcastSmartPlaylistStore.shared.playlists
        guard !query.isEmpty else { return playlists.map(PrimusePodcastSmartPlaylistEntity.init) }
        return playlists
            .filter { $0.name.localizedCaseInsensitiveContains(query) }
            .map(PrimusePodcastSmartPlaylistEntity.init)
    }

    @MainActor
    func suggestedEntities() async throws -> [PrimusePodcastSmartPlaylistEntity] {
        PodcastSmartPlaylistStore.shared.playlists.map(PrimusePodcastSmartPlaylistEntity.init)
    }
}

/// 播放指定播客智能列表（按列表内设定的优先置顶与筛选排序规则自动排队播放）。
struct PrimusePlayPodcastSmartPlaylistIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "intent_podcast_smart_playlist_title"
    static let description = IntentDescription("intent_podcast_smart_playlist_description")

    @Parameter(title: "podcast_smart_playlists_title")
    var playlist: PrimusePodcastSmartPlaylistEntity

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = PodcastStore.shared
        store.loadIfNeeded()
        guard let resolved = PodcastSmartPlaylistStore.shared.playlist(id: playlist.id) else {
            return .result(dialog: IntentDialog("smart_playlist_unavailable"))
        }
        let episodes = PodcastSmartPlaylistStore.shared.episodes(for: resolved, in: store)
        guard let first = episodes.first else {
            return .result(dialog: IntentDialog("podcast_no_matching_episodes"))
        }
        let continuing = Array(episodes.dropFirst().prefix(50))
        await AppServices.shared.playerService.playPodcast(first, continuing: continuing)
        let message = String(format: String(localized: "intent_podcast_smart_playlist_playing_format"), resolved.name)
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: message)))
    }
}

/// 恢复跨空间离开播客时记住的 Up Next 队列（适合操作按钮与 CarPlay 自动化）。
struct PrimuseResumePodcastQueueIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "intent_resume_podcast_queue_title"
    static let description = IntentDescription("intent_resume_podcast_queue_description")

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let player = AppServices.shared.playerService
        guard let summary = player.rememberedPodcastQueueSummary,
              await player.resumeRememberedPodcastQueue() else {
            return .result(dialog: IntentDialog("intent_resume_podcast_queue_empty"))
        }
        let message = String(format: String(localized: "intent_resume_podcast_queue_playing_format"), summary.lead.title)
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: message)))
    }
}

// MARK: - Spoken Word & Radio Audio Effects / Bookmarks

/// 切换当前播客、有声书或直播电台的人声增强（复用按项覆盖策略）。
struct PrimuseToggleVoiceBoostIntent: AppIntent {
    static let title: LocalizedStringResource = "intent_toggle_voice_boost_title"
    static let description = IntentDescription("intent_toggle_voice_boost_description")

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let player = AppServices.shared.playerService
        guard player.currentSong != nil else {
            return .result(dialog: IntentDialog("intent_listening_nothing_playing"))
        }
        if player.isLiveRadio, !player.canToggleCurrentRadioVoiceBoost {
            return .result(dialog: IntentDialog("intent_voice_boost_unavailable"))
        }
        player.toggleVoiceBoostForCurrentItem()
        let key = player.currentEffectiveVoiceBoostEnabled
            ? "intent_voice_boost_enabled"
            : "intent_voice_boost_disabled"
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: String(localized: String.LocalizationValue(key)))))
    }
}

/// 单键循环切换当前播客或有声书的智能速度强度（关 → 轻柔 → 标准 → 强力 → 关）。
struct PrimuseCycleSmartSpeedIntent: AppIntent {
    static let title: LocalizedStringResource = "intent_cycle_smart_speed_title"
    static let description = IntentDescription("intent_cycle_smart_speed_description")

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let player = AppServices.shared.playerService
        guard player.currentItemIsSpokenWord, !player.isLiveRadio else {
            return .result(dialog: IntentDialog("intent_smart_speed_unavailable"))
        }
        let next = player.cycleSmartSpeedLevelForCurrentItem()
        let levelTitle = NSLocalizedString(next.titleKey, comment: "")
        let message = String(format: String(localized: "intent_smart_speed_set_format"), levelTitle)
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: message)))
    }
}

/// 在当前播客或有声书播放位置添加书签（适合操作按钮或 Siri 语音记录金句）。
struct PrimuseAddSpokenWordBookmarkIntent: AppIntent {
    static let title: LocalizedStringResource = "intent_add_bookmark_title"
    static let description = IntentDescription("intent_add_bookmark_description")

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let player = AppServices.shared.playerService
        guard player.currentItemIsSpokenWord, !player.isLiveRadio else {
            return .result(dialog: IntentDialog("intent_bookmark_unavailable"))
        }
        let added = player.addSpokenWordBookmark()
        let text = String(localized: added ? "transcript_reader_bookmark_added" : "transcript_reader_bookmark_exists")
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: text)))
    }
}
