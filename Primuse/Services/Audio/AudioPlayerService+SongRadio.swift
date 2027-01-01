import Foundation
import PrimuseKit

/// 正在放的这台电台还在等服务器的什么：开始之后才到的推荐，或者快放完时请它接着给的那一批。
/// 换了队列，它跟着 `InstalledSongRadio` 一起没了，还在等的请求随之断开。
@MainActor
final class SongRadioServerLink {
    private(set) var waiting: Task<Void, Never>?
    /// 上一次请服务器接着给时正在放的那一条：同一首歌放着的时候只问一次。
    private(set) var askedWhilePlaying: UUID?
    /// 这台电台开始以后进过队列的歌：电台自己的，和听的人加进来的。
    // crash-pattern: allow song-id-collection-property 一台电台放进过队列的歌，几十到几百首
    private var queuedSongIDs: Set<String> = []

    deinit { waiting?.cancel() }

    /// 等新的就不再等旧的。
    func wait(askedWhilePlaying entryID: UUID? = nil, for arrival: @escaping @MainActor () async -> Void) {
        waiting?.cancel()
        if let entryID { askedWhilePlaying = entryID }
        waiting = Task { @MainActor [weak self] in
            await arrival()
            guard !Task.isCancelled else { return }
            self?.waiting = nil
        }
    }

    func noteQueued(_ entries: [QueueEntry]) { queuedSongIDs.formUnion(entries.lazy.map(\.song.id)) }

    /// App 自己换下来的，以后还能再推荐。
    func noteSwappedOut(_ songIDs: [String]) { queuedSongIDs.subtract(songIDs) }

    /// 进过队列、现在不在了的：听的人删掉的，或者放过以后清掉的。
    func takenOut(of entries: [QueueEntry]) -> Set<String> {
        queuedSongIDs.subtracting(entries.lazy.map(\.song.id))
    }
}

/// 点「歌曲电台」那一刻播放器在放什么，和等的这会儿听的人又做了什么。等服务器可能要几十秒，电台准备好时按它决定
/// 从哪里接上、出不出声、接在哪几首后面。
@MainActor
final class SongRadioStartPoint {
    /// 说好放完就停的那几样：睡眠定时、队列里的停止点、每首播完都停。
    private struct StopRequest: Equatable {
        let sleepSongID: String?
        let queueEntryID: UUID?
        let eachTrack: EachTrackStop?

        @MainActor
        init(_ player: AudioPlayerService) {
            sleepSongID = player.sleepStopAfterSongID
            queueEntryID = player.queueStopAfterEntryID
            eachTrack = player.eachTrackStop
        }
    }

    /// 还在等的那几个：手机上一个，车上一个。
    private static let waiting = NSHashTable<SongRadioStartPoint>.weakObjects()

    private let seedID: String
    private let seedWasCurrent: Bool
    private let hadCurrentSong: Bool
    private let wasPlaying: Bool
    private let wasAtTrackEnd: Bool
    private let wasLiveRadio: Bool
    private let stopRequest: StopRequest
    /// 见 `AudioPlayerService.castingCommandGeneration`：变了就是之后又有人按过播放或暂停。
    private let commandGeneration: UInt64
    private let playerID: ObjectIdentifier
    private var queueToken: UInt64
    /// 等的时候听的人加进队列的那几条。
    private var queuedEntryIDs: Set<UUID> = []

    init(seed: Song, on player: AudioPlayerService) {
        seedID = seed.id
        seedWasCurrent = player.currentSong?.id == seed.id
        hadCurrentSong = player.currentSong != nil
        wasPlaying = player.isPlaying
        wasAtTrackEnd = player.isAtTrackEnd
        wasLiveRadio = player.isLiveRadio
        stopRequest = StopRequest(player)
        commandGeneration = player.castingCommandGeneration
        playerID = ObjectIdentifier(player)
        queueToken = player.queueRequestToken
        Self.waiting.add(self)
    }

    /// 听的人往这个播放器的队列里加了几条。`emptyQueueRequest`：队列原来是空的，为它们新建了一条，
    /// 这是新建之前的请求号；只加歌、没有另外放别的，不算换了队列。
    fileprivate static func noteQueued(
        _ entryIDs: [UUID], on player: AudioPlayerService, startingQueueAfter emptyQueueRequest: UInt64?
    ) {
        for start in waiting.allObjects where start.playerID == ObjectIdentifier(player) {
            start.queuedEntryIDs.formUnion(entryIDs)
            if start.queueToken == emptyQueueRequest { start.queueToken = player.queueRequestToken }
        }
    }

