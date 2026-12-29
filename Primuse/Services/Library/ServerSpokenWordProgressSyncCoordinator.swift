import Foundation
import Observation
import PrimuseKit

extension SpokenWordStore {
    typealias ServerProgress = (songID: String, position: TimeInterval, duration: TimeInterval, isFinished: Bool, updatedAt: Date)

    @discardableResult
    func adoptServerProgress(
        songID: String, position: TimeInterval, duration: TimeInterval, isFinished: Bool, updatedAt: Date,
        audiobookshelf: Bool = false
    ) -> Bool {
        adoptServerProgress([(songID, position, duration, isFinished, updatedAt)], audiobookshelf: audiobookshelf) > 0
    }

    func adoptServerProgress(_ entries: ArraySlice<ServerProgress>, audiobookshelf: Bool = false) -> Int {
        mergeServerProgress(entries, audiobookshelf: audiobookshelf, resolve: { $0 }, didAdopt: { _ in })
    }

    /// 即使书库里没有匹配的章节，也按输入条数让出主线程。返回 nil 表示这轮请求已失效。
    func adoptServerProgressInBatches<Record>(
        _ records: [Record], audiobookshelf: Bool = false, isCurrent: () -> Bool,
        resolve: (Record) -> ServerProgress?, didAdopt: (Record) -> Void = { _ in }
    ) async -> Int? {
        let batchSize = 128
        var adopted = 0
        for start in stride(from: 0, to: records.count, by: batchSize) {
            if start > 0 { await Task.yield() }
            guard !Task.isCancelled, isCurrent() else { return nil }
            let end = min(start + batchSize, records.count)
            adopted += mergeServerProgress(records[start..<end], audiobookshelf: audiobookshelf, resolve: resolve, didAdopt: didAdopt)
        }
        guard !Task.isCancelled, isCurrent() else { return nil }
        return adopted
    }

    func adoptListeningProgress(
        _ records: [ServerListeningProgress], songIDsByPath: [String: String],
        excludingPath: String? = nil, protectedAtStart: String? = nil, protectedSongID: () -> String? = { nil },
        didAdopt: (String) -> Void = { _ in }, isCurrent: () -> Bool
    ) async -> Int? {
        let isABS = records.first.map {
            AudiobookshelfAPIProtocol.trackReference(from: $0.songPath) != nil
                || AudiobookshelfAPIProtocol.catalogEntryReference(from: $0.songPath) != nil
        } ?? false
        return await adoptServerProgressInBatches(records, audiobookshelf: isABS, isCurrent: isCurrent, resolve: { record in
            guard record.songPath != excludingPath, let id = songIDsByPath[record.songPath],
                  id != protectedAtStart, id != protectedSongID() else { return nil }
            return (id, record.position, record.duration, record.isFinished, record.updatedAt)
        }, didAdopt: { record in
            if let id = songIDsByPath[record.songPath] { didAdopt(id) }
        })
    }
}

/// 进度不随书目数量变化；启动、回前台与手动刷新单独读取，按服务端时间合并。
/// 同时承接 Ting Reader 与 Audiobookshelf 的有声进度同步，复用冷却、安全指纹校验、分批按 ID 查询与播放中保护。
@MainActor
@Observable
final class ServerSpokenWordProgressSyncCoordinator {
    private let defaults: UserDefaults
    private let store: SpokenWordStore
    private let sources: () -> [MusicSource]
    /// 这个源里这些 id 的歌(id 由进度记录算出)。nil:此刻答不了(曲库读不了),不是「一首都没有」。
    /// 在主线程外读(`MusicLibrary.sourceVisibleSongsOffTheMain`):一本多文件的书能带出几百个 id。
    private let songs: @MainActor (_ sourceID: String, _ songIDs: [String]) async -> [Song]?
    private let fetch: @MainActor (MusicSource) async throws -> [TingReaderListeningProgress]
    private let fetchAudiobookshelf: (@MainActor (MusicSource) async throws -> [ServerListeningProgress])?
    private let protectedSongID: () -> String?
    private let didAdopt: (Song) -> Void
    /// 一轮读取确认了可用进度后，重新判断暂停中的播放器该接哪一章。
    private let didFinishAdopting: () -> Void
    private var disabledSourceIDs: Set<String>
    private(set) var refreshingSourceIDs: Set<String> = []
    private(set) var failedSourceIDs: Set<String> = []
    @ObservationIgnored private var lastAttempt: [String: Date] = [:]
    @ObservationIgnored private var preferenceRevision: [String: Int] = [:]

