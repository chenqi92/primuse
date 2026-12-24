import Foundation
import PrimuseKit

/// P2 过渡规则:目录可读(`catalogHost.revisions.isReadable`)时播放器、队列、首页读目录,
/// 否则照旧读内存模型。读目录出错也退回内存模型。
enum PlaybackCatalogAccess {
    /// 目录现在能读就给读接口,否则 nil。
    @MainActor
    static func reader(for library: MusicLibrary?) -> LibraryCatalogReader? {
        guard let host = library?.catalogHost, host.revisions.isReadable else { return nil }
        return host.reader
    }
}

/// `queueLibraryFromCatalog` 的结果。
enum CatalogLibraryQueueOutcome: Equatable, Sendable {
    /// 目录不能用(还没迁完、读失败):调用方照旧走内存路径。
    case unavailable
    /// 队列装上了。
    case installed
    /// 列表一首能放的都没有,或者点的那首已经不在可见曲库里;什么也没动。
    case nothingToPlay
    /// 准备期间来了新的请求,这一个作废。
    case superseded
}

extension AudioPlayerService {
    // MARK: - Whole-library requests from the catalog

    /// 整库播放(播放全部、随机全部、从这首开始、点歌接整库)在目录上排队:id 列表在目录里拼、
    /// 在主线程外过滤与打乱,只物化装进播放器的那一窗(`QueueWindowPolicy`),其余照旧记在续接里。
    /// 与 `play(queueIDs:)` 的内存路径给出同一张列表、同一套顺序规则(见 `planLibraryQueue`)。
    ///
    /// - Parameter willInstall: 确实要装队列时、装之前在主线程上调用(关随机、捐 Siri 交互)。
    ///   列表一首能放的都没有、请求被后来的取代时不调用,和原来「没有歌就什么也不动」一致。
    /// - Returns: false 表示目录不能用(还没迁完、读失败),调用方照旧走 `play(queueIDs:)`;
    ///   true 表示这次请求已经处理(放了、被取代、或者没有可放的歌)。
    @discardableResult
    func playLibraryFromCatalog(
        _ request: CatalogLibraryQueueRequest,
        caller: String = #fileID,
        callerLine: Int = #line,
        willInstall: () -> Void = {}
    ) async -> Bool {
        await queueLibraryFromCatalog(request, caller: caller, callerLine: callerLine, willInstall: willInstall) != .unavailable
    }

