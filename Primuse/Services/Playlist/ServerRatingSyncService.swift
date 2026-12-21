import Foundation
import PrimuseKit

@MainActor
protocol ServerRatingManaging: AnyObject {
    func fetchServerRating(target: ServerSongRatingTarget, source: MusicSource) async throws -> Int?
    func setServerRating(target: ServerSongRatingTarget, source: MusicSource, rating: Int?) async throws -> Int?
    /// 这首歌(服务端条目 id)在服务端属于哪张专辑。
    func serverAlbumID(forSongItemID songItemID: String, source: MusicSource) async throws -> String?
}

extension ServerRatingManaging {
    func serverAlbumID(forSongItemID songItemID: String, source: MusicSource) async throws -> String? { nil }
}

extension SourceManager: ServerRatingManaging {}

/// Only locally authored mutations enter this device's durable outbox.
/// Portable reviews carry identity and clocks, never permission to replay writes.
@MainActor
final class ServerRatingSyncService {
    private struct Entry: ServerRatingOutboxEntry, Sendable {
        let id: UUID
        let target: ServerSongRatingTarget
        let version: TimeInterval
        let rating: Int?
        let securityFingerprint: String
        let review: LibraryReview
        var baseline: Int?
        var pending = true
        var blockedByConflict = false
    }

    private let sourceManager: any ServerRatingManaging
    private let sourcesStore: any ServerFavoriteSourcesProviding
    private let library: MusicLibrary
    private let outbox: ServerRatingOutbox<Entry>
    private var pendingTargets: [String: Set<ServerSongRatingTarget>] = [:]
    private var checkedReview: (id: UUID, revision: Int)?
    private var entries: [ServerSongRatingTarget: Entry] = [:] {
        didSet { entriesChangeCount &+= 1 }
    }
    /// `entries` 每改一次加一。采纳那一轮在主线程外做完整库的比对时,靠它(和评分的修订号)看比对期间状态有没有动过。
    private var entriesChangeCount: UInt64 = 0
    private var migratedExistingRatings: Bool
    private var tasks: [String: Task<Void, Never>] = [:]
    private var freshMutations = Set<UUID>()
    /// 正在反查服务端专辑 id 的本机专辑;查完时把那一刻最新的评分发出去。
    private var albumTargetResolutions: [String: Task<Void, Never>] = [:]
    /// 歌曲模型不在内存里时的续传(S7e)一次只跑一份:后来的接在前一份后面。
    private var resumeWithoutTheModelTask: Task<Void, Never>?
    private var resumeWithoutTheModelGeneration: UInt64 = 0

    init(
        sourceManager: any ServerRatingManaging,
        sourcesStore: any ServerFavoriteSourcesProviding,
        library: MusicLibrary,
        defaults: UserDefaults = .standard
    ) {
        self.sourceManager = sourceManager
        self.sourcesStore = sourcesStore
        self.library = library
        outbox = ServerRatingOutbox(defaults: defaults, key: library.serverRatingStorageKey)
        let storage = outbox.load()
        migratedExistingRatings = storage.migratedExistingRatings
        entries = storage.entries
        rebuildPendingTargets()
    }

    func target(for song: Song) -> ServerSongRatingTarget? {
        guard let source = sourcesStore.source(id: song.sourceID), !source.isDeleted else { return nil }
        return ServerSongRatingTarget.make(song: song, source: source)
    }

    func localRatingDidChange(_ review: LibraryReview) {
        if review.subject.kind == .album, review.serverRatingTarget == nil {
            resolveAlbumTarget(for: review.subject)
            return
        }
        enqueue(review, startImmediately: true)
    }

    /// 本机给一张还没跟服务端对上号的专辑打了分:找一个支持专辑评分、有这张专辑的歌的源,
    /// 从其中一首歌反查服务端专辑 id,绑上再上传。清掉评分不用对号(服务端那边本来就对不上)。
    private func resolveAlbumTarget(for subject: LibraryReviewSubject) {
        guard albumTargetResolutions[subject.storageKey] == nil,
              let review = library.storedLibraryReview(for: subject),
              review.rating != nil, !review.isDeleted,
              let songs = albumSongsForRating(subject),
              let candidate = albumRatingCandidate(songs: songs) else { return }
        let key = subject.storageKey
        albumTargetResolutions[key] = Task { @MainActor [weak self] in
            defer { self?.albumTargetResolutions[key] = nil }
            guard let self else { return }
            do {
                guard let albumID = try await self.sourceManager.serverAlbumID(
                    forSongItemID: candidate.songItemID, source: candidate.source
                ), let target = ServerSongRatingTarget.album(serverAlbumID: albumID, source: candidate.source),
                   let current = self.sourcesStore.source(id: candidate.source.id),
                   MusicSourceScopeFingerprint.make(for: current, includeSourceID: true)
                    == target.accountFingerprint,
                   let bound = self.library.bindServerRating(target, to: subject) else { return }
                self.enqueue(bound, startImmediately: true)
            } catch {
                plog("Server album rating lookup failed: \(String(describing: type(of: error)))")
            }
        }
    }

    /// 这张本机专辑的可见歌曲。S7e:歌曲模型不在内存里时只从曲库目录答(`songsFromTheCatalog`);目录答不了时不当成
    /// 「这张专辑没有歌」(那样这条评分就再不上传了),等模型装回来再对号。
    private func albumSongsForRating(_ subject: LibraryReviewSubject) -> [Song]? {
        if let songs = library.songsFromTheCatalog(forAlbum: subject.entityID) { return songs }
        if library.isReady || library.authoritativeCatalogLookup != nil { return library.albumSongs(subject.entityID) }
        library.onUsable { [weak self] in self?.resolveAlbumTarget(for: subject) }
        return nil
    }