    init(
        defaults: UserDefaults = .standard,
        store: SpokenWordStore = .shared,
        sources: @escaping () -> [MusicSource],
        songs: @escaping @MainActor (_ sourceID: String, _ songIDs: [String]) async -> [Song]?,
        fetch: @escaping @MainActor (MusicSource) async throws -> [TingReaderListeningProgress],
        fetchAudiobookshelf: (@MainActor (MusicSource) async throws -> [ServerListeningProgress])? = nil,
        protectedSongID: @escaping () -> String?,
        didAdopt: @escaping (Song) -> Void = { _ in },
        didFinishAdopting: @escaping () -> Void = {}
    ) {
        self.defaults = defaults
        self.store = store
        self.sources = sources
        self.songs = songs
        self.fetch = fetch
        self.fetchAudiobookshelf = fetchAudiobookshelf
        self.protectedSongID = protectedSongID
        self.didAdopt = didAdopt
        self.didFinishAdopting = didFinishAdopting
        disabledSourceIDs = Set(defaults.stringArray(forKey: Self.defaultsKey) ?? [])
    }
}

extension ServerSpokenWordProgressSyncCoordinator {
    private static let defaultsKey = "primuse.ting-reader-progress-auto-sync.disabled.v1"
    static let cooldown: TimeInterval = 30

    var hasSources: Bool { sources().contains(where: supportsSource) }

    static func supports(_ source: MusicSource) -> Bool {
        source.type == .tingReader && source.isEnabled && !source.isDeleted
    }

    func supportsSource(_ source: MusicSource) -> Bool {
        guard source.isEnabled, !source.isDeleted else { return false }
        if source.type == .tingReader { return true }
        return source.type == .audiobookshelf && fetchAudiobookshelf != nil
    }

    func isEnabled(for sourceID: String) -> Bool { !disabledSourceIDs.contains(sourceID) }

    func setEnabled(_ enabled: Bool, for sourceID: String) {
        if enabled { disabledSourceIDs.remove(sourceID) }
        else { disabledSourceIDs.insert(sourceID) }
        preferenceRevision[sourceID, default: 0] += 1
        lastAttempt.removeValue(forKey: sourceID)
        defaults.set(Array(disabledSourceIDs).sorted(), forKey: Self.defaultsKey)
    }

    func refresh(sourceID: String? = nil, manual: Bool = false) async {
        for source in sources() where supportsSource(source) && (sourceID == nil || source.id == sourceID) {
            guard !Task.isCancelled else { return }
            guard manual || isEnabled(for: source.id),
                  manual || lastAttempt[source.id].map({ Date().timeIntervalSince($0) >= Self.cooldown }) != false,
                  refreshingSourceIDs.insert(source.id).inserted else { continue }
            defer { refreshingSourceIDs.remove(source.id) }
            lastAttempt[source.id] = Date()
            failedSourceIDs.remove(source.id)
            let fingerprint = MusicSourceSecurityRevision.scopedFingerprint(for: source)
            let revision = preferenceRevision[source.id, default: 0]
            let protectedAtStart = protectedSongID()
            do {
                switch source.type {
                case .tingReader:
                    try await refreshTingReader(
                        source: source,
                        manual: manual,
                        fingerprint: fingerprint,
                        revision: revision,
                        protectedAtStart: protectedAtStart
                    )
                case .audiobookshelf:
                    try await refreshAudiobookshelf(
                        source: source,
                        manual: manual,
                        fingerprint: fingerprint,
                        revision: revision,
                        protectedAtStart: protectedAtStart
                    )
                default:
                    continue
                }
            } catch is CancellationError {
                return
            } catch {
                failedSourceIDs.insert(source.id)
                plog("Spoken-word server progress refresh failed (\(source.type.rawValue)): \(LogRedactionPolicy.errorSummary(error))")
            }
        }
    }