    /// 同 `playLibraryFromCatalog`,但分得清处理的结果(Siri 要据此答复放了还是没找到)。
    func queueLibraryFromCatalog(
        _ request: CatalogLibraryQueueRequest,
        caller: String = #fileID,
        callerLine: Int = #line,
        willInstall: () -> Void = {}
    ) async -> CatalogLibraryQueueOutcome {
        guard let library, let reader = PlaybackCatalogAccess.reader(for: library) else { return .unavailable }
        if !request.leadingIDs.isEmpty {
            let present: [String: Song]
            do {
                present = try await reader.songsByID(request.leadingIDs, visibility: .visible)
            } catch {
                return .unavailable
            }
            // 目录跟写内存有一小段滞后:前面那几首(点的那首、最近播放)内存里可见、目录里还没有时,
            // 整个请求走内存路径,免得点的歌被当成「不在曲库」挑掉、从别的歌开始放。
            if request.leadingIDs.contains(where: { present[$0] == nil && library.visibleSong(id: $0) != nil }) {
                plog("🎶 Catalog queue request: leading songs not in the catalog yet; using the in-memory library")
                return .unavailable
            }
            // 点的那首已经不在可见曲库里:什么也不做,也不打断别的还在准备的请求(同原来先查再排队)。
            if request.requiresFirstLeadingSong, let first = request.leadingIDs.first, present[first] == nil {
                plog("🎶 Catalog queue request: the requested song is not in the visible library")
                return .nothingToPlay
            }
        }
        queueRequestToken &+= 1
        let token = queueRequestToken
        // 随机的整库请求也按抽歌偏好(#332)排,连着放的歌(#335)排在一起 —— 同 `play(queueIDs:)`。
        let isShuffled = !(request.order == .asGiven || request.order == .rotatedToStart)
        let weighting = isShuffled ? shuffleWeighting() : nil
        let linkGraph = isShuffled ? shuffleLinkGraph() : .empty
        let neighborIDs = linkGraph.isEmpty ? [] : Self.shuffleLinkNeighborIDs(in: library, graph: linkGraph)
        let startedAt = ProcessInfo.processInfo.systemUptime
        let plan: CatalogLibraryQueuePlan
        do {
            plan = try await reader.planLibraryQueue(
                request, weighting: weighting, linkGraph: linkGraph, linkNeighborIDs: neighborIDs
            )
        } catch {
            // 等目录的这段时间里又来了新的请求:这一个作废,不再退回内存路径去盖掉它。
            guard queueRequestToken == token else { return .superseded }
            plog("🎶 Catalog queue request failed (\(error)); using the in-memory library")
            return .unavailable
        }
        guard queueRequestToken == token else {
            plog("🎶 Catalog queue request superseded while preparing")
            return .superseded
        }
        let prepareMS = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
        switch plan {
        case .missingFirstLeadingSong:
            plog("🎶 Catalog queue request: the requested song is not in the visible library")
            return .nothingToPlay
        case .empty(let requestedCount):
            plog("🎶 Catalog queue request of \(requestedCount) ids resolved to nothing")
            return .nothingToPlay
        case .prepared(let prepared, let requestedCount):
            plog("🎶 Catalog queue request ids=\(requestedCount) order=\(request.order) installed=\(prepared.items.count) continuation=\(prepared.continuation?.requestedCount ?? 0) prepare=\(prepareMS)ms")
            willInstall()
            await play(prepared: prepared, startsAtChosenSong: request.startsAtChosenSong, caller: caller, callerLine: callerLine)
            return .installed
        }
    }

    /// 随机连播(#335)可能带进列表的歌:设了「接着放下一首」的歌的下一首、设了「先放上一首」的
    /// 歌的上一首。`ShuffleLinkPolicy.bringingLinkedSongs` 只会拿这些去问 `includes`。
    static func shuffleLinkNeighborIDs(in library: MusicLibrary, graph: ShuffleLinkGraph) -> [String] {
        var ids: [String] = []
        for songID in library.songIDs(forPlaylist: MusicLibrary.shuffleLinkNextPlaylistID) {
            if let next = graph.successor(of: songID) { ids.append(next) }
        }
        for songID in library.songIDs(forPlaylist: MusicLibrary.shuffleLinkPreviousPlaylistID) {
            if let previous = graph.predecessor(of: songID) { ids.append(previous) }
        }
        return ids
    }

    // MARK: - Continuation refill from the catalog