    /// 这张本机专辑在哪个支持专辑评分的源上有歌,取其中服务端条目 id 最小的那首(结果稳定)。
    private func albumRatingCandidate(songs: [Song]) -> (source: MusicSource, songItemID: String)? {
        var best: (source: MusicSource, songItemID: String)?
        for song in songs where !song.isCueTrack && !song.isStreamDescriptor {
            guard let source = sourcesStore.source(id: song.sourceID),
                  source.isEnabled, !source.isDeleted,
                  ServerRatingWritebackPolicy.supportsAlbumRatings(source.type),
                  let itemID = ServerRatingWritebackPolicy.songID(
                    fromConnectorPath: song.filePath, sourceType: source.type
                  ) else { continue }
            if let best, (best.source.id, best.songItemID) <= (source.id, itemID) { continue }
            best = (source, itemID)
        }
        return best
    }

    /// 扫描读到的服务端专辑评分(#172)。`ratedAlbums` 是打过分的专辑(服务端专辑 id → 1…5),
    /// 不在里面的按没评分算;`songAlbumIDs` 是同一次走查里歌曲所属的服务端专辑。
    /// 只处理这次走查里见到、能唯一对上一张本机专辑的服务端专辑;采纳规则与歌曲相同。
    /// 整库那一遍(把这个源的每首歌对到本机专辑、按服务端专辑分组、逐张按采纳规则筛)在主线程外做,
    /// 主线程只拿到「可能有动作」的那几张,按此刻的状态重算一遍再写:比对期间本机改过的评分照旧以本机为准。
    func serverAlbumRatingsObserved(
        source: MusicSource,
        ratedAlbums: [String: Int],
        songAlbumIDs: [String: String]
    ) async {
        guard !songAlbumIDs.isEmpty, ServerRatingWritebackPolicy.supportsAlbumRatings(source.type),
              source.isEnabled, !source.isDeleted, !library.isExternalSnapshotWriteOwned else { return }
        // 本机专辑 → 它在这个源上的歌落在哪几张服务端专辑里,在目录那一遍里边走边建(与专辑数同阶,不攒整个源的歌)。
        // S7c: 歌曲模型不在内存里时从目录一个完整、一致的版本里读(`serverAlbumGroupsOutsideTheModel`),
        // 不再要扫描末尾的 `.scan` 占用;答不了就这一次不采纳(同以前没就绪时)。
        let groups: AlbumGroups
        if (library.appliesSmallStateWithoutTheModel || library.isReady),
           let found = await library.serverAlbumGroupsOutsideTheModel(
               sourceID: source.id, sourceType: source.type, songAlbumIDs: songAlbumIDs
           ), !library.isExternalSnapshotWriteOwned {
            groups = found
        } else {
            plog("⭐️ \(source.name): album ratings not checked now (the catalog cannot answer); the next walk sees them again")
            return
        }
        let sourceID = source.id
        let accountFingerprint = MusicSourceScopeFingerprint.make(for: source, includeSourceID: true)
        var pairs: [AlbumRatingPair] = []
        for _ in 1...3 {
            let stamp = ratingStateStamp()
            let albumReviews = albumReviewsByEntityID()
            let states = importStates(sourceID: sourceID)
            let resolving = Set(albumTargetResolutions.keys)
            pairs = await Task.detached(priority: .utility) {
                ServerRatingSyncService.albumRatingPairsToApply(
                    groups: groups, ratedAlbums: ratedAlbums,
                    sourceID: sourceID, accountFingerprint: accountFingerprint,
                    albumReviews: albumReviews, states: states, resolving: resolving
                )
            }.value
            // 比对期间评分或条目没动过:筛出来的就是此刻该做的;动过就按新状态再筛一遍(最多三次,之后逐张重算兜底)。
            if stamp == ratingStateStamp() { break }
        }
        guard !library.isExternalSnapshotWriteOwned else {
            plog("⭐️ \(source.name): album ratings not checked now (the catalog cannot answer); the next walk sees them again")
            return
        }
        let securityFingerprint = MusicSourceSecurityRevision.scopedFingerprint(for: source)
        var adopted = 0
        var changed = false
        for pair in pairs {
            guard let target = ServerSongRatingTarget.album(serverAlbumID: pair.serverAlbumID, source: source)
            else { continue }
            let localAlbumID = pair.localAlbumID
            let serverAlbumID = pair.serverAlbumID
            let subject = LibraryReviewSubject.album(localAlbumID)
            var local = library.storedLibraryReview(for: subject)
            // 已经绑在别的源 / 别的服务端专辑上的评分不抢。
            if let bound = local?.serverRatingTarget, bound != target { continue }
            let observed = ratedAlbums[serverAlbumID] ?? 0
            let decision = ServerRatingImportPolicy.decision(
                observed: observed,
                baseline: entries[target]?.baseline,
                local: local?.isDeleted == false ? (local?.rating ?? 0) : 0,
                hasPendingLocalEdit: entries[target]?.pending == true
                    || albumTargetResolutions[subject.storageKey] != nil
            )
            switch decision {
            case .keep:
                continue
            case .adopt:
                local = library.applyServerObservedRating(
                    observed == 0 ? nil : observed,
                    to: subject,
                    target: target
                )
                adopted += 1
            case .recordBaseline:
                // 两边一样:顺手对上号,之后本机再改就不用先反查专辑 id。
                if local?.serverRatingTarget == nil,
                   let bound = library.bindServerRating(target, to: subject) {
                    local = bound
                }
            }
            if recordImportedBaseline(target: target, observed: observed, local: local, securityFingerprint: securityFingerprint) {
                changed = true
            }
        }
        if changed { persist() }
        if adopted > 0 {
            plog("⭐️ \(source.name): adopted \(adopted) album rating(s) changed on the server")
        }
    }

