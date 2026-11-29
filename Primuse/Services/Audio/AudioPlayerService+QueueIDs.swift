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
        recentItem: RecentPlaybackItem? = nil,
        caller: String = #fileID,
        callerLine: Int = #line
    ) async {
        guard !ids.isEmpty, library != nil else { return }
        switch await prepareQueue(ids: ids, startingAt: index, order: order, playableOnly: playableOnly) {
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
            await play(prepared: prepared, recentItem: recentItem, caller: caller, callerLine: callerLine)
        }
    }

    /// `play(queueIDs:)` 的准备:过滤、旋转或打乱、截窗口,只把这一窗物化。新请求一来,旧的作废。
    func prepareQueue(
        ids: [String], startingAt index: Int, order: LargeQueueRequestOrder, playableOnly: Bool
    ) async -> QueueIDsPreparation {
        guard let library else { return .nothing }
        queueRequestToken &+= 1
        let token = queueRequestToken
        // 开关关着时模型不是在内存里就是在启动装载中:走下面原来那条路,行为不变。
        guard !library.isReady, library.songModelResidencyEnabled else {
            return await prepareQueueInMemory(ids: ids, startingAt: index, order: order, playableOnly: playableOnly,
                                              library: library, token: token)
        }
        // 不装模型的启动还在第一次发布之前:只等它可用(不装模型)。
        if library.launchMayPublishWithoutTheSongModel, !library.isUsable {
            _ = await library.whenUsable(timeout: SongModelArrayRead.defaultTimeout)
            guard queueRequestToken == token else { return .superseded }
        }
        if !library.isReady,
           let answer = await prepareQueueFromTheCatalog(ids: ids, startingAt: index, order: order,
                                                         playableOnly: playableOnly, library: library, token: token) {
            return answer
        }
        guard queueRequestToken == token else { return .superseded }
        // 目录答不了(读不了、路上的写等不到确认、读失败):点了就要放 —— 占用一次模型,装回来照装着时那样排。
        guard let hold = await SongModelArrayRead.hold(library, timeout: Self.queueRequestHoldTimeout) else {
            return queueRequestToken == token ? .cannotAnswer : .superseded
        }
        defer { hold.end() }
        guard queueRequestToken == token else { return .superseded }
        return await prepareQueueInMemory(ids: ids, startingAt: index, order: order, playableOnly: playableOnly,
                                          library: library, token: token)
    }

    /// 歌曲模型在内存里:按整库查找表排(原来的做法)。
    private func prepareQueueInMemory(
        ids: [String], startingAt index: Int, order: LargeQueueRequestOrder, playableOnly: Bool,
        library: MusicLibrary, token: UInt64
    ) async -> QueueIDsPreparation {
        // crash-pattern: allow legacy-library-api 模型在内存里(开关关着,或刚为这一下占用、装回来)时才读;只在主线程外排队用,用完即放
        let lookup = library.visibleSongLookup()
        // 随机的整库请求也按抽歌偏好(#332)排, 装进窗口的那一段才是偏好想先播的歌。
        let isShuffled = !(order == .asGiven || order == .rotatedToStart)
        let weighting = isShuffled ? shuffleWeighting() : nil
        // 随机时连着放的歌(#335)排在一起。
        let linkGraph = isShuffled ? shuffleLinkGraph() : .empty
        let startedAt = ProcessInfo.processInfo.systemUptime
        let prepared = await Task.detached(priority: .userInitiated) {
            var random = QueueRequestRandom()
            return LargeQueueRequestPlanner.plan(
                ids: ids,
                startIndex: index,
                order: order,
                includes: { id in lookup.contains(id: id, playableOnly: playableOnly) },
                resolve: { lookup.song(id: $0) },
                linkGraph: linkGraph,
                shuffleInPlace: { ids in
                    if let weighting {
                        ids = weighting.shuffled(ids: ids, lookup: lookup, using: &random)
                    } else {
                        ids.shuffle(using: &random)
                    }
                }
            )
        }.value
        guard queueRequestToken == token else { return .superseded }
        guard let prepared else { return .nothing }
        let prepareMS = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
        return .prepared(prepared, milliseconds: prepareMS, fromCatalog: false)
    }

    /// 歌曲模型不在内存里:在曲库目录的一个版本上排(`QueueIDsCatalogPlanner`)。nil:目录此刻答不了。
    private func prepareQueueFromTheCatalog(
        ids: [String], startingAt index: Int, order: LargeQueueRequestOrder, playableOnly: Bool,
        library: MusicLibrary, token: UInt64
    ) async -> QueueIDsPreparation? {
        #if DEBUG
        if Self.queueRequestCatalogRefusesForTesting { return nil }
        #endif
        // 路上还有没确认的写时先等它们进目录(至多 2 秒):目录此刻就是内存模型的样子才拿来排。
        guard let catalog = await library.continuationCatalogOutsideTheModel() else { return nil }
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
            weighting: weighting, linkGraph: linkGraph, linkNeighborIDs: neighborIDs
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
    }

    /// nil:一首能排进队列的都没有。读失败时抛出。
    static func plan(_ request: Request, in catalog: LibraryCatalog) throws -> PreparedQueueRequest<Song>? {
        try catalog.readingOneVersion { read -> PreparedQueueRequest<Song>? in
            let weighting = request.weighting.map {
                LibraryQueueRequestWeighting(preference: $0.preference, counts: $0.counts)
            }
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
                guard let song = resolved[id] else { continue }
                if selected == nil, offset >= planned.selectedIndex { selected = songs.count }
                songs.append(song)
            }
            guard !songs.isEmpty else { return nil }
            return PreparedQueueRequest(
                items: songs, selectedIndex: selected ?? songs.count - 1, continuation: planned.continuation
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
    /// 目录答不了时等模型装回来的上限(同 `SongModelArrayRead.defaultTimeout`);测试把它调短。
    nonisolated(unsafe) static var queueRequestHoldTimeout: Duration = .seconds(60)

    #if DEBUG
    /// 测试用:给了它时 `play(queueIDs:)` 把准备好的那一窗交给它,不装队列、不起播(测试进程里放不了声音)。
    nonisolated(unsafe) static var queueRequestSinkForTesting: (@MainActor (PreparedQueueRequest<Song>) -> Void)?
    /// 测试用:当目录答不了。
    nonisolated(unsafe) static var queueRequestCatalogRefusesForTesting = false
    #endif
}