    /// 续接的下一批(`QueueWindowPolicy.refillBatch` 首)从目录按 id 取,主线程外;取到后与内存路径
    /// 一样接到队尾(`appendContinuation`)。返回 true 表示这一批交给目录了(或已经在取)。
    /// 目录读失败时退回内存路径。
    func refillQueueFromCatalog(_ continuation: QueueContinuation, library: MusicLibrary) -> Bool {
        guard let reader = PlaybackCatalogAccess.reader(for: library) else { return false }
        guard queueContinuationReadTask == nil else { return true }
        let repeatsAll = repeatMode == .all
        let token = continuation.token
        let keepsExcluded = playsOnlyExcludedSongs
        queueContinuationReadTask = Task { [weak self] in
            var remainder = continuation
            var additions: [Song] = []
            do {
                while additions.count < QueueWindowPolicy.refillBatch {
                    let ids = remainder.takeNext(
                        maxCount: QueueWindowPolicy.refillBatch - additions.count,
                        repeatsAll: repeatsAll
                    )
                    guard !ids.isEmpty else { break }
                    // 同内存路径:还在可见曲库里、能放的才接上,先后不变。
                    let found = try await reader.orderedSongs(
                        ids: ids, visibility: .visible, playableOnly: true, includesExcluded: keepsExcluded
                    )
                    if found.count == ids.count {
                        additions.append(contentsOf: found)
                    } else {
                        // 目录跟写内存有一小段滞后:目录里没有的(刚加进来的歌)再问内存模型。
                        let byID = Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                        for id in ids {
                            if let song = byID[id] ?? library.visibleSong(id: id), song.isPlayable {
                                additions.append(song)
                            }
                        }
                    }
                }
            } catch {
                // 续接换过(`queueContinuation` 的 didSet 会取消这个任务)就不用再管。
                guard !Task.isCancelled, let self else { return }
                plog("🎶 Queue continuation catalog read failed (\(error)); reading the in-memory library")
                self.queueContinuationReadTask = nil
                self.refillQueueFromContinuationIfNeeded(allowsCatalog: false)
                return
            }
            guard !Task.isCancelled, let self else { return }
            guard self.queueContinuation?.token == token else {
                self.queueContinuationReadTask = nil
                return
            }
            // `appendContinuation` 换掉 `queueContinuation`,它的 didSet 顺带清掉这个任务。
            self.appendContinuation(additions, remainder: remainder.isExhausted ? nil : remainder)
        }
        return true
    }

    /// 眼下排着的全是标成「不放进资料库」的歌:这条队列是从音乐源的文件页点的,后面的照样接上。别的队列(播放中才把文件夹
    /// 标掉的)已经排着的照放,接下一批时不再要它们。
    var playsOnlyExcludedSongs: Bool {
        guard let exclusions = library?.shownExclusions, !queueEntries.isEmpty else { return false }
        return queueEntries.allSatisfy { exclusions.excludes($0.song) }
    }

    /// 启动期间曲库尚未可用(`!library.isUsable`)时续接下一批:指定了音乐源范围时走 `prepareStartupSongs` 过滤。
    func prepareColdStartupContinuation(
        _ request: QueueContinuation,
        repeatsAll: Bool,
        library: MusicLibrary
    ) async -> PreparedQueueRequest<Song>? {
        guard let sources = request.musicSourceIDs else {
            return await library.prepareStartupContinuation(request, repeatsAll: repeatsAll, keepsExcluded: playsOnlyExcludedSongs)
        }
        var remainder = request
        var items: [Song] = []
        while items.count < QueueWindowPolicy.refillBatch {
            let ids = remainder.takeNext(
                maxCount: QueueWindowPolicy.refillBatch - items.count,
                repeatsAll: repeatsAll
            )
            guard !ids.isEmpty else { break }
            guard let matched = await library.prepareStartupSongs(
                ids: ids, sourceIDs: sources, musicOnly: true
            ) else { return nil }
            items.append(contentsOf: matched)
        }
        return PreparedQueueRequest(
            items: items,
            selectedIndex: 0,
            continuation: remainder.isExhausted ? nil : remainder
        )
    }

    // MARK: - Session restore lookups

    /// 恢复会话、恢复音乐队列时按 id 取能放的歌。目录可读时从目录取;nil 表示调用方照旧读内存模型。
    static func catalogPlayableSongs(
        ids: Set<String>,
        library: MusicLibrary,
        visibility: LibraryCatalogVisibility,
        includesExcluded: Bool = false
    ) async -> [String: Song]? {
        guard let reader = PlaybackCatalogAccess.reader(for: library) else { return nil }
        guard !ids.isEmpty else { return [:] }
        do {
            let rows = try await reader.songsByID(
                ids, visibility: visibility, playableOnly: true, includesExcluded: includesExcluded
            )
            // 目录还没跟上内存(上次退出前刚加的歌还没写进目录)时,缺的那几首内存里能放就整批读内存,
            // 免得恢复出来的队列少歌、当前那首被当成不可用。
            let lagging = ids.contains { id in
                guard rows[id] == nil else { return false }
                let song = visibility.includesDisabledSources ? library.storedSong(id: id) : library.visibleSong(id: id)
                return song?.isPlayable == true
            }
            if lagging {
                plog("🎶 Playback restore: catalog is behind the library; using the in-memory library")
                return nil
            }
            return rows
        } catch {
            plog("🎶 Playback restore catalog read failed (\(error)); using the in-memory library")
            return nil
        }
    }