    func placement(on player: AudioPlayerService) -> SongRadioPlacement {
        let keepsCurrent = staysPut(on: player)
        // 播放器清空了、换到或离开了广播：人已经另外选了。停着的广播后面也没有能接的队列。
        let changedKind = player.isLiveRadio != wasLiveRadio || (player.isLiveRadio && keepsCurrent)
        return .decide(
            seedWasCurrent: seedWasCurrent,
            queueWasReplaced: player.queueRequestToken != queueToken || changedKind
                || (hadCurrentSong && player.currentSong == nil),
            seedIsCurrent: player.currentSong?.id == seedID,
            queueRanOut: player.isAtTrackEnd && (!wasAtTrackEnd || hasNewerCommand(on: player)),
            staysPut: keepsCurrent
        )
    }

    /// 正在放（或停着）的这首留在原处，电台排在它后面、不自己出声：等的时候停下来了（人按了暂停、耳机拔了、
    /// 睡眠定时到点，或者说好放完就停的那首放完了），或者刚说好放完这首就停。队列自己放到头、播放出错停下的不算。
    fileprivate func staysPut(on player: AudioPlayerService) -> Bool {
        guard player.currentSong != nil else { return false }
        if player.isPlaying || player.isLoading {
            return player.stopsAfterCurrentSong && StopRequest(player) != stopRequest
        }
        if hasNewerCommand(on: player), player.askedStopCommand == player.castingCommandGeneration { return true }
        // 没在这里按暂停也停下了：来了电话，或者在投放的那台设备上按的。
        return wasPlaying && !player.isAtTrackEnd && player.lastPlaybackError == nil
    }

    /// 等的时候才打开（或换成）的「每首播完都停」。
    fileprivate func eachTrackStopIsNew(on player: AudioPlayerService) -> Bool {
        player.eachTrackStop != nil && player.eachTrackStop != stopRequest.eachTrack
    }

    /// 等的时候听的人加进来、还没放到的，按接下来的先后。
    fileprivate func songsQueuedMeanwhile(on player: AudioPlayerService) -> [Song] {
        guard !queuedEntryIDs.isEmpty else { return [] }
        return player.unplayedQueueEntries.filter { queuedEntryIDs.contains($0.id) }.map(\.song)
    }

    private func hasNewerCommand(on player: AudioPlayerService) -> Bool {
        player.castingCommandGeneration != commandGeneration
    }
}

extension SongRadioQueue {
    /// 装上并开始放。`start` 是点的那一刻：起始歌曲已经放完就不重放，人已经另外放了别的就不抢过来，
    /// 已经让它停下的只排好队列、不出声，等的时候自己加的歌接在当前这首后面。
    /// - Returns: false 表示没有装上。
    @MainActor
    @discardableResult
    func play(
        on player: AudioPlayerService, from start: SongRadioStartPoint? = nil, caller: String = #fileID
    ) async -> Bool {
        let placement = start?.placement(on: player) ?? .fromSeed
        guard placement != .superseded else { return false }
        let staysPut = start?.staysPut(on: player) ?? false
        let own = start?.songsQueuedMeanwhile(on: player) ?? []
        let (queue, index) = arranged(placement, current: player.currentSong, own: own)
        let ownIDs = Set(own.map(\.id))
        let radio = SongRadioContext(
            source: context.source, origins: context.origins.filter { !ownIDs.contains($0.key) }, run: context.run
        )
        if start?.eachTrackStopIsNew(on: player) == true {
            player.usePreparedQueueOrder()
        } else {
            // 电台按排好的先后一直放下去：退出随机，也退出原来开着的「每首播完都停」。
            player.shuffleEnabled = false
        }
        if staysPut {
            player.setQueue(
                queue, startAt: index, songRadio: SongRadioSnapshot(context: radio, songs: queue), keepsCurrentSong: true
            )
        } else {
            await player.play(queue: queue, startingAt: index, songRadio: radio, caller: caller)
        }
        if context.source == .serverOnly { player.registerOutsideSongsForLiking(songs) }
        player.followServer(for: self)
        return true
    }

