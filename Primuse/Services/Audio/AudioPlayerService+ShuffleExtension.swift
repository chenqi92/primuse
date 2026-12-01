import Foundation
import PrimuseKit

/// 按播放器实例与队列标识保存会话内的「早跳」反馈, 换队列自动清空, 不持久化。
@MainActor
private enum ShuffleSessionFeedbackRegistry {
    private struct WeakPlayer {
        weak var value: AudioPlayerService?
    }

    private struct Entry {
        let player: WeakPlayer
        let queueIdentity: UUID
        var feedback: SmartShuffleSessionFeedback
    }

    private static var entries: [ObjectIdentifier: Entry] = [:]

    static func feedback(for player: AudioPlayerService) -> SmartShuffleSessionFeedback {
        pruneReleased()
        guard let entry = entries[ObjectIdentifier(player)],
              entry.player.value === player,
              entry.queueIdentity == player.queueIdentity else { return .empty }
        return entry.feedback
    }

    static func recordEarlySkip(
        _ descriptor: SmartShuffleTrackDescriptor,
        for player: AudioPlayerService
    ) -> SmartShuffleSessionFeedback {
        pruneReleased()
        let id = ObjectIdentifier(player)
        var current = (entries[id]?.player.value === player && entries[id]?.queueIdentity == player.queueIdentity)
            ? (entries[id]?.feedback ?? .empty)
            : .empty
        current.recordEarlySkip(descriptor)
        if entries[id] == nil, entries.count >= 4, let evicted = entries.keys.first {
            entries.removeValue(forKey: evicted)
        }
        entries[id] = Entry(player: WeakPlayer(value: player), queueIdentity: player.queueIdentity, feedback: current)
        return current
    }

    private static func pruneReleased() {
        entries = entries.filter { $0.value.player.value != nil }
    }
}

extension AudioPlayerService {
    func smartShuffleDescriptor(for song: Song?) -> SmartShuffleTrackDescriptor? {
        guard let song else { return nil }
        var resolver = ShuffleArtistKeyResolver()
        return SmartShuffleTrackDescriptor.make(from: song, resolver: &resolver)
    }

    func currentShuffleSessionFeedback() -> SmartShuffleSessionFeedback {
        ShuffleSessionFeedbackRegistry.feedback(for: self)
    }

    func lastUpcomingShuffledSong() -> Song? {
        guard let lastIndex = shuffledIndices.last, queueEntries.indices.contains(lastIndex) else {
            return currentSong
        }
        return queueEntries[lastIndex].song
    }

    func smartShuffleArrange(
        _ songs: [Song],
        linkGraph: ShuffleLinkGraph,
        preservingLeadingCount: Int = 0,
        previousContext: Song? = nil,
        feedback: SmartShuffleSessionFeedback = .empty
    ) -> [Song] {
        guard songs.count - max(0, preservingLeadingCount) > 1 else { return songs }
        var resolver = ShuffleArtistKeyResolver()
        let context = previousContext.map { SmartShuffleTrackDescriptor.make(from: $0, resolver: &resolver) }
        return SmartShufflePolicy.arrange(
            songs,
            preservingLeadingCount: preservingLeadingCount,
            linkGraph: linkGraph,
            previousContext: context,
            feedback: feedback,
            maxArrangedCount: SmartShufflePolicy.defaultMaxArrangedCount,
            descriptor: { SmartShuffleTrackDescriptor.make(from: $0, resolver: &resolver) }
        )
    }

    func smartShuffleArrangeIndices(
        _ indices: [Int],
        linkGraph: ShuffleLinkGraph,
        preservingLeadingCount: Int = 0,
        previousContext: Song? = nil,
        feedback: SmartShuffleSessionFeedback = .empty
    ) -> [Int] {
        guard indices.count - max(0, preservingLeadingCount) > 1 else { return indices }
        let entries = queueEntries
        var resolver = ShuffleArtistKeyResolver()
        let context = previousContext.map { SmartShuffleTrackDescriptor.make(from: $0, resolver: &resolver) }
        return SmartShufflePolicy.arrange(
            indices,
            preservingLeadingCount: preservingLeadingCount,
            linkGraph: linkGraph,
            previousContext: context,
            feedback: feedback,
            maxArrangedCount: SmartShufflePolicy.defaultMaxArrangedCount,
            descriptor: { idx in
                guard entries.indices.contains(idx) else { return nil }
                return SmartShuffleTrackDescriptor.make(from: entries[idx].song, resolver: &resolver)
            }
        )
    }