    /// 扫描读到的服务端评分(条目 id → 0…5;走查读到的每一首都在,没打分的是 0,不是只有打过分的)。
    /// 是否采纳见 `ServerRatingImportPolicy`;采纳不是本机编辑,不进上传队列,只把基线记成服务端的值(#172)。
    /// 整库那一遍(对号、建评分表、逐首按采纳规则筛)在主线程外做,主线程只拿到「可能有动作」的几首,
    /// 按此刻的状态重算一遍再写:比对期间本机改过的评分照旧以本机为准。
    func serverRatingsObserved(source: MusicSource, ratings: [String: Int]) async {
        guard !ratings.isEmpty, ServerRatingWritebackPolicy.supports(source.type),
              source.isEnabled, !source.isDeleted, !library.isExternalSnapshotWriteOwned else { return }
        let accountFingerprint = MusicSourceScopeFingerprint.make(for: source, includeSourceID: true)
        // 这个源上可能有动作的那几首,库内顺序:目录那一遍里就按 `SongRatingWalkFilter` 丢掉用不上的行
        // (走查里绝大多数歌没打分、也没有评分与条目),不先攒成整个源那么多行。S7c: 歌曲模型不在内存里时从目录一个完整、
        // 一致的版本里读(`serverRatedSongsOutsideTheModel`),不再要扫描末尾的 `.scan` 占用;答不了就这一次不采纳(同以前没就绪时)。
        let sourceID = source.id
        var rows: [SongRatingRow] = []
        for _ in 1...3 {
            let stamp = ratingStateStamp()
            let reviews = library.allLibraryReviews
            let states = importStates(sourceID: sourceID)
            let walkFilter = SongRatingWalkFilter(ratings: ratings, reviews: reviews, states: states)
            let found: [(songID: String, itemID: String, albumID: String?)]
            if (library.appliesSmallStateWithoutTheModel || library.isReady),
               let walked = await library.serverRatedSongsOutsideTheModel(
                   sourceID: sourceID, sourceType: source.type,
                   matchingRow: { walkFilter.keeps(songID: $0, itemID: $1) }, withAlbumIDs: false
               ), !library.isExternalSnapshotWriteOwned {
                found = walked
            } else {
                plog("⭐️ \(source.name): ratings not checked now (the catalog cannot answer); the next walk sees them again")
                return
            }
            rows = await Task.detached(priority: .utility) {
                ServerRatingSyncService.songRatingRowsToApply(
                    found: found, ratings: ratings, sourceID: sourceID, accountFingerprint: accountFingerprint,
                    reviews: reviews, states: states
                )
            }.value
            // 比对期间评分或条目没动过:筛出来的就是此刻该做的;动过就按新状态再走一遍(最多三次,之后逐首重算兜底)。
            if stamp == ratingStateStamp() { break }
        }
        guard !library.isExternalSnapshotWriteOwned else {
            plog("⭐️ \(source.name): ratings not checked now (the catalog cannot answer); the next walk sees them again")
            return
        }
        // 一首一首去问 `storedLibraryReview` 是「歌数 × 评分数」;先把现有评分按绑定的
        // 服务端条目、按歌曲各建一张表。合并规则与它相同。表按此刻的状态建,只为筛出来的那几首用。
        var boundReviews: [ServerSongRatingTarget: LibraryReview] = [:]
        var unboundReviews: [String: LibraryReview] = [:]
        if !rows.isEmpty {
            for review in library.allLibraryReviews {
                if let target = review.serverRatingTarget {
                    boundReviews[target] = boundReviews[target].map {
                        LibraryReviewReconciliationPolicy.winner(local: $0, remote: review)
                    } ?? review
                } else {
                    unboundReviews[review.subject.storageKey] = review
                }
            }
        }
        let securityFingerprint = MusicSourceSecurityRevision.scopedFingerprint(for: source)
        var adopted = 0
        var changed = false
        for row in rows {
            let target = ServerSongRatingTarget(sourceID: sourceID, itemID: row.itemID, accountFingerprint: accountFingerprint)
            let observed = row.observed
            let subject = LibraryReviewSubject.song(row.songID)
            var local = Self.combinedReview(bound: boundReviews[target], unbound: unboundReviews[subject.storageKey])
            let decision = ServerRatingImportPolicy.decision(
                observed: observed,
                baseline: entries[target]?.baseline,
                local: local?.isDeleted == false ? (local?.rating ?? 0) : 0,
                hasPendingLocalEdit: entries[target]?.pending == true
            )
            switch decision {
            case .keep:
                continue
            case .adopt:
                local = library.applyServerObservedRating(
                    observed == 0 ? nil : observed,
                    to: subject,
                    target: target
                )
                adopted += 1
            case .recordBaseline:
                break
            }
            if recordImportedBaseline(target: target, observed: observed, local: local, securityFingerprint: securityFingerprint) {
                changed = true
            }
        }
        if changed { persist() }
        if adopted > 0 {
            plog("⭐️ \(source.name): adopted \(adopted) rating(s) changed on the server")
        }
    }

    /// 采纳之后(或两边一致时)把服务端的值记成基线:已有条目就改基线,没有条目又有本机评分才新建一条。返回有没有改动。
    private func recordImportedBaseline(
        target: ServerSongRatingTarget, observed: Int, local: LibraryReview?, securityFingerprint: String
    ) -> Bool {
        if entries[target] != nil {
            entries[target]?.baseline = observed
            return true
        }
        guard let local else { return false }
        entries[target] = Entry(
            id: UUID(), target: target, version: local.ratingVersion, rating: local.rating,
            securityFingerprint: securityFingerprint,
            review: local,
            baseline: observed,
            pending: false
        )
        return true
    }

    /// 这个源上每个条目的基线与待上传标记:交给主线程外的筛选用的一份只读快照。
    private func importStates(sourceID: String) -> [ServerSongRatingTarget: RatingImportState] {
        var states: [ServerSongRatingTarget: RatingImportState] = [:]
        for (target, entry) in entries where target.sourceID == sourceID {
            states[target] = RatingImportState(baseline: entry.baseline, pending: entry.pending)
        }
        return states
    }

    private func albumReviewsByEntityID() -> [String: LibraryReview] {
        var reviews: [String: LibraryReview] = [:]
        for review in library.allLibraryReviews where review.subject.kind == .album {
            reviews[review.subject.entityID] = review
        }
        return reviews
    }

