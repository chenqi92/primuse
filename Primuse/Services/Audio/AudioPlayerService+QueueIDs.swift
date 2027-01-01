import Foundation
import PrimuseKit

/// `play(queueIDs:)` 准备那一步的结果。
enum QueueIDsPreparation {
    /// 装上这一窗;`fromCatalog` 是歌曲模型不在内存里、在曲库目录上排的。
    case prepared(PreparedQueueRequest<Song>, milliseconds: Int, fromCatalog: Bool)
    /// 列表里一首能排进队列的都没有(原来的「resolved to nothing」)。
    case nothing
    /// 准备期间来了新的请求,这一个作废。
    case superseded
    /// 歌曲模型不在内存里、目录答不了、占用也没等到模型:此刻答不了,不是「没有歌」。
    case cannotAnswer
}

extension AudioPlayerService {
    /// Play requests over lists that can be the whole library (all songs, a
    /// folder, a search result). Callers hand over IDs only; filtering,
    /// rotating, shuffling and cutting the window run off the main actor, and
    /// only the installed window is turned into `Song` values.
    ///
    /// 歌曲模型不在内存里(放掉了、这次启动没装)时整库查找表是空的:改在曲库目录上排(P1),
    /// 与装着模型时排出同一张队列;目录答不了时占用一次模型(`.userAction`)再照装着时那样排,
    /// 还是不行就什么也不放,提示「曲库准备中」,不默不作声。
    func play(
        queueIDs ids: [String],
        startingAt index: Int = 0,
        order: LargeQueueRequestOrder = .asGiven,
        playableOnly: Bool = true,
        startsAtChosenSong: Bool = false,
        recentItem: RecentPlaybackItem? = nil,
        from collection: SpeedPitchCollection? = nil,
        caller: String = #fileID,
        callerLine: Int = #line
    ) async {
        guard !ids.isEmpty, library != nil else { return }
        let firstID = ids.indices.contains(index) ? ids[index] : nil
        let selection = await prepareSongloftStart(
            item: recentItem, first: nil, firstID: firstID, resume: !startsAtChosenSong && order == .asGiven,
            shuffled: order == .shuffled, indexOf: { ids.firstIndex(of: $0) }
        )
        guard !selection.cancelled else { return }
        switch await prepareQueue(
            ids: ids, startingAt: selection.index ?? index, order: order, playableOnly: playableOnly, keepsRequestedStart: startsAtChosenSong
        ) {
        case .superseded:
            plog("🎶 Queue request of \(ids.count) ids superseded while preparing")
        case .nothing:
            plog("🎶 Queue request of \(ids.count) ids resolved to nothing")
        case .cannotAnswer:
            plog("🎶 Queue request of \(ids.count) ids: the song model is out and the catalog cannot answer; nothing played")
            showPlaybackError(String(localized: "library_preparing"))
        case .prepared(let prepared, let prepareMS, let fromCatalog):
            plog("🎶 Queue request ids=\(ids.count) order=\(order) installed=\(prepared.items.count) continuation=\(prepared.continuation?.requestedCount ?? 0) prepare=\(prepareMS)ms\(fromCatalog ? " catalog" : "")")
            #if DEBUG
            if let sink = Self.queueRequestSinkForTesting {
                sink(prepared)
                return
            }
            #endif
            await play(
                prepared: prepared, startsAtChosenSong: startsAtChosenSong,
                recentItem: recentItem, from: collection, caller: caller, callerLine: callerLine
            )
        }
    }