    /// 随机播放期间(非「完全随机」档位)用户手动早跳(实听 < 20s 且 < 35%): 记录会话内跳过反馈并即时重排
    /// 当前曲目之后的后续窗口, 让下一首及后续曲目顺滑避开刚跳过的歌手/专辑/连续流派。
    func noteManualShuffleSkipIfNeeded(
        of song: Song?,
        listenedSeconds: Double,
        duration: Double
    ) {
        guard shuffleEnabled,
              playbackSettings.shufflePreference != .uniform,
              let song,
              SmartShuffleSessionFeedback.isEarlySkip(listenedSeconds: listenedSeconds, duration: duration),
              let descriptor = smartShuffleDescriptor(for: song) else { return }
        let feedback = ShuffleSessionFeedbackRegistry.recordEarlySkip(descriptor, for: self)
        let anchor = shuffleAnchorPosition ?? shufflePosition
        guard shuffledIndices.indices.contains(anchor), anchor + 1 < shuffledIndices.count else { return }
        let updated = smartShuffleArrangeIndices(
            shuffledIndices,
            linkGraph: shuffleLinkGraph(),
            preservingLeadingCount: anchor + 1,
            feedback: feedback
        )
        if updated != shuffledIndices {
            shuffledIndices = updated
            pendingNextShuffleIndices = nil
            invalidatePreparedQueueSuccessor()
        }
    }

    /// 各入口「随机播放」先自己排好整张列表再交给 `play(queue:)`, 第一首就是排在最前的那首;
    /// 完全随机(`.uniform`)保持纯均匀 `shuffled()`, 加权偏好档位叠加防扎堆与顺滑过渡重排(仅重排有界窗口), 连着放的歌(#335)保持整块。
    func shufflePlayOrder(_ songs: [Song]) -> [Song] {
        let graph = shuffleLinkGraph()
        let weighting = shuffleWeighting()
        let ordered: [Song]
        if graph.isEmpty || library == nil || songs.isEmpty {
            if songs.count > 1, let weighting {
                ordered = weighting.shuffled(songs, song: { $0 })
            } else {
                ordered = songs.shuffled()
            }
        } else if let library {
            let ids = ShuffleLinkPolicy.bringingLinkedSongs(songs.map(\.id), graph: graph) { id in
                library.unobservedVisibleSong(id: id)?.isPlayable == true
            }
            var list: [Song] = []
            list.reserveCapacity(ids.count)
            var original = songs.makeIterator()
            var pending = original.next()
            for id in ids {
                if let song = pending, song.id == id {
                    list.append(song)
                    pending = original.next()
                } else if let song = library.unobservedVisibleSong(id: id) {
                    list.append(song)
                }
            }
            let order = ShuffleLinkPolicy.shuffled(Array(list.indices), graph: graph, id: { list[$0].id }) { heads in
                guard heads.count > 1, let weighting else { return heads.shuffled() }
                return weighting.shuffled(heads, song: { list[$0] })
            }
            ordered = order.map { list[$0] }
        } else {
            ordered = songs
        }
        guard playbackSettings.shufflePreference != .uniform else { return ordered }
        return smartShuffleArrange(ordered, linkGraph: graph)
    }