    /// 队列怎么排：当前这首，听的人自己加的，再是电台的。两边都有的只留他加的那一份。
    private func arranged(
        _ placement: SongRadioPlacement, current: Song?, own: [Song]
    ) -> (queue: [Song], index: Int) {
        let keepsCurrent = placement == .afterCurrentSong || placement == .behindCurrentSong
        guard let first = (keepsCurrent ? current : nil) ?? songs.first else { return (songs, 0) }
        // 起始歌曲这就要放了，等的时候又加过它的不再放一遍；正在放的那首又加一遍是要再听一遍。
        let own = current?.id == first.id ? own : own.filter { $0.id != first.id }
        let queued = Set(own.map(\.id)).union([first.id])
        let given = placement == .behindCurrentSong ? songs : Array(songs.dropFirst())
        let queue = [first] + own + given.filter { !queued.contains($0.id) }
        return (queue, placement == .fromFirstRecommendation ? min(1, queue.count - 1) : 0)
    }
}

extension AudioPlayerService {
    // MARK: - 听的人自己加的、说好要停的

    /// 听的人往队列里加了这几条。`emptyQueueRequest` 见 `SongRadioStartPoint.noteQueued`。
    func noteQueuedByListener(_ entries: [QueueEntry], startingQueueAfter emptyQueueRequest: UInt64? = nil) {
        serverLink?.noteQueued(entries)
        SongRadioStartPoint.noteQueued(entries.map(\.id), on: self, startingQueueAfter: emptyQueueRequest)
    }

    /// 「下一首播放」进来的那几条。
    func noteQueuedNext(_ entries: [QueueEntry]) {
        noteHandQueuedEntries(entries.map(\.id))
        noteQueuedByListener(entries)
    }

    /// 说好放完正在放的这首就停。
    fileprivate var stopsAfterCurrentSong: Bool {
        currentTrackEndStop != nil || (sleepStopAfterSongID != nil && sleepStopAfterSongID == currentSong?.id)
    }

    /// 这一轮还没放到的那些，按接下来的先后。清空队列以后又加了歌时，排在当前位置的那首也还没放。
    fileprivate var unplayedQueueEntries: [QueueEntry] {
        let upcoming = QueuePresentationPolicy.firstCurrentRoundUpcomingIndices(
            queueCount: queueEntries.count,
            currentIndex: currentIndex,
            shuffledIndices: usesManagedShuffleOrder ? shuffledIndices : nil,
            shufflePosition: shuffleAnchorPosition ?? shufflePosition,
            limit: queueEntries.count
        ).map { queueEntries[$0] }
        guard queueEntries.indices.contains(currentIndex),
              queueEntries[currentIndex].song.id != currentSong?.id else { return upcoming }
        return [queueEntries[currentIndex]] + upcoming
    }
}

extension AudioPlayerService {
    // MARK: - 服务器的推荐