    /// 恢复会话时按 id 取能放的歌(上次退出时排着的都要,标成「不放进资料库」的也在内)。`catalogCouldNotAnswer`:曲库有目录却读不了(没跟上、读失败),这次拿不到的歌
    /// 不能当成「歌没了」;没有目录的曲库以内存模型为准,照旧。
    static func restoreLookupSongs(
        ids: Set<String>,
        library: MusicLibrary,
        startupSourceIDs: Set<String>?
    ) async -> (songs: [Song], catalogCouldNotAnswer: Bool) {
        if let startupSourceIDs, let saved = await library.prepareStartupSongs(
            ids: Array(ids), sourceIDs: startupSourceIDs, keepsExcluded: true
        ) {
            return (saved.filter(\.isPlayable), false)
        }
        await library.whenUsable()
        if let catalogRows = await catalogPlayableSongs(
            ids: ids, library: library, visibility: .visible, includesExcluded: true
        ) {
            return (Array(catalogRows.values), false)
        }
        return await MainActor.run {
            (ids.compactMap { library.unobservedVisibleSong(id: $0) }.filter(\.isPlayable), library.catalogHost != nil)
        }
    }

    /// 存着的队列一首都接不上时再问一句:这些歌是不是还在,只是来源关着。问不出来按「还在」算,会话先留着。
    static func hasSwitchedOffSongs(
        ids: Set<String>,
        outsideLibrarySongs: SavedSongsOutsideLibrary,
        library: MusicLibrary?
    ) async -> Bool {
        if outsideLibrarySongs.unavailableIDs.contains(where: { ids.contains($0) }) { return true }
        guard let library else { return false }
        if let saved = await library.prepareStartupSavedQueue(ids: Array(ids)) { return !saved.isEmpty }
        guard library.isUsable else { return true }
        let rows = await catalogPlayableSongs(ids: ids, library: library, visibility: .includingDisabledSources)
        return rows?.isEmpty != true
    }

    /// 上次没接上是因为来源关着:有来源开关变了,播放器又还空着,就再试一次(停着,不自动开始放)。
    func retrySessionRestoreAfterSourceChange() {
        guard currentSong == nil, playbackSessionRestoreLifecycle.restoreCouldNotBeAttempted else { return }
        Task { @MainActor [weak self] in
            let services = AppServices.shared
            await self?.restorePlaybackSessionIfAvailable(
                startupSourceIDs: Set(services.sourcesStore.sources.filter(\.isEnabled).map(\.id)),
                radioStations: services.radioStationsStore.allStations
            )
        }
    }

    static let unattemptedSessionRestoreRetryDelays: [Duration] = [.seconds(3), .seconds(10), .seconds(30), .seconds(60)]

    /// 没能试的会话恢复(曲库答不上来)在同一次启动里隔一阵再试几次;目录一能读就接上。只由第一次没能试的那一轮排,
    /// 重试自己再没能试时不再另起一条。到时已经有人在放别的、或者恢复已经看过会话,就停。
    func scheduleUnattemptedSessionRestoreRetry(startupSourceIDs: Set<String>?, radioStations: [RadioStation]?) {
        plog("Playback session restore postponed: the library could not answer (retries=\(playbackSessionRestoreLifecycle.unattemptedRetries))")
        guard playbackSessionRestoreLifecycle.unattemptedRetries == 0 else { return }
        Task { @MainActor [weak self] in
            for delay in Self.unattemptedSessionRestoreRetryDelays {
                try? await Task.sleep(for: delay)
                guard let self, self.playbackSessionRestoreLifecycle.restoreCouldNotBeAttempted else { return }
                await self.restorePlaybackSessionIfAvailable(startupSourceIDs: startupSourceIDs, radioStations: radioStations)
            }
        }
    }
}

