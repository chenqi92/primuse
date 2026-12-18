import SwiftUI
import PrimuseKit

enum LibrarySection: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case recommendations, favorites, playlists, artists, genres, albums, songs, spokenWord, folders, radio, statistics
    /// 按发行年代、年份浏览专辑。
    case releaseDate
    /// 订阅的播客。默认收起,在资料库设置里打开。
    case podcasts
    /// 环境音(白噪音、雨声…)。默认收起,第一次有了环境音时亮出来一次;没有内容时不出现。
    case ambient
    /// MV:独立 MV 与带同名 MV 的歌,排在「歌曲」旁边;没有 MV 时不出现。
    case musicVideos

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .recommendations: return "library_recommendations_title"
        case .favorites: return "library_quick_access"
        case .folders: return "library_browse_folder"
        case .statistics: return "stats_title"
        case .playlists: return "tab_playlists"
        case .artists: return "tab_artists"
        case .genres: return "tab_genres"
        case .albums: return "tab_albums"
        case .songs: return "tab_songs"
        case .spokenWord: return "tab_spoken_word"
        case .radio: return "radio_title"
        case .releaseDate: return "library_release_date_title"
        case .podcasts: return "listening_space_podcast"
        case .ambient: return "listening_space_ambient"
        case .musicVideos: return "library_music_videos_title"
        }
    }

    var icon: String {
        switch self {
        case .recommendations: return "sparkles"
        case .favorites: return LikeSymbolStyle.current.filled
        case .folders: return "folder.fill"
        case .statistics: return "chart.bar.fill"
        case .playlists: return "music.note.list"
        case .artists: return "music.mic"
        case .genres: return "tag.fill"
        case .albums: return "square.stack.fill"
        case .songs: return "music.note"
        case .spokenWord: return ListeningSpace.spokenWord.systemImage
        case .radio: return ListeningSpace.radio.systemImage
        case .releaseDate: return "calendar"
        case .podcasts: return ListeningSpace.podcast.systemImage
        case .ambient: return ListeningSpace.ambient.systemImage
        case .musicVideos: return "play.rectangle.fill"
        }
    }

    /// 电台、有声书、播客用首页顶部切换里那一类的颜色(`ListeningSpace`),两处认得出是同一个。
    @MainActor
    var color: Color {
        switch self {
        case .recommendations: return Color(red: 0.71, green: 0.48, blue: 0.40)
        case .favorites: return .pink
        case .folders: return .orange
        case .statistics: return .green
        case .playlists: return .red
        case .artists: return .pink
        case .genres: return .teal
        case .albums: return .purple
        case .songs: return .blue
        case .spokenWord: return ListeningSpace.spokenWord.glyphTileTint
        case .radio: return ListeningSpace.radio.glyphTileTint
        case .releaseDate: return .indigo
        case .podcasts: return ListeningSpace.podcast.glyphTileTint
        case .ambient: return ListeningSpace.ambient.glyphTileTint
        case .musicVideos: return .cyan
        }
    }

    var localizedTitle: String {
        switch self {
        case .recommendations: return String(localized: "library_recommendations_title")
        case .favorites: return String(localized: "library_quick_access")
        case .folders: return String(localized: "library_browse_folder")
        case .statistics: return String(localized: "stats_title")
        case .playlists: return String(localized: "tab_playlists")
        case .artists: return String(localized: "tab_artists")
        case .genres: return String(localized: "tab_genres")
        case .albums: return String(localized: "tab_albums")
        case .songs: return String(localized: "tab_songs")
        case .spokenWord: return String(localized: "tab_spoken_word")
        case .radio: return String(localized: "radio_title")
        case .releaseDate: return String(localized: "library_release_date_title")
        case .podcasts: return String(localized: "listening_space_podcast")
        case .ambient: return String(localized: "listening_space_ambient")
        case .musicVideos: return String(localized: "library_music_videos_title")
        }
    }
}

enum LibraryDisplayConfiguration {
    static let sectionOrderKey = LibrarySectionLayoutPolicy.orderKey
    static let hiddenSectionsKey = LibrarySectionLayoutPolicy.hiddenKey

    /// 资料库先是藏品本身;智能推荐与听歌统计排在最后,默认还收起来。
    static let defaultSectionOrder: [LibrarySection] = [
        .favorites,
        .songs,
        .musicVideos,
        .albums,
        .artists,
        .genres,
        .folders,
        .releaseDate,
        .playlists,
        .radio,
        .spokenWord,
        .podcasts,
        .ambient,
        .recommendations,
        .statistics,
    ]

    /// 没设过显隐时收起来的分类。推荐与排行、统计在首页都有自己的区块;Mac 首页没有
    /// 统计入口,侧栏那一行就留着。播客要订阅了才有内容,用的人打开。环境音第一次识别到
    /// 内容时亮出来一次(`revealAmbientIfNeeded`)。
    static var defaultHiddenSections: Set<LibrarySection> {
        #if os(macOS)
        [.recommendations, .podcasts, .ambient]
        #else
        [.recommendations, .statistics, .podcasts, .ambient]
        #endif
    }

    /// 播客分类上线时已经存过显隐的人:补进隐藏集合一次,别凭空多出一行。
    static let podcastsDefaultHiddenMigrationKey = "primuse.library.podcastsDefaultHidden.v1"

    static func decodeSectionOrder(_ rawValue: String) -> [LibrarySection] {
        let stored = (LibrarySectionLayoutPolicy.decodeNames(rawValue) ?? [])
            .compactMap(LibrarySection.init(rawValue:))
        return LibrarySectionLayoutPolicy.completedOrder(stored, defaultOrder: defaultSectionOrder)
    }

    static func encodeSectionOrder(_ sections: [LibrarySection]) -> String {
        LibrarySectionLayoutPolicy.encodeNames(sections.map(\.rawValue))
    }

    /// 实际收起来的分类。从没设过(空串)时是 `defaultHiddenSections`。
    static func decodeHiddenSections(_ rawValue: String) -> Set<LibrarySection> {
        LibrarySectionLayoutPolicy.hidden(
            rawValue: rawValue,
            defaultHidden: defaultHiddenSections,
            section: LibrarySection.init(rawValue:)
        )
    }

    static func encodeHiddenSections(_ sections: Set<LibrarySection>) -> String {
        LibrarySectionLayoutPolicy.encodeNames(defaultSectionOrder.filter(sections.contains).map(\.rawValue))
    }

    static func visibleSections(orderRawValue: String, hiddenRawValue: String) -> [LibrarySection] {
        let hidden = decodeHiddenSections(hiddenRawValue)
        return decodeSectionOrder(orderRawValue).filter { !hidden.contains($0) }
    }

    /// 启动时、任何界面读资料库分类之前调一次:升级前调过顺序却没关过任何分类的人,
    /// 把「全部显示」写实,默认收起的两类不会凭空消失。
    static func migrateDefaultHiddenSectionsIfNeeded() {
        LibrarySectionLayoutPolicy.migrateDefaultHiddenIfNeeded()
        LibrarySectionLayoutPolicy.hideNewSectionIfNeeded(
            LibrarySection.podcasts.rawValue,
            migrationKey: podcastsDefaultHiddenMigrationKey
        )
        // 环境音分类上线时已经存过显隐的人:先补进隐藏集合,等第一次有环境音时再亮出来。
        LibrarySectionLayoutPolicy.hideNewSectionIfNeeded(
            LibrarySection.ambient.rawValue,
            migrationKey: AmbientSoundLibrarySection.defaultHiddenMigrationKey
        )
    }

    static let podcastsRevealedForLocalFilesKey = "primuse.library.podcastsRevealedForLocalFiles.v1"

    /// 资料库里第一次有了本机的播客文件:播客分类亮出来一次。这些文件原先在有声书架上,
    /// 归到播客以后分类还收着的话,看起来就是丢了。
    static func revealPodcastsForLocalFilesIfNeeded() {
        LibrarySectionLayoutPolicy.revealSectionIfNeeded(
            LibrarySection.podcasts.rawValue,
            defaultHidden: defaultSectionOrder.filter(defaultHiddenSections.contains).map(\.rawValue),
            migrationKey: podcastsRevealedForLocalFilesKey
        )
    }

    /// 资料库里第一次识别到环境音:「环境音」分类亮出来一次。之后收起照用户的来。
    static func revealAmbientIfNeeded() {
        LibrarySectionLayoutPolicy.revealSectionIfNeeded(
            LibrarySection.ambient.rawValue,
            defaultHidden: defaultSectionOrder.filter(defaultHiddenSections.contains).map(\.rawValue),
            migrationKey: AmbientSoundLibrarySection.revealedKey
        )
    }
}

enum LibraryStartupNavigationHint {
    static let defaultsKey = "primuse.library.startupNavigation.v1"

    private struct Snapshot: Codable, Equatable {
        let sourceIDs: [String]
        let hasSpokenWord: Bool
    }

    static func showsSpokenWord(
        isReady: Bool, hasSpokenWord: Bool, enabledSourceIDs: Set<String>,
        defaults: UserDefaults = .standard
    ) -> Bool {
        if isReady { return hasSpokenWord }
        guard let data = defaults.data(forKey: defaultsKey),
              let saved = try? JSONDecoder().decode(Snapshot.self, from: data),
              Set(saved.sourceIDs) == enabledSourceIDs else { return false }
        return saved.hasSpokenWord
    }

    static func record(
        isReady: Bool, hasSpokenWord: Bool, enabledSourceIDs: Set<String>,
        defaults: UserDefaults = .standard
    ) {
        guard isReady else { return }
        let next = Snapshot(sourceIDs: enabledSourceIDs.sorted(), hasSpokenWord: hasSpokenWord)
        if let data = defaults.data(forKey: defaultsKey),
           (try? JSONDecoder().decode(Snapshot.self, from: data)) == next { return }
        guard let data = try? JSONEncoder().encode(next) else { return }
        defaults.set(data, forKey: defaultsKey)
    }
}

struct LibraryStartupPlaybackIntent: Equatable {
    let commandGeneration: UInt64
    let queueRequest: UInt64
    let playID: UUID?
}

@MainActor
@Observable
final class LibraryStartupPlaybackCoordinator {
    private enum Selection {
        case disk(PreparedQueueRequest<Song>)
        case published
    }

    struct Request: Equatable {
        let id = UUID()
        let shuffled: Bool
        let intent: LibraryStartupPlaybackIntent
        let sourceIDs: Set<String>
    }

    private(set) var pending: Request?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var isVisible = false
    @ObservationIgnored private var isActive = false

    static func intent(of player: AudioPlayerService) -> LibraryStartupPlaybackIntent {
        .init(commandGeneration: player.castingCommandGeneration,
              queueRequest: player.queueRequestToken, playID: player.playID)
    }

    func setContext(isVisible: Bool, isActive: Bool) {
        self.isVisible = isVisible
        self.isActive = isActive
        if !isVisible || !isActive { cancel() }
    }

    func cancel() {
        guard pending != nil else { return }
        pending = nil
        task?.cancel()
        task = nil
    }

    func cancelIfSuperseded(by intent: LibraryStartupPlaybackIntent) {
        if let pending, pending.intent != intent { cancel() }
    }