    /// 电台先用别的推荐开始了：服务器的推荐到了再换进来，正在放的不受影响。
    func followServer(for radio: SongRadioQueue) {
        guard let late = radio.late, let run = radio.context.run,
              let installed = installedSongRadio, installed.run == run else { return }
        let places = Dictionary(
            radio.songs.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first }
        )
        installed.serverLink.wait { [weak self] in
            guard let arrived = await late(), !Task.isCancelled,
                  let self, self.installedSongRadio?.run == run else { return }
            // 答复到之前人自己拖过顶着的那几首，先后和给的时候不一样了：一首也不换下来，服务器的接在它们后面。
            // 删掉几首、放过几首不算拖过。
            let left = self.queueEntries.dropFirst(self.currentIndex + 1)
                .filter { self.isRadioStandIn($0) }.compactMap { places[$0.song.id] }
            let isRearranged = !self.shuffleEnabled && zip(left, left.dropFirst()).contains { $0 > $1 }
            let standIns = isRearranged ? [] : self.queueEntries.filter { self.isRadioStandIn($0) }.map(\.id)
            let count = self.replaceUpcoming(
                Set(standIns), with: Array(arrived.songs.dropFirst()), origins: arrived.context.origins, asAutoplay: false
            )
            plog("📻 Song radio: the server answered after the start, songs put in=\(count)")
        }
    }

    /// 电台先用别的推荐顶着的。
    private func isRadioStandIn(_ entry: QueueEntry) -> Bool {
        guard let origin = installedSongRadio?.origins[entry.id] else { return false }
        return origin != .server
    }

    /// 「仅服务器」「服务器优先」的电台快放完时，在后台请服务器接着给。剩一首还没放时就去要，
    /// 它有一两首歌的时间慢慢找；没等到不耽误放歌：服务器优先照旧先用曲库里相似的接上，答复到了再换，
    /// 仅服务器照旧停在最后一首。
    func askServerToContinueRadioIfNeeded() {
        askServerToContinueQueueIfNeeded()
        guard serverMayContinueRadio, let radio = installedSongRadio, radio.serverLink.waiting == nil,
              queueEntries.count - currentIndex <= 2, let library, let sourceManager else { return }
        let playing = queueEntries[currentIndex]
        guard radio.serverLink.askedWhilePlaying != playing.id,
              let seed = (queueEntries.last(where: { radio.origins[$0.id] == .server }) ?? queueEntries.last)?.song
        else { return }
        let takesUnindexed = radio.source == .serverOnly
        radio.serverLink.wait(askedWhilePlaying: playing.id) { [weak self, weak link = radio.serverLink] in
            guard let request = await sourceManager.requestServerSimilarSongs(for: seed, limit: SongRadioBuilder.limit),
                  case .songs(let songs) = await request.answer(
                      in: library, takesUnindexed: takesUnindexed, besides: { [weak self] in self?.queue ?? [] }
                  ), !songs.isEmpty, !Task.isCancelled,
                  let self, let link, self.installedSongRadio?.serverLink === link,
                  self.serverMayContinueRadio else { return }
            self.continueRadio(withServerSongs: songs)
        }
    }

    /// 按顺序放到头就停的音乐队列，「播完后继续播放相似歌曲」又开着，才请服务器接着给。
    private var serverMayContinueRadio: Bool {
        guard let source = installedSongRadio?.source, source != .automatic else { return false }
        return queueMayContinue
    }

    private var queueMayContinue: Bool {
        guard playbackSettings.autoContinueSimilarEnabled, repeatMode == .off, !shuffleEnabled,
              !isMedleyActive, !isInstallingMedleyQueue, !isLiveRadio, queueContinuation == nil,
              queueEntries.indices.contains(currentIndex) else { return false }
        let playing = queueEntries[currentIndex].song
        return !isDLNACast(playing)
            && ShuffleLibraryContinuationPolicy.continuesFromLibrary(currentSpace: listeningSpace(of: playing))
    }

    private func continueRadio(withServerSongs songs: [Song]) {
        guard let radio = installedSongRadio, queueEntries.indices.contains(currentIndex) else { return }
        // 曲库里挑来先接上、还没放的那几首。
        let standIns = queueEntries.dropFirst(currentIndex + 1).filter {
            autoContinuationEntryIDs.contains($0.id) && radio.origins[$0.id] != .server
        }
        var list = songs
        if radio.source == .serverFirst, list.count < QueueContinuationPolicy.batchSize {
            list += standIns.map(\.song)
        }
        let count = replaceUpcoming(
            Set(standIns.map(\.id)), with: list,
            origins: Dictionary(songs.map { ($0.id, SongRadioOrigin.server) }, uniquingKeysWith: { first, _ in first }),
            asAutoplay: true
        )
        plog("📻 Song radio: continued by the server, songs put in=\(count)")
    }

    /// 把还没放的那些里 App 先挑来顶着的（`standIns`）换成 `songs`，照给的先后填进它们的位置；没有可换的就接在后面。
    /// 放过的、正在放的、听的人自己加的和排过的、标着「播完这首后停止」的、服务器先前给的都不动；
    /// 他删掉的、放过又清掉的不再放回来。服务器给的都已经在队列里时什么也不换。
    /// - Returns: 换进来几首。
    private func replaceUpcoming(
        _ standIns: Set<UUID>, with songs: [Song], origins: [String: SongRadioOrigin], asAutoplay: Bool
    ) -> Int {
        guard let link = serverLink, !isLiveRadio, !isMedleyActive,
              queueEntries.indices.contains(currentIndex) else { return 0 }
        let currentEntryID = queueEntries[currentIndex].id
        let upcomingIDs = QueuePresentationPolicy.firstCurrentRoundUpcomingIndices(
            queueCount: queueEntries.count,
            currentIndex: currentIndex,
            shuffledIndices: usesManagedShuffleOrder ? shuffledIndices : nil,
            shufflePosition: shuffleAnchorPosition ?? shufflePosition,
            limit: queueEntries.count
        ).map { queueEntries[$0].id }
        let kept = handQueuedEntryIDs.union([queueStopAfterEntryID].compactMap { $0 })
        let replaced = standIns.intersection(upcomingIDs).subtracting(kept)
        let swappedOut = queueEntries.filter { replaced.contains($0.id) }.map(\.song.id)
        let takenOut = link.takenOut(of: queueEntries)
        var queuedSongIDs = Set(queueEntries.lazy.filter { !replaced.contains($0.id) }.map(\.song.id))
        let added = songs.filter {
            $0.isPlayable && !takenOut.contains($0.id) && queuedSongIDs.insert($0.id).inserted
        }.map { QueueEntry(song: $0) }
        guard added.contains(where: { origins[$0.song.id] == .server }) else { return 0 }

        let tail = (asAutoplay ? nil : queueInsertionIndexBeforeAutoContinuation()) ?? queueEntries.count
        let entries = SongRadioReplacement.filling(queueEntries, with: added, at: tail) { replaced.contains($0.id) }
        var traversal: [Int] = []
        var anchor = 0
        if shuffleEnabled {
            // 随机时按这一轮的先后换，不重新洗牌：放过的还在前面，没放的别的歌还在原来的第几首。
            let playedAndCurrent = usesManagedShuffleOrder
                ? Array(shuffledIndices.prefix((shuffleAnchorPosition ?? shufflePosition) + 1))
                : Array(0...currentIndex)
            let playedIDs = playedAndCurrent.compactMap { index in
                queueEntries.indices.contains(index) ? queueEntries[index].id : nil
            }
            let order = SongRadioReplacement.filling(
                upcomingIDs, with: added.map(\.id).shuffled(), at: upcomingIDs.count, where: replaced.contains
            )
            let indexByID = Dictionary(
                entries.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first }
            )
            traversal = (playedIDs + order).compactMap { indexByID[$0] }
            anchor = max(0, playedIDs.count - 1)
        }

        guard let current = entries.firstIndex(where: { $0.id == currentEntryID }) else { return 0 }
        invalidatePreparedQueueSuccessor()
        queueEntries = entries
        currentIndex = current
        link.noteSwappedOut(swappedOut)
        link.noteQueued(entries)
        autoContinuationEntryIDs.subtract(replaced)
        if asAutoplay { autoContinuationEntryIDs.formUnion(added.map(\.id)) }
        if var radio = installedSongRadio {
            radio.origins = radio.origins.filter { !replaced.contains($0.key) }
            for entry in added { radio.origins[entry.id] = origins[entry.song.id] }
            installedSongRadio = radio
        }
        if installedSongRadio.map({ $0.source == .serverOnly }) ?? true { registerOutsideSongsForLiking(added.map(\.song)) }
        if isAppleMusicMode {
            isPrimuseManagingAppleMusicQueue = true
            AppServices.shared.appleMusic.prepareForPrimuseManagedQueue()
        }
        pendingNextShuffleIndices = nil
        if shuffleEnabled {
            shuffledIndices = traversal
            shufflePosition = anchor
        }
        persistPlaybackSession()
        if isPlaybackActuallyActive {
            prefetchNextSong()
        } else {
            synchronizeAppleMusicQueue()
        }
        return added.count
    }
}

