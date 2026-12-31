import AppIntents
import Foundation
import PrimuseKit

/// Primuse 的 App Intents 集合 ── iOS 16+ Shortcuts / Siri 入口 + iOS 17+
/// Live Activity / iOS 18 Control Center 按钮入口。
///
/// 跟老 SiriKit (`INPlayMediaIntent`, 见 `PlayMediaIntentHandler`) 并存:
/// - 老 SiriKit 主要给 CarPlay 语音 / 系统媒体快捷键 (锁屏 / 灵动岛) 用,
///   API 受 Apple 媒体 intent schema 约束。
/// - 这里的 App Intents 是面向用户在 Shortcuts.app 里搭流程, 也支持 Siri
///   直接说"用 Primuse [动作]"。可以自由定义参数和返回值。
///
/// **跨进程注意**:
/// 这份文件同时被 widget extension target 引用 (供 Control Widget /
/// Lock Screen Live Activity 按钮 引用 intent 类型), 所以 `perform()` 里
/// 不能直接 `AppServices.shared.xxx` —— widget 进程没这个符号会 link
/// 不过。改走 `PrimuseIntentBridge` 闭包, 主 app 启动时把真正的实现注入。
/// 所有 intent 都 conform `AudioPlaybackIntent`, 系统会把 `perform()`
/// 路由到主 app 进程跑(必要时唤醒主 app), 那时 bridge 已经注入完毕。

// MARK: - Play / Pause / Skip

/// 小组件、控制中心的切歌与快进快退键可能在 Primuse 没在运行时按下: 系统在后台拉起
/// App 来跑 `perform()`, 这时上次的队列还没恢复。先恢复再执行; 是这次点击把 App 拉起来
/// 的, 执行完还没在放就接着放 —— 这时按切歌键就是想听。
@MainActor
func performRestoringPlaybackSession(_ command: @MainActor () async -> Void) async {
    let bridge = PrimuseIntentBridge.shared
    let wasIdle = !bridge.hasLoadedPlayback()
    _ = await bridge.restorePlaybackSession()
    await command()
    if wasIdle { bridge.playIfStopped() }
}

@MainActor
func performSetPlayingFromIntent(_ value: Bool) async {
    let bridge = PrimuseIntentBridge.shared
    let wasIdle = !bridge.hasLoadedPlayback()
    _ = await bridge.restorePlaybackSession()
    // 这次点击才把 App 拉起来: 控制中心或小组件上的「暂停」是上次留下的状态,
    // 点下去的时候什么都没在放, 按「播放」处理。
    bridge.setPlaying(value || wasIdle)
}

@MainActor
private func togglePlaybackFromIntent() async {
    let bridge = PrimuseIntentBridge.shared
    if bridge.hasLoadedPlayback() {
        bridge.togglePlayPause()
        return
    }
    // 指令到达时还没有可暂停的曲目。等队列恢复期间，前台自动续播可能已经开始。
    guard await bridge.restorePlaybackSession(), !Task.isCancelled else { return }
    bridge.playIfStopped()
}

struct PrimusePlayPauseIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play / Pause"
    static let description = IntentDescription("Toggle Primuse playback.")

    @MainActor
    func perform() async throws -> some IntentResult {
        await togglePlaybackFromIntent()
        return .result()
    }
}

/// Control Center toggle 专用 ── `ControlWidgetToggle` 要求 intent conform
/// `SetValueIntent`, 系统会把"用户想要的目标状态" (true = 想播放) 直接
/// 注入到 `value` 上。跟上面纯 toggle 的 `PrimusePlayPauseIntent` 不同步
/// 共存,各自给不同 surface (Shortcuts vs Control Center)。
struct PrimuseSetPlayingIntent: AudioPlaybackIntent, SetValueIntent {
    static let title: LocalizedStringResource = "Set Playing"
    static let description = IntentDescription("Start or pause Primuse playback.")

    @Parameter(title: "Playing")
    var value: Bool

    init() {}
    init(value: Bool) { self.value = value }

    @MainActor
    func perform() async throws -> some IntentResult {
        await performSetPlayingFromIntent(value)
        return .result()
    }
}