    /// 队列里这一段位置按抽歌偏好排成的随机顺序; 完全随机(`.uniform`)保持纯均匀 `shuffled()`,
    /// 加权档位再做有界窗口的防扎堆与过渡重排。连着放的歌排在一起(#335); 给了 `lead` 时它打头。
    func shuffledQueueIndices(
        _ range: Range<Int>,
        leading lead: Int? = nil,
        previousContext: Song? = nil
    ) -> [Int] {
        let entries = queueEntries
        let weighting = shuffleWeighting()
        let graph = shuffleLinkGraph()
        let rawOrder: [Int]
        if graph.isEmpty {
            var order: [Int]
            if range.count > 1, let weighting {
                order = weighting.shuffled(Array(range), song: { entries.indices.contains($0) ? entries[$0].song : nil })
            } else {
                order = Array(range).shuffled()
            }
            if let lead {
                if let position = order.firstIndex(of: lead) { order.remove(at: position) }
                order.insert(lead, at: 0)
            }
            rawOrder = order
        } else {
            var elements = Array(range)
            if let lead, !range.contains(lead) { elements.insert(lead, at: 0) }
            rawOrder = ShuffleLinkPolicy.shuffled(
                elements,
                graph: graph,
                id: { entries.indices.contains($0) ? entries[$0].song.id : nil },
                leading: lead
            ) { heads in
                guard heads.count > 1, let weighting else { return heads.shuffled() }
                return weighting.shuffled(heads, song: { entries.indices.contains($0) ? entries[$0].song : nil })
            }
        }
        guard playbackSettings.shufflePreference != .uniform else { return rawOrder }
        return smartShuffleArrangeIndices(
            rawOrder,
            linkGraph: graph,
            preservingLeadingCount: lead != nil ? 1 : 0,
            previousContext: previousContext,
            feedback: currentShuffleSessionFeedback()
        )
    }

    /// 把续进来的那一段接到队列末尾, 只让这些新歌组成下一轮随机(`extendExhaustedShuffleFromLibrary` 与目录那条路共用)。
    /// 一首都没有时什么也不动。
    func appendShuffleExtension(_ additions: [Song]) -> Bool {
        guard !additions.isEmpty else { return false }
        let firstNewIndex = queueEntries.count
        invalidatePreparedQueueSuccessor()
        queueEntries.append(contentsOf: additions.map { QueueEntry(song: $0) })
        pendingNextShuffleIndices = nil
        shuffledIndices = shuffledQueueIndices(firstNewIndex..<queueEntries.count, leading: currentIndex)
        shufflePosition = 0
        plog("🔀 Extended exhausted shuffle queue by \(additions.count) library songs")
        return true
    }

    /// 同 `extendExhaustedShuffleFromLibrary`, 歌曲模型不在内存里时在曲库目录上挑(P1): 候选是可见、能放、不是不喜欢的
    /// 音乐(库内顺序, 去掉队列里已有的), 打乱(抽歌偏好加权、随机连播)与截一段同内存那条路, 只把接上的这一段(至多一窗)
    /// 按 id 取成整首歌。等目录的这一会儿队列变了就不接。nil: 目录此刻答不了, 调用方占住模型照内存那样挑。
    func extendExhaustedShuffleFromTheCatalog() async -> Bool? {
        guard let library, let catalog = await MusicDiscoveryEngine.settledDiscoveryCatalog(library) else { return nil }
        let generation = queueGeneration
        let queueIDs = queueEntries.map(\.song.id)
        let currentID = currentSong?.id
        let previousContext = smartShuffleDescriptor(for: currentSong)
        let feedback = currentShuffleSessionFeedback()
        let graph = shuffleLinkGraph()
        let weighting = await ShufflePlayCountStore.shared.weightingOutsideTheModel(
            for: playbackSettings.shufflePreference, library: library, catalog: catalog
        )
        let request = ShuffleExtensionCatalogPicker.Request(
            queueIDs: queueIDs, currentID: currentID, dislikedIDs: library.dislikedSongIDs, weighting: weighting,
            linkGraph: graph, linkNeighborIDs: graph.isEmpty ? [] : Self.shuffleLinkNeighborIDs(in: library, graph: graph),
            previousContext: previousContext, feedback: feedback
        )
        let picked = await Task.detached(priority: .userInitiated) {
            Result { try ShuffleExtensionCatalogPicker.pick(request, in: catalog) }
        }.value
        guard case .success(let additions) = picked else {
            if case .failure(let error) = picked { plog("🔀 Shuffle extension catalog read failed (\(error))") }
            return nil
        }
        // 等目录的这一会儿换了队列、关了随机、或者这一轮又有歌可放了:这一段不接。
        guard queueGeneration == generation, queueEntries.count == queueIDs.count, shuffleEnabled,
              nextSongInQueue() == nil, queueEntries.indices.contains(currentIndex) else { return false }
        return appendShuffleExtension(additions)
    }
}

