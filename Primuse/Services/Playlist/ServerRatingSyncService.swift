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
    private struct Entry: Codable {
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

    private struct Storage: Codable {
        var migratedExistingRatings = false
        var entries: [Entry] = []
    }

    private let sourceManager: any ServerRatingManaging
    private let sourcesStore: any ServerFavoriteSourcesProviding
    private let library: MusicLibrary
    private let defaults: UserDefaults
    private let storageKey: String
    private var entries: [ServerSongRatingTarget: Entry] = [:]
    private var migratedExistingRatings: Bool
    private var tasks: [String: Task<Void, Never>] = [:]
    private var freshMutations = Set<UUID>()
    /// 正在反查服务端专辑 id 的本机专辑;查完时把那一刻最新的评分发出去。
    private var albumTargetResolutions: [String: Task<Void, Never>] = [:]
    /// 各源曲库里现有歌曲的服务端条目 id,曲库一改(`songMutationGeneration` 前进)就作废。
    /// 每条评分都整库逐首解析一遍路径时,评分一多启动、回前台都把主线程卡上十几秒(#182)。
    private var songItemIDsGeneration: UInt64?
    private var songItemIDsBySource: [String: (sourceType: MusicSourceType, itemIDs: Set<String>)] = [:]
    /// 歌曲模型不在内存里时的续传(S7e)一次只跑一份:后来的接在前一份后面。
    private var resumeWithoutTheModelTask: Task<Void, Never>?

    init(
        sourceManager: any ServerRatingManaging,
        sourcesStore: any ServerFavoriteSourcesProviding,
        library: MusicLibrary,
        defaults: UserDefaults = .standard
    ) {
        self.sourceManager = sourceManager
        self.sourcesStore = sourcesStore
        self.library = library
        self.defaults = defaults
        storageKey = library.serverRatingStorageKey
        let savedData = defaults.data(forKey: storageKey)
        let storage = savedData.flatMap {
            try? JSONDecoder().decode(Storage.self, from: $0)
        } ?? Storage(migratedExistingRatings: savedData != nil)
        migratedExistingRatings = storage.migratedExistingRatings
        for entry in storage.entries {
            if let existing = entries[entry.target], existing.version > entry.version { continue }
            entries[entry.target] = entry
        }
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
    func serverAlbumRatingsObserved(
        source: MusicSource,
        ratedAlbums: [String: Int],
        songAlbumIDs: [String: String]
    ) async {
        guard !songAlbumIDs.isEmpty, ServerRatingWritebackPolicy.supportsAlbumRatings(source.type),
              source.isEnabled, !source.isDeleted, !library.isExternalSnapshotWriteOwned else { return }
        // 这个源上的歌:(此刻所在的本机专辑, 服务端条目 id),库内顺序。S7c: 歌曲模型不在内存里时从目录一个完整、一致的版本里读
        // (`serverRatedSongsOutsideTheModel`),不再要扫描末尾的 `.scan` 占用;答不了就这一次不采纳(同以前没就绪时)。
        let sourceSongs: [(albumID: String?, itemID: String)]
        if let found = await library.serverRatedSongsOutsideTheModel(
            sourceID: source.id, sourceType: source.type, itemIDs: Set(songAlbumIDs.keys), withAlbumIDs: true
        ), !library.isExternalSnapshotWriteOwned {
            sourceSongs = found.map { ($0.albumID, $0.itemID) }
        } else if let catalog = await library.catalogHost?.mirror.caughtUpCatalog {
            let itemKeys = Set(songAlbumIDs.keys)
            let sourceID = source.id
            let sourceType = source.type
            guard let scanned = try? await Task.detached(priority: .utility, operation: {
                () throws -> [(albumID: String?, itemID: String)] in
                var rows: [(albumID: String?, itemID: String)] = []
                try catalog.forEachSong(.source(sourceID)) { _, song in
                    guard !song.isCueTrack, !song.isStreamDescriptor,
                          let itemID = ServerRatingWritebackPolicy.songID(fromConnectorPath: song.filePath, sourceType: sourceType),
                          itemKeys.contains(itemID) else { return true }
                    rows.append((song.albumID, itemID))
                    return true
                }
                return rows
            }).value else { return }
            sourceSongs = scanned
        } else {
            plog("⭐️ \(source.name): album ratings not checked now (the catalog cannot answer); the next walk sees them again")
            return
        }
        // 本机专辑 → 它在这个源上的歌落在哪几张服务端专辑里。
        var serverAlbumsByLocalAlbum: [String: Set<String>] = [:]
        for song in sourceSongs {
            guard let localAlbumID = song.albumID, !localAlbumID.isEmpty,
                  let serverAlbumID = songAlbumIDs[song.itemID] else { continue }
            serverAlbumsByLocalAlbum[localAlbumID, default: []].insert(serverAlbumID)
        }
        let securityFingerprint = MusicSourceSecurityRevision.scopedFingerprint(for: source)
        var adopted = 0
        var changed = false
        for (localAlbumID, serverAlbumIDs) in serverAlbumsByLocalAlbum {
            // 本机一张专辑对应服务端好几张(或反过来被拆开)时说不清该听哪张的。
            guard serverAlbumIDs.count == 1, let serverAlbumID = serverAlbumIDs.first,
                  let target = ServerSongRatingTarget.album(serverAlbumID: serverAlbumID, source: source)
            else { continue }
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
            if entries[target] != nil {
                entries[target]?.baseline = observed
                changed = true
            } else if let local {
                entries[target] = Entry(
                    id: UUID(), target: target, version: local.ratingVersion, rating: local.rating,
                    securityFingerprint: securityFingerprint,
                    review: local,
                    baseline: observed,
                    pending: false
                )
                changed = true
            }
        }
        if changed { persist() }
        if adopted > 0 {
            plog("⭐️ \(source.name): adopted \(adopted) album rating(s) changed on the server")
        }
    }

    /// 扫描读到的服务端评分(条目 id → 0…5)。是否采纳见 `ServerRatingImportPolicy`;
    /// 采纳不是本机编辑,不进上传队列,只把基线记成服务端的值(#172)。
    func serverRatingsObserved(source: MusicSource, ratings: [String: Int]) async {
        guard !ratings.isEmpty, ServerRatingWritebackPolicy.supports(source.type),
              source.isEnabled, !source.isDeleted, !library.isExternalSnapshotWriteOwned else { return }
        let accountFingerprint = MusicSourceScopeFingerprint.make(for: source, includeSourceID: true)
        // 这个源上服务端打过分的那几首,库内顺序。S7c: 歌曲模型不在内存里时从目录一个完整、一致的版本里读
        // (`serverRatedSongsOutsideTheModel`),不再要扫描末尾的 `.scan` 占用;答不了就这一次不采纳(同以前没就绪时)。
        let rated: [(songID: String, target: ServerSongRatingTarget)]
        if let found = await library.serverRatedSongsOutsideTheModel(
            sourceID: source.id, sourceType: source.type, itemIDs: Set(ratings.keys), withAlbumIDs: false
        ), !library.isExternalSnapshotWriteOwned {
            rated = found.map { ($0.songID, ServerSongRatingTarget(sourceID: source.id, itemID: $0.itemID, accountFingerprint: accountFingerprint)) }
        } else if let catalog = await library.catalogHost?.mirror.caughtUpCatalog {
            let itemKeys = Set(ratings.keys)
            let sourceID = source.id
            let sourceType = source.type
            guard let scanned = try? await Task.detached(priority: .utility, operation: {
                () throws -> [(songID: String, target: ServerSongRatingTarget)] in
                var rows: [(songID: String, target: ServerSongRatingTarget)] = []
                try catalog.forEachSongPathAndCueFlag(.source(sourceID)) { songID, filePath, isCueTrack in
                    guard !isCueTrack,
                          let itemID = ServerRatingWritebackPolicy.songID(fromConnectorPath: filePath, sourceType: sourceType),
                          itemKeys.contains(itemID) else { return true }
                    rows.append((songID, ServerSongRatingTarget(sourceID: sourceID, itemID: itemID, accountFingerprint: accountFingerprint)))
                    return true
                }
                return rows
            }).value else { return }
            rated = scanned
        } else {
            plog("⭐️ \(source.name): ratings not checked now (the catalog cannot answer); the next walk sees them again")
            return
        }
        // 一首一首去问 `storedLibraryReview` 是「歌数 × 评分数」;先把现有评分按绑定的
        // 服务端条目、按歌曲各建一张表。合并规则与它相同。
        var boundReviews: [ServerSongRatingTarget: LibraryReview] = [:]
        var unboundReviews: [String: LibraryReview] = [:]
        for review in library.allLibraryReviews {
            if let target = review.serverRatingTarget {
                boundReviews[target] = boundReviews[target].map {
                    LibraryReviewReconciliationPolicy.winner(local: $0, remote: review)
                } ?? review
            } else {
                unboundReviews[review.subject.storageKey] = review
            }
        }
        let securityFingerprint = MusicSourceSecurityRevision.scopedFingerprint(for: source)
        var adopted = 0
        var changed = false
        for (songID, target) in rated {
            guard let observed = ratings[target.itemID] else { continue }
            let subject = LibraryReviewSubject.song(songID)
            var local = [boundReviews[target], unboundReviews[subject.storageKey]]
                .compactMap { $0 }
                .reduce(nil as LibraryReview?) { result, next in
                    result.map { LibraryReviewReconciliationPolicy.winner(local: $0, remote: next) } ?? next
                }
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
            if entries[target] != nil {
                entries[target]?.baseline = observed
                changed = true
            } else if let local {
                entries[target] = Entry(
                    id: UUID(), target: target, version: local.ratingVersion, rating: local.rating,
                    securityFingerprint: securityFingerprint,
                    review: local,
                    baseline: observed,
                    pending: false
                )
                changed = true
            }
        }
        if changed { persist() }
        if adopted > 0 {
            plog("⭐️ \(source.name): adopted \(adopted) rating(s) changed on the server")
        }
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
        if changed { persist() }
    }

    /// `resume(sourceID:)` 此刻有没有要做的(AM-a):还没迁移过本机原有的评分,或者这个源有记着的评分条目。
    /// 没有时 `resume` 什么都不改,刷新那一轮不为它占用歌曲模型。
    func hasWorkToResume(sourceID: String) -> Bool {
        !migratedExistingRatings || entries.values.contains { $0.target.sourceID == sourceID }
    }

    func resume(sourceID: String? = nil) {
        guard library.readiness == .ready, !library.isExternalSnapshotWriteOwned else {
            // S7e:歌曲模型不在内存里时照同一个先后从小状态与曲库目录续(`resumeWithoutTheSongModel`),不占用;答不了时
            // 与以前一样这一次什么都不做,等下一次续传(镜像刷新那一轮会为它占用)。
            resumeWithoutTheSongModelInBackground(sourceID: sourceID)
            return
        }
        // Acknowledgement can precede the debounced library snapshot. Keep
        // both pending and confirmed local edits recoverable after a restart.
        library.restoreLocallyAuthoredServerRatings(entries.values.compactMap { entry in
            guard sourceID == nil || entry.target.sourceID == sourceID,
                  currentSource(for: entry) != nil, hasItem(for: entry) else { return nil }
            return entry.review
        })
        if !migratedExistingRatings {
            // The initial upgrade moves this installation's existing positive
            // ratings once. Bound/imported reviews and empty ratings are not writes.
            migratedExistingRatings = true
            var migratedTargets = Set<ServerSongRatingTarget>()
            let previouslyBoundTargets = Set(library.allLibraryReviews.compactMap(\.serverRatingTarget))
            for review in library.allLibraryReviews where review.subject.kind == .song
                && review.serverRatingTarget == nil && review.rating != nil && !review.isDeleted {
                guard let song = library.songForSynchronization(id: review.subject.entityID),
                      let target = target(for: song),
                      library.bindServerRating(target, to: review.subject) != nil else { continue }
                if !previouslyBoundTargets.contains(target) { migratedTargets.insert(target) }
            }
            for target in migratedTargets {
                guard let review = library.review(forServerRatingTarget: target) else { continue }
                enqueue(review, startImmediately: false)
            }
            persist()
        }
        let sourceIDs = Set(entries.values.filter {
            $0.pending && !$0.blockedByConflict && (sourceID == nil || $0.target.sourceID == sourceID)
        }.map(\.target.sourceID))
        for id in sourceIDs { start(sourceID: id) }
    }

    func waitForPendingMutations(sourceID: String) async {
        while let task = tasks[sourceID] { await task.value }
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
        entries[target] = entry
        freshMutations.insert(entry.id)
        if startImmediately {
            persist()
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
            library.onReady { [weak self] in self?.resume(sourceID: sourceID) }
        }
        drainLoop: while let entry = entries.values.first(where: {
            $0.target.sourceID == sourceID && $0.pending && !$0.blockedByConflict
                && !attempted.contains($0.id)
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
            do {
                let remote = try await sourceManager.fetchServerRating(target: entry.target, source: source)
                guard currentSource(for: entry) != nil else { continue }
                guard let currentAfterFetch = await currentForDrain(entry) else {
                    park(entry, fresh: fresh)
                    break drainLoop
                }
                guard currentAfterFetch else { continue }
                if remote == entry.rating {
                    finish(entry, confirmed: remote ?? 0)
                    continue
                }
                if !fresh, let baseline = entry.baseline, baseline != (remote ?? 0) {
                    // Another client changed the value since this edit was queued.
                    // Keep the local choice, but require a new edit before overwriting it.
                    entries[entry.target]?.blockedByConflict = true
                    persist()
                    library.presentServerRatingError()
                    continue
                }
                entries[entry.target]?.baseline = remote ?? 0
                persist()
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
                case false?: persist()
                case nil:
                    // 写已经确认;这一条留着,下一次读回的值等于它时了结,不再写。
                    persist()
                    park(entry, fresh: false)
                    break drainLoop
                }
            } catch {
                // 答不了时按还作数处理:只是记下、照旧提示,不了结也不重写。
                guard currentSource(for: entry) != nil, await currentForDrain(entry) != false else { continue }
                persist()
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

    private func isCurrent(_ entry: Entry) -> Bool {
        guard entries[entry.target]?.id == entry.id,
              let review = library.review(forServerRatingTarget: entry.target),
              review.ratingVersion == entry.version, review.rating == entry.rating,
              hasItem(for: entry) else { return false }
        return true
    }

    /// 歌曲目标看曲库里还有没有这首;专辑目标看绑着它的那张本机专辑在这个源上还有没有歌。
    private func hasItem(for entry: Entry) -> Bool {
        let target = entry.target
        guard target.isAlbum else { return hasSong(for: target, ratedSongID: entry.review.subject.entityID) }
        guard let review = library.review(forServerRatingTarget: target),
              review.subject.kind == .album else { return false }
        return library.albumSongs(review.subject.entityID).contains { $0.sourceID == target.sourceID }
    }

    private func hasSong(for target: ServerSongRatingTarget, ratedSongID: String) -> Bool {
        guard let sourceType = sourcesStore.source(id: target.sourceID)?.type else { return false }
        // 打分的那首通常还在,按 id 直接看它;换了 id 或已不在时才查整个源。
        if let song = library.storedSong(id: ratedSongID),
           Self.itemID(of: song, sourceID: target.sourceID, sourceType: sourceType) == target.itemID {
            return true
        }
        return songItemIDs(sourceID: target.sourceID, sourceType: sourceType).contains(target.itemID)
    }

    private func songItemIDs(sourceID: String, sourceType: MusicSourceType) -> Set<String> {
        let generation = library.songMutationGenerationForMaintenance
        if songItemIDsGeneration != generation {
            songItemIDsGeneration = generation
            songItemIDsBySource.removeAll()
        }
        if let cached = songItemIDsBySource[sourceID], cached.sourceType == sourceType {
            return cached.itemIDs
        }
        guard let catalog = library.authoritativeCatalogLookup?.catalog
                ?? library.lookupOutsideTheModel?.catalog
                ?? library.catalogHost?.mirror.caughtUpCatalog else { return [] }
        var itemIDs = Set<String>()
        do {
            try catalog.forEachSongPathAndCueFlag(.source(sourceID)) { _, filePath, isCueTrack in
                guard !isCueTrack,
                      let itemID = ServerRatingWritebackPolicy.songID(fromConnectorPath: filePath, sourceType: sourceType)
                else { return true }
                itemIDs.insert(itemID)
                return true
            }
        } catch {
            return []
        }
        songItemIDsBySource[sourceID] = (sourceType, itemIDs)
        return itemIDs
    }

    private static func itemID(of song: Song, sourceID: String, sourceType: MusicSourceType) -> String? {
        guard song.sourceID == sourceID, !song.isCueTrack, !song.isStreamDescriptor else { return nil }
        return ServerRatingWritebackPolicy.songID(fromConnectorPath: song.filePath, sourceType: sourceType)
    }

    private func finish(_ entry: Entry, confirmed: Int? = nil) {
        guard entries[entry.target]?.id == entry.id else { return }
        entries[entry.target]?.pending = false
        if let confirmed { entries[entry.target]?.baseline = confirmed }
        persist()
    }

    private func persist() {
        let storage = Storage(migratedExistingRatings: migratedExistingRatings, entries: Array(entries.values))
        guard let data = try? JSONEncoder().encode(storage) else { return }
        defaults.set(data, forKey: storageKey)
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
        guard library.readiness != .ready, hasWorkToResume(sourceID: sourceID) else {
            resume(sourceID: sourceID)
            return
        }
        // 启动、回前台排着的那一份先做完,这一份也排进去:同一份 outbox 不并着改。
        let previous = resumeWithoutTheModelTask
        let run = Task { @MainActor [weak self] () -> ResumeWithoutTheModel in
            await previous?.value
            return await self?.resumeWithoutTheSongModel(sourceID: sourceID) ?? .done
        }
        resumeWithoutTheModelTask = Task { _ = await run.value }
        switch await run.value {
        case .done:
            return
        case .needsTheSongModel(let reason):
            await acquireSongModel(reason)
            resume(sourceID: sourceID)
        }
    }

    /// 启动、回前台排着的那一份续传(模型不在内存里时)做完为止;测试与诊断用。
    func waitForResumeWithoutTheSongModel() async {
        await resumeWithoutTheModelTask?.value
    }

    /// `resume(sourceID:)` 在模型不在内存里时从同步入口进来(启动收尾、回前台、源改了线路、上传停下等装好):排一份
    /// `resumeWithoutTheSongModel`,接在前一份后面。答不了时与以前一样这一次不做(没有占用可用);途中模型装回来了就照旧
    /// `resume`。
    private func resumeWithoutTheSongModelInBackground(sourceID: String?) {
        guard library.readiness != .ready, !library.isExternalSnapshotWriteOwned, library.isUsable else { return }
        let previous = resumeWithoutTheModelTask
        resumeWithoutTheModelTask = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            if case .needsTheSongModel(let reason) = await self.resumeWithoutTheSongModel(sourceID: sourceID) {
                if self.library.readiness == .ready {
                    self.resume(sourceID: sourceID)
                } else {
                    plog("⭐️ server ratings resume waits for the song model: \(reason)")
                }
            }
        }
    }

    /// `resume(sourceID:)` 的三步,同一个先后,模型不在内存里时(S7e):
    /// 1. 把条目里比曲库新的评价补回(只动小状态):先只比小状态(`restoresAnyLocallyAuthoredServerRating`),什么都补不进
    ///    就不读目录;要补的,每条「这首 / 这张专辑还在不在」从目录答(`serverRatingItemPresence`,答「不在」只在一致的版本上),
    ///    交给 `restoreLocallyAuthoredServerRatings` 的是与装着时同样的那几条(同一个筛法、同一张表的 `values` 先后)。
    /// 2. 一次性的迁移:本机原有的、没绑服务端条目的正评分,按 id 一批批从目录取歌(`songsForSynchronization(ids:)`,
    ///    待写登记 → 目录,同 `songForSynchronization`),算出条目再绑上、排进上传;取歌要么全答得出、要么一条都不动。
    /// 3. 有要上传的源开始上传(上传逐条核对也不等模型,见 `currentForDrain`)。
    /// 答不了(曲库还不可用、小状态落不了盘、目录答不了、读的时候条目一直在变)时什么都不动,给出原因。
    private func resumeWithoutTheSongModel(sourceID: String?) async -> ResumeWithoutTheModel {
        guard library.readiness != .ready else { return .needsTheSongModel("the song model is back") }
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
            guard library.readiness != .ready else { return .needsTheSongModel("the song model is back") }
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
        let sourceIDs = Set(entries.values.filter {
            $0.pending && !$0.blockedByConflict && (sourceID == nil || $0.target.sourceID == sourceID)
        }.map(\.target.sourceID))
        for id in sourceIDs { start(sourceID: id) }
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

    /// 上传逐条核对用的 `isCurrent(entry)`:模型在内存里照旧;不在时小状态那一半(条目还是这一条、曲库里的评价还是这个
    /// 时钟与值)照旧判,「这首 / 这张专辑还在不在」从目录答。nil:答不了 —— 调用方不了结、不上传,停下等下一次。
    private func currentForDrain(_ entry: Entry) async -> Bool? {
        if library.readiness == .ready { return isCurrent(entry) }
        func smallStateHolds() -> Bool {
            guard entries[entry.target]?.id == entry.id,
                  let review = library.review(forServerRatingTarget: entry.target),
                  review.ratingVersion == entry.version, review.rating == entry.rating else { return false }
            return true
        }
        guard library.isUsable else { return nil }
        guard smallStateHolds() else { return false }
        guard let present = await itemPresence(of: [entry])?.first else { return nil }
        // 读目录时等过:模型装回来了就照装着时判;小状态那一半再问一次。
        if library.readiness == .ready { return isCurrent(entry) }
        guard smallStateHolds() else { return false }
        return present
    }

    /// 这几条各自的 `hasItem(for:)`,模型不在内存里时(与输入一一对应)。不用问曲库就答得出「不在」的(源已不在、专辑目标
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
