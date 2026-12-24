#if os(tvOS)
import Foundation
import MusicKit
import PrimuseKit

/// Apple TV 上的 Apple Music 播放。
///
/// Apple Music 是 DRM 流:既读不到字节,也不能经 iPhone 中继转发,只有 MusicKit 的
/// `ApplicationMusicPlayer` 能播,而且它会独占音频会话。所以这里只负责三件事 ——
/// 授权、起播、把系统播放器的状态按固定节奏回灌出去;音频会话的交接由调用方
/// (`TVPlaybackCoordinator`)在移交前先停掉 `TVAudioEngine` 完成。
@MainActor
final class TVAppleMusicPlayer {
    /// 起播过程中的失败原因,已经是可以直接显示给用户的一句话。
    enum StartFailure: Error, Equatable {
        case notAuthorized(AppleMusicTVPlaybackPolicy.Readiness)
        case itemNotFound
        case playbackFailed(String)
    }

    /// 回灌给引擎的一拍状态。
    struct Tick: Equatable {
        struct SongInfo: Equatable {
            let id: String
            let title: String
            let artist: String
            let album: String
            let duration: TimeInterval?
            let artworkURL: String?
        }

        let currentTime: TimeInterval
        let duration: TimeInterval?
        let song: SongInfo?
        let isPlaying: Bool
        /// 系统播放器已经放完了整个队列 —— 调用方据此推进自己的播放队列。
        let didFinish: Bool
    }

    /// 与 `TVAudioEngine` 的周期观察器同频。逐字歌词靠引擎的墙钟外推按帧推进,
    /// 这里不需要更密。
    private static let mirrorInterval: Duration = .milliseconds(250)

    private var mirrorTask: Task<Void, Never>?
    private(set) var activeItemID: String?
    private var activeDuration: TimeInterval = 0
    /// 交给系统播放器的那串曲目和从哪首开始,条目没带歌时靠它认出放到了哪首。
    private var queued: (songs: [MusicKit.Song], start: Int) = ([], 0)
    private var queueFollower: AppleMusicQueueFollower?

    var authorizationState: AppleMusicAuthorizationState {
        Self.map(MusicAuthorization.currentStatus)
    }

    // MARK: 起播

    /// 起播一首歌。返回后调用方应开始消费 `startMirroring` 推来的状态。
    func play(
        itemID: String,
        startAt: TimeInterval,
        autoPlay: Bool,
        canContinue: () -> Bool
    ) async throws -> TimeInterval {
        let song = try await resolveSong(itemID: itemID)
        try checkCurrent(canContinue)
        try await ensureReady(for: song)
        return try await startQueue([song], startAt: startAt, autoPlay: autoPlay,
                                    canContinue: canContinue)
    }

    /// 整张专辑入队播放。`startTrackID` 给了就从那一首开始(专辑页「Apple Music 上的其余曲目」)。
    func playAlbum(id: String, startTrackID: String? = nil, autoPlay: Bool,
                   canContinue: () -> Bool) async throws -> TimeInterval {
        let request = MusicCatalogResourceRequest<MusicKit.Album>(
            matching: \.id, equalTo: MusicItemID(rawValue: id)
        )
        guard let album = try await request.response().items.first else {
            throw StartFailure.itemNotFound
        }
        let tracks = try await Self.songs(in: album.with([.tracks]).tracks)
        try checkCurrent(canContinue)
        let startIndex = startTrackID.flatMap { id in tracks.firstIndex { $0.id.rawValue == id } } ?? 0
        return try await playSongs(tracks, startIndex: startIndex, autoPlay: autoPlay, canContinue: canContinue)
    }

    /// 播放某位艺术家的热门曲目。
    func playArtistTopSongs(id: String, autoPlay: Bool, canContinue: () -> Bool) async throws -> TimeInterval {
        let request = MusicCatalogResourceRequest<MusicKit.Artist>(
            matching: \.id, equalTo: MusicItemID(rawValue: id)
        )
        guard let artist = try await request.response().items.first else {
            throw StartFailure.itemNotFound
        }
        let songs = try await artist.with([.topSongs]).topSongs ?? []
        try checkCurrent(canContinue)
        return try await playSongs(Array(songs), autoPlay: autoPlay, canContinue: canContinue)
    }