    func start(
        shuffled: Bool, library: MusicLibrary, player: AudioPlayerService,
        sourceIDs: Set<String>, startingWith firstID: String? = nil,
        currentSourceIDs: @escaping @MainActor () -> Set<String>
    ) {
        guard isVisible, isActive else { return }
        player.registerPlayIntent()
        let started = ContinuousClock.now
        request(
            shuffled: shuffled, intent: Self.intent(of: player), sourceIDs: sourceIDs,
            prepare: { () -> Selection? in
                while !library.isReady && !Task.isCancelled {
                    let preference = shuffled ? player.playbackSettings.shufflePreference : .uniform
                    guard let page = await library.prepareStartupPlayback(shuffled: shuffled, startingWith: firstID,
                        sourceIDs: sourceIDs, preference: preference,
                        localPlayCounts: preference == .uniform ? [:] : ShufflePlayCountStore.shared.localPlayCounts())
                    else { break }
                    if !shuffled || preference == player.playbackSettings.shufflePreference { return .disk(page) }
                }
                return await library.whenReady(timeout: .seconds(60)) ? .published : nil
            },
            currentIntent: { Self.intent(of: player) }, currentSourceIDs: currentSourceIDs
        ) { selection in
            if case .disk(let queue) = selection, !library.isReady {
                guard !queue.items.isEmpty else { return }
                plog("🎶 Startup queue window=\(queue.items.count) shuffled=\(shuffled) prepare=\(started.duration(to: .now))")
                player.shuffleEnabled = false
                await player.play(prepared: queue)
            } else {
                var ids = await Self.wholeLibraryPlaybackIDs(library: library)
                if let firstID { ids.insert(firstID, at: 0) }
                guard !ids.isEmpty else { return }
                let order: LargeQueueRequestOrder = shuffled ? .shuffled : .asGiven
                player.shuffleEnabled = false
                await player.play(queueIDs: ids, order: firstID != nil ? .shuffledAfterStart : order, startsAtChosenSong: firstID != nil)
            }
        }
    }

    /// 「播放全部 / 随机播放全部」交给播放器的整库 id。目录可读时从目录流式取(可播放的音乐、
    /// 不含不喜欢的,库内顺序;不可播放的那些播放器本来也会按 `playableOnly` 挑掉),
    /// 读失败或目录不可读时照旧用内存模型的 `musicSongIDsExcludingDisliked`。
    static func wholeLibraryPlaybackIDs(library: MusicLibrary) async -> [String] {
        if let host = library.catalogHost, host.revisions.isReadable {
            do {
                return try await host.reader.playbackSongIDs(excluding: library.dislikedSongIDs)
            } catch {
                plog("🎶 catalog whole-library ids failed (\(error))")
            }
        }
        return []
    }

    func request<Selection>(
        shuffled: Bool, intent: LibraryStartupPlaybackIntent, sourceIDs: Set<String>,
        prepare: @escaping @MainActor () async -> Selection?,
        currentIntent: @escaping @MainActor () -> LibraryStartupPlaybackIntent,
        currentSourceIDs: @escaping @MainActor () -> Set<String>,
        play: @escaping @MainActor (Selection) async -> Void
    ) {
        cancel()
        guard isVisible, isActive else { return }
        let request = Request(shuffled: shuffled, intent: intent, sourceIDs: sourceIDs)
        pending = request
        task = Task { [weak self] in
            let selection = await prepare()
            guard let self, self.pending?.id == request.id else { return }
            guard let selection, !Task.isCancelled, self.isVisible, self.isActive,
                  currentIntent() == request.intent, currentSourceIDs() == request.sourceIDs else {
                self.cancel()
                return
            }
            // Consume before invoking playback; its own intent changes must not cancel the accepted action.
            self.pending = nil
            self.task = nil
            await play(selection)
        }
    }
}

struct LibraryStartupPlaybackControls: View {
    let coordinator: LibraryStartupPlaybackCoordinator
    let play: (Bool) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button { play(false) } label: {
                Label("play_all", systemImage: "play.fill").frame(maxWidth: .infinity)
            }
            .accessibilityIdentifier("library.startup.playAll")
            Button { play(true) } label: {
                Label("shuffle_all", systemImage: "shuffle").frame(maxWidth: .infinity)
            }
            .accessibilityIdentifier("library.startup.shuffleAll")
        }
        .buttonStyle(.bordered)
        .disabled(coordinator.pending != nil)
    }
}

struct LibraryStartupPlaybackFeedback: View {
    let coordinator: LibraryStartupPlaybackCoordinator

    var body: some View {
        if coordinator.pending != nil {
            HStack(spacing: 12) {
                ProgressView()
                Button("cancel") { coordinator.cancel() }
                    .accessibilityIdentifier("library.startup.cancelPlay")
            }
        }
    }
}

/// 仅在开启主动离线模式（全局或部分单源）时于资料库顶部浮现的轻量状态条，平时零占位。
struct LibraryOfflineModeBanner: View {
    var horizontalInset: CGFloat = 14

    @Environment(SourceManager.self) private var sourceManager

    var body: some View {
        if sourceManager.hasActiveManualOfflineMode {
            let isGlobal = sourceManager.isGlobalOfflineMode
            let partialCount = sourceManager.activeManualOfflineSourceCount
            HStack(spacing: 8) {
                Image(systemName: "wifi.slash")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(
                    isGlobal
                        ? String(localized: "offline_mode_banner_global")
                        : String(format: String(localized: "offline_mode_banner_partial_format"), partialCount)
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                Spacer(minLength: 8)
                Button(LocalizedStringKey(isGlobal ? "offline_mode_turn_off_short" : "offline_mode_restore_all_short")) {
                    sourceManager.clearAllManualOfflineModes()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.horizontal, horizontalInset)
            .padding(.top, 4)
            .padding(.bottom, 2)
            .accessibilityIdentifier("library.offlineMode.banner")
        }
    }
}

/// 资料库分类入口的图标画法。「彩色」是白色符号压在各分类自己颜色的方块上;「简洁」去掉方块,
/// 符号统一跟主题色、能填充的用填充版,像系统音乐、图书 App 的资料库列表。
enum LibraryIconStyle: String, CaseIterable, Identifiable, Sendable {
    case colorful, simple

    /// 跟资料库分类的顺序、显隐一起经 iCloud 同步。
    static let storageKey = "primuse.library.iconStyle.v1"

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .colorful: return String(localized: "library_icon_style_colorful")
        case .simple: return String(localized: "library_icon_style_simple")
        }
    }
}

/// 资料库分类的图标,两种画法共用一个尺寸格子,切换样式时标题不挪位置。
struct LibrarySectionGlyph: View {
    let section: LibrarySection
    let style: LibraryIconStyle
    var side: CGFloat = 40

    var body: some View {
        switch style {
        case .colorful:
            Image(systemName: section.icon)
                .font(.system(size: side * 0.425, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: side, height: side)
                .background(section.color.gradient, in: RoundedRectangle(cornerRadius: side / 4, style: .continuous))
        case .simple:
            // 电台、有声书、播客在这里也用主题色:一列图标颜色一致才是「简洁」,
            // 它们自己的颜色仍用在首页顶部切换、小组件和播放页。
            Image(systemName: section.icon)
                .symbolVariant(.fill)
                .font(.system(size: side * 0.55, weight: .medium))
                .foregroundStyle(.tint)
                .frame(width: side, height: side)
        }
    }
}

private struct LibraryStackRegistersCollectionDetailsKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// 资料库导航栈已经在根上登记了流派、智能歌单的详情。流派页、歌单页就不再自己登记，
    /// 免得同一种值在一条栈里登记两次；单独挂出来的地方（iPad 侧栏、Mac）照旧自己登记。
    var libraryStackRegistersCollectionDetails: Bool {
        get { self[LibraryStackRegistersCollectionDetailsKey.self] }
        set { self[LibraryStackRegistersCollectionDetailsKey.self] = newValue }
    }
}

#if DEBUG
/// 编译机上无人值守取证用：往资料库某一页的导航栈里推一个值、或退一层。
/// 推入走的是和点卡片一样的值导航，转场源在屏幕上时就是缩放转场。
@MainActor
enum LibraryDebugNavigation {
    enum Target {
        case album(Album)
        case genre(LibraryGenre)
        case smartPlaylist(SmartPlaylist)
    }

    struct Request {
        let section: LibrarySection
        /// nil 表示退一层。
        let target: Target?
    }

    static let notification = Notification.Name("primuse.debug.libraryNavigation")

    static func push(_ album: Album, in section: LibrarySection) {
        post(Request(section: section, target: .album(album)))
    }

    static func push(_ genre: LibraryGenre, in section: LibrarySection) {
        post(Request(section: section, target: .genre(genre)))
    }

    static func push(_ smartPlaylist: SmartPlaylist, in section: LibrarySection) {
        post(Request(section: section, target: .smartPlaylist(smartPlaylist)))
    }

    static func pop(in section: LibrarySection) {
        post(Request(section: section, target: nil))
    }

    private static func post(_ request: Request) {
        NotificationCenter.default.post(name: notification, object: request)
    }
}
#endif

enum LibraryDeepLink: Equatable, Sendable {
    case root
    case section(LibrarySection)
    case album(Album)
    case artist(Artist)
    case playlist(Playlist)
    case song(String)
}

extension EnvironmentValues {
    /// 根视图切到资料库、推到这个详情页。迷你条长按菜单的「前往专辑」「前往艺人」用;
    /// 没注入时为 nil,菜单里就不给这两项。
    @Entry var openLibraryDestination: (@MainActor (LibraryDeepLink) -> Void)? = nil
}

typealias LibraryPinKind = QuickAccessPinKind
typealias LibraryPinReference = QuickAccessPinReference

enum LibraryPinStorage {
    static let defaultsKey = "primuse.library.quickAccess.v1"
    static let likedSongsPin = LibraryPinReference(
        kind: .playlist,
        itemID: MusicLibrary.likedSongsPlaylistID
    )

    static func decode(_ rawValue: String) -> [LibraryPinReference] {
        QuickAccessPinStorageCodec.decode(rawValue, defaultPins: [likedSongsPin])
    }

    static func encode(_ pins: [LibraryPinReference]) -> String {
        QuickAccessPinStorageCodec.encode(pins)
    }

    /// Artist IDs changed key once (case/width/diacritic folding). A pinned
    /// artist follows its new ID; the legacy pin is kept so nothing the user
    /// chose disappears.
    @discardableResult
    static func migrateArtistIdentities(
        renames: [String: String],
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard !renames.isEmpty else { return false }
        let rawValue = defaults.string(forKey: defaultsKey) ?? ""
        guard !rawValue.isEmpty else { return false }
        let pins = decode(rawValue)
        var existingArtistIDs = Set(
            pins.filter { $0.kind == .artist }.map(\.itemID)
        )

        var updated: [LibraryPinReference] = []
        updated.reserveCapacity(pins.count)
        var changed = false
        for pin in pins {
            updated.append(pin)
            guard pin.kind == .artist,
                  let currentID = renames[pin.itemID],
                  !existingArtistIDs.contains(currentID) else { continue }
            existingArtistIDs.insert(currentID)
            updated.append(LibraryPinReference(kind: .artist, itemID: currentID))
            changed = true
        }
        guard changed else { return false }
        defaults.set(encode(updated), forKey: defaultsKey)
        return true
    }
}

private enum LibraryPodcastCover: Identifiable {
    case subscription(PodcastShow)
    case libraryEpisode(Song)

    var id: String {
        switch self {
        case .subscription(let show): "subscription:" + show.id
        case .libraryEpisode(let song): "episode:" + song.id
        }
    }
}

struct LibraryHubStartupPreview: Codable {
    struct Scope: Codable, Equatable {
        let sources: Set<String>
        let artistMode: String
        let hidesSingleOnlyAlbumArtists: Bool
    }