    private func ratingStateStamp() -> RatingStateStamp {
        RatingStateStamp(
            reviews: library.libraryReviewRevision, entries: entriesChangeCount,
            albumResolutions: albumTargetResolutions.count
        )
    }

    /// 音乐源只换了线路（加外网地址、换 QuickConnect / FN Connect ID、改反向代理前缀）
    /// 时账号没变：已绑定评分与待发送评分里的账号指纹、安全指纹都换成新线路算出的值。
    /// 不换的话评分在界面上查不到，待发送的也会被当成换了账号直接丢掉。新值与旧版
    /// App 用同一套算法，跨设备、跨版本都对得上。换账号、改凭据不走这里，照旧作废。
    func sourceRouteDidChange(previous: MusicSource, current: MusicSource) {
        guard ServerRatingWritebackPolicy.supports(current.type),
              SourceScanContentScopePolicy.contentUnchanged(previous: previous, current: current) else {
            return
        }
        let previousAccount = MusicSourceScopeFingerprint.make(for: previous, includeSourceID: true)
        let currentAccount = MusicSourceScopeFingerprint.make(for: current, includeSourceID: true)
        let previousSecurity = MusicSourceSecurityRevision.scopedFingerprint(for: previous)
        let currentSecurity = MusicSourceSecurityRevision.scopedFingerprint(for: current)
        guard previousAccount != currentAccount || previousSecurity != currentSecurity else { return }

        library.rebindServerRatingTargets(
            sourceID: current.id,
            fromAccountFingerprint: previousAccount,
            toAccountFingerprint: currentAccount
        )
        var changed = false
        for (target, entry) in entries
        where target.sourceID == current.id && target.accountFingerprint == previousAccount {
            let rebound = ServerSongRatingTarget(
                sourceID: target.sourceID,
                itemID: target.itemID,
                accountFingerprint: currentAccount,
                itemKind: target.itemKind
            )
            entries.removeValue(forKey: target)
            changed = true
            if let newer = entries[rebound], newer.version >= entry.version { continue }
            var review = entry.review
            if review.serverRatingTarget == target { review.serverRatingTarget = rebound }
            entries[rebound] = Entry(
                id: entry.id,
                target: rebound,
                version: entry.version,
                rating: entry.rating,
                securityFingerprint: entry.securityFingerprint == previousSecurity
                    ? currentSecurity
                    : entry.securityFingerprint,
                review: review,
                baseline: entry.baseline,
                pending: entry.pending,
                blockedByConflict: entry.blockedByConflict
            )
        }
        if changed {
            rebuildPendingTargets()
            persist()
        }
    }

    private func rebuildPendingTargets() {
        checkedReview = nil
        pendingTargets.removeAll()
        for entry in entries.values where entry.pending && !entry.blockedByConflict {
            pendingTargets[entry.target.sourceID, default: []].insert(entry.target)
        }
    }

    /// `resume(sourceID:)` 此刻有没有要做的(AM-a):还没迁移过本机原有的评分,或者这个源有记着的评分条目。
    /// 没有时 `resume` 什么都不改,刷新那一轮不为它占用歌曲模型。
    func hasWorkToResume(sourceID: String) -> Bool {
        !migratedExistingRatings || entries.values.contains { $0.target.sourceID == sourceID }
    }

    func resume(sourceID: String? = nil) {
        resumeWithoutTheSongModelInBackground(sourceID: sourceID)
    }

    func waitForPendingMutations(sourceID: String) async {
        while true {
            if let resumeTask = resumeWithoutTheModelTask {
                await resumeTask.value
                continue
            }
            if let task = tasks[sourceID] {
                await task.value
                continue
            }
            break
        }
    }

    func waitForAlbumTargetResolutions() async {
        while let task = albumTargetResolutions.values.first { await task.value }
    }

    private func enqueue(_ review: LibraryReview, startImmediately: Bool) {
        guard let target = review.serverRatingTarget,
              let source = sourcesStore.source(id: target.sourceID),
              ServerRatingWritebackPolicy.supports(source.type), !source.isDeleted,
              !target.isAlbum || ServerRatingWritebackPolicy.supportsAlbumRatings(source.type),
              target.accountFingerprint == MusicSourceScopeFingerprint.make(for: source, includeSourceID: true)
        else { return }
        if let existing = entries[target], existing.version >= review.ratingVersion { return }
        let entry = Entry(
            id: UUID(), target: target, version: review.ratingVersion, rating: review.rating,
            securityFingerprint: MusicSourceSecurityRevision.scopedFingerprint(for: source),
            review: review,
            baseline: entries[target]?.baseline
        )
        if let replaced = entries.updateValue(entry, forKey: target) { freshMutations.remove(replaced.id) }
        pendingTargets[source.id, default: []].insert(target)
        freshMutations.insert(entry.id)
        if startImmediately {
            persist(target)
            start(sourceID: source.id)
        }
    }