    /// 整张列表的「加入队列末尾」(Mac 歌曲页页头等):在主线程外筛出可见可播的 id,只物化当前窗口放得下的那一段
    /// (`QueueWindowPolicy.windowLimit`),超出的留在 `QueueContinuation` 里按批续上;不在主线程逐首查目录,也不整库物化。
    func appendToQueue(queueIDs ids: [String]) async {
        guard !ids.isEmpty, library != nil else { return }
        let insertionIndex = queueInsertionIndexBeforeAutoContinuation() ?? queueEntries.count
        let trailingPendingCount = queueContinuation.map { max(0, $0.requestedCount - $0.nextOffset) } ?? 0
        let windowBudget = trailingPendingCount == 0
            ? max(0, QueueWindowPolicy.windowLimit - insertionIndex)
            : 0
        switch await prepareQueueMutation(ids: ids, deduplicate: false, materializingPrefix: windowBudget) {
        case .nothing:
            return
        case .cannotAnswer:
            plog("🎶 Append queue request of \(ids.count) ids: the song model is out and the catalog cannot answer")
            showPlaybackError(String(localized: "library_preparing"))
        case .prepared(let admittedIDs, let headSongs):
            guard !admittedIDs.isEmpty else { return }
            let currentInsertion = queueInsertionIndexBeforeAutoContinuation() ?? queueEntries.count
            let currentTrailing = queueContinuation.map { max(0, $0.requestedCount - $0.nextOffset) } ?? 0
            // 全部放得进当前窗口且没有旧续接:直接走 `appendToQueue(_:)`,与小列表逐项一致。
            if queueContinuation == nil,
               currentTrailing == 0,
               currentInsertion + admittedIDs.count <= QueueWindowPolicy.windowLimit,
               headSongs.count == admittedIDs.count {
                appendToQueue(headSongs)
                return
            }
            let existing = queueContinuation
            let existingLeading = existing.map { $0.requestedIDs(in: $0.leadingOffset..<$0.leadingEnd) } ?? []
            let existingTrailing = existing.map { $0.requestedIDs(in: $0.nextOffset..<$0.requestedCount) } ?? []
            if let autoplayStart = queueInsertionIndexBeforeAutoContinuation() {
                queueEntries.removeSubrange(autoplayStart...)
            }
            resetAutoContinuation()
            let canAppendHead = existingTrailing.isEmpty && queueEntries.count < QueueWindowPolicy.windowLimit
            let headLimit = canAppendHead ? min(headSongs.count, QueueWindowPolicy.windowLimit - queueEntries.count) : 0
            let installedHead = headLimit > 0 ? Array(headSongs.prefix(headLimit)) : []
            if !installedHead.isEmpty {
                appendToQueue(installedHead)
            }
            let tailIDs = Array(admittedIDs.dropFirst(installedHead.count))
            let combinedTrailing = existingTrailing + tailIDs
            if !combinedTrailing.isEmpty || !existingLeading.isEmpty {
                let liveIDs = queueEntries.map(\.song.id)
                let allIDs = existingLeading + liveIDs + combinedTrailing
                let window = existingLeading.count..<(existingLeading.count + liveIDs.count)
                setQueueContinuation(QueueContinuation(requestedIDs: allIDs, window: window))
                persistPlaybackSession()
            }
        }
    }

    /// 整张列表的「下一首播放」(Mac 歌曲页页头等):按首次出现去重、在主线程外筛出可见可播的 id,只物化前
    /// `QueueWindowPolicy.windowLimit` 首插到当前曲目后面,超出的与原先排在后面的歌一起收进 `QueueContinuation`。
    @discardableResult
    func insertNextInQueue(queueIDs ids: [String]) async -> Int? {
        guard !ids.isEmpty, library != nil else { return nil }
        switch await prepareQueueMutation(
            ids: ids, deduplicate: true, materializingPrefix: QueueWindowPolicy.windowLimit
        ) {
        case .nothing:
            return nil
        case .cannotAnswer:
            plog("🎶 Insert-next queue request of \(ids.count) ids: the song model is out and the catalog cannot answer")
            showPlaybackError(String(localized: "library_preparing"))
            return nil
        case .prepared(let admittedIDs, let headSongs):
            guard !admittedIDs.isEmpty, !headSongs.isEmpty else { return nil }
            if queueEntries.isEmpty {
                let request = queueRequestToken
                setQueue(headSongs, startAt: 0)
                noteQueuedByListener(queueEntries, startingQueueAfter: request)
                if admittedIDs.count > headSongs.count {
                    setQueueContinuation(QueueContinuation(requestedIDs: admittedIDs, window: 0..<headSongs.count))
                    persistPlaybackSession()
                }
                return 0
            }
            guard queueEntries.indices.contains(currentIndex) else { return nil }
            if admittedIDs.count <= QueueWindowPolicy.windowLimit, headSongs.count == admittedIDs.count {
                return insertNextInQueue(headSongs)
            }
            let admittedSet = Set(admittedIDs)
            let existing = queueContinuation
            let existingLeading = (existing.map { $0.requestedIDs(in: $0.leadingOffset..<$0.leadingEnd) } ?? [])
                .filter { !admittedSet.contains($0) }
            let existingTrailing = (existing.map { $0.requestedIDs(in: $0.nextOffset..<$0.requestedCount) } ?? [])
                .filter { !admittedSet.contains($0) }
            let tailIDs = Array(admittedIDs.dropFirst(headSongs.count))
            if !shuffleEnabled {
                if let autoplayStart = queueInsertionIndexBeforeAutoContinuation() {
                    queueEntries.removeSubrange(autoplayStart...)
                }
                resetAutoContinuation()
                let displacedUpcoming = queueEntries[(currentIndex + 1)...].map(\.song.id)
                    .filter { !admittedSet.contains($0) }
                if currentIndex + 1 < queueEntries.count {
                    queueEntries.removeSubrange((currentIndex + 1)...)
                }
                setQueueContinuation(nil)
                let insertedAt = insertNextInQueue(headSongs)
                let liveIDs = queueEntries.map(\.song.id)
                let allIDs = existingLeading + liveIDs + tailIDs + displacedUpcoming + existingTrailing
                let window = existingLeading.count..<(existingLeading.count + liveIDs.count)
                setQueueContinuation(QueueContinuation(requestedIDs: allIDs, window: window))
                persistPlaybackSession()
                return insertedAt
            } else {
                let insertedAt = insertNextInQueue(headSongs)
                let liveIDs = queueEntries.map(\.song.id)
                let allIDs = existingLeading + liveIDs + tailIDs + existingTrailing
                let window = existingLeading.count..<(existingLeading.count + liveIDs.count)
                setQueueContinuation(QueueContinuation(requestedIDs: allIDs, window: window))
                persistPlaybackSession()
                return insertedAt
            }
        }
    }