    private func validatedCurrentSource(
        id: String,
        manual: Bool,
        fingerprint: String,
        revision: Int
    ) -> MusicSource? {
        guard !Task.isCancelled,
              manual || (isEnabled(for: id) && preferenceRevision[id, default: 0] == revision),
              let current = sources().first(where: { $0.id == id }), supportsSource(current),
              MusicSourceSecurityRevision.scopedFingerprint(for: current) == fingerprint else {
            return nil
        }
        return current
    }

    /// 每批至多 5,000 个向曲库要，避免源内列表上限截断靠后的章节或条目。
    /// 有一批答不了返回 nil，调用方整轮跳过且不进冷却。读在主线程外,回来后调用方要再确认一次源。
    private func resolveSongs(sourceID: String, ids: [String]) async -> [Song]? {
        var seen = Set<String>()
        let unique = ids.filter { seen.insert($0).inserted }
        var resolved: [Song] = []
        for start in stride(from: 0, to: unique.count, by: LibraryScale.maxMaterializedRows) {
            let end = min(unique.count, start + LibraryScale.maxMaterializedRows)
            guard let batch = await songs(sourceID, Array(unique[start..<end])) else { return nil }
            resolved.append(contentsOf: batch)
        }
        return resolved
    }

    private func refreshTingReader(
        source: MusicSource,
        manual: Bool,
        fingerprint: String,
        revision: Int,
        protectedAtStart: String?
    ) async throws {
        let records = try await fetch(source)
        guard validatedCurrentSource(
            id: source.id,
            manual: manual,
            fingerprint: fingerprint,
            revision: revision
        ) != nil else { return }
        let chapterIDs = records.map { TingReaderCatalogBook.songID(sourceID: source.id, chapterID: $0.chapterID) }
        let bookEntryIDs = Array(Set(records.map {
            TingReaderAPIProtocol.catalogEntrySongID(sourceID: source.id, bookID: $0.bookID)
        }))
        guard let sourceSongs = await resolveSongs(sourceID: source.id, ids: chapterIDs + bookEntryIDs) else {
            lastAttempt[source.id] = nil
            plog("Ting Reader progress refresh skipped: the library cannot read the reported chapters now")
            return
        }
        guard let current = validatedCurrentSource(
            id: source.id,
            manual: manual,
            fingerprint: fingerprint,
            revision: revision
        ) else { return }
        var byChapter: [String: Song] = [:]
        var bookEntriesByBookID: [String: Song] = [:]
        for song in sourceSongs where song.sourceID == source.id && !current.excludedServerLibraryIDs.contains(song.serverLibraryID ?? "") {
            if let ref = TingReaderAPIProtocol.trackReference(from: song.filePath) {
                if byChapter[ref.chapterID] == nil { byChapter[ref.chapterID] = song }
            } else if let catalogRef = TingReaderAPIProtocol.catalogEntryReference(from: song.filePath) {
                if bookEntriesByBookID[catalogRef.bookID] == nil { bookEntriesByBookID[catalogRef.bookID] = song }
            }
        }
        // 单章进度直接记入 SpokenWordStore(按确定性章节 songID)，供打开书籍详情页或续播该章时直接命中。
        var directChapterEntries: [SpokenWordStore.ServerProgress] = []
        var newestByBook: [String: TingReaderListeningProgress] = [:]
        for record in records where bookEntriesByBookID[record.bookID] != nil {
            let chapterSongID = TingReaderCatalogBook.songID(sourceID: source.id, chapterID: record.chapterID)
            guard chapterSongID != protectedAtStart, chapterSongID != protectedSongID() else { continue }
            let p = record.progress
            directChapterEntries.append((chapterSongID, p.position, p.duration, p.isFinished, p.updatedAt))
            if let prev = newestByBook[record.bookID] {
                if p.updatedAt.timeIntervalSinceReferenceDate > prev.progress.updatedAt.timeIntervalSinceReferenceDate {
                    newestByBook[record.bookID] = record
                }
            } else {
                newestByBook[record.bookID] = record
            }
        }
        if !directChapterEntries.isEmpty {
            _ = store.adoptServerProgress(directChapterEntries[...], audiobookshelf: false)
        }
        for (bookID, latest) in newestByBook where !latest.progress.isFinished {
            let chapterSongID = TingReaderCatalogBook.songID(sourceID: source.id, chapterID: latest.chapterID)
            let ref = ServerPagedBookReference(provider: .tingReader, sourceID: source.id, itemID: bookID)
            ServerPagedBookResumeStore.record(
                bookKey: ref.serverBookKey,
                chapterSongID: chapterSongID,
                updatedAt: latest.progress.updatedAt
            )
        }
        // 若本地是书籍级代表行，把每本书最新未完结章节的更新时间同步到代表行，驱动书架「继续收听」排序与进度显示。
        var bookLevelRecords: [TingReaderListeningProgress] = Array(newestByBook.values)
        for record in records where byChapter[record.chapterID] != nil {
            bookLevelRecords.append(record)
        }
        await apply(bookLevelRecords, source: current, manual: manual, fingerprint: fingerprint, revision: revision,
                    protectedAtStart: protectedAtStart,
                    songForRecord: { byChapter[$0.chapterID] ?? bookEntriesByBookID[$0.bookID] }) { record, song in
            if let trackRef = TingReaderAPIProtocol.trackReference(from: song.filePath) {
                guard trackRef.bookID == record.bookID else { return nil }
                let progress = record.progress
                return (song.id, progress.position, progress.duration, progress.isFinished, progress.updatedAt)
            }
            guard TingReaderAPIProtocol.catalogEntryReference(from: song.filePath)?.bookID == record.bookID else { return nil }
            let progress = record.progress
            // 单章听完不等于整本书听完：代表行在单章完结时保留非零在听位置，避免把整本书误标为已听完。
            let bookDuration = song.duration > 0 ? song.duration : max(progress.duration * 2, 1)
            let bookPosition = progress.isFinished ? min(max(1, progress.duration), bookDuration * 0.5) : max(1, progress.position)
            return (song.id, bookPosition, bookDuration, false, progress.updatedAt)
        }
    }