#if os(iOS)
extension PlaybackPreferenceControl {
    var kind: String { "com.welape.yuanyin.control.\(rawValue)" }

    func enabled(in defaults: UserDefaults?) -> Bool {
        defaults?.bool(forKey: kind) ?? false
    }

    @MainActor
    func publish(_ enabled: Bool, in defaults: UserDefaults, reload: @MainActor (String) -> Void) {
        guard self.enabled(in: defaults) != enabled else { return }
        defaults.set(enabled, forKey: kind)
        reload(kind)
    }
}

/// 高保真直通或投放时，应用内音量开关仍然保留用户的选择，只有百分比不可用。
struct AppVolumeControlState {
    let position: Double?
    let appVolumeEnabled: Bool
    let mixesWithOtherAudio: Bool

    static let upKind = "com.welape.yuanyin.control.appVolumeUp"
    static let downKind = "com.welape.yuanyin.control.appVolumeDown"
    private static let key = "control.appVolumePercent"

    static func percent(in defaults: UserDefaults?) -> Int? {
        guard let value = defaults?.object(forKey: key) as? Int, (0...100).contains(value) else { return nil }
        return value
    }

    @MainActor
    func publish(in defaults: UserDefaults?, reload: @MainActor (String) -> Void) {
        guard let defaults else { return }
        let value = position.map { Int(($0 * 100).rounded()) }
        if Self.percent(in: defaults) != value {
            defaults.set(value, forKey: Self.key)
            reload(Self.downKind)
            reload(Self.upKind)
        }
        PlaybackPreferenceControl.appVolume.publish(appVolumeEnabled, in: defaults, reload: reload)
        PlaybackPreferenceControl.mixWithOthers.publish(mixesWithOtherAudio, in: defaults, reload: reload)
    }
}

/// 控制中心里连着按音量键时,晚一点才刷新另一个键。
/// 被按的键在动作做完后由系统自己刷新;这时再要求重载两个键,键要等重载完才能按下一次。
@MainActor
final class AppVolumeControlReloads {
    static let quietPeriod: Duration = .milliseconds(700)

    private let reload: @MainActor (String) -> Void
    private var pending: Task<Void, Never>?

    init(reload: @escaping @MainActor (String) -> Void) { self.reload = reload }

    /// `pressed`:刚按的那个键。音量调不了时两个键都要马上变灰。
    func publish(_ state: AppVolumeControlState, in defaults: UserDefaults?, pressed: String) {
        var changed: [String] = []
        state.publish(in: defaults) { changed.append($0) }
        let steps = [AppVolumeControlState.downKind, AppVolumeControlState.upKind]
        guard state.position != nil else { return changed.forEach(reload) }
        changed.filter { !steps.contains($0) }.forEach(reload)
        guard changed.contains(where: { steps.contains($0) }) else { return }
        pending?.cancel()
        pending = Task { [reload] in
            try? await Task.sleep(for: Self.quietPeriod)
            guard !Task.isCancelled else { return }
            steps.filter { $0 != pressed }.forEach(reload)
        }
    }
}

struct PrimuseAdjustAppVolumeIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "playback_app_volume"
    static let isDiscoverable = false

    @Parameter(title: "volume_up")
    var increase: Bool

    init() {}
    init(increase: Bool) { self.increase = increase }

    @MainActor
    func perform() async throws -> some IntentResult {
        PrimuseIntentBridge.shared.adjustApplicationVolume(increase)
        return .result()
    }
}

struct PrimuseSetAppVolumeIntent: AudioPlaybackIntent, SetValueIntent {
    static let title: LocalizedStringResource = "playback_app_volume"
    static let isDiscoverable = false

    @Parameter(title: "playback_app_volume")
    var value: Bool

    init() {}
    init(value: Bool) { self.value = value }

    @MainActor
    func perform() async throws -> some IntentResult {
        PrimuseIntentBridge.shared.setPlaybackPreference(.appVolume, value)
        return .result()
    }
}

struct PrimuseSetMixWithOthersIntent: AudioPlaybackIntent, SetValueIntent {
    static let title: LocalizedStringResource = "playback_mix_with_others"
    static let isDiscoverable = false