/// 没装电台的那条队列在等服务器的什么。换了队列，记号对不上就作废。
@MainActor
private final class QueueServerLink {
    let queueToken: UInt64
    let link = SongRadioServerLink()

    init(queueToken: UInt64) { self.queueToken = queueToken }
}

extension AudioPlayerService {
    // MARK: - 平常的队列放到头

    private static let queueServerLinks = NSMapTable<AudioPlayerService, QueueServerLink>.weakToStrongObjects()

    /// 眼前这条队列在等服务器的什么：装着电台的在电台那里，平常的队列另记一份。没问过的是 nil。
    var serverLink: SongRadioServerLink? {
        if let installedSongRadio { return installedSongRadio.serverLink }
        guard let asked = Self.queueServerLinks.object(forKey: self), asked.queueToken == queueRequestToken else { return nil }
        return asked.link
    }

    /// 没装电台的队列放到最后一首、歌曲电台的来源选了「仅服务器」时，也请这首歌的服务器推荐，不在资料库里的也收。
    /// 资料库里挑的照常先接上（「下一首」马上能按），答复到了再把还没放到的那几首换掉；没有推荐、等不到就不换。
    private func askServerToContinueQueueIfNeeded() {
        guard installedSongRadio == nil, serverMayContinueQueue, autoContinuationDecision == .similarSongs,
              let library, let sourceManager else { return }
        let playing = queueEntries[currentIndex]
        let token = queueRequestToken
        let link: SongRadioServerLink
        if let asked = serverLink {
            link = asked
        } else {
            let asked = QueueServerLink(queueToken: token)
            Self.queueServerLinks.setObject(asked, forKey: self)
            link = asked.link
        }
        guard link.waiting == nil, link.askedWhilePlaying != playing.id else { return }
        link.noteQueued(queueEntries)
        link.wait(askedWhilePlaying: playing.id) { [weak self] in
            guard let request = await sourceManager.requestServerSimilarSongs(
                for: playing.song, limit: SongRadioBuilder.limit, needsDetails: true
            ) else { return }
            while !Task.isCancelled, self?.isStillPlaying(playing.id, token: token) == true {
                switch await request.answer(
                    in: library, within: SongRadioWaits.listener.standIn, takesUnindexed: true,
                    besides: { [weak self] in self?.songsStaying ?? [] }
                ) {
                case .pending:
                    continue
                case .noAnswer:
                    return
                case .songs(let songs):
                    guard !Task.isCancelled, let self, self.isStillPlaying(playing.id, token: token) else { return }
                    self.continueQueue(withServerSongs: songs)
                    return
                }
            }
        }
    }