    private func refreshAudiobookshelf(
        source: MusicSource,
        manual: Bool,
        fingerprint: String,
        revision: Int,
        protectedAtStart: String?
    ) async throws {
        guard let fetchAudiobookshelf else { return }
        let records = try await fetchAudiobookshelf(source)
        // ID 只由条目和文件身份决定，扩展名变动不影响匹配。哈希和路径解析离开主线程，
        // 每次只保留一批曲库模型，避免一部长书独占整轮刷新。
        func current() -> MusicSource? {
            validatedCurrentSource(id: source.id, manual: manual, fingerprint: fingerprint, revision: revision)
        }
        var hasListeningProgress = false
        let limit = LibraryScale.maxMaterializedRows
        for start in stride(from: 0, to: records.count, by: limit) {
            guard current() != nil else { return }
            let slice = records[start...].prefix(limit)
            let matched = await Task.detached(priority: .utility) {
                slice.compactMap { record -> (String, ServerListeningProgress)? in
                    if let catalogRef = AudiobookshelfAPIProtocol.catalogEntryReference(from: record.songPath) {
                        let id = AudiobookshelfAPIProtocol.catalogEntrySongID(
                            sourceID: source.id,
                            itemID: catalogRef.itemID,
                            kind: catalogRef.kind
                        )
                        return (id, record)
                    }
                    guard let id = AudiobookshelfAPIProtocol.songID(sourceID: source.id, trackPath: record.songPath) else { return nil }
                    return (id, record)
                }
            }.value
            guard current() != nil else { return }
            guard let batch = await resolveSongs(sourceID: source.id, ids: matched.map(\.0)) else {
                lastAttempt[source.id] = nil
                plog("Audiobookshelf progress refresh skipped: the library cannot read the reported items now")
                return
            }
            guard let validated = current() else { return }
            let byID = Dictionary(batch.compactMap { song -> (String, Song)? in
                guard song.sourceID == source.id,
                      !validated.excludedServerLibraryIDs.contains(song.serverLibraryID ?? "") else { return nil }
                return (song.id, song)
            }, uniquingKeysWith: { first, _ in first })
            func song(for id: String) -> Song? {
                // tvOS 的曲库通常存短 ID，迁移中的快照也可能保留服务端长 ID。
                byID[id] ?? byID[TVScanPipelinePolicy.canonicalSongID(id)]
            }
            guard await store.adoptServerProgressInBatches(matched, audiobookshelf: true, isCurrent: {
                current() != nil
            }, resolve: { id, progress in
                let playing = self.protectedSongID()
                guard let song = song(for: id), song.id != protectedAtStart, song.id != playing,
                      id != protectedAtStart, id != playing else { return nil }
                hasListeningProgress = true
                return (song.id, progress.position, progress.duration, progress.isFinished, progress.updatedAt)
            }, didAdopt: { id, _ in
                if let song = song(for: id) { self.didAdopt(song) }
            }) != nil else { return }
        }
        store.persistLocally(waitForWrite: false)
        if hasListeningProgress { didFinishAdopting() }
    }