    static let storageKey = "primuse.library.hubPreview.v2"
    let scope: Scope
    let stamp: MusicLibrary.PresentationCacheStamp
    let counts: [String: Int]
    let chapters: Int
    let coverSongIDs: [String: [String]] // crash-pattern: allow song-id-collection-property bounded up to 3 preview cover song IDs per LibrarySection

    static func decode(_ data: Data?, scope: Scope, stamp: MusicLibrary.PresentationCacheStamp) -> Self? {
        guard let data, data.count <= 64 * 1024,
              let saved = try? PropertyListDecoder().decode(Self.self, from: data),
              saved.scope == scope, saved.stamp == stamp else { return nil }
        return saved
    }

    func encoded() -> Data? {
        guard let data = try? PropertyListEncoder().encode(self), data.count <= 64 * 1024 else { return nil }
        return data
    }
}

@MainActor
private final class LibraryArtworkPreviewSessionStore {
    private struct InFlight {
        let build: SessionStableSnapshotBuild
        let task: Task<LibraryArtworkPreviewSelection, Never>
    }

    static let shared = LibraryArtworkPreviewSessionStore()

    private var cache = SessionStableSnapshotCache<LibraryArtworkPreviewSelection>()
    private var inFlight: InFlight?

    func cachedSelection(for revision: String) -> LibraryArtworkPreviewSelection? {
        cache.cachedValue(for: revision)
    }

    func invalidateForManualRefresh() {
        cache.invalidateForManualRefresh()
        inFlight?.task.cancel()
    }

    func selection(
        for revision: String,
        build: @escaping @Sendable (String) -> LibraryArtworkPreviewSelection
    ) async -> LibraryArtworkPreviewSelection? {
        if let cached = cache.cachedValue(for: revision) {
            return cached
        }

        let operation: InFlight
        if let current = inFlight,
           current.build.revision == revision,
           cache.isCurrentBuild(current.build) {
            operation = current
        } else if let current = inFlight {
            current.task.cancel()
            _ = await current.task.value
            guard !Task.isCancelled else { return nil }
            if inFlight?.build == current.build {
                inFlight = nil
            }
            return await selection(for: revision, build: build)
        } else {
            let buildContext = cache.beginBuild(for: revision)
            operation = InFlight(
                build: buildContext,
                task: Task.detached(priority: .utility) {
                    build(buildContext.randomSeed)
                }
            )
            inFlight = operation
        }

        let value = await operation.task.value
        let accepted = value.revision == revision && cache.commit(value, for: operation.build)
        if inFlight?.build == operation.build {
            inFlight = nil
        }
        if accepted { return value }
        return cache.cachedValue(for: revision)
    }
}

/// 资料库浏览区的一段: 要么是整幅的「快速访问」货架, 要么是一串等高的分类入口。
private struct LibraryBrowseRun: Identifiable {
    let id: String
    let isQuickAccess: Bool
    let sections: [LibrarySection]
}

struct LibraryView: View {
    @Environment(SourcesStore.self) private var startupSourcesStore
    @Environment(SourceManager.self) private var sourceManager
    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(RadioStationsStore.self) private var radioStationsStore
    #if os(iOS)
    @Environment(\.appNavigationMode) private var appNavigationMode
    @Environment(\.minimalSelectSection) private var minimalSelectSection
    @Environment(\.minimalPageSwitchMotion) private var pageSwitchMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @AppStorage(HomeFilterBarConfiguration.showsLibrarySectionsKey) private var showsStandardSectionTabs = false
    #if os(iOS)
    @Environment(\.pmVerticalBarEdge) private var libraryVerticalBarEdge
    #endif
    @State private var sectionHasBatchSelection = false
    @Environment(\.openLibraryDestination) private var openLibraryDestination
    @Environment(\.pmHeightClass) private var heightClass
    /// 极简导航没有首页:「开始听」那一行卡片放在「歌曲」页顶上,可在界面编辑里关。
    @AppStorage(ListeningIntentService.minimalSongsVisibilityKey) private var showsMinimalStartListening = true
    @AppStorage(LibrarySectionPagingPolicy.storageKey) private var sectionSwipeEnabled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #endif
    @Binding private var deepLink: LibraryDeepLink?
    private let rootSection: LibrarySection?
    private let targetMinimalSection: LibrarySection?
    private let onActiveSectionChange: (LibrarySection?) -> Void
    @State private var navigationPath = NavigationPath()
    @State private var activeSection: LibrarySection?
    /// 资料库这一层导航栈的 zoom 命名空间。
    @Namespace private var libraryZoomNamespace
    @State private var songLocationRequest: SongLibraryLocationRequest?
    @State private var didRestorePersistedPage = false
    @State private var showQuickAccessEditor = false
    @AppStorage("primuse.navigation.libraryPage.v1")
    private var persistedPageID = ""
    @AppStorage(LibraryIconStyle.storageKey)
    private var iconStyle = LibraryIconStyle.colorful
    @AppStorage(LibraryPinStorage.defaultsKey)
    private var quickAccessRawValue = ""
    @AppStorage(HomeFolderPinStorage.key)
    private var folderPinsRawValue = ""
    /// 收藏的目录要靠目录索引才对得上标题与封面；只在收藏了目录时才建。
    @State private var favoriteFolderModel = HomeDiscoveryModel()
    @AppStorage(LibraryDisplayConfiguration.sectionOrderKey)
    private var sectionOrderRawValue = ""
    @AppStorage(LibraryDisplayConfiguration.hiddenSectionsKey)
    private var hiddenSectionsRawValue = ""
    @AppStorage(QuickAccessCoverStyle.storageKey) private var quickAccessCoverStyle = QuickAccessCoverStyle.automatic
    @AppStorage(ArtistBrowseMode.storageKey)
    private var artistBrowseModeRaw = ArtistBrowseMode.allArtists.rawValue
    @AppStorage(AlbumArtistReleaseFilter.storageKey)
    private var hidesSingleOnlyAlbumArtists = false
    @State private var artworkPreviewSelection = LibraryArtworkPreviewSelection()
    /// 上一次真正挑完封面预览的时刻, 给资料库内容驱动的重挑做节流。
    @State private var artworkPreviewBuiltAt: Date?
    @State private var startupPreview: LibraryHubStartupPreview?
    @State private var startupCoverSongs: [String: Song] = [:] // crash-pattern: allow library-array-property bounded up to 3 startup preview cover songs per LibrarySection
    /// 歌曲模型不在内存里时 MV、有声书、环境音入口上的头三首(从曲库目录读,见 `LibraryHubReleased`)。
    @State private var releasedTileSongs: [LibrarySection: [Song]] = [:]
    /// 最后一次答出的收藏区显示顺序(模型在内存里现算,不在时从曲库目录对;此刻答不了时照它摆,见 `shownPins`)。
    @State private var lastVisiblePins: [LibraryPinReference]?
    @AppStorage(LibraryHubStartupPreview.storageKey) private var hubPreviewData: Data?

    private var hubScope: LibraryHubStartupPreview.Scope {
        .init(sources: Set(startupSourcesStore.sources.filter(\.isEnabled).map(\.id)),
              artistMode: artistBrowseModeRaw, hidesSingleOnlyAlbumArtists: hidesSingleOnlyAlbumArtists)
    }

    private var currentStartupPreview: LibraryHubStartupPreview? {
        guard !hubIsLive, startupPreview?.scope == hubScope else { return nil }
        return startupPreview
    }

    /// 入口此刻按真的数画(6c 单元 4 U3):模型在内存里,或者模型放掉了而曲库目录的计数读到了。
    /// 第一次发布之前(还没装过)照旧画启动时存下的那份。
    private var hubIsLive: Bool {
        (library.isUsable && catalogHubCounts != nil) || (library.catalogHost == nil && library.isReady)
    }

    /// 模型放掉时入口上各分类的数,从曲库目录的计数来;答不了的为 nil(显示存下的数或「—」)。
    private func releasedCount(_ section: LibrarySection) -> Int? {
        guard let counts = catalogHubCounts else { return nil }
        switch section {
        case .folders: return counts.visibleSongCount
        case .songs: return counts.music
        case .albums: return counts.albums
        case .artists:
            if ArtistBrowseMode.resolved(artistBrowseModeRaw) == .allArtists { return counts.artists }
            return AlbumArtistCatalogCount.current(in: library, hidingSingleOnly: hidesSingleOnlyAlbumArtists)
        case .genres: return counts.genres
        case .playlists: return listedPlaylistCount
        case .ambient: return counts.ambient
        case .musicVideos: return counts.musicVideos
        default: return nil
        }
    }