    @Parameter(title: "playback_mix_with_others")
    var value: Bool

    init() {}
    init(value: Bool) { self.value = value }

    @MainActor
    func perform() async throws -> some IntentResult {
        PrimuseIntentBridge.shared.setPlaybackPreference(.mixWithOthers, value)
        return .result()
    }
}
#endif

/// What "用 Primuse 播放 / 暂停 / 下一首" asks for. Spoken one-way commands
/// must do exactly what they say: bound to the toggle above, "暂停" while
/// paused started playback and "播放" while playing paused it. One App
/// Shortcut carries all of them, leaving room for books, podcasts and the
/// sleep timer within the ten the system allows.
enum PrimusePlaybackAction: String, AppEnum {
    case play, pause, toggle, resume, next, previous

    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: LocalizedStringResource("Playback Action", table: "SettingsSearch")
    )
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .play: DisplayRepresentation(title: LocalizedStringResource("Play", table: "SettingsSearch")),
        .pause: DisplayRepresentation(title: LocalizedStringResource("Pause", table: "SettingsSearch")),
        .toggle: DisplayRepresentation(title: LocalizedStringResource("Play or Pause", table: "SettingsSearch")),
        .resume: DisplayRepresentation(title: LocalizedStringResource("Resume", table: "SettingsSearch")),
        .next: DisplayRepresentation(title: LocalizedStringResource("Next Track", table: "SettingsSearch")),
        .previous: DisplayRepresentation(title: LocalizedStringResource("Previous Track", table: "SettingsSearch")),
    ]
}

/// Voice counterpart of `PrimusePlayPauseIntent`; widgets and Control Center
/// keep the plain toggle and the target-state intent.
struct PrimusePlaybackControlIntent: AudioPlaybackIntent {
    static let title = LocalizedStringResource("Control Playback", table: "SettingsSearch")
    static let description = IntentDescription(
        LocalizedStringResource("Play, pause, or toggle Primuse playback.", table: "SettingsSearch")
    )

    @Parameter(
        title: LocalizedStringResource("Playback Action", table: "SettingsSearch"),
        default: .toggle
    )
    var action: PrimusePlaybackAction

    init() {}
    init(action: PrimusePlaybackAction) { self.action = action }

    @MainActor
    func perform() async throws -> some IntentResult {
        let bridge = PrimuseIntentBridge.shared
        switch action {
        case .play, .resume:
            // Nothing to resume: "play" starts the music library, as Siri's
            // own "play music" does.
            if await bridge.restorePlaybackSession() {
                bridge.setPlaying(true)
            } else {
                await bridge.shuffleLibrary()
            }
        case .pause:
            bridge.setPlaying(false)
        case .toggle:
            await togglePlaybackFromIntent()
        case .next:
            await performRestoringPlaybackSession { await bridge.next("PrimusePlaybackControlIntent") }
        case .previous:
            await performRestoringPlaybackSession { await bridge.previous("PrimusePlaybackControlIntent") }
        }
        return .result()
    }
}

struct PrimuseNextIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Next Track"
    static let description = IntentDescription("Skip to the next track in Primuse.")

    @MainActor
    func perform() async throws -> some IntentResult {
        await performRestoringPlaybackSession { await PrimuseIntentBridge.shared.next("PrimuseNextIntent") }
        return .result()
    }
}

struct PrimusePreviousIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Previous Track"
    static let description = IntentDescription("Go back to the previous track in Primuse.")

    @MainActor
    func perform() async throws -> some IntentResult {
        await performRestoringPlaybackSession { await PrimuseIntentBridge.shared.previous("PrimusePreviousIntent") }
        return .result()
    }
}

/// 按用户设置的秒数后退 / 前进（快捷指令入口；小组件使用带交互门控的 `PrimuseWidgetSkip*Intent`）。
struct PrimuseSkipBackwardIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Skip Back"
    static let description = IntentDescription("Go back a few seconds in the book playing in Primuse.")

    @MainActor
    func perform() async throws -> some IntentResult {
        await performRestoringPlaybackSession { PrimuseIntentBridge.shared.skipBackward() }
        return .result()
    }
}

