import Foundation
import PrimuseKit

extension AudioPlayerService {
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
        let graph = shuffleLinkGraph()
        let weighting = await ShufflePlayCountStore.shared.weightingOutsideTheModel(
            for: playbackSettings.shufflePreference, library: library, catalog: catalog
        )
        let request = ShuffleExtensionCatalogPicker.Request(
            queueIDs: queueIDs, currentID: currentID, dislikedIDs: library.dislikedSongIDs, weighting: weighting,
            linkGraph: graph, linkNeighborIDs: graph.isEmpty ? [] : Self.shuffleLinkNeighborIDs(in: library, graph: graph)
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
            let weighting = request.weighting.map {
                LibraryQueueRequestWeighting(preference: $0.preference, counts: $0.counts)
            }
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
            return chosen.compactMap { songs[$0] }
        }.value
    }
}
