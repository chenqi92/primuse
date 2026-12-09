import AppIntents
import Foundation
import PrimuseKit

// MARK: - Books

struct PrimuseSpokenWordBookEntity: AppEntity, Identifiable, Hashable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "intent_book")
    static let defaultQuery = PrimuseSpokenWordBookQuery()

    let id: String
    let title: String
    let author: String?

    init(_ book: SpokenWordBook) {
        id = book.id
        title = book.title
        author = book.author
    }

    init(_ summary: SiriSpokenWordBookSummary) {
        id = summary.id
        title = summary.title
        author = summary.author
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: author.map { "\($0)" })
    }
}

struct PrimuseSpokenWordBookQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [PrimuseSpokenWordBookEntity] {
        let books = await AppServices.shared.siriSpokenWordBookSummariesWhenReady()
        let byID = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return identifiers.compactMap { byID[$0].map(PrimuseSpokenWordBookEntity.init) }
    }

    func entities(matching string: String) async throws -> [PrimuseSpokenWordBookEntity] {
        let books = await AppServices.shared.siriSpokenWordBookSummariesWhenReady()
        let named = books.map { book in
            SiriNamedMediaItem(
                id: book.id,
                name: book.title,
                aliases: book.author.map { ["\(book.title) \($0)", "\($0) \(book.title)"] } ?? []
            )
        }
        guard let result = SiriNamedMediaResolver.resolve(
            query: string,
            namespace: "audiobook",
            items: named
        ) else { return [] }
        let byID = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return result.candidates.compactMap { byID[$0.id].map(PrimuseSpokenWordBookEntity.init) }
    }

    /// The values of "用 Primuse 继续听<书名>".
    func suggestedEntities() async throws -> [PrimuseSpokenWordBookEntity] {
        let books = await AppServices.shared.siriSpokenWordBookSummariesWhenReady()
        let archived = await MainActor.run { SpokenWordStore.shared.archivedBookIDs }
        return books.lazy
            .filter { !archived.contains($0.id) }
            .prefix(SiriListeningCatalog.bookLimit)
            .map(PrimuseSpokenWordBookEntity.init)
    }
}

/// "用 Primuse 继续听书" carries on with the book last listened to; naming a
/// book starts it where it was left.
struct PrimuseContinueListeningIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "intent_continue_book_title"
    static let description = IntentDescription("intent_continue_book_description")

    @Parameter(title: "intent_book")
    var book: PrimuseSpokenWordBookEntity?

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let services = AppServices.shared
        let books = await services.siriSpokenWordBookSummariesWhenReady()
        plog("🎙️ AppIntent continue book named=\(book != nil) books=\(books.count)")
        let candidate: SiriSpokenWordBookSummary?
        if let book {
            candidate = books.first { $0.id == book.id }
            guard candidate != nil else {
                return .result(dialog: IntentDialog("intent_book_not_found"))
            }
        } else {
            let archived = SpokenWordStore.shared.archivedBookIDs
            candidate = books
                .filter { $0.isInProgress && !archived.contains($0.id) }
                .max { ($0.lastListenedAt ?? .distantPast) < ($1.lastListenedAt ?? .distantPast) }
        }
        guard let chosen = candidate else {
            if books.isEmpty {
                return .result(dialog: IntentDialog("intent_book_library_empty"))
            }
            throw $book.needsValueError(IntentDialog("intent_book_which"))
        }
        guard await services.startSpokenWordBookForIntentAnswering(bookID: chosen.id) else {
            return .result(dialog: IntentDialog("intent_book_not_found"))
        }
        let message = String(format: String(localized: "intent_book_playing_format"), chosen.title)
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: message)))
    }
}

// MARK: - Podcasts

struct PrimusePodcastShowEntity: AppEntity, Identifiable, Hashable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "intent_podcast")
    static let defaultQuery = PrimusePodcastShowQuery()

    let id: String
    let title: String
    let author: String?

    init(_ show: SiriPodcastShow) {
        id = show.id
        title = show.title
        author = show.author
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: author.map { "\($0)" })
    }
}

struct PrimusePodcastShowQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [PrimusePodcastShowEntity] {
        let shows = await AppServices.shared.siriPodcastCatalogAnswering()
        let byID = Dictionary(shows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return identifiers.compactMap { byID[$0].map(PrimusePodcastShowEntity.init) }
    }