struct PrimuseSkipForwardIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Skip Forward"
    static let description = IntentDescription("Go forward a few seconds in the book playing in Primuse.")

    @MainActor
    func perform() async throws -> some IntentResult {
        await performRestoringPlaybackSession { PrimuseIntentBridge.shared.skipForward() }
        return .result()
    }
}

/// 「继续收听」小组件点一本书: 从上次停下的地方接着播, 与书架上点「继续」同一条路。
struct PrimuseResumeSpokenWordBookIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Continue Listening"
    static let description = IntentDescription("Continue a book in Primuse from where you left off.")
    static let isDiscoverable = false

    /// `SpokenWordBook.id`。
    @Parameter(title: "Book")
    var bookID: String

    init() {}
    init(bookID: String) { self.bookID = bookID }

    /// 小组件上点的正是在听的这本书时当播放键用: 在播就暂停, 停着就接着播。
    @MainActor
    func perform() async throws -> some IntentResult {
        guard WidgetSettings.clickableInteractionEnabled() else { return .result() }
        let bridge = PrimuseIntentBridge.shared
        if !bridge.togglePlaybackIfCurrentBook(bookID) {
            _ = await bridge.resumeSpokenWordBook(bookID)
        }
        return .result()
    }
}

struct PrimusePlayListeningWidgetIntent: AudioPlaybackIntent {
    static let title = LocalizedStringResource("Play", table: "SettingsSearch")
    static let isDiscoverable = false
    @Parameter(title: "Name") var itemID: String
    @Parameter(title: "server_share_target_type") var kind: String

    init() {}
    init(itemID: String, kind: String) { self.itemID = itemID; self.kind = kind }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard WidgetSettings.clickableInteractionEnabled() else { return .result() }
        switch ListeningWidgetKind(rawValue: kind) {
        case .radio:
            // 正在播的台再点一下是停, 跟 App 电台页一样; 停不停看播放器此刻的状态, 不看小组件上的快照。
            let bridge = PrimuseIntentBridge.shared
            if !bridge.stopRadioStationIfPlaying(itemID) {
                _ = await bridge.playRadioStation(SiriMediaIdentifier.namespaced(itemID, as: "radio"))
            }
        case .podcast, .recentPodcast:
            // 正在播的这一集再点一下是暂停, 暂停着的原地接着播, 跟播放页的播放键一样。
            let bridge = PrimuseIntentBridge.shared
            if !bridge.togglePlaybackIfCurrentItem(itemID) {
                _ = await bridge.playPodcastEpisode(itemID)
            }
        case nil:
            break
        }
        return .result()
    }
}

/// 收听台「最近播放」里点一张专辑封面, 或「音乐」格: 照着小组件上那一项播。
/// 只传 `RecentAlbumEntry.id`, 专辑、最后听的那首和它属于哪种收听都由主 app
/// 从同一份 App Group 快照里查 —— 书从上次停下的地方接着听, 播客播那一集。
struct PrimusePlayRecentAlbumIntent: AudioPlaybackIntent {
    static let title = LocalizedStringResource("Play", table: "SettingsSearch")
    static let isDiscoverable = false
    @Parameter(title: "Album") var albumKey: String

    init() {}
    init(albumKey: String) { self.albumKey = albumKey }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard WidgetSettings.clickableInteractionEnabled() else { return .result() }
        _ = await PrimuseIntentBridge.shared.playRecentAlbum(albumKey)
        return .result()
    }
}

#if PRIMUSE_WIDGET_EXTENSION
/// What one of the listening desk's two tiles shows. Only the widget
/// configuration uses it, so it lives in the extension alone, as does its
/// strings table (`WidgetConfiguration.strings` in the extension's resources).
enum PrimuseListeningDeskTileContent: String, AppEnum {
    case podcast, radio, music, audiobook

    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: LocalizedStringResource("Tile Content", table: "WidgetConfiguration")
    )
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .podcast: DisplayRepresentation(title: LocalizedStringResource("Podcasts", table: "WidgetConfiguration")),
        .radio: DisplayRepresentation(title: LocalizedStringResource("Radio", table: "WidgetConfiguration")),
        .music: DisplayRepresentation(title: LocalizedStringResource("Music", table: "WidgetConfiguration")),
        .audiobook: DisplayRepresentation(title: LocalizedStringResource("Audiobooks", table: "WidgetConfiguration")),
    ]
}