// MARK: - Queue songs the library does not hold

extension AudioPlayerService {
    /// 队列里曲库没有的歌另存一份,冷启动恢复会话时才找得回来:Apple Music 目录曲,
    /// 服务器专辑页和在线搜索里还没入库的歌。播客另有自己的一份,DLNA 投来的、只有歌名放不了的不留。
    func rememberSongsOutsideLibrary(current: Song) {
        let isQueued = queueEntries.indices.contains(currentIndex)
        var songs: [Song] = isQueued && queueEntries[currentIndex].song.id == current.id ? [] : [current]
        // 从眼前这一百首排起:超过上限时留下的是正在听的这一段。
        let start = isQueued ? currentIndex - currentIndex % 100 : 0
        songs += queueEntries[start...].map(\.song)
        songs += queueEntries[..<start].map(\.song)
        songs.removeAll { isExternalURLItem($0) || AppleMusicLibraryService.isNameOnly($0) }
        let lookup = library?.lookupOutsideTheModel
        // 曲库此刻答不上来:整条都是 Apple Music 的照存;混着别的就不动原来那份,等下一次存会话时再问。
        if lookup == nil, songs.contains(where: { $0.sourceID != AppleMusicLibraryIdentity.sourceID }) { return }
        SongsOutsideLibraryMemory.shared.remember(songs, notIn: lookup, of: library, beside: playbackSessionStore.url)
    }
}

/// 恢复会话时读回来的那几首曲库外的歌,按来源此刻能不能用分开:来源关着、或者还不认识的不接,但也不算没了。
struct SavedSongsOutsideLibrary: Sendable {
    // crash-pattern: allow library-array-property 只有存着的那条队列里曲库外的歌,至多 SongsOutsideLibraryMemory.limit(300)首
    let playable: [Song]
    let unavailableIDs: [String]

    init(_ songs: [Song], startupSourceIDs: Set<String>?, disabledSourceIDs: Set<String>) {
        func isAvailable(_ song: Song) -> Bool {
            // Apple Music 目录曲不看来源开关:没加 Apple Music 音乐源也能搜能放。
            if song.sourceID == AppleMusicLibraryIdentity.sourceID { return true }
            return !disabledSourceIDs.contains(song.sourceID)
                && startupSourceIDs?.contains(song.sourceID) != false
        }
        playable = songs.filter { isAvailable($0) }
        unavailableIDs = songs.filter { !isAvailable($0) }.map(\.id)
    }

    /// 这些歌是不是全在这一份里,不用问曲库。
    func covers(_ ids: Set<String>) -> Bool {
        ids.isSubset(of: playable.map(\.id))
    }
}

/// 队列里曲库没有的那几首歌,冷启动恢复播放会话时用。
///
/// 恢复只认曲库里的歌;这些歌不在曲库,把元数据另存一份小文件,恢复时读回来。
/// 和 `PodcastPlaybackMemory` 一个道理。在不在曲库到主线程外按 id 一次问清,这批歌变了才写。
@MainActor
final class SongsOutsideLibraryMemory {
    static let shared = SongsOutsideLibraryMemory()
    /// 续播一批十几首、专辑页一整张,几百首足够。
    private nonisolated static let limit = 300
    /// 一次问这么多首:按 id 的读连接主线程也在用,不一口气占住它。
    private nonisolated static let lookupBatch = 100