    /// 播放用户自己的 Apple Music 歌单。
    func playLibraryPlaylist(id: String, startID: String? = nil, shuffled: Bool = false, autoPlay: Bool, canContinue: () -> Bool) async throws -> TimeInterval {
        guard let tracks = try await Self.libraryPlaylistSongs(id: id, map: { $0 }) else {
            throw StartFailure.itemNotFound
        }
        try checkCurrent(canContinue)
        let ordered = shuffled ? tracks.shuffled() : tracks
        let index = startID.flatMap { selected in ordered.firstIndex { $0.id.rawValue == selected } }
        guard startID == nil || index != nil else { throw StartFailure.itemNotFound }
        return try await playSongs(ordered, startIndex: index ?? 0, autoPlay: autoPlay, canContinue: canContinue)
    }

    struct PlaylistRow: Identifiable, Sendable {
        let id: String
        let title: String
        let artist: String
    }

    nonisolated static func libraryPlaylistRows(id: String) async throws -> [PlaylistRow]? {
        try await libraryPlaylistSongs(id: id) {
            PlaylistRow(id: $0.id.rawValue, title: $0.title, artist: $0.artistName)
        }
    }

    /// 逐页读，详情页只保留展示字段。用户明确点播时再构造 MusicKit 队列。
    @concurrent
    nonisolated private static func libraryPlaylistSongs<Row: Sendable>(
        id: String, map: @Sendable (MusicKit.Song) -> Row
    ) async throws -> [Row]? {
        var request = MusicLibraryRequest<MusicKit.Playlist>()
        request.filter(matching: \.id, equalTo: MusicItemID(rawValue: id))
        request.limit = 1
        guard let playlist = try await request.response().items.first else { return nil }
        guard var batch = try await playlist.with([.tracks]).tracks else { return [] }
        var collected: [Row] = []
        while true {
            try Task.checkCancellation()
            for case .song(let song) in batch { collected.append(map(song)) }
            guard batch.hasNextBatch, let next = try await batch.nextBatch() else { break }
            batch = next
        }
        return collected
    }

    /// 同上：按资料库 id 查一首歌，也在后台创建和执行请求。
    @concurrent
    nonisolated private static func librarySong(id: MusicItemID) async throws -> MusicKit.Song? {
        var request = MusicLibraryRequest<MusicKit.Song>()
        request.filter(matching: \.id, equalTo: id)
        request.limit = 1
        return try await request.response().items.first
    }

    /// 专辑页补全(#2 的电视版):资料库里这张 Apple Music 专辑只收了几首时,目录里其余的曲目。
    struct AlbumRemainder: Equatable {
        struct Track: Equatable, Identifiable {
            let id: String
            let title: String
            let artist: String
            let duration: TimeInterval
            let number: Int
        }

        /// 目录里的专辑 ID,选中其中一首时整张专辑从那首开始放。
        let albumID: String
        let title: String
        let artist: String
        /// 资料库里没有的那几首,按专辑曲序。
        let tracks: [Track]
    }

    /// 按专辑名和艺人在目录里找到这张专辑,和资料库里已有的曲目对一遍,剩下的就是要补的。
    /// 没授权、放不了目录曲、目录里找不到或者已经收全时返回 nil。
    static func albumRemainder(
        title: String,
        artist: String,
        librarySongs: [PrimuseKit.Song]
    ) async -> AlbumRemainder? {
        guard !librarySongs.isEmpty,
              MusicAuthorization.currentStatus == .authorized,
              await canPlayCatalogContent(),
              let album = await AppleMusicCatalogNeighbors.album(matchingTitle: title, artist: artist),
              !Task.isCancelled else { return nil }
        let tracks = await AppleMusicCatalogNeighbors.tracks(of: album)
        guard !tracks.isEmpty, !Task.isCancelled else { return nil }
        let slots = AppleMusicAlbumCompletionPolicy.merge(
            catalogTracks: tracks.map {
                AppleMusicTrackIdentity(
                    itemID: $0.id.rawValue, title: $0.title, artist: $0.artistName,
                    album: $0.albumTitle, duration: $0.duration
                )
            },
            librarySongs: librarySongs.map {
                AppleMusicTrackIdentity(
                    itemID: $0.id, alternateIDs: [$0.filePath], title: $0.title, artist: $0.artistName,
                    album: $0.albumTitle, duration: $0.duration > 0 ? $0.duration : nil
                )
            }
        )
        let missing: [AlbumRemainder.Track] = slots.compactMap { slot in
            guard case .catalog(let offset) = slot else { return nil }
            let song = tracks[offset]
            return AlbumRemainder.Track(
                id: song.id.rawValue,
                title: song.title,
                artist: song.artistName,
                duration: song.duration ?? 0,
                number: song.trackNumber.flatMap { $0 > 0 ? $0 : nil } ?? offset + 1
            )
        }
        guard !missing.isEmpty else { return nil }
        plog("💿 Apple Music TV album '\(album.title)' library=\(librarySongs.count) missing=\(missing.count)")
        return AlbumRemainder(albumID: album.id.rawValue, title: album.title, artist: album.artistName,
                              tracks: missing)
    }