    private func start(sourceID: String) {
        guard tasks[sourceID] == nil else { return }
        tasks[sourceID] = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.drain(sourceID: sourceID)
            self.tasks[sourceID] = nil
        }
    }

    private func drain(sourceID: String) async {
        var attempted = Set<UUID>()
        // S7e:「答不了」的那一条留着、停下,等装好(或下一次续传)再排 —— 不当成作废了结,也不上传。
        func park(_ entry: Entry, fresh: Bool) {
            if fresh { freshMutations.insert(entry.id) }
            if !library.isReady {
                library.onReady { [weak self] in self?.resume(sourceID: sourceID) }
            }
        }
        drainLoop: while let entry = pendingTargets[sourceID]?.lazy.compactMap({ self.entries[$0] }).first(where: {
            !attempted.contains($0.id)
        }) {
            // 曲库没装好时「这条评分还作不作数」答不出(评价、歌曲都查不到):不能当成作废了结。留着,装好再排。
            // 每一轮都问:上一条的网络往返期间状态可能变了。
            // S7e:歌曲模型放掉之后(曲库可用)由小状态与曲库目录答(`currentForDrain`),不等装回来。
            guard library.readiness == .ready || library.isUsable else {
                library.onReady { [weak self] in self?.resume(sourceID: sourceID) }
                break
            }
            attempted.insert(entry.id)
            let fresh = freshMutations.remove(entry.id) != nil
            // Disabled sources keep their pending edit until re-enabled.
            guard sourcesStore.source(id: sourceID)?.isEnabled != false else { continue }
            guard let source = currentSource(for: entry) else {
                finish(entry)
                continue
            }
            guard let current = await currentForDrain(entry) else {
                park(entry, fresh: fresh)
                break
            }
            guard current else {
                finish(entry)
                continue
            }
            guard currentSource(for: entry) != nil else { continue }
            do {
                let remote = try await sourceManager.fetchServerRating(target: entry.target, source: source)
                guard currentSource(for: entry) != nil else { continue }
                guard let currentAfterFetch = await currentForDrain(entry) else {
                    park(entry, fresh: fresh)
                    break drainLoop
                }
                guard currentAfterFetch, currentSource(for: entry) != nil else { continue }
                if remote == entry.rating {
                    finish(entry, confirmed: remote ?? 0)
                    continue
                }
                if !fresh, let baseline = entry.baseline, baseline != (remote ?? 0) {
                    // Another client changed the value since this edit was queued.
                    // Keep the local choice, but require a new edit before overwriting it.
                    entries[entry.target]?.blockedByConflict = true
                    pendingTargets[sourceID]?.remove(entry.target)
                    persist(entry.target)
                    library.presentServerRatingError()
                    continue
                }
                if entry.baseline != (remote ?? 0) {
                    entries[entry.target]?.baseline = remote ?? 0
                    persist(entry.target)
                }
                let confirmed = try await sourceManager.setServerRating(
                    target: entry.target, source: source, rating: entry.rating
                )
                guard currentSource(for: entry) != nil else { continue }
                guard confirmed == entry.rating else { throw URLError(.badServerResponse) }
                // A newer local edit may have arrived while this write was in flight.
                // It inherits the actual server baseline, not this request's version.
                entries[entry.target]?.baseline = confirmed ?? 0
                switch await currentForDrain(entry) {
                case true?: finish(entry, confirmed: confirmed ?? 0)
                case false?: persist(entry.target)
                case nil:
                    // 写已经确认;这一条留着,下一次读回的值等于它时了结,不再写。
                    persist(entry.target)
                    park(entry, fresh: false)
                    break drainLoop
                }
            } catch {
                // 答不了时按还作数处理:只是记下、照旧提示,不了结也不重写。
                guard currentSource(for: entry) != nil, await currentForDrain(entry) != false else { continue }
                if fresh { library.presentServerRatingError() }
                plog("Server rating sync failed: \(String(describing: type(of: error)))")
            }
        }
    }

    private func currentSource(for entry: Entry) -> MusicSource? {
        guard let source = sourcesStore.source(id: entry.target.sourceID),
              source.isEnabled, !source.isDeleted, ServerRatingWritebackPolicy.supports(source.type),
              !entry.target.isAlbum || ServerRatingWritebackPolicy.supportsAlbumRatings(source.type),
              !MusicSourceSecurityRevision.hasPendingChange(for: source.id),
              MusicSourceSecurityRevision.scopedFingerprint(for: source) == entry.securityFingerprint,
              MusicSourceScopeFingerprint.make(for: source, includeSourceID: true) == entry.target.accountFingerprint
        else { return nil }
        return source
    }

    private func finish(_ entry: Entry, confirmed: Int? = nil) {
        guard entries[entry.target]?.id == entry.id else { return }
        entries[entry.target]?.pending = false
        pendingTargets[entry.target.sourceID]?.remove(entry.target)
        if let confirmed { entries[entry.target]?.baseline = confirmed }
        persist(entry.target)
    }

    private func persist(_ changed: ServerSongRatingTarget? = nil) {
        outbox.save(entries, migratedExistingRatings: migratedExistingRatings, changed: changed)
    }
}

// MARK: - 歌曲模型不在内存里时的续传:镜像刷新那一轮、启动与回前台、上传逐条核对(DL3、S7e)

extension ServerRatingSyncService {
    /// 续传在模型不在内存里时的结果:做完了(同 `resume` 做的那几步),或者要占用歌曲模型(带原因)。
    private enum ResumeWithoutTheModel {
        case done
        case needsTheSongModel(String)
    }

    /// 服务端镜像刷新那一轮的 `resume(sourceID:)`。模型在内存里、或者这个源没有要续的(`hasWorkToResume`):照旧。
    /// 模型不在时照 `resume` 的先后从小状态与曲库目录做(`resumeWithoutTheSongModel`):确认过的条目一直留着(常态)、
    /// 它们的评价都已经在曲库里时什么都不改、不读目录(DL3);要补回的评价、一次性的迁移、要上传的评分都不再为它装
    /// 模型(S7e)。只有目录此刻答不了、小状态此刻落不了盘时才占用,占用之后照旧 `resume`。
    func resumeInMirrorRound(sourceID: String, acquireSongModel: @MainActor (String) async -> Void) async {
        guard hasWorkToResume(sourceID: sourceID) else { return }
        // 启动、回前台排着的那一份先做完,这一份也排进去:同一份 outbox 不并着改。
        let previous = resumeWithoutTheModelTask
        resumeWithoutTheModelGeneration &+= 1
        let generation = resumeWithoutTheModelGeneration
        let run = Task { @MainActor [weak self] () -> ResumeWithoutTheModel in
            await previous?.value
            return await self?.resumeWithoutTheSongModel(sourceID: sourceID) ?? .done
        }
        resumeWithoutTheModelTask = Task { @MainActor [weak self] in
            _ = await run.value
            if self?.resumeWithoutTheModelGeneration == generation {
                self?.resumeWithoutTheModelTask = nil
            }
        }
        switch await run.value {
        case .done:
            return
        case .needsTheSongModel(let reason):
            await acquireSongModel(reason)
            _ = await resumeWithoutTheSongModel(sourceID: sourceID)
        }
    }