    private func apply<Record>(
        _ records: [Record], source: MusicSource, manual: Bool, fingerprint: String, revision: Int,
        protectedAtStart: String?, songForRecord: (Record) -> Song?,
        progress: (Record, Song) -> SpokenWordStore.ServerProgress?
    ) async {
        var hasListeningProgress = false
        let adopted = await store.adoptServerProgressInBatches(records, audiobookshelf: source.type == .audiobookshelf, isCurrent: {
            self.validatedCurrentSource(id: source.id, manual: manual, fingerprint: fingerprint, revision: revision) != nil
        }, resolve: { record in
            guard let song = songForRecord(record), song.id != protectedAtStart,
                  song.id != self.protectedSongID(), let entry = progress(record, song) else { return nil }
            hasListeningProgress = true
            return entry
        }, didAdopt: { record in
            if let song = songForRecord(record) { self.didAdopt(song) }
        })
        guard adopted != nil else { return }
        store.persistLocally(waitForWrite: false)
        if hasListeningProgress { didFinishAdopting() }
    }
}

/// 每轮重新读取 /me。短期只复用完全相同的进度换算结果，不挤掉播放、章节和文字稿需要的条目。
actor AudiobookshelfProgressReader {
    private struct Projection {
        let records: [AudiobookshelfMediaProgress]
        let tracks: [[ServerListeningProgress]]
        let libraryID: String
        let expires: ContinuousClock.Instant
    }
    private var cached: [String: Projection] = [:]

    func cachedTracks(
        for id: String, records: [AudiobookshelfMediaProgress], excluding: Set<String>
    ) -> [ServerListeningProgress]? {
        guard let hit = cached[id], hit.expires > .now, hit.records == records else { return nil }
        if excluding.contains(hit.libraryID) { return [] }
        return hit.tracks.isEmpty ? nil : hit.tracks.flatMap { $0 }
    }

    func read(
        _ records: [AudiobookshelfMediaProgress], client: AudiobookshelfServiceClient, excluding: Set<String>
    ) async throws -> [ServerListeningProgress] {
        try Task.checkCancellation()
        var ids = [String]()
        var indices = [String: [Int]]()
        for (index, record) in records.enumerated() where record.lastUpdate != nil {
            if indices[record.libraryItemID] == nil { ids.append(record.libraryItemID) }
            indices[record.libraryItemID, default: []].append(index)
        }
        guard !ids.isEmpty else { return [] }
        var output = [[ServerListeningProgress]](repeating: [], count: records.count)
        var next: [String: Projection] = [:]
        var available = AudiobookshelfRecentItems.defaultMaximumTracks
        var pending = [String]()
        var received = false
        var failure: Error?

        func accept(_ value: Projection, id: String, positions: [Int]) {
            received = true
            if !excluding.contains(value.libraryID) {
                for (i, tracks) in zip(positions, value.tracks) { output[i] = tracks }
            }
            let weight = max(positions.count, value.tracks.reduce(0) { $0 + $1.count })
            if weight <= available, next.count < AudiobookshelfAPIProtocol.recentProgressItemLimit {
                next[id] = value
                available -= weight
            }
        }

        for id in ids {
            guard let positions = indices[id], let hit = cached[id], hit.expires > .now,
                  !hit.tracks.isEmpty || excluding.contains(hit.libraryID),
                  hit.records.elementsEqual(positions.lazy.map({ records[$0] })) else {
                pending.append(id)
                continue
            }
            accept(hit, id: id, positions: positions)
        }

        var start = 0
        while start < pending.count {
            try Task.checkCancellation()
            var end = start
            var duration: TimeInterval = 0
            // 进度没有文件数，播客和时长未知的书每批至多四个，长书按总时长缩小批次。
            while end < pending.count, end - start < AudiobookshelfAPIProtocol.recentProgressItemLimit {
                guard let group = indices[pending[end]], let index = group.first else { throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.invalidPageCount")) }
                let record = records[index]
                let seconds = group.count > 500 ? .infinity
                    : record.episodeID == nil && record.duration > 0 ? record.duration : 12 * 3600
                if end > start, duration + seconds > 48 * 3600 { break }
                duration += seconds
                end += 1
            }
            let batch = Array(pending[start..<end])
            start = end
            let items: [String: AudiobookshelfCatalogItem]
            do {
                let expansion = try await client.expandedCatalogItems(ids: batch)
                if expansion.items.isEmpty, let error = expansion.unreadError { throw error }
                items = expansion.items
            } catch {
                try Task.checkCancellation()
                if error is CancellationError || (error as? URLError)?.code == .cancelled
                    || (error as? AudiobookshelfServiceError) == .authenticationFailed { throw error }
                switch error {
                case AudiobookshelfServiceError.badServerResponse(403), AudiobookshelfServiceError.badServerResponse(404):
                    continue
                default:
                    failure = error
                    continue
                }
            }
            for id in batch {
                try Task.checkCancellation()
                guard let item = items[id], let positions = indices[id] else { continue }
                let group = positions.map { records[$0] }
                if excluding.contains(item.libraryID) {
                    accept(Projection(records: group, tracks: [], libraryID: item.libraryID,
                                      expires: .now + .seconds(120)), id: id, positions: positions)
                    continue
                }
                let episodeIndex = item.episodeIndex(forProgressCount: group.count)
                let tracks = group.map { record -> [ServerListeningProgress] in
                    guard let stamp = record.lastUpdate else { return [] }
                    return item.trackProgress(from: record, episodeIndex: episodeIndex).map { track in
                        ServerListeningProgress(
                            songPath: AudiobookshelfAPIProtocol.trackPath(
                                itemID: id, kind: track.kind, fileExtension: track.fileExtension
                            ), position: track.position, duration: track.duration,
                            isFinished: track.isFinished, updatedAt: stamp
                        )
                    }
                }
                accept(Projection(records: group, tracks: tracks, libraryID: item.libraryID,
                                  expires: .now + .seconds(120)), id: id, positions: positions)
            }
        }
        try Task.checkCancellation()
        if !received, let failure { throw failure }
        cached = next
        return output.flatMap { $0 }
    }
}

/// 详情页、续听和后台预取共用同一份单书索引。仅保留最近打开的几本书，不持有章节模型。
@MainActor
final class PagedSpokenWordProgress {
    private static var recent: [PagedSpokenWordProgress] = []
    private let reference: ServerPagedBookReference
    private var index = ServerPagedBookProgressIndex()

    private init(_ reference: ServerPagedBookReference) {
        self.reference = reference
    }

    static func forBook(_ reference: ServerPagedBookReference) -> PagedSpokenWordProgress {
        let entry: PagedSpokenWordProgress
        if let i = recent.firstIndex(where: { $0.reference == reference }) {
            entry = recent.remove(at: i)
        } else {
            entry = PagedSpokenWordProgress(reference)
            if recent.count == 4 { recent.removeFirst() }
        }
        recent.append(entry)
        return entry
    }

    func receive(_ page: ServerBookChapterPage, store: SpokenWordStore = .shared) {
        if !page.progressRecords.isEmpty {
            let entries: [SpokenWordStore.ServerProgress] = page.progressRecords.map {
                ($0.songID, $0.position, $0.duration, $0.isFinished, $0.updatedAt)
            }
            let adopted = store.adoptServerProgress(entries[...], audiobookshelf: reference.provider == .audiobookshelf)
            if adopted > 0 { store.persistLocally(waitForWrite: false) }
        }
        if !reference.isPodcast { index.include(page, progress: store.progress(forSongID:)) }
        // 浏览另一页不能用请求时间覆盖更新的本机续听位置。
        if let id = page.resumeSongID, let stamp = store.position(forSongID: id)?.updatedAt {
            ServerPagedBookResumeStore.record(
                bookKey: reference.serverBookKey, chapterSongID: id, chapterIndex: page.resumeIndex, updatedAt: stamp
            )
        }
    }

    func startPage(
        requestedID: String? = nil, requestedIndex: Int? = nil,
        pageSize: Int = ServerBookChapterPage.defaultPageSize,
        store: SpokenWordStore = .shared,
        fetch: (Int) async throws -> ServerBookChapterPage
    ) async throws -> (page: ServerBookChapterPage, startSongID: String?) {
        let key = reference.serverBookKey
        let previous = ServerPagedBookResumeStore.anchor(forBookKey: key)
        let initial = requestedIndex ?? previous?.chapterIndex ?? 0
        var page = try await fetch(ServerBookChapterPage.pageOffset(containingIndex: initial, pageSize: pageSize))
        let anchor = ServerPagedBookResumeStore.anchor(forBookKey: key)
        let wanted = requestedID ?? anchor?.chapterSongID ?? page.resumeSongID
        let ordinal = requestedIndex ?? anchor?.chapterIndex ?? page.resumeIndex
        if page.offset > 0 && page.songs.isEmpty {
            page = try await fetch(0)
        } else if let ordinal, (0..<page.totalCount).contains(ordinal),
                  !page.songs.contains(where: { $0.id == wanted }) {
            let target = ServerBookChapterPage.pageOffset(containingIndex: ordinal, pageSize: pageSize)
            if target != page.offset { page = try await fetch(target) }
        }
        if let requestedIndex, requestedID == nil, page.songs.indices.contains(requestedIndex - page.offset) {
            return (page, page.songs[requestedIndex - page.offset].id)
        }
        if let playable = page.songs.first(where: { song in
            song.id == wanted && (requestedID != nil || !store.isFinished(songID: song.id)
                || store.position(forSongID: song.id) != nil)
        }) {
            return (page, playable.id)
        }
        if !reference.isPodcast, !page.songs.isEmpty, page.songs.allSatisfy({ store.isFinished(songID: $0.id) }) {
            let first = index.firstUnfinishedIndex(totalCount: page.totalCount, progress: store.progress(forSongID:)) ?? 0
            let target = ServerBookChapterPage.pageOffset(containingIndex: first, pageSize: pageSize)
            if target != page.offset { page = try await fetch(target) }
        }
        let firstUnfinished = page.songs.first { !store.isFinished(songID: $0.id) }
        return (page, firstUnfinished?.id ?? page.songs.first?.id)
    }

    func project(
        _ window: SpokenWordBook, offset: Int, totalCount: Int, totalDuration: TimeInterval,
        store: SpokenWordStore = .shared
    ) -> SpokenWordBook {
        guard !reference.isPodcast, totalCount > 1, window.id == reference.serverBookKey else { return window }
        #if os(tvOS)
        let entryID = TVScanPipelinePolicy.canonicalSongID(reference.catalogEntrySongID)
        #else
        let entryID = reference.catalogEntrySongID
        #endif
        return index.project(
            window, offset: offset, totalCount: totalCount, totalDuration: totalDuration,
            catalog: store.progress(forSongID: entryID),
            anchor: ServerPagedBookResumeStore.anchor(forBookKey: reference.serverBookKey),
            progress: store.progress(forSongID:)
        )
    }
}