    /// 目录单曲放完接着放相似的歌(#166 的电视版):相似艺人与本人的热门曲接在系统播放器
    /// 队列后面,由 MusicKit 自己往下放,状态回灌照常把标题、封面换成正在放的那首。
    /// 电视端没有 Last.fm 凭据,只用 MusicKit 目录里的相似艺人;手机那一路见 `similarCatalogSongs`。
    func appendSimilarCatalogSongs(seedItemID: String, canContinue: () -> Bool) async {
        typealias Policy = AppleMusicCatalogContinuationPolicy
        guard activeItemID == seedItemID,
              let seed = try? await resolveSong(itemID: seedItemID),
              !Task.isCancelled, canContinue() else { return }
        let lists = await AppleMusicCatalogNeighbors.artistTopSongs(around: seed)
        guard !Task.isCancelled, canContinue(), activeItemID == seedItemID else { return }
        let seedKey = Policy.songKey(title: seed.title, artist: seed.artistName)
        var songsByID: [String: MusicKit.Song] = [:]
        for song in lists.joined() where songsByID[song.id.rawValue] == nil {
            songsByID[song.id.rawValue] = song
        }
        let picked = Policy.assemble(
            similarTracks: [],
            artistTopSongs: lists.map { $0.map(AppleMusicCatalogNeighbors.candidate) },
            isExcluded: { candidate in
                candidate.id == seedItemID
                    || Policy.songKey(title: candidate.title, artist: candidate.artist) == seedKey
            }
        )
        let songs = picked.compactMap { songsByID[$0.id] }
        guard !songs.isEmpty else {
            plog("♾️ Apple Music TV continuation found nothing for '\(seed.title)'")
            return
        }
        do {
            try await ApplicationMusicPlayer.shared.queue.insert(songs, position: .tail)
            queued.songs += songs
            queueFollower = nil
            plog("♾️ Apple Music TV continuation appended \(songs.count) songs after '\(seed.title)'")
        } catch {
            plog("⚠️Apple Music TV continuation insert failed: \(error.localizedDescription)")
        }
    }

    /// 把一串曲目交给系统播放器。返回起播那首的时长,供引擎先把进度条画对。
    private func playSongs(_ songs: [MusicKit.Song], startIndex: Int = 0, autoPlay: Bool,
                           canContinue: () -> Bool) async throws -> TimeInterval {
        guard songs.indices.contains(startIndex) else { throw StartFailure.itemNotFound }
        try await ensureReady(for: songs[startIndex])
        return try await startQueue(songs, startIndex: startIndex, startAt: 0, autoPlay: autoPlay,
                                    canContinue: canContinue)
    }

    private func checkCurrent(_ canContinue: () -> Bool) throws {
        try Task.checkCancellation()
        guard canContinue() else { throw CancellationError() }
    }

    private struct QueueStartError: Error {
        let underlying: Error
        let failedWhilePlaying: Bool
        let stage: String
    }