    private struct Question: Equatable {
        let url: URL
        let ids: [String]
        /// 两本删除账的版本:别的设备删掉的歌同步过来时不发通知,账变了就重新问。
        let removals: [UInt64]
    }

    private struct Saved: Equatable, Sendable {
        let url: URL
        let ids: Set<String>
    }

    private var asked: Question?
    private var writeTask: Task<Saved?, Never>?

    /// 跟会话文件放在一起(沿用原来只存 Apple Music 目录曲的那个文件)。
    private nonisolated static func fileURL(beside sessionURL: URL) -> URL {
        sessionURL.deletingLastPathComponent().appendingPathComponent("AppleMusic/now-playing-catalog-songs.json")
    }

    /// `lookup` 为 nil 时这批歌都按不在曲库里算。用户删掉的、从本机移除的歌也不在曲库里:还挂在队列里也不存,
    /// 免得下次打开又回来。
    func remember(
        _ songs: [Song], notIn lookup: LibraryCatalogSongLookup?, of library: MusicLibrary?, beside sessionURL: URL
    ) {
        let url = Self.fileURL(beside: sessionURL)
        let question = Question(
            url: url, ids: songs.map(\.id),
            removals: [library?.deletedSongIdentitiesRevision ?? 0, library?.deviceLocalExclusionRevision ?? 0]
        )
        guard asked != question else { return }
        asked = question
        let tombstones = library?.deletedSongIdentities ?? []
        let exclusions = library?.deviceLocalExcludedSongIdentities ?? []
        var prefixes: [String: String] = [:]
        for sourceID in Set(songs.map(\.sourceID)) {
            prefixes[sourceID] = library?.sourceIdentityResolver?(sourceID)
        }
        let sourcePrefixes = prefixes
        let previous = writeTask
        // 一次接一次地写,后到的那份不会被先发出的旧写入盖掉。
        writeTask = Task.detached(priority: .utility) { [weak self] in
            let saved = await previous?.value
            var seen = Set<String>()
            let candidates = songs.filter { song in
                guard seen.insert(song.id).inserted else { return false }
                return song.sourceID == AppleMusicLibraryIdentity.sourceID
                    || LibrarySongAdmissionPolicy.verdict(
                        for: song, prefix: sourcePrefixes[song.sourceID],
                        tombstones: tombstones, deviceExclusions: exclusions
                    ) == .admitted
            }
            var outside: [Song] = []
            do {
                if let lookup {
                    for start in stride(from: 0, to: candidates.count, by: Self.lookupBatch) {
                        let batch = Array(candidates[start..<min(start + Self.lookupBatch, candidates.count)])
                        for (song, sourceID) in zip(batch, try lookup.sourceIDs(ids: batch.map(\.id))) where sourceID == nil {
                            outside.append(song)
                        }
                    }
                } else {
                    outside = candidates
                }
            } catch {
                // 曲库中途答不了:原来那份不动,下一次存会话时再问。
                await self?.forgetAsked()
                return saved
            }
            let kept = Array(outside.prefix(Self.limit))
            let next = Saved(url: url, ids: Set(kept.map(\.id)))
            guard next != saved else { return saved }
            guard !kept.isEmpty else {
                try? FileManager.default.removeItem(at: url)
                return next
            }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(kept).write(to: url, options: .atomic)
                return next
            } catch {
                plog("Queue songs outside the library could not be saved: \(error.localizedDescription)")
                await self?.forgetAsked()
                return saved
            }
        }
    }

    private func forgetAsked() { asked = nil }

    /// 文件只有几百首的元数据,也不在主线程上读。
    func songs(beside sessionURL: URL) async -> [Song] {
        let url = Self.fileURL(beside: sessionURL)
        let pending = writeTask
        return await Task.detached(priority: .userInitiated) {
            _ = await pending?.value
            guard let data = try? Data(contentsOf: url),
                  let songs = try? JSONDecoder().decode([Song].self, from: data) else { return [] }
            return songs
        }.value
    }
}