    func entities(matching string: String) async throws -> [PrimusePodcastShowEntity] {
        let shows = await AppServices.shared.siriPodcastCatalogAnswering()
        guard let result = SiriNamedMediaResolver.resolve(
            query: string,
            namespace: "podcastshow",
            items: SiriPodcastShow.namedItems(shows, query: string)
        ) else { return [] }
        let byID = Dictionary(shows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return result.candidates.compactMap { byID[$0.id].map(PrimusePodcastShowEntity.init) }
    }

    /// The values of "用 Primuse 播放播客<节目>". 系统每次启动都来要(快捷指令的参数):不装模型。
    func suggestedEntities() async throws -> [PrimusePodcastShowEntity] {
        await AppServices.shared.siriShortcutPodcastShowsAnswering().map(PrimusePodcastShowEntity.init)
    }
}

/// "用 Primuse 播放播客" carries on with the episode in progress; naming a
/// show plays its episode the show page would play.
struct PrimusePlayPodcastIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "intent_podcast_title"
    static let description = IntentDescription("intent_podcast_description")

    @Parameter(title: "intent_podcast")
    var show: PrimusePodcastShowEntity?

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let services = AppServices.shared
        // 模型不在内存里时节目单与起播队列都从曲库目录取(U13),只有目录答不了且可能涉及本机播客时才走有界占用。
        let shows = await services.siriPodcastCatalogForPlayback(
            identifiers: show.map { [$0.id] } ?? [],
            suggestsShows: true
        )
        plog("🎙️ AppIntent podcast named=\(show != nil) shows=\(shows.count)")
        guard !shows.isEmpty else {
            return .result(dialog: IntentDialog("intent_podcast_none_subscribed"))
        }
        let candidate: PodcastIntentPlan?
        if let show {
            candidate = await services.podcastPlanForIntentAnswering(showID: show.id)
        } else if let current = await services.podcastPlanForInProgressEpisodeAnswering() {
            candidate = current
        } else {
            throw $show.needsValueError(IntentDialog("intent_podcast_which"))
        }
        guard let plan = candidate else {
            return .result(dialog: IntentDialog("intent_podcast_nothing"))
        }
        let start = await services.startPodcastForIntent(plan)
        plog("🎙️ AppIntent podcast start=\(String(describing: start))")
        switch start {
        case .started, .stillStarting:
            let message = String(
                format: String(localized: "intent_podcast_playing_format"),
                plan.episodeTitle,
                plan.showTitle
            )
            return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: message)))
        case .needsApp:
            let message = String(format: String(localized: "intent_podcast_needs_app_format"), plan.episodeTitle)
            return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: message)))
        case .failed:
            return .result(dialog: IntentDialog("intent_podcast_nothing"))
        }
    }
}

// MARK: - Sleep timer

/// "用 Primuse 定时 30 分钟" / "播完这首后停止播放" / "关闭睡眠定时".
enum PrimuseSleepTimerChoice: String, AppEnum {
    case minutes15, minutes30, minutes45, minutes60, minutes90, endOfTrack, endOfChapter, off

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "intent_sleep_type")
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .minutes15: DisplayRepresentation(title: "sleep_choice_15", synonyms: ["sleep_choice_15_spoken"]),
        .minutes30: DisplayRepresentation(title: "sleep_choice_30", synonyms: ["sleep_choice_30_spoken"]),
        .minutes45: DisplayRepresentation(title: "sleep_choice_45", synonyms: ["sleep_choice_45_spoken"]),
        .minutes60: DisplayRepresentation(title: "sleep_choice_60", synonyms: ["sleep_choice_60_spoken"]),
        .minutes90: DisplayRepresentation(title: "sleep_choice_90", synonyms: ["sleep_choice_90_spoken"]),
        .endOfTrack: DisplayRepresentation(title: "sleep_choice_end_of_track"),
        .endOfChapter: DisplayRepresentation(title: "sleep_choice_end_of_chapter"),
        .off: DisplayRepresentation(title: "sleep_choice_off", synonyms: ["sleep_choice_off_spoken"]),
    ]

    var request: SiriSleepTimerRequest {
        switch self {
        case .minutes15: .minutes15
        case .minutes30: .minutes30
        case .minutes45: .minutes45
        case .minutes60: .minutes60
        case .minutes90: .minutes90
        case .endOfTrack: .endOfTrack
        case .endOfChapter: .endOfChapter
        case .off: .off
        }
    }
}

struct PrimuseSetSleepTimerIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "intent_sleep_title"
    static let description = IntentDescription("intent_sleep_description")

    @Parameter(title: "intent_sleep_type", requestValueDialog: IntentDialog("intent_sleep_which"))
    var duration: PrimuseSleepTimerChoice

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let player = AppServices.shared.playerService
        plog("🎙️ AppIntent sleep timer choice=\(duration.rawValue)")
        switch duration.request.resolution(
            space: player.currentListeningSpace,
            hasChapters: player.hasChapters
        ) {
        case .set(let option):
            player.applySleepOption(option)
            let message: String
            switch option {
            case .minutes(let minutes):
                message = String(format: String(localized: "intent_sleep_minutes_format"), minutes)
            case .endOfChapter:
                message = String(localized: "intent_sleep_end_of_chapter")
            case .endOfTrack, .endOfBook:
                message = String(localized: "intent_sleep_end_of_track")
            }
            return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: message)))
        case .cancel:
            player.cancelSleep()
            return .result(dialog: IntentDialog("intent_sleep_cancelled"))
        case .unavailable:
            return .result(dialog: IntentDialog("intent_sleep_unavailable"))
        }
    }
}

// MARK: - Services

/// The episode a Siri request plays, and the ones queued after it.
struct PodcastIntentPlan: Equatable {
    enum Playback: Equatable {
        case subscription(PodcastEpisode, continuing: [PodcastEpisode])
        case library([Song])
    }
    let playback: Playback
    let episodeTitle: String
    let showTitle: String
}

enum PrimuseIntentPlaybackStart: Sendable {
    case started, stillStarting, needsApp, failed
}

@MainActor
extension AppServices {
    /// Books as the "continue listening" shelf orders them.
    var siriSpokenWordBooks: [SpokenWordBook] {
        Self.siriSpokenWordBooks(in: musicLibrary)
    }

    static func siriSpokenWordBooks(in library: MusicLibrary) -> [SpokenWordBook] {
        let store = SpokenWordStore.shared
        if let host = library.catalogHost {
            host.flushAuthoritativeWritesSync()
            if let catalog = host.mirror.caughtUpCatalog {
                let progress = SpokenWordBookProgressIndex.storedProgress(
                    positions: store.positions,
                    finishedAt: store.finishedAt
                )
                if let books = try? catalog.spokenWordBooks(kind: .spokenWord, progress: progress) {
                    return books
                }
            }
        }
        let chapters = syncCatalogKindSongs(.spokenWord, in: library)
        return SpokenWordBookGrouping.books(
            from: chapters.map { SpokenWordBookSupport.item(for: $0, store: store) }
        )
    }

    /// Siri can launch the app just to ask; books live in the library, which
    /// may still be loading.
    func siriSpokenWordBooksWhenReady() async -> [SpokenWordBook] {
        await Self.siriSpokenWordBooksAnswering(library: musicLibrary)
    }

    static func siriSpokenWordBooksAnswering(library: MusicLibrary) async -> [SpokenWordBook] {
        let deadline = ContinuousClock.now + .seconds(8)
        _ = await library.whenUsable(timeout: .seconds(8))
        await waitForReadableCatalog(library, until: deadline)
        return await siriSpokenWordBooksOutsideTheModel(library: library) ?? siriSpokenWordBooks(in: library)
    }

    static func syncCatalogKindSongs(_ kind: LibraryCatalogContentKind, in library: MusicLibrary) -> [Song] {
        if let host = library.catalogHost {
            host.flushAuthoritativeWritesSync()
            if let catalog = host.mirror.caughtUpCatalog {
                var songs: [Song] = []
                let disabled = library.disabledPlaybackSourceIDs
                try? catalog.forEachSong(LibrarySongScope(kinds: [kind])) { _, song in
                    guard !disabled.contains(song.sourceID),
                          let admitted = library.admittedOutsideTheModel(song) else { return true }
                    songs.append(admitted)
                    return true
                }
                return songs
            }
        }
        switch kind {
        case .spokenWord: return library.catalogSpokenWordSongs()
        case .podcast: return library.catalogLocalPodcastSongs()
        case .ambient: return library.catalogAmbientSongs()
        case .music: return library.catalogScopedSongs(.visibleMusic)
        case .collectionOnly: return []
        }
    }