/// 收听台的两格各放什么。默认左播客右电台, 跟改成可配置以前一样, 已经放在桌面上的不变样。
struct PrimuseListeningDeskConfigurationIntent: WidgetConfigurationIntent {
    static let title = LocalizedStringResource("Listening Desk", table: "WidgetConfiguration")
    static let description = IntentDescription(
        LocalizedStringResource("Choose what each tile plays.", table: "WidgetConfiguration")
    )
    static let isDiscoverable = false

    @Parameter(title: LocalizedStringResource("Leading Tile", table: "WidgetConfiguration"), default: .podcast)
    var leading: PrimuseListeningDeskTileContent

    @Parameter(title: LocalizedStringResource("Trailing Tile", table: "WidgetConfiguration"), default: .radio)
    var trailing: PrimuseListeningDeskTileContent

    init() {}
    init(leading: PrimuseListeningDeskTileContent, trailing: PrimuseListeningDeskTileContent) {
        self.leading = leading
        self.trailing = trailing
    }
}
#endif

enum PrimuseSkipDirection: String, AppEnum {
    case next, previous
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: LocalizedStringResource("Direction", table: "SettingsSearch"))
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .next: DisplayRepresentation(title: LocalizedStringResource("Next", table: "SettingsSearch")),
        .previous: DisplayRepresentation(title: LocalizedStringResource("Previous", table: "SettingsSearch"))
    ]
}

struct PrimuseSkipTrackIntent: AudioPlaybackIntent {
    static let title = LocalizedStringResource("Skip Track", table: "SettingsSearch")
    @Parameter(title: LocalizedStringResource("Direction", table: "SettingsSearch"), default: .next) var direction: PrimuseSkipDirection
    static var parameterSummary: some ParameterSummary { Summary("Play the \(\.$direction) track", table: "SettingsSearch") }

    @MainActor
    func perform() async throws -> some IntentResult {
        switch direction {
        case .next: await performRestoringPlaybackSession { await PrimuseIntentBridge.shared.next("PrimuseSkipTrackIntent") }
        case .previous: await performRestoringPlaybackSession { await PrimuseIntentBridge.shared.previous("PrimuseSkipTrackIntent") }
        }
        return .result()
    }
}

// MARK: - Like

/// 锁屏 widget / Live Activity 的喜欢按钮。
///
/// 用 `SetValueIntent` 的同款"目标状态"语义而不是纯 toggle: SwiftUI
/// `Toggle(isOn:intent:)` 会在 `perform()` 跑完前先乐观地把心填上, 所以
/// intent 必须写入一个确定的目标值。无条件取反的话, 用户连点两次就会跟
/// 乐观 UI 反相。
struct PrimuseSetLikedIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "intent_set_liked_title"
    static let description = IntentDescription("intent_set_liked_description")

    @Parameter(title: "intent_set_liked_parameter")
    var value: Bool

    init() {}
    init(value: Bool) { self.value = value }

    @MainActor
    func perform() async throws -> some IntentResult {
        await PrimuseIntentBridge.shared.setLiked(value)
        return .result()
    }
}

// MARK: - Play by name

struct PrimusePlaySongIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Song"
    static let description = IntentDescription(
        "Find a song by title (and optional artist) and play it."
    )

    /// `requestValueDialog` 让系统在没值时自己问一句;短语 "Play a song in
    /// Primuse" 本身不带参数占位,不给这句提示时 Siri 只会甩一个通用问法。
    @Parameter(
        title: "Title",
        requestValueDialog: IntentDialog("Which song? Tell Siri the song title.")
    )
    var query: String

    @Parameter(title: "Artist", description: "Optional, narrows the match if multiple songs share a title.")
    var artist: String?

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await PrimuseIntentBridge.shared.playSong(query, artist)
        return .result(dialog: IntentDialog(
            LocalizedStringResource(stringLiteral: PrimuseSongIntentDialog.text(for: outcome))
        ))
    }
}