    private enum QueueMutationPreparation {
        case prepared(admittedIDs: [String], headSongs: [Song])
        case nothing
        case cannotAnswer
    }

    private func prepareQueueMutation(
        ids: [String],
        deduplicate: Bool,
        materializingPrefix prefixLimit: Int
    ) async -> QueueMutationPreparation {
        guard let library else { return .nothing }
        let orderedInput: [String]
        if deduplicate {
            var seen = Set<String>()
            seen.reserveCapacity(min(ids.count, 4_096))
            orderedInput = ids.filter { seen.insert($0).inserted }
        } else {
            orderedInput = ids
        }
        guard !orderedInput.isEmpty else { return .nothing }

        if !library.isUsable {
            _ = await library.whenUsable(timeout: Self.queueRequestHoldTimeout)
        }
        if let fromCatalog = await prepareQueueMutationFromCatalog(
            orderedInput: orderedInput, prefixLimit: prefixLimit, library: library
        ) {
            return fromCatalog
        }
        return .cannotAnswer
    }

    private func prepareQueueMutationFromCatalog(
        orderedInput: [String],
        prefixLimit: Int,
        library: MusicLibrary
    ) async -> QueueMutationPreparation? {
        #if DEBUG
        if Self.queueRequestCatalogRefusesForTesting { return nil }
        #endif
        guard let catalog = await MusicDiscoveryEngine.settledDiscoveryCatalog(library) else { return nil }
        let limit = max(0, min(prefixLimit, QueueWindowPolicy.windowLimit))
        let computed = await Task.detached(priority: .userInitiated) {
            Result {
                try catalog.readingOneVersion { read -> ([String], [Song])? in
                    guard let answers = try read.queueRequestAnswers(
                        orderedInput, playableOnly: true, weighting: nil, isCancelled: { Task.isCancelled }
                    ) else { return nil }
                    let excluded = answers.excludedIDs
                    let admitted = orderedInput.filter { !excluded.contains($0) }
                    guard !admitted.isEmpty else { return ([], []) }
                    guard limit > 0 else { return (admitted, []) }
                    let headIDs = Array(admitted.prefix(limit))
                    let resolved = try read.queueWindowSongs(ids: Array(Set(headIDs)), playableOnly: true)
                    let headSongs = headIDs.compactMap { resolved[$0] }
                    return (admitted, headSongs)
                }.value
            }
        }.value
        switch computed {
        case .success(let pair?):
            guard !pair.0.isEmpty else { return .nothing }
            let admittedHead = pair.1.compactMap { library.admittedOutsideTheModel($0) }
            if limit > 0, admittedHead.count < pair.1.count {
                let rejected = Set(pair.1.map(\.id)).subtracting(admittedHead.map(\.id))
                let filteredIDs = pair.0.filter { !rejected.contains($0) }
                guard !filteredIDs.isEmpty else { return .nothing }
                return .prepared(admittedIDs: filteredIDs, headSongs: admittedHead)
            }
            return .prepared(admittedIDs: pair.0, headSongs: admittedHead)
        case .success(nil):
            return nil
        case .failure(let error):
            plog("🎶 Queue mutation of \(orderedInput.count) ids: catalog read failed (\(error))")
            return nil
        }
    }