    /// 启动、回前台排着的那一份续传做完为止;测试与诊断用。
    func waitForResumeWithoutTheSongModel() async {
        while let task = resumeWithoutTheModelTask { await task.value }
    }

    private func resumeWithoutTheSongModelInBackground(sourceID: String?) {
        guard !library.isExternalSnapshotWriteOwned else { return }
        guard library.isUsable else {
            library.onUsable { [weak self] in self?.resume(sourceID: sourceID) }
            return
        }
        let previous = resumeWithoutTheModelTask
        resumeWithoutTheModelGeneration &+= 1
        let generation = resumeWithoutTheModelGeneration
        resumeWithoutTheModelTask = Task { @MainActor [weak self] in
            await previous?.value
            defer {
                if self?.resumeWithoutTheModelGeneration == generation {
                    self?.resumeWithoutTheModelTask = nil
                }
            }
            guard let self else { return }
            if case .needsTheSongModel(let reason) = await self.resumeWithoutTheSongModel(sourceID: sourceID) {
                plog("⭐️ server ratings resume deferred: \(reason)")
            }
        }
    }

    private func resumeWithoutTheSongModel(sourceID: String?) async -> ResumeWithoutTheModel {
        guard !library.isExternalSnapshotWriteOwned else { return .done }
        guard library.isUsable else { return .needsTheSongModel("the library is not usable yet") }
        func currentEntries() -> [Entry] {
            entries.values.filter { (sourceID == nil || $0.target.sourceID == sourceID) && currentSource(for: $0) != nil }
        }
        for attempt in 1...3 {
            let current = currentEntries()
            // 只比小状态:这些评分没有一条比曲库里那条新,就什么都补不进去(筛掉不在了的只会更少)。
            guard library.restoresAnyLocallyAuthoredServerRating(current.map(\.review)) else { break }
            guard library.appliesSmallStateWithoutTheModel else { return .needsTheSongModel("small state cannot be written now") }
            guard let presence = await itemPresence(of: current) else {
                return .needsTheSongModel("a rated item is not answered from the catalog")
            }
            guard library.appliesSmallStateWithoutTheModel, currentEntries().map(\.id) == current.map(\.id) else {
                if attempt < 3 { continue }
                return .needsTheSongModel("the outbox kept changing during the catalog read")
            }
            let reviews = zip(current, presence).compactMap { entry, present in present ? entry.review : nil }
            library.restoreLocallyAuthoredServerRatings(reviews)
            let tag = sourceID.map { LogRedactionPolicy.digest($0) } ?? "all"
            plog("⭐️ server ratings checked without the song model source=\(tag) entries=\(reviews.count)")
            break
        }
        if !migratedExistingRatings {
            guard library.appliesSmallStateWithoutTheModel else { return .needsTheSongModel("small state cannot be written now") }
            guard let migration = migrationTargetsWithoutTheModel() else {
                return .needsTheSongModel("songs of existing ratings are not answered from the catalog")
            }
            // 以下与 `resume` 的迁移逐句相同,只是歌是事先按 id 一批批取好的(同一轮主线程里,中间没有等待)。
            migratedExistingRatings = true
            var migratedTargets = Set<ServerSongRatingTarget>()
            for (review, target) in migration.candidates {
                guard let target, library.bindServerRating(target, to: review.subject) != nil else { continue }
                if !migration.previouslyBoundTargets.contains(target) { migratedTargets.insert(target) }
            }
            for target in migratedTargets {
                guard let review = library.review(forServerRatingTarget: target) else { continue }
                enqueue(review, startImmediately: false)
            }
            persist()
        }
        for (id, targets) in pendingTargets where !targets.isEmpty && (sourceID == nil || id == sourceID) {
            start(sourceID: id)
        }
        return .done
    }

    /// 迁移要的那一份:`allLibraryReviews` 里要迁的评价(同 `resume` 的筛法、同一个先后)各自的条目(歌按 id 取不到就是 nil,
    /// 同 `songForSynchronization` 给 nil),以及迁移之前已经绑着的条目。歌按 2,000 首一批取,每批只留算出的条目,不攒歌。
    /// nil:有一批取不了(目录答不了、读失败)—— 一条都不迁,不把「答不了」当成「这首不在」。
    private func migrationTargetsWithoutTheModel() -> (
        candidates: [(review: LibraryReview, target: ServerSongRatingTarget?)],
        previouslyBoundTargets: Set<ServerSongRatingTarget>
    )? {
        let reviews = library.allLibraryReviews
        let previouslyBoundTargets = Set(reviews.compactMap(\.serverRatingTarget))
        let pending = reviews.filter {
            $0.subject.kind == .song && $0.serverRatingTarget == nil && $0.rating != nil && !$0.isDeleted
        }
        var candidates: [(review: LibraryReview, target: ServerSongRatingTarget?)] = []
        candidates.reserveCapacity(pending.count)
        var start = 0
        while start < pending.count {
            let end = min(pending.count, start + 2_000)
            let batch = pending[start..<end]
            guard let songs = library.songsForSynchronization(ids: batch.map(\.subject.entityID)) else { return nil }
            for (review, song) in zip(batch, songs) {
                candidates.append((review, song.flatMap { target(for: $0) }))
            }
            start = end
        }
        return (candidates, previouslyBoundTargets)
    }