    /// 曲库目录读得了(或到点)才返回。不装歌曲模型的启动里「可用」先到,目录要稍后才读得了;系统一启动就来问
    /// Siri 的建议,这时要等它,否则答出来的少了本机的书和节目。没有目录时不等。
    static func waitForReadableCatalog(_ library: MusicLibrary, until deadline: ContinuousClock.Instant) async {
        while library.readableCatalogReader == nil, library.catalogHost != nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// 全部有声书(书架的分书),直接在主线程外从曲库目录 `book` + `songBook` 聚合(与 `spokenWordSongs` 分书完全一致),
    /// 不在 `@MainActor` 跑整库 `SpokenWordBookGroupingRules.assign`。目录答不了时为 nil。
    static func siriSpokenWordBooksOutsideTheModel(library: MusicLibrary) async -> [SpokenWordBook]? {
        guard let reader = library.readableCatalogReader else { return nil }
        let store = SpokenWordStore.shared
        let progress = SpokenWordBookProgressIndex.storedProgress(
            positions: store.positions,
            finishedAt: store.finishedAt
        )
        do {
            return try await reader.read { catalog in
                try catalog.spokenWordBooks(kind: .spokenWord, progress: progress)
            }
        } catch {
            plog("🎙️ Siri catalog: spoken-word books from the catalog failed (\(error))")
            return nil
        }
    }

    /// 一类可见的有声内容(有声书章节 = `spokenWordSongs`,本机播客单集 = `localPodcastSongs`),从曲库目录流式取,
    /// 库内顺序。目录答不了时为 nil。
    static func songsOutsideTheModel(kind: LibraryCatalogContentKind, library: MusicLibrary) async -> [Song]? {
        guard let reader = library.readableCatalogReader else { return nil }
        do {
            return try await reader.read { catalog in
                var songs: [Song] = []
                try catalog.forEachSong(LibrarySongScope(kinds: [kind])) { _, song in
                    guard !Task.isCancelled else { throw CancellationError() }
                    songs.append(song)
                    return true
                }
                return songs
            }
        } catch {
            plog("🎙️ Siri catalog: \(kind) items from the catalog failed (\(error))")
            return nil
        }
    }

    /// 同 `siriPodcastCatalog(subscriptions:limit:)`,歌曲模型不在内存里时用:本机播客单集与各单集在哪档节目、节目名
    /// 从曲库目录取(`podcastShowPlacements`)。也回本机播客有几档节目。目录答不了时为 nil。
    static func siriPodcastCatalogOutsideTheModel(
        subscriptions: [PodcastShow], limit: Int = .max, library: MusicLibrary
    ) async -> (shows: [SiriPodcastShow], libraryShowCount: Int)? {
        guard let episodes = await songsOutsideTheModel(kind: .podcast, library: library),
              let reader = library.readableCatalogReader else { return nil }
        let ids = episodes.map(\.id)
        let placements: [String: LibraryCatalogShowPlacement]
        do {
            placements = try await reader.read { try $0.podcastShowPlacements(songIDs: ids) }
        } catch {
            plog("🎙️ Siri catalog: podcast shows from the catalog failed (\(error))")
            return nil
        }
        let showCount = Set(placements.values.map(\.showID)).count
        let shows = SiriPodcastShow.catalog(
            subscriptions: subscriptions, libraryEpisodes: episodes, libraryShowCount: showCount, limit: limit
        ) { id in
            guard let placement = placements[id], let title = placement.title else { return nil }
            return (placement.showID, title)
        }
        return (shows, showCount)
    }

    var siriShortcutBooks: [SpokenWordBook] {
        SiriListeningCatalog.shortcutBooks(
            siriSpokenWordBooks,
            archivedBookIDs: SpokenWordStore.shared.archivedBookIDs
        )
    }

    /// Starts a book where it was left and returns at once: the first
    /// chapter of a remote book can take longer than Siri waits.
    func startSpokenWordBookForIntent(_ book: SpokenWordBook, from itemID: String? = nil) -> Bool {
        guard let start = spokenWordBookStart(bookID: book.id, from: itemID) else { return false }
        Task { @MainActor [playerService] in
            await playerService.play(queue: start.songs, startingAt: start.index, startsAtChosenSong: true)
        }
        return true
    }

    /// 同 `startSpokenWordBookForIntent`;歌曲模型不在内存里时从曲库目录取这本书的章节(不装回模型)。
    func startSpokenWordBookForIntentAnswering(_ book: SpokenWordBook, from itemID: String? = nil) async -> Bool {
        await startSpokenWordBookForIntentAnswering(bookID: book.id, from: itemID)
    }

    func startSpokenWordBookForIntentAnswering(bookID: String, from itemID: String? = nil) async -> Bool {
        guard let start = await spokenWordBookStartAnswering(bookID: bookID, from: itemID) else { return false }
        Task { @MainActor [playerService] in
            await playerService.play(queue: start.songs, startingAt: start.index, startsAtChosenSong: true)
        }
        return true
    }

    /// What a music lookup found, as Siri plays it: spoken-word items as part
    /// of their book (`SiriSpokenWordRouting`); nil for songs, which queue as
    /// they are.
    func siriSpokenWordStart(forFound songs: [Song], namesItem: Bool) -> (book: SpokenWordBook, itemID: String?)? {
        Self.siriSpokenWordStart(forFound: songs, namesItem: namesItem, library: musicLibrary)
    }

    /// 同 `siriSpokenWordStart`。6c: 歌曲模型不在内存里时按曲库目录的分书(`bookPlacement`、`bookRowList`),
    /// 只组找到的那几首所在的书,不装回模型(45 万首时 8 秒内装不完)。
    func siriSpokenWordStartAnswering(forFound songs: [Song], namesItem: Bool) async -> (book: SpokenWordBook, itemID: String?)? {
        await Self.siriSpokenWordStartAnswering(forFound: songs, namesItem: namesItem, library: musicLibrary)
    }

    static func siriSpokenWordStartAnswering(
        forFound songs: [Song], namesItem: Bool, library: MusicLibrary
    ) async -> (book: SpokenWordBook, itemID: String?)? {
        if let catalogStart = await siriSpokenWordStartOutsideTheModel(
            forFound: songs, namesItem: namesItem, library: library
        ) {
            return catalogStart
        }
        return siriSpokenWordStart(forFound: songs, namesItem: namesItem, library: library)
    }

    static func siriSpokenWordStart(
        forFound songs: [Song], namesItem: Bool, library: MusicLibrary
    ) -> (book: SpokenWordBook, itemID: String?)? {
        guard let first = songs.first else { return nil }
        var placements = library.spokenWordBookIDs
        if placements[first.id] == nil, let catalog = library.catalogHost?.mirror.caughtUpCatalog,
           let found = try? catalog.bookPlacementsAtPoint(songIDs: songs.map(\.id)) {
            for (songID, placement) in found where placement.kind == .spokenWord {
                placements[songID] = placement.bookID
            }
        }
        guard placements[first.id] != nil else { return nil }
        let books = siriSpokenWordBooks(in: library)
        guard let start = SiriSpokenWordRouting.start(
            forFoundSongIDs: songs.map(\.id),
            bookID: { placements[$0] },
            books: books,
            namesItem: namesItem
        ), let book = books.first(where: { $0.id == start.bookID }) else {
            return nil
        }
        plog("🎙️ Siri spoken-word lookup routed to its book namesItem=\(namesItem) fromItem=\(start.itemID != nil)")
        return (book, start.itemID)
    }

    /// The songs a widget's recently played album stands for, in track order:
    /// its library album, else the album of the song last heard in it, else —
    /// for entries written before those were kept — an exact title (and
    /// artist) match. Never a fuzzy match: a tap must not start another album.
    func recentAlbumSongs(for entry: RecentAlbumEntry) -> [Song] {
        let library = musicLibrary
        if let albumID = entry.albumID {
            let songs = library.albumSongs(albumID)
            if !songs.isEmpty { return songs }
        }
        if let songID = entry.songID, let song = library.song(id: songID) {
            if let albumID = song.albumID {
                let songs = library.albumSongs(albumID)
                if !songs.isEmpty { return songs }
            }
            return [song]
        }
        func same(_ value: String?, _ expected: String) -> Bool {
            value?.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(expected) == .orderedSame
        }
        let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = entry.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let host = library.catalogHost else { return [] }
        host.flushAuthoritativeWritesSync()
        guard let catalog = host.mirror.caughtUpCatalog,
              let keys = try? catalog.albumKeys(visibleOnly: true).keys else { return [] }
        var start = 0
        while start < keys.count {
            let end = min(keys.count, start + LibraryScale.maxMaterializedRows)
            if let albums = try? catalog.albums(keys: keys[start..<end], visibleCounts: true),
               let matched = albums.first(where: { album in
                   same(album.title, title) && (artist.isEmpty || same(album.artistName, artist))
               }) {
                let tracks = library.albumSongs(matched.id)
                if !tracks.isEmpty { return tracks }
            }
            start = end
        }
        return []
    }

    /// Siri 按名字找歌时比对的有声条目:从曲库目录流式挑出可能命中的候选。
    static func spokenWordSongsForIntent(_ query: SiriMediaSearchQuery, library: MusicLibrary) async -> [Song] {
        await SiriLibrarySongs.candidates(for: query, in: .spokenWord, library: library)
    }

    /// 点名要的环境音(「放雨声」):从曲库目录的环境音里只取可能命中的候选。
    static func ambientSongsForIntent(_ query: SiriMediaSearchQuery, library: MusicLibrary) async -> [Song] {
        guard let reader = library.readableCatalogReader else { return [] }
        do {
            return try await reader.siriCandidateSongs(
                query: query, resolvedItemIDs: [], scope: LibrarySongScope(kinds: [.ambient])
            )
        } catch {
            plog("🎙️ Siri ambient candidates: catalog read failed (\(error))")
            return []
        }
    }

    /// 资料库里有没有可见的歌(「库是空的」与「没找到」分开说)。答不了时当作有,免得把答不了说成库是空的。
    static func libraryHasVisibleSongsForIntent(_ library: MusicLibrary) async -> Bool {
        if let count = LibraryCountsModel.visibleSongCount(in: library) { return count > 0 }
        guard let reader = library.readableCatalogReader,
              let count = try? await reader.read({ try $0.songCount(.visible) }) else { return true }
        return count > 0
    }

    /// "继续播放《三体》。" — what Siri says when a lookup landed in a book.
    static func intentBookPlayingMessage(_ book: SpokenWordBook) -> String {
        String(format: String(localized: "intent_book_playing_format"), book.title)
    }

    /// The song "more like this" starts from: the one playing, or — while a
    /// book, an episode or a station plays — the song the music was left on.
    /// Nil rather than a chapter or a station: their "similar songs" are noise.
    var siriMusicSeedSong: Song? {
        let player = playerService
        if let song = player.currentSong, player.currentListeningSpace == .music {
            return song
        }
        guard let snapshot = MusicSessionMemoryStore.shared.memory?.snapshot,
              snapshot.queueSongIDs.indices.contains(snapshot.currentIndex) else {
            return nil
        }
        return musicLibrary.song(id: snapshot.queueSongIDs[snapshot.currentIndex])
    }

    /// The book's songs in reading order and the one to start from (`itemID`,
    /// or where the book was left), with the resume position prepared.
    func spokenWordBookStart(bookID requestedBookID: String, from itemID: String? = nil) -> (songs: [Song], index: Int)? {
        Self.spokenWordBookStart(bookID: requestedBookID, from: itemID, library: musicLibrary)
    }

    /// 同 `spokenWordBookStart`;歌曲模型不在内存里时从曲库目录取这本书的章节(不装回模型)。
    func spokenWordBookStartAnswering(bookID: String, from itemID: String? = nil) async -> (songs: [Song], index: Int)? {
        await Self.spokenWordBookStartAnswering(bookID: bookID, from: itemID, library: musicLibrary)
    }

    static func spokenWordBookStartAnswering(
        bookID: String, from itemID: String? = nil, library: MusicLibrary
    ) async -> (songs: [Song], index: Int)? {
        let current = library.currentSpokenWordBookID(for: bookID)
        if let found = await spokenWordBookOutsideTheModel(bookID: current, library: library) {
            let songsByID = Dictionary(found.songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let ordered = found.book.items.compactMap { songsByID[$0.id] }
            guard let index = SpokenWordBookSupport.prepareStart(of: found.book, songs: ordered, from: itemID) else {
                return nil
            }
            return (ordered, index)
        }
        return spokenWordBookStart(bookID: bookID, from: itemID, library: library)
    }

    static func spokenWordBookStart(
        bookID requestedBookID: String, from itemID: String? = nil, library: MusicLibrary
    ) -> (songs: [Song], index: Int)? {
        let bookID = library.currentSpokenWordBookID(for: requestedBookID)
        var songs: [Song] = []
        if let host = library.catalogHost {
            host.flushAuthoritativeWritesSync()
            if let catalog = host.mirror.caughtUpCatalog,
               let rowids = try? catalog.bookRowList(bookID: bookID).rowids {
                var start = rowids.startIndex
                while start < rowids.endIndex {
                    let end = rowids.index(start, offsetBy: LibraryScale.maxMaterializedRows, limitedBy: rowids.endIndex) ?? rowids.endIndex
                    if let chunk = try? catalog.songs(rowids: rowids[start..<end]) {
                        songs.append(contentsOf: chunk.compactMap { library.admittedOutsideTheModel($0) })
                    }
                    start = end
                }
            }
        }
        if songs.isEmpty {
            // 书的归属整份读一次(每读一次要逐首查目录),不在筛每一首时重读。
            let placements = library.spokenWordBookIDs
            songs = syncCatalogKindSongs(.spokenWord, in: library).filter { placements[$0.id] == bookID }
        }
        guard !songs.isEmpty else { return nil }
        let store = SpokenWordStore.shared
        let books = SpokenWordBookGrouping.books(
            from: songs.map { SpokenWordBookSupport.item(for: $0, store: store) }
        )
        guard let book = books.first(where: { $0.id == bookID }) ?? books.first else { return nil }
        let songsByID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = book.items.compactMap { songsByID[$0.id] }
        guard let index = SpokenWordBookSupport.prepareStart(of: book, songs: ordered, from: itemID) else {
            return nil
        }
        return (ordered, index)
    }

    /// 歌曲模型不在内存里时 `siriSpokenWordStart` 的目录形态:找到的歌各在哪本书里(`bookPlacement`,
    /// 只认有声书),再把这几本书各自的章节从目录取出来、照书架的分书组成书。目录答不了时为 nil。
    private static func siriSpokenWordStartOutsideTheModel(
        forFound songs: [Song], namesItem: Bool, library: MusicLibrary
    ) async -> (book: SpokenWordBook, itemID: String?)? {
        guard let first = songs.first, let reader = library.readableCatalogReader else { return nil }
        let ids = namesItem ? [first.id] : songs.map(\.id)
        let placements: [String: String]
        do {
            placements = try await reader.read { catalog in
                var found: [String: String] = [:]
                for id in ids {
                    if let placement = try catalog.bookPlacement(songID: id), placement.kind == .spokenWord {
                        found[id] = placement.bookID
                    }
                }
                return found
            }
        } catch {
            plog("🎙️ Siri spoken-word lookup: catalog placement failed (\(error))")
            return nil
        }
        guard placements[first.id] != nil else { return nil }
        var books: [SpokenWordBook] = []
        for bookID in Set(placements.values).sorted() {
            if let found = await spokenWordBookOutsideTheModel(bookID: bookID, library: library) {
                books.append(found.book)
            }
        }
        guard let start = SiriSpokenWordRouting.start(
            forFoundSongIDs: songs.map(\.id),
            bookID: { placements[$0] },
            books: books,
            namesItem: namesItem
        ), let book = books.first(where: { $0.id == start.bookID }) else {
            return nil
        }
        plog("🎙️ Siri spoken-word lookup routed to its book from the catalog namesItem=\(namesItem)")
        return (book, start.itemID)
    }

    /// 一本书在曲库目录里的章节(库内顺序),直接按 `songBook_book` 索引在主线程外组成那本书。
    static func spokenWordBookOutsideTheModel(
        bookID: String, library: MusicLibrary
    ) async -> (book: SpokenWordBook, songs: [Song])? {
        guard let reader = library.readableCatalogReader else { return nil }
        let store = SpokenWordStore.shared
        let progress = SpokenWordBookProgressIndex.storedProgress(
            positions: store.positions,
            finishedAt: store.finishedAt
        )
        do {
            return try await reader.read { catalog in
                try catalog.spokenWordBook(id: bookID, kind: .spokenWord, progress: progress)
            }
        } catch {
            plog("🎙️ Siri spoken-word book: catalog chapters failed (\(error))")
            return nil
        }
    }

    /// Subscriptions are read from disk after launch; Siri may ask before.
    func siriPodcastShowsWhenLoaded(timeout: Duration = .seconds(3)) async -> [PodcastShow] {
        await Self.siriPodcastShowsWhenLoaded(store: .shared, timeout: timeout)
    }

    static func siriPodcastShowsWhenLoaded(
        store: PodcastStore = .shared,
        timeout: Duration = .seconds(3)
    ) async -> [PodcastShow] {
        store.loadIfNeeded()
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !store.isLoaded, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return store.shows
    }

    func siriPodcastCatalog(subscriptions: [PodcastShow], limit: Int = .max) -> [SiriPodcastShow] {
        Self.siriPodcastCatalog(subscriptions: subscriptions, limit: limit, library: musicLibrary)
    }

    static func siriPodcastCatalog(subscriptions: [PodcastShow], limit: Int = .max, library: MusicLibrary) -> [SiriPodcastShow] {
        let episodes = syncCatalogKindSongs(.podcast, in: library)
        var placements: [String: LibraryCatalogShowPlacement] = [:]
        if let catalog = library.catalogHost?.mirror.caughtUpCatalog, !episodes.isEmpty {
            placements = (try? catalog.podcastShowPlacements(songIDs: episodes.map(\.id))) ?? [:]
        }
        let showCount = placements.isEmpty
            ? library.localPodcastShowCount
            : Set(placements.values.map(\.showID)).count
        return SiriPodcastShow.catalog(
            subscriptions: subscriptions, libraryEpisodes: episodes,
            libraryShowCount: showCount, limit: limit
        ) { id in
            if let placement = placements[id], let title = placement.title {
                return (placement.showID, title)
            }
            guard let showID = library.localPodcastShowID(forSongID: id),
                  let title = library.localPodcastShowTitle(forSongID: id) else { return nil }
            return (showID, title)
        }
    }

    /// 交给 Siri 的播客清单(订阅 + 本机播客):等「可用」与目录可读后从曲库目录取。
    static func siriPodcastCatalogAnswering(
        subscriptions: [PodcastShow], limit: Int = .max, library: MusicLibrary
    ) async -> [SiriPodcastShow] {
        let deadline = ContinuousClock.now + .seconds(8)
        _ = await library.whenUsable(timeout: .seconds(8))
        await waitForReadableCatalog(library, until: deadline)
        if let answer = await siriPodcastCatalogOutsideTheModel(subscriptions: subscriptions, limit: limit, library: library) {
            return answer.shows
        }
        return SiriPodcastShow.catalog(subscriptions: subscriptions, libraryEpisodes: [], libraryShowCount: 0, limit: limit) { _ in
            nil
        }
    }

    /// 全部订阅加本机播客(问名字、按 id 取、意图里看有没有播客)。
    func siriPodcastCatalogAnswering() async -> [SiriPodcastShow] {
        _ = await siriPodcastShowsWhenLoaded()
        return await Self.siriPodcastCatalogAnswering(subscriptions: PodcastStore.shared.shows, library: musicLibrary)
    }

    /// 快捷指令的播客参数:最近在听的订阅在前,名额 `podcastShowLimit`。
    func siriShortcutPodcastShowsAnswering() async -> [SiriPodcastShow] {
        _ = await siriPodcastShowsWhenLoaded()
        let store = PodcastStore.shared
        let subscriptions = SiriListeningCatalog.shortcutShows(
            store.shows, recentShowIDs: store.inProgressEpisodes(limit: 50).map { $0.show.id }
        )
        return await Self.siriPodcastCatalogAnswering(
            subscriptions: subscriptions, limit: SiriListeningCatalog.podcastShowLimit, library: musicLibrary
        )
    }

    /// The episode the show page's play button would start, and what follows.
    func podcastPlanForIntent(showID: String) -> PodcastIntentPlan? {
        if let id = SiriPodcastShow.libraryID(for: showID) {
            return Self.libraryPodcastPlan(showID: id, in: musicLibrary)
        }
        return Self.subscriptionPodcastPlan(showID: showID, podcastStore: .shared)
    }

    /// The episode last listened to and not finished, across every show.
    func podcastPlanForInProgressEpisode() -> PodcastIntentPlan? {
        Self.podcastPlanForInProgressEpisode(in: musicLibrary)
    }

    func podcastPlanForEpisodeIntent(id: String) -> PodcastIntentPlan? {
        let store = PodcastStore.shared
        guard let found = store.episode(id: id), store.isSubscribed(found.show.id) else { return nil }
        return Self.podcastPlan(
            episode: found.episode,
            in: store.episodes(forShowID: found.show.id),
            showTitle: found.show.title,
            podcastStore: store
        )
    }

    /// Answers inside Siri's time budget. An episode on a cleartext host
    /// needs the confirmation only the app on screen can show.
    func startPodcastForIntent(_ plan: PodcastIntentPlan) async -> PrimuseIntentPlaybackStart {
        let player = playerService
        return await IntentResponseDeadline.race(within: .seconds(4)) {
            switch plan.playback {
            case .library(let queue):
                await player.play(queue: queue, startingAt: 0)
            case .subscription(let episode, let continuing):
                if !PodcastDownloadStore.shared.isDownloaded(episode.id) {
                    do {
                        _ = try await PodcastNetwork.reachableURL(for: episode.enclosureURL)
                    } catch PodcastNetwork.Failure.insecureHTTP {
                        return PrimuseIntentPlaybackStart.needsApp
                    } catch {}
                }
                await player.playPodcast(episode, continuing: continuing)
            }
            return .started
        } onTimeout: {
            .stillStarting
        }
    }
}
