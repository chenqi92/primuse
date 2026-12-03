import Foundation
import Observation
import PrimuseKit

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
        let ids = records.map { TingReaderCatalogBook.songID(sourceID: source.id, chapterID: $0.chapterID) }
        guard let sourceSongs = await resolveSongs(sourceID: source.id, ids: ids) else {
            lastAttempt[source.id] = nil
            plog("Ting Reader progress refresh skipped: the library cannot read the reported chapters now")
            return
        }
        // 读曲库时让出了主线程:源可能刚被关掉同步、换了账号或删掉,再确认一次才写进度。
        guard let current = validatedCurrentSource(
            id: source.id,
            manual: manual,
            fingerprint: fingerprint,
            revision: revision
        ) else { return }
        let byChapter = Dictionary(
            sourceSongs.compactMap { song -> (String, Song)? in
                guard song.sourceID == source.id,
                      !current.excludedServerLibraryIDs.contains(song.serverLibraryID ?? ""),
                      let ref = TingReaderAPIProtocol.trackReference(from: song.filePath) else { return nil }
                return (ref.chapterID, song)
            }, uniquingKeysWith: { first, _ in first }
        )
        var hasListeningProgress = false
        for record in records {
            guard let song = byChapter[record.chapterID],
                  TingReaderAPIProtocol.trackReference(from: song.filePath)?.bookID == record.bookID,
                  song.id != protectedAtStart, song.id != protectedSongID() else { continue }
            let progress = record.progress
            hasListeningProgress = true
            if store.adoptServerProgress(
                songID: song.id, position: progress.position, duration: progress.duration,
                isFinished: progress.isFinished, updatedAt: progress.updatedAt
            ) {
                didAdopt(song)
            }
        }
        store.persistLocally()
        if hasListeningProgress { didFinishAdopting() }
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
        guard validatedCurrentSource(
            id: source.id,
            manual: manual,
            fingerprint: fingerprint,
            revision: revision
        ) != nil else { return }
        let ids = records.compactMap { AudiobookshelfAPIProtocol.songID(sourceID: source.id, trackPath: $0.songPath) }
        guard let sourceSongs = await resolveSongs(sourceID: source.id, ids: ids) else {
            lastAttempt[source.id] = nil
            plog("Audiobookshelf progress refresh skipped: the library cannot read the reported items now")
            return
        }
        // 同上:读曲库时让出了主线程,再确认一次源。
        guard let current = validatedCurrentSource(
            id: source.id,
            manual: manual,
            fingerprint: fingerprint,
            revision: revision
        ) else { return }
        let byPath = Dictionary(
            sourceSongs.compactMap { song -> (String, Song)? in
                guard song.sourceID == source.id,
                      !current.excludedServerLibraryIDs.contains(song.serverLibraryID ?? "") else { return nil }
                return (song.filePath, song)
            }, uniquingKeysWith: { first, _ in first }
        )
        var hasListeningProgress = false
        for progress in records {
            guard let song = byPath[progress.songPath],
                  song.id != protectedAtStart, song.id != protectedSongID() else { continue }
            hasListeningProgress = true
            if store.adoptServerProgress(
                songID: song.id, position: progress.position, duration: progress.duration,
                isFinished: progress.isFinished, updatedAt: progress.updatedAt
            ) {
                didAdopt(song)
            }
        }
        store.persistLocally()
        if hasListeningProgress { didFinishAdopting() }
    }
}