    /// 同一个服务端条目可能有多首本机歌曲。主线程外合并它们的评分，网络往返间只要
    /// 本机评分没变，就不重复遍历。歌曲有没有被移除仍然每次都要查。
    private func reviewIsCurrent(_ entry: Entry) async -> Bool {
        guard entries[entry.target]?.id == entry.id else { return false }
        let revision = library.libraryReviewRevision
        if checkedReview?.id == entry.id, checkedReview?.revision == revision { return true }
        let reviews = library.libraryReviewsBySubject.values
        let match = await Task.detached(priority: .userInitiated) {
            var winner: LibraryReview?
            for review in reviews where review.serverRatingTarget == entry.target {
                winner = winner.map { LibraryReviewReconciliationPolicy.winner(local: $0, remote: review) } ?? review
            }
            return winner
        }.value
        guard entries[entry.target]?.id == entry.id else { return false }
        let current = revision == library.libraryReviewRevision ? match : library.review(forServerRatingTarget: entry.target)
        guard current?.ratingVersion == entry.version, current?.rating == entry.rating else { return false }
        checkedReview = (entry.id, library.libraryReviewRevision)
        return true
    }

    /// nil 表示目录此刻答不了，不了结也不上传。
    private func currentForDrain(_ entry: Entry) async -> Bool? {
        guard library.isUsable else { return nil }
        guard await reviewIsCurrent(entry) else { return false }
        guard let present = await itemPresence(of: [entry])?.first else { return nil }
        guard await reviewIsCurrent(entry) else { return false }
        return present
    }

    /// 这几条各自「条目还在不在」(原 `hasItem(for:)`),模型不在内存里时(与输入一一对应)。不用问曲库就答得出「不在」的(源已不在、专辑目标
    /// 没有绑着的本机专辑)当场答;其余一次交给 `serverRatingItemPresence`。nil:答不了。
    private func itemPresence(of entries: [Entry]) async -> [Bool]? {
        let probes = entries.map { entry -> MusicLibrary.ServerRatingItemProbe? in
            let target = entry.target
            if target.isAlbum {
                guard let review = library.review(forServerRatingTarget: target),
                      review.subject.kind == .album else { return nil }
                return .init(sourceID: target.sourceID, itemID: target.itemID, subject: .album(id: review.subject.entityID))
            }
            guard let sourceType = sourcesStore.source(id: target.sourceID)?.type else { return nil }
            return .init(
                sourceID: target.sourceID, itemID: target.itemID,
                subject: .song(id: entry.review.subject.entityID, sourceType: sourceType)
            )
        }
        guard let answers = await library.serverRatingItemPresence(probes.compactMap { $0 }) else { return nil }
        var next = answers.makeIterator()
        return probes.map { $0 == nil ? false : (next.next() ?? false) }
    }
}

// MARK: - 评分采纳的整库筛选(主线程外,纯函数)

extension ServerRatingSyncService {
    /// 筛出来、要交回主线程的一首:本机歌曲 id、服务端条目 id、服务端此刻的评分。
    struct SongRatingRow: Sendable, Equatable {
        let songID: String
        let itemID: String
        let observed: Int
    }

    /// 筛出来、要交回主线程的一张:本机专辑 id 与它唯一对上的服务端专辑 id。
    struct AlbumRatingPair: Sendable, Equatable {
        let localAlbumID: String
        let serverAlbumID: String
    }

    /// 本机专辑 → 它的歌落在的服务端专辑:第一张,和「落在好几张」的那些本机专辑。内存与专辑数同阶。
    struct AlbumGroups: Sendable, Equatable {
        private(set) var firstServerAlbum: [String: String] = [:]
        private(set) var ambiguous = Set<String>()

        init() {}

        mutating func add(localAlbumID: String, serverAlbumID: String) {
            guard !localAlbumID.isEmpty else { return }
            if let first = firstServerAlbum[localAlbumID] {
                if first != serverAlbumID { ambiguous.insert(localAlbumID) }
            } else {
                firstServerAlbum[localAlbumID] = serverAlbumID
            }
        }
    }

    /// 目录那一遍里用的判断:一首歌能不能进 `songRatingRowsToApply` 的输入。只丢掉一定是空操作的行 ——
    /// 这一行的采纳结果要有动作,服务端值非 0(可能 `.adopt`),或者这个条目有记录(基线要改),或者有评分绑在这个条目上、
    /// 或者这首歌有没绑定的评分(本机评分非空,新建条目),三者都没有时本机评分为空、条目为空、服务端值为 0:
    /// `.recordBaseline` 且无条目无评分,什么也不改(见 `importNeedsAction`)。给的是超集(不看源与账号指纹),
    /// 精确的筛选还在后面。
    struct SongRatingWalkFilter: Sendable {
        let ratings: [String: Int]
        private let entryItemIDs: Set<String>
        private let boundItemIDs: Set<String>
        // crash-pattern: allow song-id-collection-property 只含本机写过评分的歌,与评分条数同阶,只活在一次采纳里
        private let reviewedSongIDs: Set<String>

        init(ratings: [String: Int], reviews: [LibraryReview], states: [ServerSongRatingTarget: RatingImportState]) {
            self.ratings = ratings
            entryItemIDs = Set(states.keys.map(\.itemID))
            var bound = Set<String>()
            var songs = Set<String>()
            for review in reviews {
                if let target = review.serverRatingTarget {
                    bound.insert(target.itemID)
                } else if review.subject.kind == .song {
                    songs.insert(review.subject.entityID)
                }
            }
            boundItemIDs = bound
            reviewedSongIDs = songs
        }

        func keeps(songID: String, itemID: String) -> Bool {
            guard let observed = ratings[itemID] else { return false }
            return observed != 0 || entryItemIDs.contains(itemID) || boundItemIDs.contains(itemID)
                || reviewedSongIDs.contains(songID)
        }
    }

    /// 条目里决定采纳规则的两个量(见 `ServerRatingImportPolicy.decision`):基线与有没有待上传的本机改动。
    struct RatingImportState: Sendable, Equatable {
        let baseline: Int?
        let pending: Bool
    }

    /// 比对前后各取一次:评分、条目、专辑反查任一动过就不相等。
    struct RatingStateStamp: Equatable {
        let reviews: Int
        let entries: UInt64
        let albumResolutions: Int
    }