    /// `play(queueIDs:)` 的准备:过滤、旋转或打乱、截窗口,只把这一窗物化。新请求一来,旧的作废。
    func prepareQueue(
        ids: [String], startingAt index: Int, order: LargeQueueRequestOrder, playableOnly: Bool,
        keepsRequestedStart: Bool = false
    ) async -> QueueIDsPreparation {
        guard let library else { return .nothing }
        queueRequestToken &+= 1
        let token = queueRequestToken
        if !library.isUsable {
            _ = await library.whenUsable(timeout: Self.queueRequestHoldTimeout)
            guard queueRequestToken == token else { return .superseded }
        }
        if let answer = await prepareQueueFromTheCatalog(
            ids: ids, startingAt: index, order: order, playableOnly: playableOnly,
            keepsRequestedStart: keepsRequestedStart, library: library, token: token
        ) {
            return answer
        }
        return queueRequestToken == token ? .cannotAnswer : .superseded
    }

    /// 在曲库目录的一个版本上排(`QueueIDsCatalogPlanner`)。nil:目录此刻答不了。
    private func prepareQueueFromTheCatalog(
        ids: [String], startingAt index: Int, order: LargeQueueRequestOrder, playableOnly: Bool,
        keepsRequestedStart: Bool, library: MusicLibrary, token: UInt64
    ) async -> QueueIDsPreparation? {
        #if DEBUG
        if Self.queueRequestCatalogRefusesForTesting { return nil }
        #endif
        guard let catalog = await MusicDiscoveryEngine.settledDiscoveryCatalog(library) else { return nil }
        guard queueRequestToken == token else { return .superseded }
        let isShuffled = !(order == .asGiven || order == .rotatedToStart)
        let weighting = isShuffled
            ? await ShufflePlayCountStore.shared.weightingOutsideTheModel(
                for: playbackSettings.shufflePreference, library: library, catalog: catalog
            )
            : nil
        guard queueRequestToken == token else { return .superseded }
        let linkGraph = isShuffled ? shuffleLinkGraph() : .empty
        let neighborIDs = linkGraph.isEmpty ? [] : Self.shuffleLinkNeighborIDs(in: library, graph: linkGraph)
        let request = QueueIDsCatalogPlanner.Request(
            ids: ids, startIndex: index, order: order, playableOnly: playableOnly,
            weighting: weighting, linkGraph: linkGraph, linkNeighborIDs: neighborIDs,
            keepsRequestedStart: keepsRequestedStart
        )
        let startedAt = ProcessInfo.processInfo.systemUptime
        let planned = await Task.detached(priority: .userInitiated) {
            Result { try QueueIDsCatalogPlanner.plan(request, in: catalog) }
        }.value
        guard queueRequestToken == token else { return .superseded }
        switch planned {
        case .success(let prepared?):
            let prepareMS = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
            return .prepared(prepared, milliseconds: prepareMS, fromCatalog: true)
        case .success(nil):
            return .nothing
        case .failure(let error):
            plog("🎶 Queue request of \(ids.count) ids: catalog read failed (\(error))")
            return nil
        }
    }
}

/// `play(queueIDs:)` 在曲库目录上排队:与装着模型时 `LargeQueueRequestPlanner` 的输入逐项对应,
/// 全在目录的同一个版本里(一个读事务)、主线程外做完。
/// - `includes`:可见(已启用的源)且(要时)能放 —— 按段问出「不收的那些」(`queueRequestAnswers`),
///   随机连播(#335)会带进来的邻居另问一次;
/// - 打乱:不加权时同 `shuffle()`;加权(#332)时每首的权重在同一趟里算好,只记与默认权重不同的那些;
/// - `resolve`:只把装进播放器的那一窗按 id 取成整首歌,找不到的跳过,起点按 planner 的规则落在其后第一首。
enum QueueIDsCatalogPlanner {
    struct Request: Sendable {
        var ids: [String]
        var startIndex: Int
        var order: LargeQueueRequestOrder
        var playableOnly: Bool
        var weighting: ShuffleWeighting?
        var linkGraph: ShuffleLinkGraph
        var linkNeighborIDs: [String]
        /// 起点是点的那一首:它排不进或取不到时一首也不排(`LargeQueueRequestPlanner` 同名参数)。
        var keepsRequestedStart = false
    }