    private var regularPlaylists: [Playlist] {
        library.playlistsForDisplay.filter { $0.id != MusicLibrary.likedSongsPlaylistID }
    }
    /// 入口的数量与封面拼图不算藏起来的歌单(#589);收藏区照常认全部。
    private var listedPlaylistCount: Int { PlaylistHiddenState.shared.visible(regularPlaylists).count + PlaylistHiddenState.shared.visible(library.smartPlaylists).count }
    private var catalogHubCounts: LibraryHubCatalogCounts? {
        LibraryHubCatalogCountsModel.shared(for: library)?.readableCounts
    }
    private var visibleSongCount: Int { catalogHubCounts?.visibleSongCount ?? library.catalogVisibleSongCount() }
    private var musicSongCount: Int { catalogHubCounts?.music ?? library.catalogMusicSongCount() }
    private var albumCount: Int { catalogHubCounts?.albums ?? library.catalogAlbumCount() }
    private var artistCount: Int { releasedCount(.artists) ?? library.catalogArtistCount() }
    private var genreCount: Int { catalogHubCounts?.genres ?? 0 }
    private var ambientCount: Int { catalogHubCounts?.ambient ?? 0 }
    private var hasContent: Bool {
        visibleSongCount > 0
            || albumCount > 0
            || artistCount > 0
            || !regularPlaylists.isEmpty
            || !library.smartPlaylists.isEmpty
            || !radioStationsStore.stations.isEmpty
    }
    /// 收藏区的显示顺序（见 `FavoriteCollectionStore`），已经去掉对不上的。模型不在内存里时从曲库目录对(U3c,
    /// `LibraryHubPins`),有一项此刻答不了时为 nil。
    private var visiblePins: [LibraryPinReference]? {
        _ = quickAccessRawValue
        _ = folderPinsRawValue
        return LibraryHubPins.visible(library: library, playlists: regularPlaylists, folderIndex: favoriteFolderModel.index)
    }
    /// 收藏区此刻按哪一份摆:答得出就用此刻的(模型在内存里现算,不在时从曲库目录对,U3c),答不了时用最后一次答出的。
    private var shownPins: [LibraryPinReference]? {
        visiblePins ?? lastVisiblePins
    }
    /// 资料库首页的收藏货架只摆前面这些，其余在「查看全部」里。
    private var shelfPins: [LibraryPinReference] {
        Array((shownPins ?? []).prefix(usesMinimalSectionControls ? 12 : 20))
    }
    /// 放掉之后曲库目录读不了而货架还要整库(书的收藏、没有目录索引时目录的收藏、一次都没答出过时):入口占用模型直到它回来。
    private var shelfNeedsTheSongModel: Bool {
        guard !library.isReady, visibleLibrarySections.contains(.favorites), library.readableCatalogReader == nil else { return false }
        guard let pins = lastVisiblePins else { return true }
        return pins.contains { $0.kind == .book || ($0.kind == .folder && favoriteFolderModel.index == nil) }
    }
    /// 「专辑艺术家」列法放掉之后按 U4b 的目录列表数人、挑头像(U3c);只看完整专辑的那一种按 RC-b 的名单(C1),发行类别
    /// 还没算齐、目录读不了时入口占用模型(`LibraryHubArtistTile`)。
    private var artistTileNeedsTheSongModel: Bool {
        !library.isReady && visibleLibrarySections.contains(.artists)
            && LibraryHubArtistTile.needsTheSongModel(library, modeRawValue: artistBrowseModeRaw, hidingSingleOnly: hidesSingleOnlyAlbumArtists)
    }
    private var hasFolderFavorites: Bool {
        !FavoriteCollectionStore.collectedFolderIDs(in: folderPinsRawValue).isEmpty
    }
    private var likedPlaylist: Playlist {
        library.playlistsForDisplay.first(where: { $0.id == MusicLibrary.likedSongsPlaylistID })
            ?? Playlist(
                id: MusicLibrary.likedSongsPlaylistID,
                name: String(localized: "playlist_liked_name")
            )
    }
    private var visibleLibrarySections: [LibrarySection] {
        LibraryDisplayConfiguration.visibleSections(
            orderRawValue: sectionOrderRawValue,
            hiddenRawValue: hiddenSectionsRawValue
        )
        // 「有声内容」只在真的有的时候出现: 绝大多数曲库一本有声书也没有,
        // 给它们摆一个永远空着的入口是噪音。
        .filter { $0 != .spokenWord || LibraryStartupNavigationHint.showsSpokenWord(
            isReady: hubIsLive, hasSpokenWord: library.hasSpokenWordContent,
            enabledSourceIDs: Set(startupSourcesStore.sources.filter(\.isEnabled).map(\.id))
        ) }
        // 「环境音」同样只在真有环境音时出现。
        .filter { $0 != .ambient || library.hasAmbientContent || (currentStartupPreview?.counts[$0.rawValue] ?? 0) > 0 }
        // 「MV」也是:曲库里一个 MV 都没有就不摆这个入口。
        .filter { $0 != .musicVideos || library.hasMusicVideoContent || (currentStartupPreview?.counts[$0.rawValue] ?? 0) > 0 }
    }
    private var artworkPreviewRevision: String {
        [
            String(library.visibleSongCollectionRevision),
            String(library.spokenWordClassificationRevision),
            String(library.ambientContentRevision),
            String(library.albumArtworkLookupRevision),
            String(library.sourceSyncCompletionRevision),
            String(library.playlistCollectionRevision),
            radioStationsStore.artworkRevision,
            artworkPreviewUserRevision,
        ].joined(separator: "#")
    }
    /// 用户操作和目录重新分组完成后直接重挑，扫描与回填仍然节流。
    private var artworkPreviewUserRevision: String {
        "\(library.artworkOverrideRevision)#\(quickAccessRawValue)#\(LibraryFavoritesStore.shared.revision)#\(artistBrowseModeRaw)#\(hidesSingleOnlyAlbumArtists)#\(PlaylistHiddenState.shared.revision)#\(library.catalogHost?.revisions.everything ?? 0)"
    }