    /// 绑定的评分与按歌曲的评分合成「本机现在的评分」:两条都有按 `winner` 取胜者,否则取有的那条。
    nonisolated static func combinedReview(bound: LibraryReview?, unbound: LibraryReview?) -> LibraryReview? {
        guard let bound else { return unbound }
        guard let unbound else { return bound }
        return LibraryReviewReconciliationPolicy.winner(local: bound, remote: unbound)
    }

    /// 只有这两种结果会动状态,别的一律是空操作,不必交给主线程:
    /// - `.adopt`:写回本机评分。
    /// - `.recordBaseline`:只在已有条目(改基线)或本机有评分(新建条目、专辑还要对号)时才有动作;
    ///   两边都没有(没打分的歌,走查里占绝大多数)什么也不做。
    /// - `.keep`:不动。
    nonisolated static func importNeedsAction(
        _ decision: ServerRatingImportPolicy.Decision, hasEntry: Bool, hasLocal: Bool
    ) -> Bool {
        switch decision {
        case .keep: return false
        case .adopt: return true
        case .recordBaseline: return hasEntry || hasLocal
        }
    }

    /// 这个源上、走查读到评分的每首歌里,按给定的评分与条目快照算出来可能有动作的那几首,库内顺序。
    nonisolated static func songRatingRowsToApply(
        found: [(songID: String, itemID: String, albumID: String?)],
        ratings: [String: Int],
        sourceID: String,
        accountFingerprint: String,
        reviews: [LibraryReview],
        states: [ServerSongRatingTarget: RatingImportState]
    ) -> [SongRatingRow] {
        var boundReviews: [ServerSongRatingTarget: LibraryReview] = [:]
        var unboundSongReviews: [String: LibraryReview] = [:]
        for review in reviews {
            if let target = review.serverRatingTarget {
                boundReviews[target] = boundReviews[target].map {
                    LibraryReviewReconciliationPolicy.winner(local: $0, remote: review)
                } ?? review
            } else if review.subject.kind == .song {
                unboundSongReviews[review.subject.entityID] = review
            }
        }
        var rows: [SongRatingRow] = []
        for song in found {
            guard let observed = ratings[song.itemID] else { continue }
            let target = ServerSongRatingTarget(sourceID: sourceID, itemID: song.itemID, accountFingerprint: accountFingerprint)
            let state = states[target]
            let local = combinedReview(bound: boundReviews[target], unbound: unboundSongReviews[song.songID])
            let decision = ServerRatingImportPolicy.decision(
                observed: observed,
                baseline: state?.baseline,
                local: local?.isDeleted == false ? (local?.rating ?? 0) : 0,
                hasPendingLocalEdit: state?.pending == true
            )
            if importNeedsAction(decision, hasEntry: state != nil, hasLocal: local != nil) {
                rows.append(SongRatingRow(songID: song.songID, itemID: song.itemID, observed: observed))
            }
        }
        return rows
    }

    /// 把每首歌对到本机专辑、按服务端专辑分组,只留「本机专辑唯一对上一张服务端专辑」且可能有动作的,按本机专辑 id 排好。
    /// 一张本机专辑对应服务端好几张的不要(说不清该听哪张)。
    nonisolated static func albumRatingPairsToApply(
        found: [(songID: String, itemID: String, albumID: String?)],
        songAlbumIDs: [String: String],
        ratedAlbums: [String: Int],
        sourceID: String,
        accountFingerprint: String,
        albumReviews: [String: LibraryReview],
        states: [ServerSongRatingTarget: RatingImportState],
        resolving: Set<String>
    ) -> [AlbumRatingPair] {
        var groups = AlbumGroups()
        for song in found {
            guard let localAlbumID = song.albumID, let serverAlbumID = songAlbumIDs[song.itemID] else { continue }
            groups.add(localAlbumID: localAlbumID, serverAlbumID: serverAlbumID)
        }
        return albumRatingPairsToApply(
            groups: groups, ratedAlbums: ratedAlbums, sourceID: sourceID, accountFingerprint: accountFingerprint,
            albumReviews: albumReviews, states: states, resolving: resolving
        )
    }

    /// 同上,分组已经在目录那一遍里建好(`MusicLibrary.serverAlbumGroupsOutsideTheModel`)。
    nonisolated static func albumRatingPairsToApply(
        groups: AlbumGroups,
        ratedAlbums: [String: Int],
        sourceID: String,
        accountFingerprint: String,
        albumReviews: [String: LibraryReview],
        states: [ServerSongRatingTarget: RatingImportState],
        resolving: Set<String>
    ) -> [AlbumRatingPair] {
        let firstServerAlbum = groups.firstServerAlbum
        let ambiguous = groups.ambiguous
        var pairs: [AlbumRatingPair] = []
        for (localAlbumID, serverAlbumID) in firstServerAlbum where !ambiguous.contains(localAlbumID) {
            // 与 `ServerSongRatingTarget.album(serverAlbumID:source:)` 同一个目标;指纹在循环外算好,不逐张算 SHA256。
            guard !serverAlbumID.isEmpty else { continue }
            let target = ServerSongRatingTarget(
                sourceID: sourceID, itemID: serverAlbumID, accountFingerprint: accountFingerprint, itemKind: .album
            )
            let local = albumReviews[localAlbumID]
            // 已经绑在别的源 / 别的服务端专辑上的评分不抢。
            if let bound = local?.serverRatingTarget, bound != target { continue }
            let state = states[target]
            let decision = ServerRatingImportPolicy.decision(
                observed: ratedAlbums[serverAlbumID] ?? 0,
                baseline: state?.baseline,
                local: local?.isDeleted == false ? (local?.rating ?? 0) : 0,
                hasPendingLocalEdit: state?.pending == true
                    || (!resolving.isEmpty && resolving.contains(LibraryReviewSubject.album(localAlbumID).storageKey))
            )
            if importNeedsAction(decision, hasEntry: state != nil, hasLocal: local != nil) {
                pairs.append(AlbumRatingPair(localAlbumID: localAlbumID, serverAlbumID: serverAlbumID))
            }
        }
        return pairs.sorted { $0.localAlbumID < $1.localAlbumID }
    }
}
