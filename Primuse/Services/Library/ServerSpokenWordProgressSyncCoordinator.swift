import Foundation
import Observation
import PrimuseKit

/// 进度不随书目数量变化；启动、回前台与手动刷新单独读取，按服务端时间合并。
/// 同时承接听书服务端（Ting Reader 与 Audiobookshelf）的有声进度同步，复用冷却、安全指纹校验与播放中保护。
@MainActor
@Observable
final class TingReaderProgressSyncCoordinator {
    private let defaults: UserDefaults
    private let store: SpokenWordStore
    private let sources: () -> [MusicSource]
    /// 这个源的歌。nil:此刻答不了(歌曲模型不在内存里),不是「一首都没有」。
    private let songs: (String) -> [Song]?
    private let fetch: @MainActor (MusicSource) async throws -> [TingReaderListeningProgress]
    private let fetchAudiobookshelf: (@MainActor (MusicSource, [String]) async throws -> [ServerListeningProgress])?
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
        songs: @escaping (String) -> [Song]?,
        fetch: @escaping @MainActor (MusicSource) async throws -> [TingReaderListeningProgress],
        fetchAudiobookshelf: (@MainActor (MusicSource, [String]) async throws -> [ServerListeningProgress])? = nil,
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

extension TingReaderProgressSyncCoordinator {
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

    private func refreshTingReader(
        source: MusicSource,
        manual: Bool,
        fingerprint: String,
        revision: Int,
        protectedAtStart: String?
    ) async throws {
        let records = try await fetch(source)
        guard let current = validatedCurrentSource(
            id: source.id,
            manual: manual,
            fingerprint: fingerprint,
            revision: revision
        ) else { return }
        // 曲库答不了这个源有哪些章节:这一轮什么也不对,也不算试过(不进冷却),曲库装好后的下一次照常对。
        guard let sourceSongs = songs(source.id) else {
            lastAttempt[source.id] = nil
            plog("Ting Reader progress refresh skipped: the library cannot list the source's chapters now")
            return
        }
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
        guard let initialSongs = songs(source.id) else {
            lastAttempt[source.id] = nil
            plog("Audiobookshelf progress refresh skipped: the library cannot list the source's items now")
            return
        }
        let candidatePaths = initialSongs.compactMap { song -> String? in
            guard song.sourceID == source.id,
                  !source.excludedServerLibraryIDs.contains(song.serverLibraryID ?? ""),
                  AudiobookshelfAPIProtocol.trackReference(from: song.filePath) != nil else { return nil }
            return song.filePath
        }
        guard !candidatePaths.isEmpty else { return }
        let records = try await fetchAudiobookshelf(source, candidatePaths)
        guard let current = validatedCurrentSource(
            id: source.id,
            manual: manual,
            fingerprint: fingerprint,
            revision: revision
        ) else { return }
        guard let latestSongs = songs(source.id) else {
            lastAttempt[source.id] = nil
            return
        }
        let byPath = Dictionary(
            latestSongs.compactMap { song -> (String, Song)? in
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