    /// nil:一首能排进队列的都没有。读失败时抛出。
    static func plan(_ request: Request, in catalog: LibraryCatalog) throws -> PreparedQueueRequest<Song>? {
        try catalog.readingOneVersion { read -> PreparedQueueRequest<Song>? in
            let weighting = request.weighting?.libraryQueueRequestWeighting
            guard let answers = try read.queueRequestAnswers(
                request.ids, playableOnly: request.playableOnly, weighting: weighting
            ) else { return nil }
            // 随机连播会带进来、又不在列表里的歌只可能是这些邻居:按同一个条件问一次(小集合)。
            var neighborVerdicts: [String: Bool] = [:]
            var weights = answers.weights
            let neighbors = Array(Set(request.linkNeighborIDs))
            if !neighbors.isEmpty, let neighborAnswers = try read.queueRequestAnswers(
                neighbors, playableOnly: request.playableOnly, weighting: weighting
            ) {
                for id in neighbors { neighborVerdicts[id] = !neighborAnswers.excludedIDs.contains(id) }
                weights.merge(neighborAnswers.weights) { kept, _ in kept }
            }
            let excluded = answers.excludedIDs
            var random = QueueRequestRandom()
            let planned = LargeQueueRequestPlanner.plan(
                ids: request.ids,
                startIndex: request.startIndex,
                order: request.order,
                includes: { id in neighborVerdicts[id] ?? !excluded.contains(id) },
                resolve: { id -> String? in id },
                linkGraph: request.linkGraph,
                keepsRequestedStart: request.keepsRequestedStart,
                shuffleInPlace: { list in
                    if let weighting = request.weighting {
                        list = weighting.shuffled(ids: list, sparseWeights: weights, using: &random)
                    } else {
                        list.shuffle(using: &random)
                    }
                }
            )
            guard let planned else { return nil }
            let window = planned.items
            let resolved = try read.queueWindowSongs(ids: Array(Set(window)))
            var songs: [Song] = []
            songs.reserveCapacity(window.count)
            var selected: Int?
            for (offset, id) in window.enumerated() {
                guard let song = resolved[id] else {
                    if request.keepsRequestedStart, request.order != .shuffled, offset == planned.selectedIndex { return nil }
                    continue
                }
                if selected == nil, offset >= planned.selectedIndex { selected = songs.count }
                songs.append(song)
            }
            guard !songs.isEmpty else { return nil }
            let finalSelected = selected ?? songs.count - 1
            if request.weighting != nil, (request.order == .shuffled || request.order == .shuffledAfterStart), songs.count > 1 {
                let frozen = (request.order == .shuffledAfterStart && finalSelected == 0) ? 1 : 0
                var resolver = ShuffleArtistKeyResolver()
                songs = SmartShufflePolicy.arrange(
                    songs,
                    preservingLeadingCount: frozen,
                    linkGraph: request.linkGraph,
                    descriptor: { SmartShuffleTrackDescriptor.make(from: $0, resolver: &resolver) }
                )
            }
            return PreparedQueueRequest(
                items: songs, selectedIndex: finalSelected, continuation: planned.continuation
            )
        }.value
    }
}

/// 整库请求打乱用的随机源。正式运行就是系统随机数(同 `shuffle()`);测试给了种子时换成可重复的序列,
/// 歌曲模型在与不在两条路才比得出「同一个随机源排出同一张队列」。
struct QueueRequestRandom: RandomNumberGenerator {
    #if DEBUG
    /// 测试用的种子;nil 时用系统随机数。
    nonisolated(unsafe) static var seedForTesting: UInt64?
    private var state: UInt64? = QueueRequestRandom.seedForTesting
    #endif

    mutating func next() -> UInt64 {
        #if DEBUG
        if var state {
            // SplitMix64。
            state &+= 0x9E37_79B9_7F4A_7C15
            self.state = state
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        #endif
        var system = SystemRandomNumberGenerator()
        return system.next()
    }
}

extension AudioPlayerService {
    /// 等曲库目录就绪的超时上限;测试可将其调短。
    nonisolated(unsafe) static var queueRequestHoldTimeout: Duration = .seconds(60)

    #if DEBUG
    /// 测试用:给了它时 `play(queueIDs:)` 把准备好的那一窗交给它,不装队列、不起播(测试进程里放不了声音)。
    nonisolated(unsafe) static var queueRequestSinkForTesting: (@MainActor (PreparedQueueRequest<Song>) -> Void)?
    /// 测试用:当目录答不了。
    nonisolated(unsafe) static var queueRequestCatalogRefusesForTesting = false
    #endif
}