/// 把点歌结果翻成一句给 Siri 念的话。键沿用整句英文:这份文件也编进小组件
/// 进程,那里查不到本地化表时至少还能念出一句能读懂的英文,而不是键名。
enum PrimuseSongIntentDialog {
    static func text(for outcome: PrimuseSongIntentOutcome) -> String {
        switch outcome {
        case .playing(let description):
            return description
        case .missingTitle:
            return String(localized: "Which song? Tell Siri the song title.")
        case .libraryNotReady:
            return String(localized: "Primuse is still loading your library. Try again in a moment.")
        case .libraryEmpty:
            return String(localized: "Your Primuse library is empty.")
        case .notFound:
            return String(localized: "No matching song in your library.")
        case .unavailable:
            return String(localized: "Open Primuse once, then try again.")
        }
    }
}

struct PrimusePlayPlaylistIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Playlist"
    static let description = IntentDescription("Find a playlist by name and play it.")

    @Parameter(title: "Name")
    var name: String

    /// 默认关: 已经建好的快捷指令和语音短语照旧按顺序放, 也不会多问一句。
    @Parameter(title: "Shuffle", default: false)
    var shuffle: Bool

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: "Please specify a playlist name.")))
        }
        let description = await PrimuseIntentBridge.shared.playPlaylist(trimmed, shuffle)
        guard let description else {
            return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: "No matching playlist in your library.")))
        }
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: description)))
    }
}

struct PrimuseShuffleAllIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Shuffle Library"
    static let description = IntentDescription("Shuffle the entire library and start playing.")

    @MainActor
    func perform() async throws -> some IntentResult {
        await PrimuseIntentBridge.shared.shuffleLibrary()
        return .result()
    }
}

struct PrimuseResumePlaybackIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Resume Playback"
    static let description = IntentDescription("Resume the current Primuse song or radio station.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let resumed = await PrimuseIntentBridge.shared.resumePlayback()
        let message = resumed
            ? "Resuming playback."
            : "There is no Primuse playback session to resume."
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: message)))
    }
}

struct PrimusePlayAlbumIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Album"
    static let description = IntentDescription("Find an album in Primuse and play it in track order.")

    @Parameter(title: "Album")
    var name: String

    @Parameter(title: "Artist", description: "Optional, narrows albums with the same name.")
    var artist: String?

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let description = await PrimuseIntentBridge.shared.playAlbum(name, artist) else {
            return .result(dialog: IntentDialog("No matching album in your library."))
        }
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: description)))
    }
}

struct PrimusePlayArtistIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Artist"
    static let description = IntentDescription("Find an artist in Primuse and play their songs.")

    @Parameter(title: "Artist")
    var name: String

    @Parameter(title: "Shuffle", default: false)
    var shuffle: Bool

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let description = await PrimuseIntentBridge.shared.playArtist(name, shuffle) else {
            return .result(dialog: IntentDialog("No matching artist in your library."))
        }
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: description)))
    }
}

struct PrimusePlayGenreIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Genre"
    static let description = IntentDescription("Play songs matching a genre in Primuse.")

    @Parameter(title: "Genre")
    var name: String

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let description = await PrimuseIntentBridge.shared.playGenre(name) else {
            return .result(dialog: IntentDialog("No matching genre in your library."))
        }
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: description)))
    }
}

struct PrimusePlaySongRadioIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Similar Songs"
    static let description = IntentDescription("Build a song radio from the current Primuse song.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let description = await PrimuseIntentBridge.shared.playSongRadio() else {
            return .result(dialog: IntentDialog("Play a song first, then try again."))
        }
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: description)))
    }
}

enum PrimuseIntentRepeatMode: String, AppEnum {
    case off
    case all
    case one

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Repeat Mode")
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .off: "Off",
        .all: "Repeat All",
        .one: "Repeat One",
    ]

    var playerValue: RepeatMode {
        switch self {
        case .off: .off
        case .all: .all
        case .one: .one
        }
    }
}

struct PrimuseSetRepeatModeIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Set Repeat Mode"
    static let description = IntentDescription("Change the Primuse repeat mode.")

    @Parameter(title: "Mode")
    var mode: PrimuseIntentRepeatMode

    init() {}
    init(mode: PrimuseIntentRepeatMode) { self.mode = mode }

    @MainActor
    func perform() async throws -> some IntentResult {
        PrimuseIntentBridge.shared.setRepeatMode(mode.playerValue)
        return .result()
    }
}

struct PrimuseSetPlaybackSpeedIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Set Playback Speed"
    static let description = IntentDescription("Set Primuse playback speed from 0.5 to 2 times.")

    @Parameter(title: "Speed", inclusiveRange: (0.5, 2.0))
    var speed: Double

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let effective = PrimuseIntentBridge.shared.setPlaybackSpeed(speed) else {
            return .result(dialog: IntentDialog(
                "Playback speed can't be changed in High Fidelity Direct mode."
            ))
        }
        return .result(dialog: IntentDialog(
            "Playback speed set to \(effective.formatted()) times."
        ))
    }
}

// MARK: - App Shortcuts (Siri phrases)

/// 给系统注册一组语音短语让 Siri 直接说出来。Apple 要求每个 phrase 必须含
/// `.applicationName` token, 跟 app 显示名拼起来 (例如 "用 Primuse 暂停")。
#if os(macOS) && !PRIMUSE_WIDGET_EXTENSION
struct PrimuseShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: PrimusePlaybackControlIntent(),
            phrases: [
                "\(\.$action) in \(.applicationName)",
            ],
            shortTitle: "Play / Pause",
            systemImageName: "play.fill"
        )
        AppShortcut(
            intent: PrimuseOpenSettingIntent(),
            phrases: [
                "Open \(\.$target) in \(.applicationName)",
                "Open a setting in \(.applicationName)",
            ],
            shortTitle: LocalizedStringResource("Open Setting", table: "SettingsSearch"),
            systemImageName: "gearshape"
        )
        AppShortcut(
            intent: PrimuseShuffleAllIntent(),
            phrases: [
                "Shuffle \(.applicationName)",
            ],
            shortTitle: "Shuffle",
            systemImageName: "shuffle"
        )
        AppShortcut(
            intent: PrimusePlaySongIntent(),
            phrases: [
                "Play a song in \(.applicationName)",
            ],
            shortTitle: "Play Song",
            systemImageName: "music.note"
        )
        AppShortcut(
            intent: PrimusePlayPlaylistIntent(),
            phrases: [
                "Play a playlist in \(.applicationName)",
            ],
            shortTitle: "Play Playlist",
            systemImageName: "music.note.list"
        )
        AppShortcut(
            intent: PrimusePlayRadioIntent(),
            phrases: [
                "Play \(\.$station) in \(.applicationName)",
            ],
            shortTitle: "Play Radio",
            systemImageName: "radio"
        )
        AppShortcut(
            intent: PrimusePlaySongRadioIntent(),
            phrases: [
                "Play similar songs in \(.applicationName)",
            ],
            shortTitle: "Similar Songs",
            systemImageName: "dot.radiowaves.left.and.right"
        )
        AppShortcut(
            intent: PrimuseContinueListeningIntent(),
            phrases: [
                "Continue listening to \(\.$book) in \(.applicationName)",
            ],
            shortTitle: "Continue Listening",
            systemImageName: "book"
        )
        AppShortcut(
            intent: PrimusePlayPodcastIntent(),
            phrases: [
                "Play the podcast \(\.$show) in \(.applicationName)",
            ],
            shortTitle: "Play Podcast",
            systemImageName: "antenna.radiowaves.left.and.right"
        )
        AppShortcut(
            intent: PrimuseSetSleepTimerIntent(),
            phrases: [
                "Set a sleep timer for \(\.$duration) in \(.applicationName)",
            ],
            shortTitle: "Sleep Timer",
            systemImageName: "moon.zzz"
        )
    }
}
#endif