    private func startQueue(_ songs: [MusicKit.Song], startIndex: Int = 0, startAt: TimeInterval,
                            autoPlay: Bool, canContinue: () -> Bool) async throws -> TimeInterval {
        guard songs.indices.contains(startIndex) else { throw StartFailure.itemNotFound }
        let first = songs[startIndex]
        plog("Apple Music TV start id=\(first.id.rawValue) title=\(first.title) duration=\(first.duration ?? 0) queueCount=\(songs.count) startAt=\(startAt) autoPlay=\(autoPlay)")
        try checkCurrent(canContinue)
        let player = ApplicationMusicPlayer.shared
        do {
            try await prepareAndPlay(songs, startIndex: startIndex, startAt: startAt, autoPlay: autoPlay,
                                     canContinue: canContinue)
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as QueueStartError {
            let nsError = failure.underlying as NSError
            if AppleMusicQueueRecoveryPolicy.shouldTreatAsStarted(
                errorDomain: nsError.domain, errorCode: nsError.code,
                failedWhilePlaying: failure.failedWhilePlaying
            ) {
                plog("Apple Music TV play reported system error after playback started")
            } else {
                guard AppleMusicQueueRecoveryPolicy.shouldRetryWithStartingItemOnly(
                    errorDomain: nsError.domain, queueItemCount: songs.count
                ) else { throw Self.playbackFailure(failure.underlying) }
                try checkCurrent(canContinue)
                plog("Apple Music TV \(failure.stage) failed for \(songs.count)-item queue "
                     + "(\(Self.describe(nsError)); first=\(Self.describe(first))); retrying selected item")
                player.stop()
                try await Task.sleep(for: AppleMusicQueueRecoveryPolicy.retryDelay)
                try checkCurrent(canContinue)
                do {
                    try await prepareAndPlay([first], startAt: startAt, autoPlay: autoPlay,
                                             canContinue: canContinue)
                } catch is CancellationError {
                    throw CancellationError()
                } catch let retryFailure as QueueStartError {
                    let retryError = retryFailure.underlying as NSError
                    if !AppleMusicQueueRecoveryPolicy.shouldTreatAsStarted(
                        errorDomain: retryError.domain, errorCode: retryError.code,
                        failedWhilePlaying: retryFailure.failedWhilePlaying
                    ) {
                        plog("Apple Music TV retry failed at \(retryFailure.stage) "
                             + "(\(Self.describe(retryError)))")
                        try await startCatalogEquivalent(
                            of: first, startAt: startAt, autoPlay: autoPlay,
                            canContinue: canContinue, failure: retryFailure.underlying
                        )
                    }
                }
            }
        }
        try checkCurrent(canContinue)
        activeItemID = first.id.rawValue
        activeDuration = first.duration ?? 0
        plog("Apple Music TV start returned id=\(first.id.rawValue) status=\(player.state.playbackStatus) time=\(player.playbackTime) entry=\(player.queue.currentEntry?.id ?? "nil")")
        return first.duration ?? 0
    }

    /// 资料库条目在电视上 prepare 一直失败(MPMusicPlayerControllerErrorDomain 6/10,09-28 起每次都是
    /// 资料库条目),换成目录里的同一首再起播一次。找不到目录条目或仍然失败就照原来的错误报出去。
    private func startCatalogEquivalent(
        of song: MusicKit.Song,
        startAt: TimeInterval,
        autoPlay: Bool,
        canContinue: () -> Bool,
        failure: Error
    ) async throws {
        guard AppleMusicTVPlaybackPolicy.usesUserLibraryLookup(itemID: song.id.rawValue),
              let catalogSong = await Self.catalogEquivalent(of: song) else {
            throw Self.playbackFailure(failure)
        }
        try checkCurrent(canContinue)
        ApplicationMusicPlayer.shared.stop()
        do {
            try await prepareAndPlay([catalogSong], startAt: startAt, autoPlay: autoPlay,
                                     canContinue: canContinue)
            plog("Apple Music TV library item started from its catalog equivalent")
        } catch is CancellationError {
            throw CancellationError()
        } catch let catalogFailure as QueueStartError {
            let catalogError = catalogFailure.underlying as NSError
            guard AppleMusicQueueRecoveryPolicy.shouldTreatAsStarted(
                errorDomain: catalogError.domain, errorCode: catalogError.code,
                failedWhilePlaying: catalogFailure.failedWhilePlaying
            ) else {
                plog("Apple Music TV catalog equivalent failed at \(catalogFailure.stage) "
                     + "(\(Self.describe(catalogError)))")
                throw Self.playbackFailure(failure)
            }
        }
    }

    /// 资料库条目对应的目录条目:播放参数里的 catalogId / globalId,或分享链接里的 `?i=`。
    private static func catalogEquivalent(of song: MusicKit.Song) async -> MusicKit.Song? {
        var candidates: [String] = []
        if let playParameters = song.playParameters,
           let data = try? JSONEncoder().encode(playParameters),
           let object = try? JSONSerialization.jsonObject(with: data) {
            collectCatalogIDs(from: object, into: &candidates)
        }
        if let url = song.url,
           let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            candidates += items.filter { $0.name.lowercased() == "i" }.compactMap(\.value)
        }
        var tried = Set<String>()
        for id in candidates where !id.isEmpty && !id.hasPrefix("i.") && tried.insert(id).inserted {
            var request = MusicCatalogResourceRequest<MusicKit.Song>(
                matching: \.id, equalTo: MusicItemID(rawValue: id)
            )
            if #available(tvOS 26.4, *) {
                request.options = [.findEquivalents]
            }
            if let catalogSong = try? await request.response().items.first {
                return catalogSong
            }
        }
        plog("Apple Music TV no catalog equivalent for library item (candidates=\(tried.count))")
        return nil
    }

    private static func collectCatalogIDs(from object: Any, into candidates: inout [String]) {
        if let dictionary = object as? [String: Any] {
            for (key, value) in dictionary {
                let normalizedKey = key.lowercased().filter(\.isLetter)
                if normalizedKey == "catalogid" || normalizedKey == "globalid" {
                    if let text = value as? String {
                        candidates.append(text)
                    } else if let number = value as? NSNumber {
                        candidates.append(number.stringValue)
                    }
                } else {
                    collectCatalogIDs(from: value, into: &candidates)
                }
            }
        } else if let array = object as? [Any] {
            for value in array { collectCatalogIDs(from: value, into: &candidates) }
        }
    }

    private func prepareAndPlay(_ songs: [MusicKit.Song], startIndex: Int = 0, startAt: TimeInterval,
                                autoPlay: Bool, canContinue: () -> Bool) async throws {
        try checkCurrent(canContinue)
        let player = ApplicationMusicPlayer.shared
        queued = (songs, startIndex)
        queueFollower = nil
        player.queue = ApplicationMusicPlayer.Queue(for: songs, startingAt: songs[startIndex])
        do {
            try await player.prepareToPlay()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw QueueStartError(underlying: error, failedWhilePlaying: false, stage: "prepare")
        }
        try checkCurrent(canContinue)
        if startAt > 0 { player.playbackTime = startAt }
        guard autoPlay else { return }
        do {
            try await player.play()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw QueueStartError(underlying: error, failedWhilePlaying: true, stage: "play")
        }
    }

    /// `MPMusicPlayerControllerErrorDomain` 的数字码没有公开含义，只记域和码查不出原因：
    /// 连同说明文字和底层错误一起记。
    private static func describe(_ error: NSError) -> String {
        var text = "domain=\(error.domain), code=\(error.code): \(error.localizedDescription)"
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            text += " underlying=\(underlying.domain)/\(underlying.code): \(underlying.localizedDescription)"
        }
        return text
    }

    /// 起播那首是资料库条目还是目录条目、带没带播放参数（不记 ID）。
    private static func describe(_ song: MusicKit.Song) -> String {
        let kind = AppleMusicTVPlaybackPolicy.usesUserLibraryLookup(itemID: song.id.rawValue) ? "library" : "catalog"
        return song.playParameters == nil ? "\(kind) noPlayParameters" : kind
    }

    private static func playbackFailure(_ error: Error) -> StartFailure {
        let nsError = error as NSError
        if nsError.domain == AppleMusicQueueRecoveryPolicy.musicPlayerErrorDomain {
            return .playbackFailed(PMString("ext.tv.appleMusic.failed"))
        }
        return .playbackFailed(error.localizedDescription)
    }

    /// 关系集合可能分页,要全部取完再入队,否则只播到第一页就结束。
    private static func songs(
        in tracks: MusicItemCollection<MusicKit.Track>?
    ) async throws -> [MusicKit.Song] {
        guard var batch = tracks else { return [] }
        var collected = Array(batch)
        while batch.hasNextBatch {
            try Task.checkCancellation()
            guard let next = try await batch.nextBatch() else { break }
            collected.append(contentsOf: next)
            batch = next
        }
        return collected.compactMap { track in
            if case .song(let song) = track { return song }
            return nil
        }
    }

    private func resolveSong(itemID: String) async throws -> MusicKit.Song {
        let id = MusicItemID(rawValue: itemID)
        let song: MusicKit.Song?
        if AppleMusicTVPlaybackPolicy.usesUserLibraryLookup(itemID: itemID) {
            song = try await Self.librarySong(id: id)
        } else {
            let request = MusicCatalogResourceRequest<MusicKit.Song>(matching: \.id, equalTo: id)
            song = try await request.response().items.first
        }
        guard let song else { throw StartFailure.itemNotFound }
        return song
    }

    /// 授权 + 订阅前置检查。没问过就地发起授权请求,免得让用户自己去设置里找。
    private func ensureReady(for song: MusicKit.Song) async throws {
        let playbackSource = AppleMusicPlaybackSourceResolver.resolve(
            itemID: song.id.rawValue,
            explicitCatalogIDs: [],
            genericPlayParameterIDs: [],
            confirmedLibraryIDs: []
        )
        var authorization = authorizationState
        if authorization == .notDetermined {
            authorization = Self.map(await MusicAuthorization.request())
        }
        let canPlayCatalog = await Self.canPlayCatalogContent()
        let readiness = AppleMusicTVPlaybackPolicy.readiness(
            authorization: authorization,
            canPlayCatalogContent: canPlayCatalog,
            playbackSource: playbackSource
        )
        guard readiness == .ready else { throw StartFailure.notAuthorized(readiness) }
    }

    /// 与 iPhone 端同一种问法:一次性读当前订阅状态,不要挂在
    /// `subscriptionUpdates` 那条无限流上等第一拍。
    private static func canPlayCatalogContent() async -> Bool {
        (try? await MusicSubscription.current)?.canPlayCatalogContent ?? false
    }

    // MARK: 传输控制

    func pause() {
        plog("Apple Music TV pause requested id=\(activeItemID ?? "nil")")
        ApplicationMusicPlayer.shared.pause()
    }

    func resume() async {
        plog("Apple Music TV resume requested id=\(activeItemID ?? "nil")")
        try? await ApplicationMusicPlayer.shared.play()
    }

    func seek(to seconds: TimeInterval) {
        ApplicationMusicPlayer.shared.playbackTime = max(0, seconds)
    }

    func stop() {
        plog("Apple Music TV stop requested id=\(activeItemID ?? "nil")")
        mirrorTask?.cancel()
        mirrorTask = nil
        activeItemID = nil
        activeDuration = 0
        queued = ([], 0)
        queueFollower = nil
        let player = ApplicationMusicPlayer.shared
        player.stop()
        player.queue = ApplicationMusicPlayer.Queue()
    }

    // MARK: 状态回灌

    /// 周期性地把系统播放器的状态交给 `onTick`,直到被取消或队列放完。
    func startMirroring(onTick: @escaping @MainActor (Tick) -> Void) {
        mirrorTask?.cancel()
        mirrorTask = Task { @MainActor [weak self] in
            var sawPlayback = false
            var furthestTime: TimeInterval = 0
            var previousState = ""
            var lastProgressLog: TimeInterval = -5
            var observedItemID: String?
            var observedDuration = self?.activeDuration ?? 0
            while !Task.isCancelled {
                guard let self, self.activeItemID != nil else { return }
                let player = ApplicationMusicPlayer.shared
                let isPlaying = player.state.playbackStatus == .playing
                let time = player.playbackTime
                let song = self.songInfo(for: player.queue.currentEntry)
                if let song {
                    if let observedItemID, observedItemID != song.id {
                        sawPlayback = false
                        furthestTime = 0
                        observedDuration = 0
                    }
                    observedItemID = song.id
                    if let duration = song.duration, duration > 0 { observedDuration = duration }
                }
                if isPlaying { sawPlayback = true }
                furthestTime = max(furthestTime, time)
                let state = "\(player.state.playbackStatus)|\(song?.id ?? "nil")"
                if state != previousState || time - lastProgressLog >= 30 {
                    plog("Apple Music TV state requested=\(self.activeItemID ?? "nil") status=\(player.state.playbackStatus) current=\(song?.id ?? "nil") title=\(song?.title ?? "nil") time=\(time) furthest=\(furthestTime) duration=\(observedDuration) sawPlayback=\(sawPlayback)")
                    previousState = state
                    lastProgressLog = time
                }
                // 当前条目在 tvOS 正常播放时也可能为空，时长保留起播与最近条目的值。
                let didFinish = AppleMusicTVPlaybackPolicy.didFinishPlayback(
                    hasObservedPlayingState: sawPlayback,
                    isStopped: player.state.playbackStatus == .stopped,
                    hasCurrentEntry: player.queue.currentEntry != nil,
                    duration: observedDuration,
                    furthestObservedTime: furthestTime
                )
                if didFinish {
                    plog("Apple Music TV finish detected requested=\(self.activeItemID ?? "nil") time=\(time) furthest=\(furthestTime)")
                }
                // 时长在起播时就拿到了,这里不再从队列条目里二次读取 ——
                // 队列条目的 item 类型会随 MusicKit 版本增删 case,没必要为一个
                // 已知值去依赖它。
                onTick(
                    Tick(
                        currentTime: time,
                        duration: song?.duration,
                        song: song,
                        isPlaying: isPlaying,
                        didFinish: didFinish
                    )
                )
                if didFinish { return }
                try? await Task.sleep(for: isPlaying ? Self.mirrorInterval : .milliseconds(500))
            }
        }
    }

    func stopMirroring() {
        mirrorTask?.cancel()
        mirrorTask = nil
    }

    /// 正在放的是哪首。条目可能只有歌名没有歌:先在交给系统的那串曲目里认,认不出就照系统
    /// 显示的来,不能让画面停在上一首。单曲没有「下一首」,保持起播时的显示。
    private func songInfo(for entry: MusicKit.MusicPlayer.Queue.Entry?) -> Tick.SongInfo? {
        guard let entry else { return nil }
        if case .song(let song) = entry.item { return Self.songInfo(song) }
        guard queued.songs.count > 1 else { return nil }
        if queueFollower == nil {
            queueFollower = AppleMusicQueueFollower(
                songs: queued.songs.map(Self.identity), entryIDs: queued.songs.map { _ in UUID() },
                nativeEntryIDs: [], startingAt: queued.start
            )
        }
        let entries = Array(ApplicationMusicPlayer.shared.queue.entries)
        queueFollower?.matchQueue(nativeIDs: entries.map(\.id), isPoll: true) { Self.described(entries[$0]) }
        switch queueFollower?.follow(entry.id, among: entries.map(\.id), entry: { Self.described(entry) }) {
        case .row(let row) where queued.songs.indices.contains(row):
            return Self.songInfo(queued.songs[row])
        case .unlisted:
            return Tick.SongInfo(
                id: "entry:\(entry.title)\n\(entry.subtitle ?? "")", title: entry.title, artist: entry.subtitle ?? "",
                album: "", duration: nil, artworkURL: entry.artwork?.url(width: 800, height: 800)?.absoluteString
            )
        default:
            return nil
        }
    }

    private static func songInfo(_ song: MusicKit.Song) -> Tick.SongInfo {
        Tick.SongInfo(
            id: song.id.rawValue,
            title: song.title,
            artist: song.artistName,
            album: song.albumTitle ?? "",
            duration: song.duration,
            artworkURL: song.artwork?.url(width: 800, height: 800)?.absoluteString
        )
    }

    private static func identity(_ song: MusicKit.Song) -> AppleMusicTrackIdentity {
        AppleMusicTrackIdentity(
            itemID: song.id.rawValue, title: song.title, artist: song.artistName,
            album: song.albumTitle, duration: song.duration
        )
    }

    private static func described(_ entry: MusicKit.MusicPlayer.Queue.Entry) -> AppleMusicQueueFollower.Entry {
        var song = entry.transientItem as? MusicKit.Song
        if case .song(let resolved) = entry.item { song = resolved }
        return AppleMusicQueueFollower.Entry(
            id: entry.id, song: song.map(identity), title: entry.title, subtitle: entry.subtitle
        )
    }

    private static func map(_ status: MusicAuthorization.Status) -> AppleMusicAuthorizationState {
        switch status {
        case .authorized: return .authorized
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }
}
#endif