/// 随机放完一轮时从整库续一段(`extendExhaustedShuffleFromLibrary`)的目录版:同样的候选、同样的打乱与截法。
enum ShuffleExtensionCatalogPicker {
    struct Request: Sendable {
        var queueIDs: [String]
        var currentID: String?
        var dislikedIDs: Set<String>
        var weighting: ShuffleWeighting?
        var linkGraph: ShuffleLinkGraph
        var linkNeighborIDs: [String]
        var previousContext: SmartShuffleTrackDescriptor? = nil
        var feedback: SmartShuffleSessionFeedback = .empty
    }

    static func pick(_ request: Request, in catalog: LibraryCatalog) throws -> [Song] {
        // 续进来的是整库随机抽的歌, 不喜欢的(#193)不在其中:可见、能放的音乐, 库内顺序(= `musicSongs`)。
        var playableIDs: [String] = []
        try catalog.forEachSongIdentity(LibrarySongScope(kinds: [.music], playableOnly: true)) { _, id, _ in
            if !request.dislikedIDs.contains(id) { playableIDs.append(id) }
            return true
        }
        let candidateIDs = ShuffleContinuationPolicy.candidateIDs(
            queueIDs: request.queueIDs, libraryIDs: playableIDs, currentID: request.currentID
        )
        playableIDs = []
        guard !candidateIDs.isEmpty else { return [] }
        return try catalog.readingOneVersion { read -> [Song] in
            let weighting = request.weighting?.libraryQueueRequestWeighting
            var weights: [String: Double] = [:]
            if let weighting, let answers = try read.queueRequestAnswers(candidateIDs, playableOnly: true, weighting: weighting) {
                weights = answers.weights
            }
            // 随机连播会带进来的歌只可能是这些邻居:可见、能放才带(同内存那条路的 `isPlayable`)。
            var neighborVerdicts: [String: Bool] = [:]
            let neighbors = Array(Set(request.linkNeighborIDs))
            if !neighbors.isEmpty,
               let answers = try read.queueRequestAnswers(neighbors, playableOnly: true, weighting: weighting) {
                for id in neighbors { neighborVerdicts[id] = !answers.excludedIDs.contains(id) }
                weights.merge(answers.weights) { kept, _ in kept }
            }
            var random = QueueRequestRandom()
            let shuffle: ([String]) -> [String] = { ids in
                if let weighting = request.weighting { return weighting.shuffled(ids: ids, sparseWeights: weights, using: &random) }
                return ids.shuffled(using: &random)
            }
            let graph = request.linkGraph
            let orderedIDs: [String]
            if graph.isEmpty {
                orderedIDs = shuffle(candidateIDs)
            } else {
                let brought = ShuffleLinkPolicy.bringingLinkedSongs(
                    candidateIDs, graph: graph, excluding: Set(request.queueIDs)
                ) { neighborVerdicts[$0] ?? false }
                orderedIDs = ShuffleLinkPolicy.shuffled(brought, graph: graph, id: { $0 }, shuffle: shuffle)
            }
            let chosen = Array(ShuffleLinkPolicy.prefix(orderedIDs, maxCount: QueueWindowPolicy.windowLimit, graph: graph, id: { $0 }))
            let songs = try read.queueWindowSongs(ids: Array(Set(chosen)))
            let resolved = chosen.compactMap { songs[$0] }
            guard request.weighting != nil, resolved.count > 1 else { return resolved }
            var resolver = ShuffleArtistKeyResolver()
            return SmartShufflePolicy.arrange(
                resolved,
                linkGraph: graph,
                previousContext: request.previousContext,
                feedback: request.feedback,
                descriptor: { SmartShuffleTrackDescriptor.make(from: $0, resolver: &resolver) }
            )
        }.value
    }
}