    /// 还是那条队列、还在放那一首，也没有别的开始管这条队列。
    private func isStillPlaying(_ entryID: UUID, token: UInt64) -> Bool {
        queueRequestToken == token && installedSongRadio == nil && serverMayContinueQueue
            && queueEntries[currentIndex].id == entryID
    }

    /// 快放完时不问也不换：下一首已经在准备了。
    private var serverMayContinueQueue: Bool {
        guard SongRadioSource.preference() == .serverOnly, queueMayContinue else { return false }
        // 队列刚装上、这首还没起播时，`duration` 和 `currentTime` 还是上一首的。
        let song = queueEntries[currentIndex].song
        let isLoaded = currentSong?.id == song.id
        let length = isLoaded && duration > 0 ? duration : song.duration
        return length - (isLoaded ? currentTime : 0) > SongRadioWaits.listener.standIn * 3
    }

    /// 换的时候留着不动的：放过的、正在放的，和听的人自己排的。
    private var songsStaying: [Song] {
        queueEntries.enumerated().filter { $0.offset <= currentIndex || !autoContinuationEntryIDs.contains($0.element.id) }
            .map(\.element.song)
    }

    private func continueQueue(withServerSongs songs: [Song]) {
        // 与资料库里挑的同一个规矩：最近放过的不挑，一次接这么多首。
        let recent = Set(library?.recentPlaybackSongIDsForSync ?? [])
        let list = Array(songs.filter { !recent.contains($0.id) }.prefix(QueueContinuationPolicy.batchSize))
        let standIns = queueEntries.dropFirst(currentIndex + 1).filter { autoContinuationEntryIDs.contains($0.id) }
        let count = replaceUpcoming(
            Set(standIns.map(\.id)), with: list,
            origins: Dictionary(list.map { ($0.id, SongRadioOrigin.server) }, uniquingKeysWith: { first, _ in first }),
            asAutoplay: true
        )
        plog("📻 Autoplay: continued by the server, songs put in=\(count)")
    }

    /// 与在线搜索搜到的一样，登记了喜欢才点得了，只在内存里。真排进队列的才登记：取消了的、超出首数没用上的都不登记。
    fileprivate func registerOutsideSongsForLiking(_ songs: [Song]) {
        guard let library, let sources = library.searchSources else { return }
        let queued = Set(queueEntries.lazy.map(\.song.id))
        let outside = songs.filter { queued.contains($0.id) && library.storedSong(id: $0.id) == nil }
        if !outside.isEmpty { library.searchFavorites.register(outside, sources: sources) }
    }
}