    init(
        deepLink: Binding<LibraryDeepLink?> = .constant(nil),
        rootSection: LibrarySection? = nil,
        targetMinimalSection: LibrarySection? = nil,
        onActiveSectionChange: @escaping (LibrarySection?) -> Void = { _ in }
    ) {
        self._deepLink = deepLink; self.rootSection = rootSection; self.targetMinimalSection = targetMinimalSection; self.onActiveSectionChange = onActiveSectionChange
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            rootContent
            #if os(iOS)
            .minimalSafeAreaBar(edge: .top) {
                VStack(spacing: 0) {
                    if rootSection != nil {
                        LibraryOfflineModeBanner()
                    }
                    standardSectionTabs(selection: rootSection)
                }
            }
            .overlay { sectionRail(selection: rootSection) }
            #endif
            .navigationTitle(rootSection?.title ?? "library_title")
            .toolbarTitleDisplayMode(.inlineLarge)
            .pmVerticalBarTitleEdge()
            #if os(iOS)
            .minimalNavigationRoot()
            #endif
            .navigationDestination(for: LibrarySection.self) { section in
                sectionDestination(section)
            }
            .navigationDestination(for: Album.self) { album in
                readyContent(readiness: LibraryStackDetail.album.readiness) {
                    AlbumDetailView(album: album)
                        .mediaZoomDestination(.album, id: album.id)
                }
                .onAppear {
                    persistedPageID = "album:\(album.id)"
                }
            }
            .navigationDestination(for: Artist.self) { artist in
                readyContent(readiness: LibraryStackDetail.artist.readiness) {
                    ArtistDetailView(artist: artist)
                        .mediaZoomDestination(.artist, id: artist.id)
                }
                .onAppear {
                    persistedPageID = "artist:\(artist.id)"
                }
            }
            .navigationDestination(for: Playlist.self) { playlist in
                readyContent(readiness: LibraryStackDetail.playlist.readiness) {
                    PlaylistDetailView(playlist: playlist)
                        .mediaZoomDestination(.playlist, id: playlist.id)
                }
                .onAppear {
                    persistedPageID = "playlist:\(playlist.id)"
                }
            }
            // 流派、智能歌单的详情也登记在栈根上（分类页里的那份让出来，见
            // `libraryStackRegistersCollectionDetails`）。登记在分类页里面时，极简模式下点流派
            // 卡片没有反应，经典模式下能进；专辑、艺人、歌单一直登记在这里，两种模式都正常。
            .navigationDestination(for: LibraryGenre.self) { genre in
                GenreDetailView(genre: genre).mediaZoomDestination(.genre, id: genre.id)
            }
            .navigationDestination(for: SmartPlaylist.self) { smart in
                SmartPlaylistDetailView(smartPlaylistID: smart.id).mediaZoomDestination(.smartPlaylist, id: smart.id)
            }
            .onAppear {
                if deepLink == nil, rootSection == nil {
                    restorePersistedPageIfNeeded()
                } else {
                    applyDeepLink(deepLink)
                }
            }
            .onChange(of: deepLink) { _, newValue in
                applyDeepLink(newValue)
            }
            .onChange(of: targetMinimalSection) { _, target in
                #if os(iOS)
                guard appNavigationMode == .minimal, rootSection == nil, deepLink == nil,
                      didRestorePersistedPage, let target, activeSection != target else { return }
                applyDeepLink(.section(target))
                #endif
            }
            .onChange(of: library.isUsable) { _, usable in
                guard usable, rootSection == nil, deepLink == nil else { return }
                restorePersistedPageIfNeeded()
            }
            #if DEBUG
            .onReceive(NotificationCenter.default.publisher(for: LibraryDebugNavigation.notification)) { note in
                // 经典外观只有一个资料库栈(rootSection 为 nil);顶部 tab 外壳里每个分类各有一个,只认点名的那个。
                guard let request = note.object as? LibraryDebugNavigation.Request,
                      rootSection == nil || rootSection == request.section else { return }
                // 流派、智能歌单的详情登记在栈根上，和点卡片走同一条值导航。
                switch request.target {
                case .album(let album): navigationPath.append(album)
                case .genre(let genre): navigationPath.append(genre)
                case .smartPlaylist(let smart): navigationPath.append(smart)
                case nil: if !navigationPath.isEmpty { navigationPath.removeLast() }
                }
            }
            #endif
            .onChange(of: navigationPath.count) { _, count in
                if didRestorePersistedPage && count == 0 {
                    persistedPageID = ""; activeSection = nil; onActiveSectionChange(nil)
                }
            }
            .sheet(isPresented: $showQuickAccessEditor) {
                FavoriteCollectionEditor()
                    .environment(favoriteFolderModel)
            }
        }
        #if os(iOS)
        .onPreferenceChange(SongBatchSelectionActivePreferenceKey.self) { sectionHasBatchSelection = $0 }
        #endif
        .mediaZoomNamespace(libraryZoomNamespace)
    }

    @ViewBuilder
    private var rootContent: some View {
        if let rootSection {
            sectionPage(rootSection)
        } else {
            if !hubIsLive || hasContent || library.upgradeMigrationState.showsProgressUI {
                libraryHub
            } else {
                emptyLibraryState
            }
        }
    }

    @ViewBuilder
    private func readyContent<Content: View>(
        section: LibrarySection? = nil,
        readiness: LibraryPageReadiness? = nil,
        @ViewBuilder _ content: @escaping () -> Content
    ) -> some View {
        #if os(iOS)
        LibraryReadyContent(startupSection: section, readiness: readiness, content: content)
        #else
        content()
        #endif
    }

    private func sectionPage(_ section: LibrarySection) -> some View {
        Group {
            #if os(iOS)
            sectionSwipePage(section)
                .gesture(standardSectionSwipe(selection: section))
            #else
            destination(for: section)
            #endif
        }
        .environment(\.libraryStackRegistersCollectionDetails, true)
    }

    private func sectionDestination(_ section: LibrarySection) -> some View {
        sectionPage(section)
            #if os(iOS)
            .environment(\.librarySectionRailActive, sectionRailEdge != nil)
            .pageSwitchEntryNudge(page: appNavigationMode == .standard ? .librarySection(section) : nil)
            .minimalSafeAreaBar(edge: .top) {
                VStack(spacing: 0) {
                    LibraryOfflineModeBanner()
                    standardSectionTabs(selection: section)
                }
            }
            // 挂在轻推外面:换分类时竖栏里的分类和顶上那排页签一样不跟着页面挪。
            .overlay { sectionRail(selection: section) }
            #endif
            .navigationTitle(section.title)
            .toolbarTitleDisplayMode(.inline)
            #if os(iOS)
            .minimalNavigationRoot(page: .librarySection(section))
            .navigationBarBackButtonHidden(appNavigationMode == .minimal)
            #endif
            .onAppear {
                #if os(iOS)
                if appNavigationMode == .minimal, let current = activeSection, current != section { return }
                #endif
                activeSection = section; persistedPageID = "section:\(section.rawValue)"; onActiveSectionChange(section)
                #if os(iOS) && DEBUG
                LibrarySectionSwitchTrace.mark("page appear")
                #endif
            }
    }

    #if os(iOS)
    /// 极简导航的音乐分类支持跟手翻页，iPad 的分类通过侧栏切换。
    private func swipeableSections(containing section: LibrarySection) -> [LibrarySection] {
        guard sectionSwipeEnabled, appNavigationMode == .minimal, rootSection == nil,
              UIDevice.current.userInterfaceIdiom == .phone else { return [] }
        let sections = MinimalNavigationPolicy.musicSections(visibleSections: visibleLibrarySections)
        return sections.count > 1 && sections.contains(section) ? sections : []
    }

    /// 分类页外面套一层横滑翻页；用不上时手势停用。
    ///
    /// 导航栈原地换页（点顶上的分类、横滑翻过去）时沿用栈里这一格的视图，这一层跟着留下来，不再按分类
    /// 换身份；里面的每一页按分类区分（见 `LibrarySectionSwipeContainer`）：换到别的分类时那一页是新建的，
    /// 横滑翻过去的那一页就是拖动时已经挂在旁边的那一个，换栈以后接着用，不再重建。
    private func sectionSwipePage(_ section: LibrarySection) -> some View {
        let sections = swipeableSections(containing: section)
        return LibrarySectionSwipeContainer(
            section: section,
            enabled: !sections.isEmpty,
            // 歌曲、专辑、艺人页右缘有字母条。
            excludesTrailingEdge: section == .songs || section == .albums || section == .artists,
            neighbor: { from, forward in
                LibrarySectionPagingPolicy.neighbor(in: sections, of: from, forward: forward)
            },
            onCommit: { next in pageToSection(next) }
        ) { page in
            sectionSwipeContent(page)
        }
    }

    /// 横滑容器里的一页：原位的那一页和拖动时挂在旁边的相邻分类都是这样建的。
    private func sectionSwipeContent(_ section: LibrarySection) -> some View {
        readyContent(section: section) {
            destination(for: section)
                .pmPageSwap(isActive: appNavigationMode == .minimal)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }

    /// 横滑翻到相邻分类：和点顶上的分类一样换掉导航栈里这一页，只是不要导航栈自己的推入动画
    /// （相邻那一页已经跟着手指滑到原位，换栈以后接着用它）。顶上的分类行从上一格把下划线滑过去。
    ///
    /// 报当前分类也放在这个不带动画的事务里，不另包 `withAnimation`：同一拍里的导航栈换页不能被带上动画，
    /// 页面已经停在原位，不能再动一次。
    private func pageToSection(_ next: LibrarySection) {
        #if DEBUG
        LibrarySectionSwitchTrace.begin(next.rawValue)
        #endif
        didRestorePersistedPage = true
        persistedPageID = "section:\(next.rawValue)"
        var path = NavigationPath()
        path.append(next)
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { activeSection = next; navigationPath = path; onActiveSectionChange(next) }
    }

    @ViewBuilder
    private func standardSectionTabs(selection: LibrarySection?) -> some View {
        #if os(iOS)
        // iPhone Duo 竖栏时分类一律归入竖栏(`sectionRail`),顶上永不再冒出一排页签。
        if sectionRailEdge == nil {
            StandardLibrarySectionTabs(selection: selection) { section in
                guard section != selection else { return }
                selectMusicSection(section, from: selection)
            }
        }
        #else
        StandardLibrarySectionTabs(selection: selection) { section in
            guard section != selection else { return }
            selectMusicSection(section, from: selection)
        }
        #endif
    }

    #if os(iOS)
    /// iPhone Duo 竖栏(普通导航模式、开着资料库分类页签)时,分类页签挪进竖栏中间。
    private var sectionRailEdge: HorizontalEdge? {
        guard let edge = libraryVerticalBarEdge, appNavigationMode == .standard,
              showsStandardSectionTabs else { return nil }
        return edge
    }

    private func railSections(selection: LibrarySection?) -> [LibrarySection] {
        StandardLibrarySectionTabsPolicy.sections(
            enabled: showsStandardSectionTabs, mode: appNavigationMode,
            selection: selection, visibleSections: visibleLibrarySections
        )
    }

    @ViewBuilder
    private func sectionRail(selection: LibrarySection?) -> some View {
        if let edge = sectionRailEdge {
            let sections = railSections(selection: selection)
            if !sections.isEmpty {
                // 多选时页面换了一套工具栏,分类先收起来,竖栏让给那些按钮。
                LibrarySectionRail(
                    sections: sections, selection: selection, edge: edge,
                    isSuspended: sectionHasBatchSelection
                ) { section in
                    guard section != selection else { return }
                    selectMusicSection(section, from: selection)
                }
            }
        }
    }
    #endif

    /// `current` 是点的时候停在哪个分类页上；在总览页上点（为空）照旧推入分类页。
    private func selectMusicSection(_ section: LibrarySection, from current: LibrarySection? = nil) {
        if appNavigationMode == .minimal {
            minimalSelectSection?(section)
        } else if rootSection == nil {
            if let current, current != section, navigationPath.count == 1 {
                switchStandardSection(from: current, to: section)
            } else {
                applyDeepLink(.section(section))
            }
        } else {
            openLibraryDestination?(.section(section))
        }
    }

    /// 普通模式在分类页之间换（点顶上那排分类、横滑）：同级换页，同极简模式。旧页截屏淡出，新页从它在
    /// 这一排里的那一侧轻推进来，下划线滑过去；导航栈原地换掉这一页，不再整页推入、也不多出一层返回。
    private func switchStandardSection(from current: LibrarySection, to next: LibrarySection) {
        let sections = StandardLibrarySectionTabsPolicy.sections(
            enabled: showsStandardSectionTabs, mode: appNavigationMode,
            selection: current, visibleSections: visibleLibrarySections
        )
        let side = reduceMotion ? nil : MinimalPageSwitchPolicy.entrySide(
            fromIndex: sections.firstIndex(of: current),
            toIndex: sections.firstIndex(of: next),
            isRightToLeft: layoutDirection == .rightToLeft
        ).map { CGFloat($0) }
        pageSwitchMotion?.begin(from: .librarySection(current), to: .librarySection(next), entrySide: side)
        pageToSection(next)
    }

    private func standardSectionSwipe(selection: LibrarySection) -> HorizontalPageSwipeGesture {
        let sections = StandardLibrarySectionTabsPolicy.sections(
            enabled: showsStandardSectionTabs, mode: appNavigationMode,
            selection: selection, visibleSections: visibleLibrarySections
        )
        let index = sections.firstIndex(of: selection)
        let enabled = UIDevice.current.userInterfaceIdiom == .phone && !sectionHasBatchSelection
            && index != nil && sections.count > 1
        return HorizontalPageSwipeGesture(enabled: enabled, respectsLibraryGestures: true) { event in
            guard case let .ended(translation, velocity) = event, let index,
                  HomeFaceSwipePolicy.exits(translationX: Double(translation), velocityX: Double(velocity)) else { return }
            let advances = layoutDirection == .rightToLeft ? translation > 0 : translation < 0
            let target = index + (advances ? 1 : -1)
            guard sections.indices.contains(target) else { return }
            selectMusicSection(sections[target], from: selection)
        }
    }
    #endif

    private var libraryHub: some View {
        let previewRevision = artworkPreviewRevision
        return ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                LibraryOfflineModeBanner(horizontalInset: 16)
                if library.showsCatalogProgressUI {
                    CatalogUpgradeMigrationProgressView(state: library.upgradeMigrationState, replaceState: library.snapshotReplaceState, inlineCard: true)
                } else if !hubIsLive, currentStartupPreview == nil {
                    ProgressView("library_preparing")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
                browseLibrarySection
            }
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .pmExtendsUnderVerticalBar()
        .onChange(of: visiblePins, initial: true) { _, pins in
            if let pins { lastVisiblePins = pins }
        }
        .background {
            if (library.isReady || library.readableCatalogReader != nil) && hasFolderFavorites {
                HomeDiscoveryObserver(model: favoriteFolderModel)
            }
        }
        .task(id: HubRefreshKey(scope: hubScope, ready: library.isReady, live: hubIsLive, revision: previewRevision)) {
            if !hubIsLive {
                await restoreHubPreview()
            }
            if hubIsLive, !Task.isCancelled, let tiles = await LibraryHubReleased.tileSongs(library: library),
               !Task.isCancelled {
                releasedTileSongs = tiles
            }
            if hubIsLive, !Task.isCancelled {
                await refreshArtworkPreviews(for: previewRevision)
                if !Task.isCancelled, artworkPreviewSelection.revision == previewRevision {
                    startupPreview = nil
                    startupCoverSongs = [:]
                }
            }
        }
        .serverCatalogPullToRefresh(alsoRefresh: {
            LibraryArtworkPreviewSessionStore.shared.invalidateForManualRefresh()
            artworkPreviewSelection = LibraryArtworkPreviewSelection()
            artworkPreviewBuiltAt = nil
            await refreshArtworkPreviews(for: artworkPreviewRevision)
        })
        .onAppear {
            if navigationPath.isEmpty {
                onActiveSectionChange(nil)
            }
        }
        .accessibilityIdentifier("library.hub")
    }

    private var quickAccessSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader("library_quick_access") {
                if !(shownPins ?? []).isEmpty {
                    NavigationLink(value: LibrarySection.favorites) {
                        HStack(spacing: 5) {
                            Text("see_all")
                            Image(systemName: "chevron.right").font(.caption)
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("library.favorites.seeAll")
                }
            }

            if usesMinimalSectionControls {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 140), spacing: 16, alignment: .topLeading)],
                    alignment: .leading,
                    spacing: 24
                ) {
                    quickAccessItems
                }
                .padding(.horizontal, 16)
                // iPhone Duo 竖栏：最右一列封面伸进竖栏，系统的玻璃胶囊浮在上面。
                .pmCoversExtendUnderVerticalBar()
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        quickAccessItems
                    }
                    .padding(.horizontal, 16)
                }
                .pmStopsAtVerticalBar()
                .contentMargins(.horizontal, 0, for: .scrollContent)
            }
        }
    }

    private var quickAccessItems: some View {
        Group {
            ForEach(shelfPins) { @Sendable pin in
                LazyItemCell {
                    pinnedItemCard(pin)
                }
            }

            Button {
                showQuickAccessEditor = true
            } label: {
                addQuickAccessLabel
            }
            .buttonStyle(.plain)
        }
    }

    /// 手机横屏 (纵向紧凑) 下分类入口排两列。Mac 没有纵向尺寸等级, 恒为 false。
    private var usesCompactBrowseLayout: Bool {
        #if os(iOS)
        heightClass.isCompact
        #else
        false
        #endif
    }

    /// 分类入口的列数。竖屏与 iPad 仍是一列(与原来的竖排完全一致); 手机横屏下
    /// 行宽有 700 多点, 一列只放得下一张 72pt 高的卡片, 右边整片空着。
    private var browseCategoryColumns: [GridItem] {
        usesCompactBrowseLayout
            ? [GridItem(.adaptive(minimum: 300), spacing: 0, alignment: .top)]
            : [GridItem(.flexible())]
    }

    private var browseLibrarySection: some View {
        Group {
            if !visibleLibrarySections.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    LazyVStack(spacing: 10) {
                        ForEach(browseRuns) { @Sendable run in
                            LazyItemCell {
                                if run.isQuickAccess {
                                    quickAccessSection
                                        .padding(.vertical, 8)
                                } else {
                                    LazyVGrid(columns: browseCategoryColumns, spacing: 10) {
                                        ForEach(run.sections) { @Sendable section in
                                            LazyItemCell {
                                                NavigationLink(value: section) {
                                                    libraryCategoryRow(section)
                                                }
                                                .buttonStyle(.plain)
                                                .accessibilityIdentifier("library.category.\(section.rawValue)")
                                                .padding(.horizontal, 16)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// 把连续的分类入口并成一段, 让它们共用一个网格。
    ///
    /// 「快速访问」不是等高的入口卡片, 而是一条整幅的横向货架 —— 混进两列网格
    /// 会把它所在的那一行撑到两百多点, 旁边的入口卡片跟着被吊在半空。所以货架
    /// 始终独占一行, 只有入口卡片进网格; 用户排的分区顺序不变。
    private var browseRuns: [LibraryBrowseRun] {
        var runs: [LibraryBrowseRun] = []
        var pending: [LibrarySection] = []

        func flushPending() {
            guard let first = pending.first else { return }
            runs.append(LibraryBrowseRun(
                id: "categories:\(first.rawValue)",
                isQuickAccess: false,
                sections: pending
            ))
            pending.removeAll()
        }

        for section in visibleLibrarySections {
            if section == .favorites {
                guard library.isReady || hubIsLive, shownPins != nil else { continue }
                flushPending()
                runs.append(LibraryBrowseRun(
                    id: "quickAccess",
                    isQuickAccess: true,
                    sections: []
                ))
            } else {
                pending.append(section)
            }
        }
        flushPending()
        return runs
    }

    private func sectionHeader<Trailing: View>(
        _ titleKey: LocalizedStringKey,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack {
            Text(titleKey)
                .font(.title3.weight(.bold))
            Spacer()
            trailing()
        }
        .padding(.horizontal, 16)
    }

    private func sectionHeader(_ titleKey: LocalizedStringKey) -> some View {
        sectionHeader(titleKey) {
            EmptyView()
        }
    }

    private func likedArtwork(size: CGFloat, cornerRadius: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [.pink, .red],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            Image(systemName: LikeSymbolStyle.current.filled)
                .font(.system(size: size * 0.33, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .shadow(color: .pink.opacity(0.18), radius: 8, y: 4)
    }

    private func quickAccessLabel<Artwork: View>(
        title: String,
        subtitle: String,
        @ViewBuilder artwork: @escaping (CGFloat) -> Artwork
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if usesMinimalSectionControls {
                GeometryReader { geometry in
                    artwork(geometry.size.width)
                }
                .aspectRatio(1, contentMode: .fit)
            } else {
                artwork(116)
                    .frame(width: 116, height: 116)
            }

            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(usesMinimalSectionControls ? 2 : 1)

            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: usesMinimalSectionControls ? nil : 116, alignment: .leading)
        .frame(maxWidth: usesMinimalSectionControls ? .infinity : nil, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var addQuickAccessLabel: some View {
        quickAccessLabel(
            title: String(localized: "library_add_quick_access"),
            subtitle: String(format: String(localized: "favorites_count_format"), (shownPins ?? []).count)
        ) { size in
            ZStack {
                RoundedRectangle(cornerRadius: quickAccessCoverStyle == .circle ? size / 2 : 16, style: .continuous)
                    .fill(Color.secondary.opacity(0.07))
                RoundedRectangle(cornerRadius: quickAccessCoverStyle == .circle ? size / 2 : 16, style: .continuous)
                    .stroke(
                        Color.secondary.opacity(0.32),
                        style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                    )
                Image(systemName: "plus")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(width: size, height: size)
        }
    }

    @ViewBuilder
    private func pinnedItemCard(_ pin: LibraryPinReference) -> some View {
        switch pin.kind {
        case .album:
            if let album = FavoriteCollectionStore.shared.membership(library: library).albums[pin.itemID] {
                NavigationLink(value: album) {
                    quickAccessLabel(
                        title: album.displayTitle,
                        subtitle: album.artistName ?? String(localized: "unknown_artist")
                    ) { size in
                        QuickAccessArtworkView(item: .album(album), size: size, cornerRadius: 16, usesZoomSource: true) {
                            libraryAlbumArtwork(album, size: size, cornerRadius: 16, showsPlaceholder: true)
                        }
                    }
                }
                .buttonStyle(.plain)
                .contextMenu { favoriteMenu(.album(album)) }
            }
        case .artist:
            if let artist = FavoriteCollectionStore.shared.membership(library: library).artists[pin.itemID] {
                NavigationLink(value: artist) {
                    quickAccessLabel(
                        title: artist.name,
                        subtitle: countText(artist.albumCount, unitKey: "albums_count")
                    ) { size in
                        QuickAccessArtworkView(item: .artist(artist), size: size, cornerRadius: 16, usesZoomSource: true) {
                            libraryArtistArtwork(artist, size: size, cornerRadius: size / 2, showsPlaceholder: true)
                        }
                    }
                }
                .buttonStyle(.plain)
                .contextMenu { favoriteMenu(.artist(artist)) }
            }
        case .playlist:
            if pin.itemID == MusicLibrary.likedSongsPlaylistID {
                NavigationLink(value: likedPlaylist) {
                    quickAccessLabel(
                        title: String(localized: "sidebar_liked_songs"),
                        subtitle: countText(
                            library.playlistCountForDisplay(MusicLibrary.likedSongsPlaylistID),
                            unitKey: "songs_count"
                        )
                    ) { size in
                        QuickAccessArtworkView(item: .playlist(likedPlaylist), size: size, cornerRadius: 16, usesZoomSource: true) {
                            likedArtwork(size: size, cornerRadius: 16)
                        }
                    }
                }
                .buttonStyle(.plain)
                .contextMenu { favoriteMenu(.playlist(likedPlaylist)) }
            } else if let playlist = regularPlaylists.first(where: { $0.id == pin.itemID }) {
                NavigationLink(value: playlist) {
                    quickAccessLabel(
                        title: playlist.name,
                        subtitle: countText(
                            library.playlistCountForDisplay(playlist.id),
                            unitKey: "songs_count"
                        )
                    ) { size in
                        QuickAccessArtworkView(item: .playlist(playlist), size: size, cornerRadius: 16, usesZoomSource: true) {
                            playlistArtwork(playlist, size: size, cornerRadius: 16)
                        }
                    }
                }
                .buttonStyle(.plain)
                .contextMenu { favoriteMenu(.playlist(playlist)) }
            }
        case .folder:
            if let id = pin.folderNodeID, let node = favoriteFolderModel.index?.node(withID: id) {
                NavigationLink {
                    HomeFolderBrowser(nodeID: node.id)
                        .environment(favoriteFolderModel)
                } label: {
                    quickAccessLabel(
                        title: HomeDiscoveryText.folderTitle(node),
                        subtitle: countText(node.descendantSongCount, unitKey: "songs_count")
                    ) { size in
                        FavoriteCollectionArtwork(entry: .folder(node), size: size)
                            .environment(favoriteFolderModel)
                    }
                }
                .buttonStyle(.plain)
                .contextMenu { favoriteMenu(.folder(node)) }
            }
        case .book:
            if let favorite = FavoriteCollectionResolver.book(id: pin.itemID, library: library) {
                NavigationLink {
                    SpokenWordBookDetailView(bookID: favorite.book.id).mediaZoomDestination(.spokenWordBook, id: favorite.book.id)
                } label: {
                    quickAccessLabel(
                        title: favorite.book.title,
                        subtitle: SpokenWordBookSupport.subtitle(favorite.book)
                    ) { size in
                        FavoriteCollectionArtwork(entry: .book(favorite), size: size, usesZoomSource: true)
                    }
                }
                .buttonStyle(.plain)
                .contextMenu { favoriteMenu(.book(favorite)) }
            }
        }
    }

    private func favoriteMenu(_ entry: FavoriteCollectionEntry) -> some View {
        FavoriteCollectionMenuItems(
            entry: entry,
            library: library,
            player: player,
            folderIndex: favoriteFolderModel.index
        )
    }

    private func libraryCategoryRow(_ section: LibrarySection) -> some View {
        HStack(spacing: 13) {
            LibrarySectionGlyph(section: section, style: iconStyle)

            VStack(alignment: .leading, spacing: 3) {
                Text(section.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(categoryCountText(section))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)
            if let covers = cachedHubCovers(for: section) {
                overlappingPreview(covers) { song in
                    CachedArtworkView(coverRef: song.coverArtFileName, songID: song.id, size: 36,
                                      cornerRadius: section == .artists ? 18 : 7, sourceID: song.sourceID,
                                      filePath: song.filePath, fileFormat: song.fileFormat)
                }
            } else {
                categoryPreview(section)
            }

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 72)
        .background(
            Color.secondary.opacity(0.07),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.secondary.opacity(0.1), lineWidth: 0.5)
        }
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    @ViewBuilder
    private func categoryPreview(_ section: LibrarySection) -> some View {
        switch section {
        case .favorites, .folders, .statistics, .releaseDate:
            EmptyView()
        case .recommendations:
            overlappingPreview(previewSongs) { song in
                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: 36,
                    cornerRadius: 7,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat
                )
            }
        case .musicVideos:
            overlappingPreview(releasedTileSongs[.musicVideos] ?? []) { song in
                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: 36,
                    cornerRadius: 7,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat,
                    placeholderIcon: "play.rectangle.fill"
                )
            }
        case .songs:
            overlappingPreview(previewSongs) { song in
                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: 36,
                    cornerRadius: 7,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat
                )
            }
        case .spokenWord:
            overlappingPreview(releasedTileSongs[.spokenWord] ?? []) { song in
                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: 36,
                    cornerRadius: 7,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat
                )
            }
        case .albums:
            artworkPreview(
                previewAlbums,
                placeholderIcon: "square.stack",
                cornerRadius: 7
            ) { album in
                libraryAlbumArtwork(
                    album,
                    size: 36,
                    cornerRadius: 7,
                    showsPlaceholder: false
                )
            }
        case .artists:
            artworkPreview(
                previewArtists,
                placeholderIcon: "music.mic",
                cornerRadius: 18
            ) { artist in
                libraryArtistArtwork(
                    artist,
                    size: 36,
                    cornerRadius: 18,
                    showsPlaceholder: false
                )
            }
        case .genres:
            overlappingPreview(previewGenreSongs) { song in
                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: 36,
                    cornerRadius: 7,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat
                )
            }
        case .playlists:
            overlappingPreview(previewPlaylists) { playlist in
                playlistArtwork(playlist, size: 36, cornerRadius: 7)
            }
        case .radio:
            overlappingPreview(previewRadioStations) { station in
                RadioStationArtworkView(station: station, size: 36, cornerRadius: 7)
            }
        case .podcasts:
            overlappingPreview(podcastCovers) { cover in
                switch cover {
                case .subscription(let show):
                    PodcastArtwork(show: show, size: 36, cornerRadius: 7)
                case .libraryEpisode(let song):
                    CachedArtworkView(coverRef: song.coverArtFileName, songID: song.id, size: 36,
                                      cornerRadius: 7, sourceID: song.sourceID,
                                      filePath: song.filePath, fileFormat: song.fileFormat)
                }
            }
        case .ambient:
            overlappingPreview(releasedTileSongs[.ambient] ?? []) { song in
                // 没有封面的声音和环境音页的声音卡一样画自己的图案,不是三块灰色占位。
                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: 36,
                    cornerRadius: 7,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat,
                    showsPlaceholder: false
                )
                .frame(width: 36, height: 36)
                .background {
                    AmbientSoundArtwork(song: song, symbolScale: 0.46, showsRipples: false)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
            }
        }
    }

    private var hasCurrentArtworkPreviewSelection: Bool {
        artworkPreviewSelection.revision == artworkPreviewRevision
    }

    /// 挑过一次之后就一直显示挑好的那份, 直到新的一份挑完。以前签名一变就先
    /// 退回列表最前面三个, 扫描时每次入库预览都要来回跳一下、整排封面重新加载。
    private var hasArtworkPreviewSelection: Bool {
        !artworkPreviewSelection.revision.isEmpty
    }

    private var podcastCovers: [LibraryPodcastCover] {
        let episodes = LibraryHubPodcastPreview.shared(for: library).currentEpisodes
        let subscriptions = PodcastStore.shared.shows.prefix(episodes.isEmpty ? 3 : 2)
        return subscriptions.map(LibraryPodcastCover.subscription)
            + episodes.prefix(3 - subscriptions.count).map(LibraryPodcastCover.libraryEpisode)
    }

    private var previewSongs: [Song] { currentMusicPreviews(artworkPreviewSelection.songs) }

    private func currentMusicPreviews(_ songs: [Song]) -> [Song] {
        guard !songs.isEmpty, !hasCurrentArtworkPreviewSelection else { return songs }
        return songs.filter { library.isVisibleMusicArtworkCandidate($0) }
    }

    private var previewAlbums: [Album] {
        hasArtworkPreviewSelection ? artworkPreviewSelection.albums : []
    }

    private var previewArtists: [Artist] {
        hasArtworkPreviewSelection ? artworkPreviewSelection.artists : []
    }

    private var previewGenreSongs: [Song] {
        releasedTileSongs[.genres] ?? []
    }

    private var previewPlaylists: [Playlist] {
        hasArtworkPreviewSelection
            ? artworkPreviewSelection.playlists
            : Array(PlaylistHiddenState.shared.visible(regularPlaylists).prefix(3))
    }

    private var previewRadioStations: [RadioStation] {
        hasArtworkPreviewSelection
            ? artworkPreviewSelection.radioStations
            : Array(radioStationsStore.stations.prefix(3))
    }

    private func albumFallbackSongs(_ album: Album) -> [Song] {
        if let songs = artworkPreviewSelection.albumFallbackSongs[album.id] { return currentMusicPreviews(songs) }
        if hasCurrentArtworkPreviewSelection { return [] }
        return LibraryHubAlbumFallback.songs(for: album, library: library)
    }

    private func artistFallbackSongs(_ artist: Artist) -> [Song] {
        currentMusicPreviews(artworkPreviewSelection.artistFallbackSongs[artist.id] ?? [])
    }

    private func libraryAlbumArtwork(
        _ album: Album,
        size: CGFloat,
        cornerRadius: CGFloat,
        showsPlaceholder: Bool
    ) -> some View {
        ZStack {
            if showsPlaceholder {
                artworkPlaceholder(
                    size: size,
                    cornerRadius: cornerRadius,
                    icon: "square.stack"
                )
            }

            ForEach(Array(albumFallbackSongs(album).reversed())) { song in
                fallbackSongArtwork(song, size: size)
            }

            AlbumArtworkView(
                album: album,
                size: size,
                cornerRadius: cornerRadius,
                showsPlaceholder: false,
                musicOnlyFallback: true
            )
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    private func libraryArtistArtwork(
        _ artist: Artist,
        size: CGFloat,
        cornerRadius: CGFloat,
        showsPlaceholder: Bool
    ) -> some View {
        ZStack {
            if showsPlaceholder {
                artworkPlaceholder(
                    size: size,
                    cornerRadius: cornerRadius,
                    icon: "music.mic"
                )
            }

            ForEach(Array(artistFallbackSongs(artist).reversed())) { song in
                fallbackSongArtwork(song, size: size)
            }

            ArtistArtworkView(
                artist: artist,
                size: size,
                cornerRadius: cornerRadius,
                showsPlaceholder: false,
                musicOnlyFallback: true
            )
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    private func artworkPlaceholder(
        size: CGFloat,
        cornerRadius: CGFloat,
        icon: String
    ) -> some View {
        CachedArtworkView(
            coverRef: nil,
            songID: nil,
            size: size,
            cornerRadius: cornerRadius,
            placeholderIcon: icon,
            showsPlaceholder: true
        )
    }

    private func fallbackSongArtwork(_ song: Song, size: CGFloat) -> some View {
        CachedArtworkView(
            coverRef: song.coverArtFileName,
            songID: song.id,
            size: size,
            cornerRadius: 0,
            sourceID: song.sourceID,
            filePath: song.filePath,
            fileFormat: song.fileFormat,
            showsPlaceholder: false
        )
    }

    private func overlappingPreview<Item: Identifiable, Content: View>(
        _ items: [Item],
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        HStack(spacing: -10) {
            if items.isEmpty {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.secondary.opacity(0.1))
                    .frame(width: 36, height: 36)
            } else {
                ForEach(items) { item in
                    content(item)
                        .overlay {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                        }
                }
            }
        }
        .frame(width: 68, alignment: .trailing)
    }

    private func artworkPreview<Item: Identifiable, Content: View>(
        _ items: [Item],
        placeholderIcon: String,
        cornerRadius: CGFloat,
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        ZStack(alignment: .trailing) {
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.secondary.opacity(0.1))
                Image(systemName: placeholderIcon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
            .frame(width: 36, height: 36)

            HStack(spacing: -10) {
                ForEach(items) { item in
                    content(item)
                }
            }
        }
        .frame(width: 68, height: 36, alignment: .trailing)
    }

    @ViewBuilder
    private func playlistArtwork(_ playlist: Playlist, size: CGFloat, cornerRadius: CGFloat) -> some View {
        PlaylistArtworkView(playlist: playlist, size: size, cornerRadius: cornerRadius)
    }

    private struct HubRefreshKey: Equatable {
        let scope: LibraryHubStartupPreview.Scope
        let ready: Bool
        let live: Bool
        let revision: String
    }

    private func cachedHubCovers(for section: LibrarySection) -> [Song]? {
        guard let saved = startupPreview, saved.scope == hubScope, !hasCurrentArtworkPreviewSelection,
              let ids = saved.coverSongIDs[section.rawValue] else { return nil }
        let songs = ids.prefix(3).compactMap {
            library.isReady ? library.unobservedVisibleSong(id: $0) : startupCoverSongs[$0]
        }
        let classification = library.isReady
            ? library.visibleContentClassification : SpokenWordStore.shared.classificationSnapshot
        return section.previewSongs(songs, classification: classification)
    }

    private func restoreHubPreview() async {
        startupPreview = nil
        startupCoverSongs = [:]
        let scope = hubScope
        guard let stamp = await library.presentationCacheStamp(), !Task.isCancelled, !library.isReady,
              scope == hubScope, let saved = LibraryHubStartupPreview.decode(hubPreviewData, scope: scope, stamp: stamp) else { return }
        startupPreview = saved
        let ids = Array(Set(saved.coverSongIDs.values.flatMap { $0.prefix(3) }))
        guard !ids.isEmpty, let songs = await library.prepareStartupSongs(ids: ids, sourceIDs: scope.sources),
              !Task.isCancelled, !library.isReady, scope == hubScope else { return }
        startupCoverSongs = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func saveHubPreview(_ selection: LibraryArtworkPreviewSelection, revision: String) async {
        let scope = hubScope
        guard hubIsLive, let stamp = await library.presentationCacheStamp(),
              !Task.isCancelled, scope == hubScope, revision == artworkPreviewRevision else { return }
        let counts: [LibrarySection: Int] = [
            .songs: musicSongCount, .folders: visibleSongCount, .albums: albumCount, .artists: artistCount,
            .genres: genreCount, .playlists: listedPlaylistCount,
            .spokenWord: catalogHubCounts?.spokenWordBooks ?? library.spokenWordBookCount, .ambient: ambientCount,
            .musicVideos: catalogHubCounts?.musicVideos ?? 0
        ]
        let sampled = selection.songs.prefix(3).map(\.id)
        let covers: [LibrarySection: [String]] = [
            .songs: sampled, .recommendations: sampled,
            .albums: selection.albums.prefix(3).compactMap { selection.albumFallbackSongs[$0.id]?.first?.id },
            .artists: selection.artists.prefix(3).compactMap { selection.artistFallbackSongs[$0.id]?.first?.id },
            .genres: previewGenreSongs.map(\.id),
            .playlists: selection.playlists.prefix(3).compactMap { library.rawSongIDs(forPlaylist: $0.id).first },
            .spokenWord: (releasedTileSongs[.spokenWord] ?? []).prefix(3).map(\.id),
            .ambient: (releasedTileSongs[.ambient] ?? []).prefix(3).map(\.id),
            .musicVideos: (releasedTileSongs[.musicVideos] ?? []).prefix(3).map(\.id)
        ]
        let saved = LibraryHubStartupPreview(scope: scope, stamp: stamp,
            counts: Dictionary(uniqueKeysWithValues: counts.map { ($0.key.rawValue, $0.value) }),
            chapters: catalogHubCounts?.spokenWordChapters ?? library.spokenWordChapterCount,
            coverSongIDs: Dictionary(uniqueKeysWithValues: covers.map { ($0.key.rawValue, $0.value) }))
        if let data = saved.encoded(), data != hubPreviewData { hubPreviewData = data }
    }

    @MainActor
    private func refreshArtworkPreviews(for revision: String) async {
        let (albumArtists, fullReleaseChoices) = LibraryHubArtistTile.faces(library, modeRawValue: artistBrowseModeRaw, hidingSingleOnly: hidesSingleOnlyAlbumArtists)
        guard hubIsLive, !(albumArtists && hidesSingleOnlyAlbumArtists && fullReleaseChoices == nil) else { return }
        if artworkPreviewSelection.revision == revision {
            await saveHubPreview(artworkPreviewSelection, revision: revision)
            return
        }
        if let cached = LibraryArtworkPreviewSessionStore.shared.cachedSelection(
            for: revision
        ) {
            artworkPreviewSelection = cached
            await saveHubPreview(cached, revision: revision)
            return
        }
        let userRevision = artworkPreviewUserRevision
        let delaySeconds: TimeInterval
        if hasArtworkPreviewSelection, artworkPreviewSelection.userRevision == userRevision {
            let elapsed = artworkPreviewBuiltAt.map { Date().timeIntervalSince($0) }
            delaySeconds = LibraryDerivedRefreshPolicy.artworkPreviewDelay(sinceLastRefresh: elapsed)
        } else {
            delaySeconds = LibraryDerivedRefreshPolicy.artworkPreviewDebounce
        }
        do {
            try await Task.sleep(for: .seconds(delaySeconds))
        } catch {
            return
        }
        guard !Task.isCancelled, artworkPreviewRevision == revision,
              let releasedCatalog = library.catalogHost?.mirror.readableCatalog else { return }
        let shownSelection = artworkPreviewSelection
        let playlistsSnapshot = PlaylistHiddenState.shared.visible(regularPlaylists)
        let radioSnapshot = radioStationsStore.stations
        let pinnedAlbumIDs = Set(shelfPins.compactMap { pin in
            pin.kind == .album ? pin.itemID : nil
        })
        let pinnedArtistIDs = Set(shelfPins.compactMap { pin in
            pin.kind == .artist ? pin.itemID : nil
        })

        var albumOverrides = Set<String>()
        var artistOverrides = Set<String>()
        var playlistOverrides = Set<String>()
        for override in library.allArtworkOverrides {
            let presentation = library.artworkPresentation(for: override.owner)
            guard presentation.uploadedContentID != nil || presentation.selectedSong != nil else {
                continue
            }
            switch override.owner.kind {
            case .album: albumOverrides.insert(override.owner.id)
            case .artist: artistOverrides.insert(override.owner.id)
            case .playlist: playlistOverrides.insert(override.owner.id)
            }
        }
        let albumOverrideIDs = albumOverrides
        let artistOverrideIDs = artistOverrides
        let playlistOverrideIDs = playlistOverrides
        let playlistMemberIDs = Dictionary(
            playlistsSnapshot.map { ($0.id, library.rawSongIDs(forPlaylist: $0.id)) },
            uniquingKeysWith: { first, _ in first }
        )

        let selection = await LibraryArtworkPreviewSessionStore.shared.selection(
            for: revision
        ) { randomSeed in
            (try? LibraryArtworkPreviewBuilder.catalogSelection(
                catalog: releasedCatalog, albumArtists: albumArtists, fullReleaseChoices: fullReleaseChoices,
                randomSeed: randomSeed, revision: revision, userRevision: userRevision,
                playlists: playlistsSnapshot, playlistMemberIDs: playlistMemberIDs, radioStations: radioSnapshot,
                albumOverrideIDs: albumOverrideIDs, artistOverrideIDs: artistOverrideIDs,
                playlistOverrideIDs: playlistOverrideIDs,
                pinnedAlbumIDs: pinnedAlbumIDs, pinnedArtistIDs: pinnedArtistIDs
            )) ?? shownSelection
        }

        guard !Task.isCancelled,
              artworkPreviewRevision == revision,
              let selection else { return }
        artworkPreviewSelection = selection
        artworkPreviewBuiltAt = Date()
        await saveHubPreview(selection, revision: revision)
    }

    private func categoryCountText(_ section: LibrarySection) -> String {
        func count(_ live: @autoclosure () -> Int, unitKey: String.LocalizationValue) -> String {
            if hubIsLive, let released = releasedCount(section) { return countText(released, unitKey: unitKey) }
            if library.catalogHost == nil, library.isReady { return countText(live(), unitKey: unitKey) }
            guard let cached = currentStartupPreview?.counts[section.rawValue] else { return "—" }
            return countText(cached, unitKey: unitKey)
        }
        switch section {
        case .favorites:
            return String(localized: "library_quick_access")
        case .folders:
            return count(visibleSongCount, unitKey: "songs_count")
        case .statistics:
            return String(localized: "stats_section_label")
        case .releaseDate:
            return String(localized: "library_release_date_subtitle")
        case .recommendations:
            return String(localized: "library_recommendations_subtitle")
        case .songs:
            // 「歌曲」只数音乐,有声内容在有声那一页按书计。
            return count(musicSongCount, unitKey: "songs_count")
        case .spokenWord:
            // 有声书按书和章节计,不是「几首歌曲」。带内嵌章节的文件按章节数算,其余一个文件一章。
            let totals: (books: Int, chapters: Int)
            if hubIsLive, let counts = catalogHubCounts {
                totals = (counts.spokenWordBooks, counts.spokenWordChapters)
            } else if library.catalogHost == nil, library.isReady {
                totals = (library.spokenWordBookCount, library.spokenWordChapterCount)
            } else if let cached = currentStartupPreview, let books = cached.counts[section.rawValue] {
                totals = (books, cached.chapters)
            } else { return "—" }
            return String(format: String(localized: "library_spoken_word_count_format"), totals.books, totals.chapters)
        case .albums:
            return count(albumCount, unitKey: "albums_count")
        case .artists:
            return count(artistCount, unitKey: "artists_count")
        case .genres:
            return count(genreCount, unitKey: "genres_count")
        case .playlists:
            return count(
                listedPlaylistCount,
                unitKey: "playlists_count"
            )
        case .radio:
            return countText(radioStationsStore.stations.count, unitKey: "radio_stations_count")
        case .podcasts:
            // 目录计数还没读到时用曲库记着的那个数,不在这里现数(主线程上读目录)。
            let localShows = catalogHubCounts?.podcastShows
                ?? (library.catalogHost == nil ? library.localPodcastShowCount : library.cachedLocalPodcastShowCount)
            return countText(PodcastStore.shared.shows.count + localShows, unitKey: "podcast_shows_count")
        case .ambient:
            return count(ambientCount, unitKey: "ambient_sounds_count")
        case .musicVideos:
            return count(catalogHubCounts?.musicVideos ?? 0, unitKey: "music_videos_count")
        }
    }

    private func countText(_ count: Int, unitKey: String.LocalizationValue) -> String {
        "\(count.formatted()) \(String(localized: unitKey))"
    }

    private var usesMinimalSectionControls: Bool {
        #if os(iOS)
        appNavigationMode == .minimal
        #else
        false
        #endif
    }

    @ViewBuilder
    private func destination(for section: LibrarySection) -> some View {
        switch section {
        case .favorites:
            FavoriteCollectionView()
        case .folders:
            HomeFolderManagementView(usesInlineControls: usesMinimalSectionControls)
        case .statistics:
            ListeningStatsScreen()
        case .releaseDate:
            ReleaseDatePage()
        case .recommendations:
            AIRecommendationLibraryView()
        case .songs:
            SongListView(locationRequest: $songLocationRequest)
                #if os(iOS)
                .environment(\.songListShowsListeningIntents, usesMinimalSectionControls && showsMinimalStartListening)
                #endif
        case .spokenWord:
            SpokenWordLibraryView()
        case .albums:
            AlbumGridView()
        case .artists:
            ArtistListView()
        case .genres:
            GenreLibraryView()
        case .playlists:
            PlaylistListView()
        case .radio:
            RadioStationsView()
        case .podcasts:
            PodcastLibraryView()
        case .ambient:
            AmbientSoundsView()
        case .musicVideos:
            MusicVideoLibraryView()
        }
    }

    private var emptyLibraryState: some View {
        ContentUnavailableView {
            Label("welcome_title", systemImage: "music.note.list")
        } description: {
            Text("welcome_desc")
        } actions: {
            // 两个按钮等宽：文案长度不同，让宽度跟着文字走会让它们上下参差。
            // 图标沿用各自在设置页与电台页已有的符号，和上方标题的图标呼应。
            VStack(spacing: 12) {
                manageSourcesButton
                    .buttonStyle(.borderedProminent)
                    .prominentLabelOnAccent()

                NavigationLink(value: LibrarySection.radio) {
                    Label("radio_manage", systemImage: "radio")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.large)
            // 空状态是整屏留白，不限宽的话按钮在 iPad 与桌面上会拉成一条横杠。
            .frame(maxWidth: 280)
        }
    }

    private var manageSourcesLabel: some View {
        Label(
            "manage_sources",
            systemImage: "externaldrive.connected.to.line.below"
        )
        .frame(maxWidth: .infinity)
    }

    /// iOS 上跳到「设置 › 音乐源」，而不是把音乐源页推进资料库自己的导航栈。
    ///
    /// 这个按钮只活在空状态里，而空状态在扫到第一首歌的那一刻就会被换成资料库
    /// 主页 —— 那时用户正停在被它推出来的音乐源页上。承载 NavigationLink 的视图
    /// 从层级里消失之后，推出去的那一页就成了没有主人的页面，返回键跟着不见，
    /// 用户被困在里面。设置页自己的导航栈根视图不会中途换掉，音乐源页也本来就
    /// 住在那里，所以两个入口（这里和首页）都汇到那一处。
    @ViewBuilder
    private var manageSourcesButton: some View {
        #if os(iOS)
        Button {
            SettingsNavigation.shared.open(SettingsPage.sources.id)
        } label: {
            manageSourcesLabel
        }
        #else
        NavigationLink {
            SourcesContentView()
        } label: {
            manageSourcesLabel
        }
        #endif
    }

    private func applyDeepLink(_ link: LibraryDeepLink?) {
        guard let link else { return }
        didRestorePersistedPage = true
        var path = NavigationPath()
        switch link {
        case .root:
            songLocationRequest = nil; persistedPageID = ""; activeSection = nil; onActiveSectionChange(nil)
        case .section(let section):
            persistedPageID = "section:\(section.rawValue)"; path.append(section); activeSection = section; onActiveSectionChange(section)
        case .album(let album):
            activeSection = .albums; appendMinimalSectionBeneathDetail(.albums, to: &path); path.append(album)
        case .artist(let artist):
            activeSection = .artists; appendMinimalSectionBeneathDetail(.artists, to: &path); path.append(artist)
        case .playlist(let playlist):
            activeSection = .playlists; appendMinimalSectionBeneathDetail(.playlists, to: &path); path.append(playlist)
        case .song(let songID):
            songLocationRequest = SongLibraryLocationRequest(songID: songID)
            persistedPageID = "section:\(LibrarySection.songs.rawValue)"; activeSection = .songs; path.append(LibrarySection.songs)
        }
        #if os(iOS)
        if case .section(let section) = link, rootSection == nil,
           (appNavigationMode == .minimal
               ? navigationPath.count <= 1
               : pageSwitchMotion?.isSwitching(to: .librarySection(section)) == true) {
            // 极简导航里分类页之间是同级换页（点顶上的去处、分类）：栈里只有一页分类时原地换掉，
            // 不要导航栈自己的推入动画，过渡交给外壳（`MinimalPageSwitchMotion`），同横滑翻页的 `pageToSection`。
            // 普通模式从首页顶上那排分类点过来时外壳也已经盖住旧页，同样原地换。
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                navigationPath = path
            }
            deepLink = nil
            return
        }
        #endif
        navigationPath = path
        deepLink = nil
    }

    /// 极简模式的资料库没有总览页：从播放页「转到专辑」这类深链进来时，详情底下垫上对应的分类页，
    /// 返回落在专辑、艺人、歌单页上，顶栏也跟着停在那一类。
    private func appendMinimalSectionBeneathDetail(_ section: LibrarySection, to path: inout NavigationPath) {
        #if os(iOS)
        guard appNavigationMode == .minimal, rootSection == nil else { return }
        path.append(section)
        onActiveSectionChange(section)
        #endif
    }

    private func restorePersistedPageIfNeeded() {
        guard !didRestorePersistedPage else { return }
        #if os(iOS)
        if appNavigationMode == .minimal, rootSection == nil, let target = targetMinimalSection {
            if !library.isReady && !visibleLibrarySections.contains(target) { return }
            didRestorePersistedPage = true; var path = NavigationPath(); path.append(target)
            activeSection = target; persistedPageID = "section:\(target.rawValue)"; onActiveSectionChange(target)
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { navigationPath = path }
            return
        }
        #endif
        if !library.isReady {
            guard let rawValue = identifier(in: persistedPageID, after: "section:"),
                  let section = LibrarySection(rawValue: rawValue),
                  visibleLibrarySections.contains(section) else { return }
        }
        didRestorePersistedPage = true
        var path = NavigationPath()
        if let rawValue = identifier(in: persistedPageID, after: "section:"),
           let section = LibrarySection(rawValue: rawValue), visibleLibrarySections.contains(section) {
            path.append(section); activeSection = section
        } else if let itemID = identifier(in: persistedPageID, after: "album:"), let album = library.visibleAlbum(id: itemID) {
            path.append(album); activeSection = .albums
        } else if let itemID = identifier(in: persistedPageID, after: "artist:"), let artist = library.visibleArtist(id: itemID) {
            path.append(artist); activeSection = .artists
        } else if let itemID = identifier(in: persistedPageID, after: "playlist:") {
            if !PlaylistHiddenState.shared.isProtected(PlaylistGrouping.reference(id: itemID)), let playlist = library.playlists.first(where: { $0.id == itemID }) {
                path.append(playlist); activeSection = .playlists
            } else if itemID == MusicLibrary.likedSongsPlaylistID {
                path.append(likedPlaylist); activeSection = .playlists
            } else if itemID == MusicLibrary.dislikedSongsPlaylistID, library.dislikedPlaylistEntryCount > 0 {
                path.append(library.dislikedPlaylistForDisplay); activeSection = .playlists
            } else { persistedPageID = ""; return }
        } else { persistedPageID = ""; return }
        // 恢复位置没有用户点击的封面来源，不启动卡片 zoom 转场。
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            navigationPath = path
        }
    }

    private func identifier(in value: String, after prefix: String) -> String? {
        guard value.hasPrefix(prefix) else { return nil }
        return String(value.dropFirst(prefix.count))
    }
}

#Preview {
    LibraryView()
        .environment(MusicLibrary())
}
